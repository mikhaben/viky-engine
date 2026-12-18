# STT warmup clip

The local STT engines decode the bundled `warmup-1s-16k.wav` speech clip at
`prepare()` time, to fail closed if a resident model produces no output. It is a
short 16 kHz mono 16-bit PCM reference clip shared by Parakeet and WhisperKit.

The clip is a one-second excerpt of John F. Kennedy's 1961 inaugural address, the `jfk` sample
that WhisperLiveKit and whisper.cpp ship. The recording is a work of the United States
government and is in the public domain.
