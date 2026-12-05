# What slows a full-size RAW develop (2026-12-04)

## Question

Copy, Share and Open hand another app a full-size JPEG of a RAW (ADR 0037), rendered on
`ImageRenderer`'s interactive lane. In the installed app, five copies of 24 MP ARWs took
3.4–6.6 s each. Would a rule that holds enrichment's RAW develops while the user waits on one
(the rule the decode budget applies to Image I/O decodes) make them faster?

## What the installed app logged

A reference library of about 170,000 items, Apple M1 Pro with 16 GB. Five ARW copies
(6192 × 4128, about 49 MB each), from `op=handOff.submit` to `op=handOff.complete`:

| Copy | Submit → handed over | `render.still` developMs | Develops beside it (from other log lines) | Free memory |
|---|---|---|---|---|
| 1 | 6.56 s | 6,356 | two background RAW develops, a default Auto reading, an edit-pane auto-crop develop | 333 MB, 4.3 GB compressed |
| 2 | 4.32 s | 4,094 | two background RAW develops in turn, an Auto reading | 173 MB |
| 3 | 4.89 s | 4,658 | the edit pane's auto-crop develop | 189 MB |
| 4 | 5.03 s | 4,801 | the edit pane's auto-crop develop | 403 MB |
| 5 | 3.45 s | 3,208 | none | 158 MB |

`queueWaitMs` was 0 and `readMs` about 10 on every copy: the develop itself is the time. The
JPEG write took about 190 ms. Finding which develops ran beside each copy took five kinds of
log line correlated by timestamp.

## Measured: a full-size develop beside others

Four of those ARWs read into memory, developed at RAW9 to an RGBA8 Display P3 bitmap as
`ImageRenderer` does, each with a fresh `CIContext`. Same Mac, no Otos running. Each "beside"
run starts N threads at utility QoS that develop the other files at 2,560 px without pause;
alone and beside runs are interleaved, so both see the same machine. Medians:

| Beside the full-size develop | Pairs | Alone | Beside | Change |
|---|---|---|---|---|
| 1 background develop (utility) | 8 | 2,809 ms | 2,907 ms | +3 % |
| 1 develop at userInitiated | 6 | 2,820 ms | 2,862 ms | +1 % |
| 2 background develops | 6 | 2,825 ms | 3,144 ms | +11 % |
| 3 background develops | 6 | 2,835 ms | 3,494 ms | +23 % |
| 8 busy CPU threads | 4 | 2,854 ms | 2,817 ms | none |
| 16 busy CPU threads | 2 | 2,791 ms | 2,930 ms | +5 % |

- The develop's own thread used 350–440 ms of CPU of its 2.8 s; the rest is GPU work. CPU load
  beside it costs nothing measurable.
- Core Image's `CIRenderInfo` for the render: 590 passes, `kernelExecutionTime` 2.40–2.49 s
  alone and 2.72–2.92 s beside two background develops. The GPU's share of the time grows
  with what shares it, and the 0.4 s outside the kernels stays.
- The first develop in a process took 4.4–4.7 s wall with the same 2.45 s of kernel time; every
  later one, each with a fresh context, took 2.8 s.

## Conclusion

- Otos runs at most two of enrichment's develops beside the user's (the background lane's and
  the default Auto reader's). Holding them while the user waits would save at most about
  0.3 s (11 %) of a 2.8 s copy, and nothing when enrichment is idle.
- The installed app's copies were 1.15–2.3 times the develop alone, including two with only
  one other develop beside them (+1.6 s, where one develop beside costs 3 %). What else
  slowed them is not in the logs: the copies ran with 150–400 MB free and 4 GB compressed,
  but nothing logged says whether the develop waited on memory, on the GPU, or on something
  else.
- So the hold is not built. Each RAW develop's log line instead says what it did and what it
  shared: its GPU kernel time and passes (`gpuMs`, `passes`), the develops running beside it
  by where they run (`beside`), and the kernel's memory-pressure level and available memory
  at its start (`systemLevel`, `availablePercent`); a hand-off's preparation splits download,
  render and write, and its completion carries the time from the command. A slow develop then
  says from one line whether its GPU work grew (shared GPU), or its wall time grew beyond its
  kernel time (waiting outside the GPU), and what ran beside it.

## Sources

- Installed app's unified log, 2026-12-04 20:28–20:32 (`op=handOff.*`, `op=render.still`,
  `op=enrichment.defaultAuto`, `op=edit.autoCrop`, `op=process.memory`).
- `docs/research/2026-10-25-raw-decoders-thumbnails-and-full-size-renders.md`: full-size
  develop 2.6–3.2 s on the same Mac.
- `docs/research/2026-10-31-raw9-speed.md`: two 2,560 px develops at once, 1,908 ms each
  against 1,127 ms alone (both at the same QoS, both 2,560 px).
- Apple, `CIRenderInfo.kernelExecutionTime` and `passCount`
  ([developer.apple.com](https://developer.apple.com/documentation/coreimage/cirenderinfo)).
