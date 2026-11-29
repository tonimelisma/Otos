# Admission control for File Provider downloads: method, adaptive limits, failure modes, evaluation

Date: 2026-11-28. Web research plus reasoning over the POC numbers in the brief. No code was changed.

Inputs taken as given (POC, real machine, OneDrive File Provider):

- Downloads cannot be cancelled or reprioritized once issued. The provider keeps its own queue with unpredictable order. A request issued behind 32 others took 6.0 s; alone it took 0.9 s.
- Small files (1–6 MB) are latency-bound at about 0.5–1 s each. Aggregate throughput rises with requests in flight: 1.7 MB/s at 4, 3.4 at 8, 5.5 at 16 and 8.2 at 32. Videos (300–600 MB) stream at 10–20 MB/s and share bandwidth with small files inside the provider rather than blocking them.
- The provider never acknowledges or refuses a request. The app re-asks every 1 s to detect drops.
- Provider thumbnails through QuickLook take about 0.5 s each, 32 concurrent finish in 2.2 s, and they slow about 2x while downloads run.

---

## 1. How such schedulers are designed methodically

The method used in practice has the same steps in every source, though sources name them differently. Raj Jain's *The Art of Computer Systems Performance Analysis* (Wiley, 1991) gives it as: state the goals, define the system, list services and outcomes, choose metrics, list parameters and factors, choose the evaluation technique, characterize the workload, design experiments, then analyze and present. Harchol-Balter's *Performance Modeling and Design of Computer Systems* (CUP, 2013) applies the same loop to scheduling: model, derive, simulate, validate. Applied here:

| Step | What it means for Otos | Source |
|---|---|---|
| 1. Objectives per class (SLOs) | Name the classes and give each one SLI and target: **user-waited** (photo opened, compare, export the user is watching), measured as p95 time from intent to bytes; **on-screen thumbnail**, measured as p95 time from the tile becoming visible to the thumbnail painting; **background**, measured as items per hour and the maximum age of the oldest backlog item (the starvation SLI). Set targets as percentiles, not means. | Google SRE book, ch. 4 "Service Level Objectives" https://sre.google/sre-book/service-level-objectives/ |
| 2. Workload characterization | Record the size distribution (small stills, large RAW, videos), the foreground arrival pattern (bursty: open, scrub, compare), the background backlog size, and the viewport-change rate while scrolling. Model it as **partly open**: user intents arrive regardless of completions, while the background walk is closed because each completion frees the next start. Results for open and closed models differ a lot, and size-based policies help much more in open systems. | Schroeder, Wierman, Harchol-Balter, "Open Versus Closed: A Cautionary Tale", NSDI '06 https://www.usenix.org/conference/nsdi-06/open-versus-closed-cautionary-tale |
| 3. Identify the bottleneck resource | Use USE (Utilization, Saturation, Errors) per resource: network link, provider daemon, disk. The POC already says the bottleneck is inside the provider's queue: the provider queues work and Otos cannot see the queue. "Saturation" is therefore inferred from latency inflation, the same way TCP Vegas does it. | Gregg, USE method https://www.brendangregg.com/usemethod.html ; ACM Queue version https://queue.acm.org/detail.cfm?id=2413037 |
| 4. Choose the policy | Use differentiated classes and keep the low-level queue (the provider's) short so that Otos's own priority queue decides order. Dean & Barroso describe Google's storage servers keeping "few operations outstanding in the operating system's disk queue, instead maintaining their own priority queues". This is the single most relevant prior design, because the provider queue is the non-preemptible "OS disk queue" here. | Dean & Barroso, "The Tail at Scale", CACM 2013 https://www.barroso.org/publications/TheTailAtScale.pdf |
| 5. Derive bounds | Little's law L = λW sizes concurrency and checks measurements for consistency. Cobham's formula for M/G/1 **non-preemptive** priority bounds the wait of the top class. Kleinrock's "power" (throughput ÷ delay) gives the operating knee. See below. | Little, "Little's Law as Viewed on Its 50th Anniversary", Oper. Res. 2011 http://web.mit.edu/sgraves/www/papers/Little's%20Law-Published.pdf ; Cobham 1954 (Oper. Res. 2(1):70) https://doi.org/10.1287/opre.2.1.70 ; Harchol-Balter book https://www.cs.cmu.edu/~harchol/PerformanceModeling/book.html |
| 6. Simulate | Run a discrete-event simulation of a provider model fitted to the POC, then replay recorded sessions through candidate policies (section 4). | Sparrow was evaluated by simulation plus traces: https://amplab.cs.berkeley.edu/wp-content/uploads/2013/11/p69-ousterhout.pdf |
| 7. Measure | Measure on the real provider with per-class percentiles, timed from the intent, not from issue (coordinated omission, section 4). | Tene, "How NOT to Measure Latency" https://videog.infoq.com/downloads/pdfdownloads/presentations/QConSF2015-GilTene-HowNOTtomeasureLatency.pdf |
| 8. Make it adaptive (only if needed) | Add an adaptive controller only after measurement shows that the knee moves across conditions (Wi-Fi vs. wired, OneDrive's own sync load). Otherwise use fixed N at the measured knee. | Netflix "Performance Under Load" https://netflixtechblog.medium.com/performance-under-load-3e6fa9a60581 |

### Bounds derived from the POC numbers

**Throughput curve, a Universal Scalability Law fit.** Fitting X(N) = λN / (1 + σ(N−1) + κN(N−1)) (Gunther) to the four points gives σ ≈ 0.013 and κ ≈ 0.00033, with a predicted peak near N ≈ 55 and about 9 MB/s. This is a four-point fit, so treat it as a hypothesis and measure N = 48 and 64 to confirm it. The fitted curve's implied mean per-request latency, W ∝ N/X and taken relative to N = 4, is:

| N in flight | 4 | 8 | 16 | 24 | 32 | 48 |
|---|---|---|---|---|---|---|
| X (MB/s, fit) | 1.7 | 3.2 | 5.6 | 7.2 | 8.2 | 9.0 |
| W relative to N=4 | 1.00 | 1.06 | 1.22 | 1.42 | 1.66 | 2.26 |

From 4 to 8 the throughput doubles while latency stays flat, so the provider is not saturated there. From 16 to 32 the throughput grows 1.5x while latency grows 1.36x. **The knee is around 12–24.** Kleinrock's power, X/W ∝ X²/N, is still rising slowly at 32, so throughput alone would push N higher. Foreground latency is what argues for staying near the knee.

**Little's law as a consistency check.** The summary numbers cannot be reconciled without knowing the run's mean file size. A request behind 32 that took 6.0 s implies the provider drained about 32 items in about 5 s, roughly 6 items/s. At 8.2 MB/s that means a mean of about 1.3 MB per item, while N = 4 at 1.7 MB/s with 1.3 MB items implies W ≈ 3 s per request, not 0.9 s. Record L, λ and W together for each POC run and check that L = λW holds before fitting any controller. If it doesn't hold, the instrumentation is measuring different things.

**Cobham and non-preemption: the main design consequence.** In M/G/1 non-preemptive priority, even the top class waits for the **residual service of whatever is already in service**. Cobham's W₁ = W₀ / (1 − ρ₁), where W₀ = Σλᵢ E[Sᵢ²]/2, carries every class's second moment. Here "in service" means everything already issued to the provider, because it cannot be cancelled and its internal order is unknown (the 6.0 s data point is consistent with roughly arrival-order service). Therefore:

- **Trunk reservation r protects admission, not latency.** It guarantees that a user-waited request can be *issued* at once. Once issued, it competes inside the provider with every background request already in flight.
- The user-waited bound is set by how many background requests are in flight **at the moment the user acts**: W_fg ≈ S_alone + (background bytes ahead) / X. For a target of p95 ≤ 2 s with S_alone ≈ 0.9 s and about 6 items/s, roughly 6–7 background items can be ahead. N = 32 of background in flight costs any user action about 6 s, whatever r is.
- **Foreground gating** (no new background starts while user-waited work is pending) helps only *after* the first foreground arrival, as background drains. It does nothing for the first request. Background in flight must therefore already be small whenever the user is likely to act: the app is frontmost and the user is interacting. Background may grow toward the knee only when the user is idle. BITS works this way ("Background transfers use idle network bandwidth"), and Dean & Barroso's shallow low-level queue gives the same result.
- **The video lane.** One 300–600 MB video holds a slot for 15–60 s and dominates E[S²], so it dominates W₀ in Cobham's formula. The POC says videos share bandwidth with small files rather than blocking them inside the provider, so their cost is bandwidth, not head-of-line blocking. Cap videos at 1 (at most 2) in flight, outside N, and count their bandwidth when interpreting small-file latency.

**Choosing r.** Little's law per class: r ≥ λ_fg × W_fg at the tail. Typical user-waited concurrency is 1–2 (open one item, compare two), so r = 2 covers it. A larger r only matters for user-watched bulk actions such as export. Trunk reservation comes from telephone loss networks and is the standard simple control there; Key showed it is optimal for a single resource but not exactly for networks (Key 1990, *Prob. Eng. Inf. Sci.* 4(2):203 https://www.cambridge.org/core/product/E0B10EA538E95911F9B13BCCFFE58579 ). Here there is one resource, the provider.

**Smallest-first buys little among small files.** Small files are latency-bound: 1 MB and 6 MB both take about 0.5–1 s. Service time is therefore nearly independent of size, and SJF's gain comes from size variance. Size matters *between* classes (stills, large RAW, video), which separate lanes already handle. Within the small-file backlog, order by usefulness (proximity to the viewport, likelihood of being opened) rather than by bytes. With no preemption, the policy is non-preemptive SJF, not SRPT, and its mean-response gain is smaller than SRPT's (Harchol-Balter book, ch. 30–33).

---

## 2. Fixed N versus adaptive concurrency limits

### The algorithms

- **Netflix concurrency-limits** (https://github.com/Netflix/concurrency-limits). The library treats the limit like a TCP congestion window and sizes it by Little's law ("Limit = Average RPS * Average Latency"):
  - **Vegas:** queue estimate = L × (1 − minRTT/sampleRTT). The limit goes +1 if the estimate is below α (2–3) and −1 if it is above β (4–6).
  - **Gradient2:** gradient = clamp(0.5, 1.0, rttTolerance × longRtt / shortRtt). The new limit is limit × gradient + queueSize, then EWMA-smoothed. Defaults are smoothing 0.2, rttTolerance 1.5, longWindow 600 and queueSize 4. It uses a long-window *average* rather than a minimum "because RPC latencies are bursty". It **does not grow while app-limited** (inflight < limit/2). It decays longRtt when longRtt/shortRtt > 2 so it can recover. Source: https://raw.githubusercontent.com/Netflix/concurrency-limits/master/concurrency-limits-core/src/main/java/com/netflix/concurrency/limits/limit/Gradient2Limit.java
  - **AIMD:** a loss-based limit (additive increase, multiplicative decrease on drop or timeout).
  - **Partitions:** each class gets a guaranteed share (the example uses 90% "live" and 10% "batch"), and unidentified traffic only gets excess. This is a direct analogue of r plus a background floor.
  - Blog post: https://netflixtechblog.medium.com/performance-under-load-3e6fa9a60581
- **Envoy adaptive concurrency** (gradient controller, https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/adaptive_concurrency_filter):
  - gradient = (minRTT + minRTT × buffer) / sampleRTT, where sampleRTT is a percentile such as p90. The new limit is gradient × limit + √limit (headroom).
  - It measures minRTT by **periodically pinning concurrency to a small min_concurrency**, with jitter so hosts don't probe in sync.
  - Documented pitfalls: the probe itself costs throughput and errors; health-check traffic must not be sampled; and "the filter needs full control" over concurrency, because requests that bypass it break the loop.
- **TCP Vegas** (Brakmo & Peterson, IEEE JSAC 1995, https://doi.org/10.1109/49.464716): Diff = (Expected − Actual) × BaseRTT estimates the packets queued at the bottleneck and holds it between α and β. This is the same idea as the Netflix Vegas limit.
- **BBR** (Cardwell et al., ACM Queue 2016, https://queue.acm.org/detail.cfm?id=3022184 ; spec https://datatracker.ietf.org/doc/html/draft-cardwell-iccrg-bbr-congestion-control-01):
  - BBR estimates bottleneck bandwidth (max delivery rate) and RTprop (min RTT) separately and runs at inflight ≈ BDP = BtlBw × RTprop, which is Kleinrock's optimal operating point.
  - The two estimates cannot be taken at once: bandwidth is seen only with a queue, and min RTT only without one. BBR therefore cycles pacing gain (above 1 to probe, below 1 to drain, then 1).
  - It periodically enters **ProbeRTT**: inflight drops to 4 segments for at least 200 ms, every 5–10 s depending on version. MinRTTFilterLen is 10 s in the draft.
- **CoDel** (RFC 8289, https://www.rfc-editor.org/rfc/rfc8289 ; Nichols & Jacobson, ACM Queue 2012):
  - It controls **sojourn time** (time spent in the queue), not queue length.
  - It acts when the *minimum* sojourn over an interval (100 ms) stays above a target (5 ms). Using the minimum separates a "good queue" (a burst that drains) from a "bad queue" (a standing one).

### How to choose N and r adaptively here

1. **Signal.** Use per-request latency from issue to completion, **for small stills only and normalized by bytes** (seconds per MB, or a latency target per size bucket). Exclude videos and user-waited requests from the controller's samples, the way Envoy excludes health checks. Videos would swamp the signal, and user-waited requests are issued at moments that bias the samples.
2. **Baseline (minRTT).** Do not run dedicated drain probes: they cost throughput, and BBR's and Envoy's experience shows they cause visible dips. Foreground gating already drains the provider whenever the user acts, so take minRTT samples from requests that ran with inflight ≤ 4. Let the baseline decay over a long window, as Gradient2 does, so a network change such as Wi-Fi to wired, or OneDrive syncing, moves it.
3. **Control law.** Use Vegas-style additive ±1 with a dead band, not AIMD. N lives in 4–48, so a multiplicative halving is a large, slow-to-recover step. On the fitted curve, Vegas's queue estimate N(1 − W₁/W_N) is about 3 at N = 16 and about 13 at N = 32. With α = 2–3 and β = 4–6, Vegas would settle around N ≈ 16, consistent with the knee.
4. **Two limits.** N_idle is adaptive and moves toward the knee when the user is idle. N_active is a small cap derived from the foreground SLO (about 6, from the Cobham reasoning above). r = 2 is fixed. Keep a background floor b = 1 so background always makes progress (see starvation, section 3).
5. **Cross-lane coupling, CoDel-style.** Thumbnails slow about 2x while downloads run, so thumbnail sojourn is a direct measure of the harm downloads do to the user-visible lane. When the minimum thumbnail latency over a window of K thumbnails exceeds the target, cut background N by one step. The minimum ignores a single slow thumbnail and reacts to a standing slowdown.

### Stability pitfalls and how they show up here

- **Control delay and oscillation.** A change in N is observed only after the requests in flight complete, about W, which is seconds. Decreases take effect only as non-preemptible work drains, while increases take effect at once. Adjusting more often than once per turnover makes the controller act on stale data and oscillate. **Mitigation:** one adjustment per window of at least N completions (count-based, not timer-based), ±1 steps, and a dead band (α/β).
- **Noisy latency.** With N ≈ 8–16, a window holds few samples, and latency is heavy-tailed (network, provider). **Mitigation:** use a percentile or EWMA over a count window, Gradient2's averaging instead of minimum for the short window, and a tolerance multiplier (1.5).
- **App-limited periods.** When the backlog is empty or the user is idle with nothing to fetch, latency looks great and a naive controller ratchets N up to its maximum. The next burst then lands on an oversized N. **Mitigation:** Gradient2's rule of not growing when inflight < limit/2.
- **Provider batching or bimodal service.** If the provider releases completions in groups or serves in an internal order, latency samples are correlated and step-shaped, so the gradient swings by group. **Mitigation:** count-based windows spanning several groups, percentiles, and the dead band. Verify batching in the POC: plot the completion timestamps.
- **Measurement resolution.** If completion is detected by the 1 s re-ask rather than by an event, every sample has up to 1 s of quantization error against a 0.5–1 s signal. That makes Vegas and Gradient useless. **Mitigation:** an event-based completion signal. If there is none, adaptive N is not feasible and fixed N is the answer. I do not know which mechanism the POC used; check it.
- **Bypass traffic.** The thumbnail lane and other processes (Finder, OneDrive's own sync) load the same provider. The controller sees their effect as latency, which is the intended behavior. But if Otos runs a second, uncoordinated issuer against the same provider, the loop breaks. **Mitigation:** one capacity owner for every Otos request to the provider (Envoy: "full control").
- **Gradient death spiral.** If the baseline is taken from a congested period, the gradient never recovers. **Mitigation:** long-window decay (Gradient2's ×0.95 when long/short > 2), and minRTT samples from drained moments.

**Recommendation from the evidence.** Start with fixed N_idle at the measured knee (about 16), N_active of about 6, r = 2, b = 1, and a video lane of 1. Add the Vegas controller only if measurements across network conditions show that the knee moves by more than a step or two. That follows the "measure before optimizing" rule, and the controller costs a feedback loop with real failure modes.

---

## 3. Failure modes of the proposed pieces, with standard mitigations

### Starvation under foreground gating
- **Precedent.** BITS: "Lower priority jobs do not receive transfer time until all the higher priority jobs are complete or in an error state" (https://learn.microsoft.com/en-us/windows/win32/bits/about-bits ; https://learn.microsoft.com/en-us/windows/win32/api/Bits/ne-bits-bg_job_priority). Linux's idle I/O class gets disk time only when no one else has asked for a grace period (https://docs.kernel.org/block/ioprio.html ; https://man7.org/linux/man-pages/man1/ionice.1.html). Chromium's ResourceScheduler limits delayable requests to 10 per client and 6 per host, and to 1 while layout-blocking requests are pending (https://chromium.googlesource.com/chromium/src.git/+/66.0.3359.66/services/network/resource_scheduler.cc ; values from that snapshot).
- **How it shows up here.** A user scrubbing through a timeline produces a continuous stream of user-waited or viewport work, and the background walk never moves. Worse, a user-waited request the provider silently dropped keeps "pending" true until the re-ask notices, so background stalls behind a ghost.
- **Mitigation.** A background floor b = 1 (Netflix partitions guarantee each class a share), or aging, where the oldest backlog item's age raises its effective class. Gate only on user-waited work that is making progress. Track "oldest background item age" as an SLI.

### Priority inversion
- **How it shows up here.** The user opens a photo whose download was already issued as *background*. The user is now waiting on a background-class request. If the scheduler classifies by issue-time class, gating does not engage, and r is spent on nothing.
- **Mitigation.** Use priority inheritance (Sha, Rajkumar & Lehoczky, IEEE ToC 1990, https://doi.org/10.1109/12.57058): reclassify the in-flight request as user-waited. It then counts against r and triggers gating. Since it cannot be re-issued at higher priority, the scheduler's only remaining lever is to stop adding background behind it.

### Convoy effect
- **How it shows up here.** Long jobs, such as videos and large RAW files, hold slots under FCFS, so short jobs wait for slots. The POC shows videos don't block small files *inside* the provider, but in-app slot accounting would still convoy if videos counted against N.
- **Mitigation.** A separate video lane with a cap of 1–2. BITS round-robins within a priority level "to prevent a large transfer job from blocking smaller jobs".

### Thundering herd on scroll and launch
- **How it shows up here.** A fast scroll or a jump to a new year makes every newly visible tile want a thumbnail at once. App launch or network recovery makes every pending request issue or re-ask at once.
- **Mitigation.** Late binding already removes the herd for thumbnails: the queue is the *set of visible tiles*, read when a slot frees, so issue rate ≤ lane concurrency. Requests issued for tiles that scrolled away are the cost. Bound that cost with lane concurrency, and cancel through `QLThumbnailGenerator.cancel(_:)` if cancellation actually stops provider work, which needs measuring (https://developer.apple.com/documentation/quicklookthumbnailing/qlthumbnailgenerator/cancel(_:) ). For launch and recovery, use a slow start: Netflix starts at initialLimit and grows, TCP uses slow start. Add jitter to re-ask phases so they do not all fire at t mod 1 s.

### Request storms and retry amplification (the 1 s re-ask)
- **Is it retry amplification?** Amplification means extra load generated *because* the system is slow, and it compounds across layers: Google cites 4³ = 64 attempts with 3 retries at each of 3 layers (https://sre.google/sre-book/addressing-cascading-failures/). The 1 s re-ask is **load-proportional to in-flight count, not to failure**: it sends about N re-asks per second regardless of health. That is a bounded constant poll, **not amplification**, *if* three things hold. A re-ask for an item already downloading must be coalesced by the provider, with no duplicate transfer and no reset of queue position. It must be cheap: N IPCs per second into the provider daemon. And the re-asks must not be synchronized.
  - If a re-ask enqueues duplicate work, it acts as a **hedged request without cancellation**. Dean & Barroso hedge only after the p95 latency and cancel the loser, which limits extra load to about 5%. A blind 1 s hedge against a 0.5–6 s service time, with no cancellation, is far beyond that.
  - **Test it in the POC:** count provider-side transfers per item with re-ask on and off, and check whether a re-asked item's latency moves.
- **Standard bounds.**
  - Per-request exponential backoff with jitter on the re-ask interval (1, 2, 4 s… capped). AWS Builders' Library: https://aws.amazon.com/builders-library/timeouts-retries-and-backoff-with-jitter/ ; Brooker, "Exponential Backoff And Jitter": https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/
  - Stop re-asking while progress is observable (bytes growing).
  - A per-client retry budget: Google retries only while retries are below 10% of requests, and at most 3 attempts per request (https://sre.google/sre-book/handling-overload/).
  - A per-process retry cap with failure once it is exhausted (same SRE chapter).

### Late versus early binding (Sparrow)
- **Sparrow** (Ousterhout et al., SOSP '13, https://amplab.cs.berkeley.edu/wp-content/uploads/2013/11/p69-ousterhout.pdf) defers assigning a task until the worker is ready, because "queue length is a poor indicator of wait time". It reports large tail improvements over batch sampling.
- **Its cost** is the worker sitting idle during the round trip to fetch the next task. That matters when the RPC is long relative to the task. The paper also notes that the design gives up preemption.
- **Here.** Late binding against a non-preemptible provider is clearly right. Early binding hands Otos's priority order to a queue whose order is unpredictable and which cannot be revoked. Late binding's cost is a local in-process pick, microseconds against a 0.5 s service, so it is negligible. The trade-off is fewer requests buffered in the provider and so less pipelining. The throughput curve shows that is affordable up to the knee.

### Size-based unfairness and starvation of large jobs
- **Literature.** Bansal & Harchol-Balter, "Analysis of SRPT Scheduling: Investigating Unfairness" (SIGMETRICS 2001, https://www.cs.cmu.edu/~harchol/Papers/unfairness.pdf): under heavy-tailed sizes, SRPT's unfairness to large jobs is "surprisingly small". Harchol-Balter et al., "Size-based scheduling to improve web performance" (TOCS 2003, https://www.cs.cmu.edu/~harchol/Papers/tocs257.pdf): about 10x for small requests, with large requests negligibly penalized. Those results are for *preemptive* SRPT under load below 1.
- **How it shows up here.** It shows up only if two things hold: a continuous stream of small work arrives, *and* nobody is waiting on the large item. The backlog is finite, since the catalog is finite, so large items are delayed rather than starved. A large item the user waits on is user-waited and outranks size. As noted above, size ordering among latency-bound small files buys little.
- **Mitigation if it appears.** Aging, or FIFO within size buckets. Track maximum backlog age per lane.

### Hysteresis against viewport flapping
- **How it shows up here.** A tile oscillating at the viewport edge during small scrolls, or a fast fling through rows, flips between wanted and unwanted. Every flip issues a thumbnail request that cannot be revoked, and with adaptive N it also adds noise to the control loop.
- **Mitigation.** Use a Schmitt-trigger band on membership: enter when visible, leave only when more than k rows beyond the overscan margin. Use scroll-phase events instead of timers: `NSScrollView.willStartLiveScrollNotification` and `didEndLiveScrollNotification`, at https://developer.apple.com/documentation/appkit/nsscrollview/willstartlivescrollnotification . During a live fling, pick tiles at the predicted rest position or in the current viewport only. Apple's prefetching protocols give the idiom: prefetch near the viewport and cancel when the viewport moves away (https://developer.apple.com/documentation/uikit/uicollectionviewdatasourceprefetching). For the adaptive controller, the α/β dead band and count windows are its hysteresis.

### Cache stampede and duplicate fetches
- **How it shows up here.** The same asset is wanted by the thumbnail lane, the download lane, and a second consumer such as the viewer plus enrichment. Each issues its own provider request, and because none can be cancelled, the duplicates burn slots.
- **Mitigation.** Single-flight, so there is one outstanding request per asset and later consumers attach to it (Go `singleflight`, https://pkg.go.dev/golang.org/x/sync/singleflight). Probabilistic early refresh (Vattani et al., VLDB 2015, https://www.vldb.org/pvldb/vol8/p886-vattani.pdf) is for TTL caches and does not apply. A per-asset owner does.

---

## 4. Evaluating a scheduler before rollout

1. **Validate a provider model first.** Write a discrete-event model of the provider with these parts:
   - an internal queue with configurable order (FIFO with noise, or random);
   - service rate as a function of concurrency, from the USL fit;
   - per-item latency of about 0.5–1 s for small items and 10–20 MB/s for videos, with bandwidth shared;
   - thumbnail slowdown under download load;
   - silent drops at a measured rate.

   Accept the model only once it reproduces the POC: 0.9 s alone, 6.0 s behind 32, the X(N) curve, and 32 thumbnails in 2.2 s. Sparrow and the SRPT web-server work both validated simulations against implementation before trusting them.
2. **Replay recorded traces.** Record real sessions as signposts or logs: intent time, class, size, viewport sequence, issue, completion, re-ask. Replay the same trace through each candidate policy in the simulator. That comparison is paired, so network variance does not confound it. Generate partly-open workloads (Schroeder et al.); closed-loop load generators hide queueing.
3. **Deterministic tests with a fake provider and a virtual clock.** Assert invariants as properties over randomized workloads (FoundationDB's simulation testing is the reference practice, https://apple.github.io/foundationdb/testing.html):
   - never more than N in flight, and never more than N − r background;
   - no background start while progressing user-waited work is pending, except the b floor;
   - every backlog item completes within a bound;
   - re-asks stay at or below the budget;
   - a request scrolled off never gets reissued;
   - one outstanding request per asset.
4. **On-device measurement.** Time user-waited latency **from intent, not from issue**. Timing from issue hides time spent in Otos's own backlog (coordinated omission, Tene, link above; HdrHistogram can correct for it). Run A/B alternation (ABAB…) on the same library and network to average out drift. Report full distributions per class.
5. **Canary metrics.** Use the SRE workbook's canary practice (https://sre.google/workbook/canarying-releases/): compare canary against control on the same SLIs over a short window with a small population, and roll back on regression. For a single-user desktop app the canary is the staged release plus exported diagnostics. Metrics:
   - p50, p95 and p99 per class: user-waited open, thumbnail time-to-paint, time to a full viewport;
   - background items per hour, and maximum backlog age;
   - wasted work, meaning completions for tiles no longer visible;
   - in-flight count against limit over time;
   - re-asks per request, and drop rate.
6. **Load test past saturation.** The SRE book calls testing until failure "the most important exercise". Test a ramp and a sudden impulse (opening a 10,000-item cloud folder) and recovery (network loss, then return), and check that the system leaves degraded mode by itself.

---

## Sources (all cited above)

- Netflix concurrency-limits: https://github.com/Netflix/concurrency-limits ; Gradient2 source: https://raw.githubusercontent.com/Netflix/concurrency-limits/master/concurrency-limits-core/src/main/java/com/netflix/concurrency/limits/limit/Gradient2Limit.java ; blog: https://netflixtechblog.medium.com/performance-under-load-3e6fa9a60581
- Envoy adaptive concurrency: https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/adaptive_concurrency_filter
- Google SRE book: handling overload https://sre.google/sre-book/handling-overload/ ; cascading failures https://sre.google/sre-book/addressing-cascading-failures/ ; SLOs https://sre.google/sre-book/service-level-objectives/ ; canarying https://sre.google/workbook/canarying-releases/
- Dean & Barroso, The Tail at Scale: https://www.barroso.org/publications/TheTailAtScale.pdf
- Gregg, USE method: https://www.brendangregg.com/usemethod.html
- Harchol-Balter book: https://www.cs.cmu.edu/~harchol/PerformanceModeling/book.html ; SRPT unfairness: https://www.cs.cmu.edu/~harchol/Papers/unfairness.pdf ; size-based web scheduling: https://www.cs.cmu.edu/~harchol/Papers/tocs257.pdf ; open vs closed: https://www.usenix.org/conference/nsdi-06/open-versus-closed-cautionary-tale
- Little's law retrospective: http://web.mit.edu/sgraves/www/papers/Little's%20Law-Published.pdf ; Cobham 1954: https://doi.org/10.1287/opre.2.1.70
- CoDel RFC 8289: https://www.rfc-editor.org/rfc/rfc8289 ; BBR: https://queue.acm.org/detail.cfm?id=3022184 and https://datatracker.ietf.org/doc/html/draft-cardwell-iccrg-bbr-congestion-control-01 ; TCP Vegas: https://doi.org/10.1109/49.464716
- Sparrow: https://amplab.cs.berkeley.edu/wp-content/uploads/2013/11/p69-ousterhout.pdf
- BITS: https://learn.microsoft.com/en-us/windows/win32/bits/about-bits ; Linux ioprio: https://docs.kernel.org/block/ioprio.html ; Chromium ResourceScheduler (M66 snapshot): https://chromium.googlesource.com/chromium/src.git/+/66.0.3359.66/services/network/resource_scheduler.cc
- Retries: https://aws.amazon.com/builders-library/timeouts-retries-and-backoff-with-jitter/ ; https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/
- Trunk reservation (Key 1990): https://www.cambridge.org/core/product/E0B10EA538E95911F9B13BCCFFE58579 ; priority inheritance: https://doi.org/10.1109/12.57058
- Coordinated omission (Tene): https://videog.infoq.com/downloads/pdfdownloads/presentations/QConSF2015-GilTene-HowNOTtomeasureLatency.pdf ; FoundationDB simulation: https://apple.github.io/foundationdb/testing.html ; singleflight: https://pkg.go.dev/golang.org/x/sync/singleflight

Verification notes. These sources were fetched or confirmed by search in this pass: the Netflix README and Gradient2 source, Envoy, SRE overload and cascading-failure chapters, the Tail at Scale PDF (the quote checked against its text), BITS, Sparrow, the SRPT papers, the BBR draft, ioprio, the Chromium snapshot and open-vs-closed. These are cited from known references and were not re-fetched: Cobham, the Vegas DOI, priority inheritance, the QLThumbnailGenerator and NSScrollView doc anchors, the Vattani VLDB URL, the SRE workbook canarying URL and the FoundationDB testing page. The USL fit and the derived knee are my own calculation on four data points.
