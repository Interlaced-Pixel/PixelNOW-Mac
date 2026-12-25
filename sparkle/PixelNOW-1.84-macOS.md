# PixelNOW 1.84

## Streaming and recording fixes

- Correct the upside-down MetalFX presentation path when enhanced frames pass through an intermediate texture.
- Preserve the stream's aspect ratio in MetalFX output, enhanced recordings, and window rendering instead of stretching non-16:9 video.
- Prevent microphone capture from starting after recording has stopped while macOS permission is pending.
- Keep incomplete GPU copies and failed command buffers out of enhanced recordings.
- Preserve the full connected-controller bitmap in low-latency gamepad input and retry rejected gamepad registrations.
- Discard game audio that cannot be converted to the recording mixer's stereo 48 kHz format instead of recording it as malformed audio.

## Library and reliability fixes

- Prevent cleared artwork from reappearing through in-flight cache loads, retain catalog selection across equivalent updates, and ignore incomplete cached game entries.
- Avoid caching cancelled waveform reads and resolve build metadata from Git's current HEAD.

## Release qualification

This archive is signed with the available Apple Development identity. It is not notarized or stapled because this release setup does not have a Developer ID Application certificate or notarization credentials. macOS may require approval in Security settings before opening the app.
