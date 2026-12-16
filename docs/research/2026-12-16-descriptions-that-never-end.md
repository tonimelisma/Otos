# Descriptions that never end

2026-12-16, macOS 27.2, `SystemLanguageModel.default`, on an M1 Pro Mac. Photos are named by what
they show here; nothing of theirs is kept.

## Question

On a reference library of about 160,000 items, some description requests failed with `Content
contains 4098 tokens, which exceeds the maximum allowed context size of 4096`. Are those requests
too large, and what do they cost?

## What the app's log showed

In five hours, 2,818 requests: a median of 2.9 s, a 95th percentile of 3.7 s, and 12 over 20 s.
Those 12 took 80 to 110 s each, 947 s of 9,339 s in all. The 10 failures logged in that time were
four photos, asked again after each pacing and first at every launch, where they held the writer for
the first five minutes.

## What the model did

The same prompt, facts and preview were sent to the model outside the app, with
`maximumResponseTokens: 256`.

| Sampling | Photo | Input tokens | Output tokens | Time | Answer |
| --- | --- | ---: | ---: | ---: | --- |
| greedy | children in a classroom | 483 | 262 | 8.7 s | one sentence, then `A child stands near a table.` without end |
| greedy | a child's hand held | 379 | 262 | 9.3 s | four sentences, then `The child is wearing a pink shirt.` without end |
| greedy | a magazine cover | 486 | 262 | 8.6 s | 41 visible characters, then nothing visible |
| greedy | a handwritten note | 456 | 262 | 9.1 s | 41 visible characters, then nothing visible |
| seeded | the same four | same | 21 to 43 | 3.5 to 8.8 s | one or two sentences, ended |

Photos whose greedy answer ended took 21 to 31 output tokens.

## Conclusions

- The requests are not too large: they hold under 500 tokens. The **answer** never ends. Greedy
  sampling writes the likeliest next words, and once those are the words just written it can't
  leave them, so it goes on until the context is full. It is deterministic, so asking again the
  same way fails the same way.
- `maximumResponseTokens` alone is not the fix: the framework returns the cut answer as a whole
  one, with no error, and the repetition would be stored as a description.
  `Response.usage.output.totalTokenCount` says it: at or over the limit for every cut answer, far
  under it for every other.
- One request sampled with a fixed seed ended for all four, and is as repeatable as greedy.
- Four photos are too few to say how often the seeded answer fails too. A photo for which both
  never end is stored as declined.
