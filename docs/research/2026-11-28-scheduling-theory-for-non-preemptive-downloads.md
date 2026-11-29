# Scheduling on-screen vs. backlog downloads under non-preemption

Research pass, 2026-11-28. This is theory plus published practice, applied to Otos's materialization
scheduler. The numbers in section 3 are illustrative and use the stated assumptions. They are not
measurements of any library.

## 0. The problem in model terms

- **Resource:** one bottleneck, the provider's download bandwidth B (and possibly its own internal
  concurrency). App-level "slots" are only an admission token, not the resource.
- **Class F (foreground, on-screen):** the user is waiting on it. Its value lies in latency, and the
  demand set is replaced wholesale on every scroll.
- **Class B (backlog):** about 150,000 items that must all be fetched. Its value lies in throughput only. The
  class is *saturated*: its queue never empties in practice, so it always has work ready to start.
- **Service is non-preemptive:** an issued fetch cannot be reprioritized, and cancelling it may not stop
  the transfer.
- **Size variance is about 1000x:** photos run 1–6 MB and videos 100 MB–1 GB.
- **No fetch is ever wasted.** Every item must eventually be downloaded, so a stale on-screen fetch is
  still backlog progress. Staleness changes the *order* of work, never whether it is worth doing.
  This fact makes the stale-demand question much easier than in web serving, where an abandoned
  request is pure waste.

## 1. The right theoretical model

### 1.1 Non-preemptive priority queue (M/G/1 and M/G/c with classes), Cobham's formula

In an M/G/1 queue with K non-preemptive priority classes (FCFS within a class), class k's mean
queueing wait is given by **Cobham's formula**:

    E[Wq_k] = E[R] / ((1 - σ_{k-1}) (1 - σ_k)),    σ_k = ρ_1 + … + ρ_k
    E[R]    = ½ Σ_{all classes j} λ_j E[S_j²]

E[R] is the mean residual work an arrival finds in service. **It sums over all classes, the
lower-priority ones included.** That is the exact cost non-preemption imposes: a high-priority
arrival cannot jump the job already in service, so it waits out that job's residual. For a saturated
low-priority class, the server is always busy, and the top class's wait tends to

    E[Wq_F] ≈ (E[S_B²] / (2 E[S_B])) / (1 - ρ_F)

The quantity E[S²]/(2E[S]) is the **mean residual life**, and it is the inspection paradox. An
arrival is more likely to land during a long job, so it waits on the second moment of the backlog's
size distribution, not on its mean. Priority does nothing about this term. Only *what is in service
when F arrives* changes it.

Kleinrock's conservation law applies to any non-preemptive, work-conserving discipline:
Σ ρ_k W_k is invariant. Priority only moves waiting from one class to another. That is fine here,
because class B's waiting time has zero cost. The cμ rule (Smith's rule) says to order classes by
cost per unit of service. F has a high cost and B has near-zero cost. *Within* B, each item is worth
"one thumbnail", so the order is shortest-first.

Multi-server (M/G/c) has no exact closed form for general service. The arrival waits for the
*first* of c in-flight jobs to finish, which is roughly the minimum of c residuals (see section 3).

Sources:
- Technion IE recitation, "M/G/1 with priorities". Derives Cobham's formula, E(R)=½Σλ_k E(S_k²),
  and the cμ rule: https://serveng.technion.ac.il/files/Recitations/rec13_gen.pdf
- CUHK CSC5420, priority queues and the conservation law:
  https://webarchive.lib.cuhk.edu.hk/20210324161124mp_/http:/www.cse.cuhk.edu.hk/~cslui/CSC5420/priority.pdf
- Harchol-Balter, *Performance Modeling and Design of Computer Systems* (Cambridge 2013). See ch. 23
  (M/G/1 and the inspection paradox), ch. 29 (non-preemptive non-size-based policies) and ch. 30
  (non-preemptive size-based policies, including priority queues):
  https://www.cambridge.org/core/books/performance-modeling-and-design-of-computer-systems/mg1-queue-and-the-inspection-paradox/D78FBA4A6A08631C626E919CA1DB4E5D ,
  https://www.cambridge.org/core/books/performance-modeling-and-design-of-computer-systems/scheduling-nonpreemptive-sizebased-policies/D3E1F2E1D97E25473C0DB84A6BEB4362 ,
  https://www.cs.cmu.edu/~harchol/PerformanceModeling/book.html
- On heavy tails: in the two-class M/G/1 queue, the waiting-time tail is governed by the heaviest
  service-time tail (Tilburg):
  https://repository.tilburguniversity.edu/server/api/core/bitstreams/bd8e237a-0e5a-4b63-b139-084504f2f06b/content

### 1.2 But the server is a shared pipe: processor sharing, not FCFS slots

A download does not have a fixed service time. Concurrent transfers share B, approximately fairly
under TCP. That is **processor sharing (PS)** at the bottleneck, and PS changes what a large job
costs a small one.

- **Under PS, a large job never blocks a small one. It only slows it.** Suppose a foreground photo
  of size s is in flight with k background flows. Fair sharing means no background flow can take more
  bytes than the photo during the photo's lifetime. Hence
  `T_F ≤ (k+1)·s / B`, independent of how large the background jobs are.
- **Under FCFS inside the provider, a large job does block.** If the provider serializes fetches,
  the photo waits behind the residual bytes ahead of it, which can be up to 1 GB.
- **A bound that holds under either discipline:** if no new background is admitted after F arrives
  and the provider is work-conserving, then
  `T_F ≤ (s + W_B) / B`, where W_B is the background *bytes still in flight*.

So the two levers are **the number of background flows in flight** (the PS bound) and **background
bytes in flight** (the universal bound). A count of slots shared by both classes is neither.

**Unknown, and it decides which bound binds:** whether the OneDrive File Provider runs concurrent
`fetchContents` transfers in parallel with fair sharing, or queues them internally. Measure it.
Start one large fetch, then a small one. If the small one completes in about s/(B/2), the transfers
are shared. If it completes in about the large one's residual, the provider serializes them. Do not
assume either.

### 1.3 Head-of-line blocking and the observed 45 s

The observed failure is the textbook case. On-screen requests shared the background slots. The
slots were held by 36 s videos, and freed slots were taken by background work again, or by one
foreground item at a time. Two separate mechanisms are at work:

1. **Slot HOL blocking.** F waits for a token held by B. Strict priority on token *acquisition* fixes
   the "background refills the slot first" race, but not the residual wait (section 1.1).
2. **Bandwidth dilution.** Even with a token, F shares B with every in-flight B flow (section 1.2).

Dean & Barroso, "The Tail at Scale" (CACM 2013) gives three rules that map directly onto this:

- "Differentiated service classes can be used to prefer scheduling requests for which a user is
  waiting over non-interactive requests."
- "Keep low-level queues short so higher-level policies take effect more quickly". Google's storage
  servers keep "few operations outstanding in the operating system's disk queue" and keep their own
  priority queues instead. This is the non-preemptible-downstream-queue lesson. The provider is
  Otos's "OS disk queue", so Otos should issue little to it and hold the rest in its own queue.
- "Reducing head-of-line blocking": break long-running requests into smaller ones (time-slicing).

  https://research.google/pubs/pub40801/ (PDF:
  https://www.andrew.cmu.edu/user/gaurij/18-847F-Readings/tail_at_scale.pdf)

### 1.4 Capacity reservation (telecom trunk reservation)

**Trunk reservation:** a low-priority call is admitted only if more than r circuits are free. A
priority call is admitted whenever any circuit is free.

- CCITT E.525 describes trunk reservation as robust to load variations and to the choice of
  parameter: https://stuff.mit.edu/afs/net/dev/reference/ccitt/1992/e/e525.asc
- Hunt & Laws (Ann. Appl. Probab. 1997) call it "simple, robust and extremely effective", and show
  it is asymptotically optimal in single-resource loss systems under heavy traffic:
  https://www.projecteuclid.org/download/pdf_1/euclid.aoap/1043862424
- AT&T/Bell Labs applied it to emergency (NSEP) traffic. Priority calls got performance "close to
  that of the uncongested network" during public overload:
  https://www.nokia.com/bell-labs/publications-and-media/publications/priority-treatment-for-nsep-traffic-in-the-att-network-u/

Reservation is non-work-conserving *in tokens*. It costs background throughput only if the
remaining c−r tokens cannot saturate B. Because the scarce resource is bandwidth, reserved tokens
that sit idle cost nothing once background concurrency already reaches the saturation knee.

### 1.5 Foreground/background ("scavenger") scheduling in OSes and transports

- **Linux `IOPRIO_CLASS_IDLE`:** idle-class I/O gets disk time "only when no one else needs the
  disk". The man page warns that it "may become starved if higher priority processes are constantly
  accessing the disk". https://docs.kernel.org/7.1/_sources/block/ioprio.rst.txt ,
  https://man7.org/linux/man-pages/man2/ioprio_get.2.html
- **Windows BITS** uses "idle network bandwidth". It has one foreground and three background
  priority levels. "Lower priority jobs do not receive transfer time until all higher priority jobs
  are complete". Its guidance is to use foreground only when "the user is actively waiting".
  https://learn.microsoft.com/en-us/windows/win32/bits/about-bits ,
  https://msdn.microsoft.com/en-us/library/aa362783.aspx ,
  https://learn.microsoft.com/en-au/windows/win32/bits/network-bandwidth
- **Chromium's ResourceScheduler** is the closest analogue. It caps in-flight "delayable" (low
  priority) requests, and the cap depends on network quality. It holds them back entirely while
  layout-blocking requests are pending. Its documented logic: it "does not dispatch low priority
  requests on the network if they are expected to contend for network resources with higher
  priority requests".
  https://chromium.googlesource.com/chromium/src/+/refs/tags/77.0.3838.3/services/network/resource_scheduler.cc
- **Transport scavengers** detect queueing from one-way delay and back off:
  - LEDBAT (RFC 6817): https://www.rfc-editor.org/rfc/rfc6817
  - TCP-LP (Kuzmanovic & Knightly, IEEE/ACM ToN 2006): https://users.cs.northwestern.edu/~akuzma/rice/TCP-LP
  - Survey (RFC 6297): https://www.ietf.org/ietf-ftp/rfc/rfc6297.txt

  Otos cannot use them, because the provider owns the transport. The idea carries over as **app-level
  admission control**: background starts only while it does not contend with F. That is the
  BITS/Chromium pattern.
- **Apple `URLSession.isDiscretionary`** is the OS-level knob for deferrable transfers. It does not
  apply to File Provider fetches, and it is listed only as the Apple-platform precedent:
  https://developer.apple.com/documentation/foundation/downloading-files-in-the-background

### 1.6 Size-based scheduling (SJF/SRPT) and size segregation

- **SRPT** minimizes mean response time. Harchol-Balter et al. found that SRPT connection scheduling
  in Apache/Linux cut mean response time by 3–8x, while "negligibly penalizing large requests" under
  heavy-tailed sizes (ACM TOCS 2003): https://www.cs.cmu.edu/~harchol/Papers/tocs257.pdf .
  Non-preemptive SJF is the variant available to Otos.
- **pFabric** (SIGCOMM 2013) runs short flows first. It gives near-optimal short-flow completion
  times, including at the 99th percentile, without hurting long-flow throughput. This is the network
  version of "mice before elephants":
  https://people.csail.mit.edu/alizadeh/papers/pfabric-sigcomm13.pdf
- **SITA (size-interval task assignment)** gives short and long jobs separate servers. Under high
  variability it beats load balancing (Crovella, Harchol-Balter, Murta):
  https://www.cs.cmu.edu/~harchol/Papers/abstract-unbalancing.html . Strict segregation wastes the
  idle long server. **Cycle stealing** lets short jobs use the long server when it is idle. Short-job
  response time then drops by orders of magnitude, and long jobs are only slightly penalized:
  https://www.cs.cmu.edu/~harchol/Papers/cmu.02.158.pdf
- **Late binding** (Sparrow, SOSP 2013) decides which task to run at the moment a worker is free,
  not at enqueue time. It keeps short tasks fast even when other tasks are 1000x longer:
  https://amplab.cs.berkeley.edu/wp-content/uploads/2013/11/p69-ousterhout.pdf

### 1.7 Stale interactive demand: LIFO, deadlines, withdrawal

- **Facebook's "Fail at Scale"** combines Adaptive LIFO with CoDel. Requests are served FIFO normally
  and switch to LIFO when a queue builds, because old requests have likely already timed out. "Adaptive
  LIFO places new requests at the front of the queue, maximizing the chance that they will meet the
  deadline set by CoDel". (Summarized from https://blog.acolyer.org/2015/11/19/fail-at-scale-controlling-queue-delay/ ;
  the original is ACM Queue 2015.) HBase implements it as `AdaptiveLifoCoDelCallQueue`:
  https://hbase.apache.org/2.0/devapidocs/src-html/org/apache/hadoop/hbase/ipc/AdaptiveLifoCoDelCallQueue.html
- **Image loaders:** SDWebImage offers a LIFO execution order for scroll-driven downloads:
  https://apache.googlesource.com/incubator-weex-playground/+/7ce40246b1c21cc230bc0561f1ecdf76c24a7799/ios/Pods/SDWebImage/SDWebImage/SDWebImageDownloader.h
- **UIKit** prefetching withdraws demand that has scrolled away. `cancelPrefetchingForItemsAt` is
  documented as the place to "cancel pending data load operations when the collection view informs you
  that the data is no longer required":
  https://developer.apple.com/documentation/uikit/prefetching-collection-view-data

LIFO is a *proxy* for "still wanted", used when the server cannot know what the client still wants.
Otos *does* know: the current viewport set is a fact. Exact set replacement therefore dominates
LIFO.

- **File Provider cancellation:** the extension returns a `Progress` whose `cancellationHandler`
  should finish the fetch. Whether the provider then actually stops its network transfer is up to
  the provider, so for scheduling purposes cancellation must be treated as unreliable:
  https://developer.apple.com/forums/thread/795365

## 2. Policies that bound on-screen latency given non-preemption

Notation:
- B: bandwidth.
- s: photo size.
- r: tokens reserved for F.
- k: background flows in flight.
- k*: the smallest background concurrency that reaches about 90% of the maximum measured throughput
  (the bandwidth-delay and per-connection-cap knee; unknown for OneDrive, must be measured).
- W_B: background bytes in flight.

| Policy | What it guarantees | Cost to background throughput | Failure modes |
|---|---|---|---|
| **P0. Shared count slots** (today) | Nothing for F | None | HOL: F waits for residual of in-flight videos; background re-takes freed slots; F dilution ∝ total in-flight |
| **P1. Strict priority on shared slots** (non-preemptive) | F is next to get a slot; wait = min residual of c in-flight jobs (Cobham) | None (work-conserving) | Residual is set by E[S²]: if all c slots hold videos, wait up to a video's full time. Does not bound latency |
| **P2. Trunk reservation:** B admitted only while free tokens > r | Up to r concurrent F fetches never wait for a token | Zero, if c−r ≥ k*. Otherwise it caps background below saturation | F still shares bandwidth with in-flight B (dilution ≤ (k+1)x under PS); r stale F fetches can fill the reservation (see §4) |
| **P3. Foreground gating (BITS/Chromium/idle-class):** no new B starts while any F is pending or in flight | No *new* interference after F arrives; T_F ≤ (s+W_B)/B under any work-conserving provider; ≤ (k+1)s/B under PS | Background pauses only while the user is waiting, which is the right trade | Continuous scrolling starves B (Linux warns of this). Acceptable, because B has no latency value and resumes the moment F drains. Needs a *fact* to end the gate (F set empty), not a timer (ADR 0033) |
| **P4. Bound background by flows (k ≤ k*) and by bytes (W_B ≤ budget), not by count of items** | Makes the P3 bound small: T_F ≤ (k*+1)s/B (PS) or (s+W_B)/B (any) | None if k* is measured correctly; that is the definition of k* | A single video exceeds any byte budget a photo can tolerate. Needs P5/P6 for large jobs. k* depends on the network, so re-measure it (Chromium varies its cap by connection type) |
| **P5. Shortest-first within background** (non-preemptive SJF by known file size) | Maximizes thumbnails completed per second; lowers the chance F arrives during a video, so the E[S²] residual shrinks while photos remain in the backlog | None (work-conserving, same bytes) | Videos wait until photo backlog drains. Fine: no latency value. Order by bytes, which is known from the listing, so no guess is needed |
| **P6. Size lanes (SITA) with cycle stealing:** at most 1 large job in flight, only on the background side; small jobs may use idle large capacity, never the reverse | A large job can occupy at most one bandwidth share; under PS, F slows by at most a factor 2 because of it | Large-job throughput limited to one at a time. Costs nothing if one large flow alone reaches its share of B | Under FCFS-in-provider the large residual still blocks F. Only splitting removes that (partial fetch: `NSFileProviderPartialContentFetching`; provider support for OneDrive unknown) |
| **P7. Split service units** (time-slicing, Dean & Barroso) | Turns non-preemptive into effectively preemptive at chunk boundaries | Small per-request overhead | Not available unless the provider supports ranged/partial fetches; whole-file materialization is atomic |

**Recommended composition** (each piece is standard, and together they give a bound):

- **P2 + P3 + P4 + P5 + P6.**
  - Reserve r tokens for on-screen demand.
  - Admit background only when no on-screen demand is pending, with at most k* flows, and with
    in-flight background bytes under a budget.
  - Order the backlog smallest-first.
  - Allow at most one large item in flight, started only under the same gate.
- **Resulting on-screen guarantee:**
  - Under PS: `T_F ≤ (k* + 1)·s/B` for the first on-screen item. The guarantee for a screenful
    follows from F's own queueing among r.
  - In the worst case of a serializing provider: `T_F ≤ (s + W_B)/B`, where W_B is dominated by at
    most one large item.
- **Throughput cost:** the backlog runs at about full B whenever the user is not waiting, because
  k* saturates by definition, and B is not idle while F runs. P3 is work-conserving in bandwidth:
  F uses it.

## 3. What 1000x size variance does to the residual (illustrative)

**Assumptions** (not measured):
- Backlog of photos taking 1 s each and videos taking 36 s each.
- Fixed service times; slots are independent stationary renewal processes.
- The arrival waits for the first slot to free. This is the M/G/c strict-priority token wait (P1),
  ignoring bandwidth sharing.

| Videos by count | E[S] | Residual life E[S²]/2E[S] | Share of slot-time on videos | E[wait], c=1 | c=2 | c=4 | c=16 |
|---|---|---|---|---|---|---|---|
| 0% | 1.00 s | 0.50 s | 0% | 0.50 s | 0.33 s | 0.20 s | 0.06 s |
| 1% | 1.35 s | 5.17 s | 27% | 5.17 s | 1.23 s | 0.30 s | 0.08 s |
| 5% | 2.75 s | 11.95 s | 65% | 11.95 s | 5.40 s | 1.64 s | 0.16 s |
| 10% | 4.50 s | 14.50 s | 80% | 14.50 s | 7.85 s | 3.21 s | 0.30 s |

What the table shows:

- **Inspection paradox:** 5% of the jobs are videos, but they hold 65% of slot-time. A random
  arrival most likely finds a slot holding a video. The mean wait is 12x a photo's service time.
- **The tail is what users feel.** With 5% videos and c=4, all four slots hold videos about
  0.65⁴ ≈ 18% of the time. In that case F waits up to 36 s. Strict priority alone (P1) cannot fix
  this. Only keeping large jobs out of the slots F needs can (P2/P6). Running videos last (P5) also
  helps, because it makes the share of slot-time on videos near 0% while photos remain.
- **The mean hides it.** The mean waits look small at high c, but adding slots also adds bandwidth
  dilution, which this table ignores. With bandwidth sharing, 16 concurrent flows make each F photo
  up to 17x slower than alone. Large c fixes token waiting and makes bandwidth sharing worse. That
  is why the token count must be small (k*) and *reserved* rather than large and shared.

Bandwidth illustration:

- At B = 100 Mbit/s ≈ 12.5 MB/s, a 3 MB photo takes 0.24 s alone.
- With k = 4 background flows it takes ≤ 1.2 s under PS. With k = 16 it takes ≤ 4.1 s.
- A 450 MB video takes 36 s alone. Under a serializing provider, an F arrival behind it waits a mean
  residual of about 18 s, and up to 36 s.

## 4. Stale demand (items scrolled off before or during their fetch)

1. **Not yet issued: withdraw and demote, never drop.** Remove the item from F and return it to the
   backlog (its size-ordered position). This is UIKit's `cancelPrefetching` semantics. Dropping it is
   wrong because the item must be fetched eventually anyway.
2. **F is a set, replaced on every viewport change.** Do not append to a queue. Order the set by
   on-screen position. This dominates LIFO, which is the proxy Facebook and SDWebImage use because
   they cannot know what is still wanted. Otos can.
3. **Late binding.** Choose *which* F item to issue at the moment a reserved token frees, against
   the viewport *then*. Do not commit at request time (Sparrow). During a fast scroll this means
   intermediate screens are never issued, without any time-based debounce, which ADR 0033 would
   forbid.
4. **Already issued and gone stale: let it finish, and reclassify it.** Cancellation may not stop
   the transfer, and the bytes are useful backlog progress. On scroll-off, move it from F's
   accounting to B's. That frees its reserved token for the new viewport at once. Its bytes count
   against W_B / k, which blocks new background admissions until it drains, so the bound still
   holds.
   - Failure mode: a burst of scrolls can create up to r stale in-flight fetches. These dilute the
     new viewport's bandwidth by at most a factor (r+1) under PS. Keep r small (sized to what
     saturates F's own need, not to a screenful).
5. **Never cancel to "make room".** Under non-preemption with an unreliable cancel, cancelling can
   leave the bandwidth consumed *and* lose the result.

## 5. Measurements this design depends on (unknown today)

- **Provider discipline:** run the small-behind-large experiment from §1.2. It decides whether the
  PS bound or the bytes bound is the binding guarantee.
- **k*:** measure throughput vs. concurrency, photos and videos separately. This gives the background
  flow cap and whether one video alone reaches its share.
- **Per-fetch overhead for small files:** fixed latency vs. bytes. If small fetches are
  latency-bound rather than bandwidth-bound, F benefits from r > 1 and k* is higher.
- **Partial-content support** in the OneDrive extension (`NSFileProviderPartialContentFetching`).
  If it exists, P7 becomes available for videos.
