# The Neural Engine aborts one description request in about 600

Date: 2026-11-30. Diagnosis for the Activity line "Apple Intelligence isn't responding. Otos
will try again." that came back after every restart of a test Mac (M1 Pro, 16 GB, macOS 27.0.1)
while the system's Apple Intelligence worked. It decides how `PhotoDescriptionWriter` reads a
request that fails in the model's service (ADR 0053).

## What the Mac said

- **Apple Intelligence is eligible and ready.** `eligibilityd` answered *eligible* (4) for the
  Apple Intelligence domains and `FOUNDATION_MODELS`; the language, Siri language and region
  matched; no configuration profile; 40 GB free. A standalone program calling
  `SystemLanguageModel.default` read `.available` and got an answer in 6.4 s with Otos quit.
- **Otos was the model's main client.** In the seven hours after login the installed Otos sent
  about 440 execute requests a minute to `TGOnDeviceInferenceProviderService` (one description
  is many requests: the safety and image guards, the tokenizers and the prompt), and wrote
  2,963 descriptions in five drains.
- **Each drain ended the same way.** At 09:06, 10:10, 10:34, 11:20 and 12:33 one request failed
  with `LanguageModelError` -1 (no public case) carrying `ModelManagerError` 1001. At each of
  those moments, and at no other, the service logged
  `ANEProgramProcessRequestDirect() Failed with status=0x15` and
  `Failed to handle request …, error tokenizing prompt: … aneInferenceError("ANE inference failed
  … Inference failed — request aborted (underlying=0x15)")`. The Neural Engine aborted the
  request; nothing names the cause.
- **The failure was the request's, not the model's.** Each of the five was a different photo.
  Four of them were described on the drain after the 15-minute pacing; the fifth had not been
  retried when Otos quit. The requests just before and after each failure were answered.

## Why it showed as Apple Intelligence not responding

`PhotoDescriber.Failure` read every error no public case names as the model's: a 2026-11-20
failure of every request (`ModelManagerError` 1026, an asset lock the system could not open)
had made 13,177 requests in three hours when it was read as each photo's. So one aborted
request in about 600 stopped every description for 15 minutes and put "Apple Intelligence isn't
responding" in Activity: about every 25 to 70 minutes, and again after each restart.

## Conclusion

A service failure of no public case tells nothing by itself: one aborted request and a service
that fails every request look the same. The next request tells them apart. The writer passes
the still over the first time (silent, like any still that failed over its photo) and stops
the model only when the next request fails in its service too. A service that fails every
request costs two requests the first time and one per pacing after, since a stop keeps the
count; an aborted request costs only that still's 15-minute pacing.

Not chosen:

- **Retrying the same still at once.** It is the same question as asking the next still, but
  re-sends the photo the abort happened on, and a still that fails for its own reason would
  hold the model's verdict.
- **Reading the error's code (1001 as transient, 1026 as fatal).** `ModelManagerError` is a
  private framework's, its codes undocumented: nothing says 1001 means only an aborted
  request, or that the next release keeps the numbering.
- **Asking `SystemLanguageModel.availability` after a failure.** It read `.available` through
  both the 1026 and the 1001 failures, so it tells neither apart.
