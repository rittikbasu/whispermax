# Coding standards

Short on purpose. A review finding must point to a line here or to the branch spec.

## Simplicity
- Make the smallest change that solves the problem. Removing code beats adding it.
- No abstraction, protocol, option or setting with only one caller or no one asking for it.
- No fallback paths for states the app cannot reach. Pick one way and make it work.
- If a fix needs more code than the feature it fixes, stop and rethink.

## What to handle
- Handle what people hit in normal use: no network, an interrupted download, a full disk, a missing permission, a changed microphone, a quit mid-task.
- Don't add code for the OS or hardware misbehaving (the GPU refusing memory, the disk lying), unless it has actually happened.
- Failures the person can fix get a clear message. Everything else is logged.

## Speed and memory
- Dictation latency and memory are features. Don't make them worse without numbers and a reason.
- Claims about speed or accuracy come with a measurement, not a guess.

## Tests
- A bug fix comes with a test that fails without it.
- Speech engine changes keep the golden transcripts byte-identical, unless changing them is the point.
- Tests use invented names and text.

## Privacy
- Speech, transcripts and history stay on the Mac. Only model and app downloads use the network.
- No real names, recordings or dictation history in the repo.

## Changes
- One branch, one purpose. Work outside the spec goes in the backlog, not the branch.
- Commits are one lowercase line: `type: what it does`.
