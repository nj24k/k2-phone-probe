# K2 Phone Probe

A separate iPhone test app. It measures **this app's** process memory and samples the speed of reading a file stored on the phone. It does not run K2, determine if K2 fits, or modify Typixa. It needs no model download, account inside the probe, Wi-Fi, upload, dependencies, or Codex.

## Install on your iPhone Air

This is an **unsigned Xcode source project**, not a tap-to-install app. For a no-cost local install, use a Mac whose Xcode can connect to the iOS version on your iPhone.

1. On the Mac, unzip the folder and open `K2PhoneProbe.xcodeproj` in Xcode. If needed, add your normal Apple Account under **Xcode → Settings → Apple Accounts**; paid membership isn't required to run on your own device.
2. Select the **K2PhoneProbe** target → **Signing & Capabilities**. Leave **Automatically manage signing** on and choose your Personal Team or existing development team. If Xcode says the bundle ID is unavailable, change it to a unique ID for this probe only.
3. Plug in the iPhone, unlock it, and follow the iPhone and Xcode trust/Developer Mode prompts if they appear. Select your iPhone as the run destination and press **Run**. For repeat measurements, launch **K2 Phone Probe** from the Home Screen after Xcode finishes installation; don't use a Simulator result as an iPhone result.
4. Tap **Check app memory** for an immediate snapshot. For the read sample, tap **Pick an on-device file** and select a file from **On My iPhone**, not iCloud Drive. A 64–256 MiB video or other file already stored there works. Keep the app in the foreground, and optionally switch on Airplane Mode before measuring. The app reads the sample without modifying it. Tap **Share result** to send only the report, not the original file or filename.

No source project alone can install this on an iPhone. A signing-capable Mac and iPhone pairing were unavailable here, so this app has not been built with Xcode, installed, or device-tested.

## Copy a report into Dot chat

After either test, touch and hold the text under **Result**. If selection handles appear, select the whole report, then tap **Copy**. Open Dot chat and paste the report. For a file-read report, add a note saying whether it was the first read or a repeat.

## Results and limits

- Baseline and after are sampled physical process footprint from Mach task info; the highest sampled footprint can miss between-sample spikes. Advisory headroom from Apple is dynamic, not a RAM cap or promise.
- The read test uses a single buffer of no more than 1 MiB and reads at most 256 MiB. Its 5-second budget is checked between reads, not a hard interruption of an OS call. It stops at less than 512 MiB advisory headroom on a physical iPhone. That is a conservative probe guard, not the phone's limit.
- The result is sequential read throughput, potentially from a cache. It does not simulate expert routing, Metal/accelerator buffers, token generation, battery use or actual K2 memory. Write down whether this was the first read or a repeat, and use the same file across comparisons.
- To measure K2 later, use a real model build with the actual tensor layout and runtime. Separately record installed bytes, peak process footprint and time to first visible reply; test offline at both short and intended maximum context.

References: [Apple: run on a physical device](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices), [Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device), [advisory memory API](https://developer.apple.com/documentation/os/os_proc_available_memory).

## Portable checks

From this directory: `sh tests/run.sh`. This checks the actual C reader on Linux, not the Apple-specific APIs, UI, provisioning or iPhone behavior.

### Internal build 21: opt-in Jan v3.5 4B test

Launch **K2 Phone Probe**, select **Jan v3.5 4B**, and tap **Download / open Jan**
on Wi-Fi. Keep the screen open for the initial 2.72 GB download. After
verification the weights are reused and chat runs offline. Jan messages live
only in that session. **Models** returns to the picker; **Typixa · build 17
baseline** uses the existing bundled model and existing chat history.

The trial pins the publisher's Apache-2.0 Q4_K_M GGUF at revision
`2b0fcab0066198e78f7c004a0815179fbce13985`, exact 2,716,066,656 bytes,
SHA-256 `2f5305d93100ad9105eeb47c45ef1af99ba6d568c734fc267b0628b3be41c07a`.
The client uses Jan's plain, tool-free ChatML format, leaves the system
persona unset, and uses temperature 0.7, top-p 0.8, top-k 20. Context is
bounded to 1,024 tokens (up to 800 prompt + 224 reply), batch 64, microbatch
32. Prompts are not sent to the model host. Downloads are streamed to disk
and inspected in 1 MiB chunks, not held in memory. The build's app ID is the
internal probe; it does not change production Typixa or publish to the store.

Source: https://huggingface.co/janhq/Jan-v3.5-4B-gguf

### Typixa One candidate file check

Use **Candidate check** in the isolated model picker to inspect a locally
provided JSON manifest and verify the matching GGUF from **On My iPhone**.
The JSON contains `schema_version` (1), `model_id`, `source_revision`,
`filename`, `bytes` and the lowercase `sha256`. Use a manifest from the
trusted Model Lab. The screen verifies integrity, samples footprint and
thermal state, and leaves the selected file untouched. Imported candidate
generation is a separate task. The Jan and historical baseline entry points
remain in the model picker.

For an unsigned iPhone SDK check with the existing device-only llama
XCFramework and without the unavailable bundled historical GGUF:

```sh
xcodebuild -project K2PhoneProbe.xcodeproj -scheme K2PhoneProbe \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO \
  EXCLUDED_SOURCE_FILE_NAMES=typixa-v2.gguf build
```

The compiled research app still requires a paired physical iPhone and Apple
Development signing for installation. The exact historical baseline route
also requires its complete matching GGUF.
