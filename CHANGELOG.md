# Changelog

Version 0.4.7 is the first public source snapshot; 0.4.8 adds the first unnotarized Mac installer preview. Earlier entries describe local development versions.

## Source publication

- Publish the source under Apache-2.0 with English/Chinese setup, contribution, privacy and security guidance.
- Use invented regression fixtures and exclude recordings, transcripts, runtime, model weights, diagnostics and local development history.
- Disable Hugging Face telemetry and implicit token use in the command-line model installer as well as the app.
- Correct the SwiftPM macOS deployment declaration for Swift tools 5.10.

## 0.6.3

- Fix dual-source and system-only recordings automatically stopping after ~5 seconds when started before a meeting begins (while no macOS application is outputting audio yet): allow CoreAudio Process Tap to remain cleanly in idle standby while `kAudioProcessPropertyIsRunningOutput` reports no active output, and begin capturing seamlessly aligned on the shared WAV timeline once playback starts.
- Scope missing-callback and stalled-tap detection to continuous active system playback (`>= 5 s` with no callbacks), preserving microphone recording with a warning-only fallback in dual-source mode and avoiding false stop errors when ending a recording during idle standby.
- Fix dual-source startup and first-run Audio Diagnostics hanging or timing out (~10–15 s) on a silent Mac (including AirPods HFP): start `AVCaptureSession` microphone capture before preparing the CoreAudio Process Tap, ignore pre-start microphone buffers during permission prompts so failed starts roll back cleanly, and arm the watchdog only after all audio backends are running.

## 0.6.2

- Replace `ScreenCaptureKit` (`SCStream`) system-audio capture with a native **CoreAudio Process Tap** (`CATapDescription` + `AudioHardwareCreateProcessTap`) paired with an independent `AVCaptureSession` microphone, fixing silent `system.wav` recordings in Safari WebRTC / Google Meet with AirPods (`VPAUAggregateAudioDevice`) and requiring only macOS **System Audio Recording Only** permission (no Screen Recording permission).
- Move CoreAudio system-audio capture to a real-time C IOProc (`AudioDeviceCreateIOProcID`) backed by a pre-faulted, lock-free SPSC ring buffer (`Synchronization.Atomic<Int>`) with wait-free triple-buffered format updates and coalesced draining, eliminating HAL IO cycle budget overloads from LucidRec.
- Add automatic mid-call tap recovery (`CoreAudioSystemTap.reconnect()`) triggered on `kAudioDeviceProcessorOverload`, default output route changes, stalled callbacks, sustained digital silence while another app outputs audio (`kAudioProcessPropertyIsRunningOutput`), or periodic short digital-zero chopping (`SystemAudioChopDetector`), seamlessly healing desynced taps without interrupting the microphone or WAV timeline.
- Add a mid-call system-audio silence watchdog that warns on persistent dropouts and clears immediately once audio returns, lower the background Python/MLX worker scheduling priority (`.utility` QoS + `nice +10`), and stabilize the footer status label to **Live transcribing** (`实时转写中`) during active recordings.

## 0.6.1

- Add **same-meeting pause and resume**: stop a meeting and click **Resume recording** later (including after relaunching the app) to append audio and transcript segments seamlessly onto the same meeting, with synchronized silence padding across source switches, multi-take crash recovery (`takeBoundaries`), cumulative playback/export, automatic archiving of earlier second passes, and separate **Resume current meeting** / **New recording** menu bar controls.
- Add selectable **recording sources** (**Both**, **Mic only**, **System only**) in the meeting card and **Settings → Recording**: mic-only mode uses `AVCaptureSession` without requiring Screen & System Audio Recording permission, and system-only mode captures computer audio without microphone permission.
- Convert the transcript version selector into a floating popover so opening it never shifts the transcript list downward.
- Fix **Settings → General → Interface language** disappearing when toggling Light/Dark appearance by switching it to a segmented control and flushing AppKit view updates after appearance transitions.
- Fix live English/Chinese updates on the recording-source segmented pickers and the built-in **Last meeting** (`上次会议`) term template name.

## 0.6.0 — LucidRec (澄录)

- Rename the app and packaged bundle to **LucidRec** (**澄录**) with a refreshed neutral-gray and blue UI and matching original icon, while preserving the existing bundle identifier, local data directory, recordings, models, and settings.
- Add Cantonese (`粤语`) and flexible multilingual speech language selection, plus a cleaner four-step setup guide and interactive footer model/memory controls.
- Speed up second-pass transcription with batched parallel decoding (`batch_size > 1`), longer 45–60s pause-aware windows, voiced-island silence gating, and broader Chinese/English spoken-repeat cleanup.
- Add optional `Qwen3-ForcedAligner-0.6B` precise sentence timestamps and per-segment bounded playback with an in-place Stop control.
- Add video import (`mp4`, `mov`, `m4v`) with audio-only extraction, main-window and folder-targeted drag-and-drop import with automatic filename deduplication, and unlimited nested folder organization on disk.
- Add automatic Hugging Face / China mirror (`hf-mirror.com`) model download routing and an adjustable memory safety limit (default 75%) that pauses transcription without interrupting recording.
- Fix live multi-channel audio downmix, worker immediate-exit message delivery, UI scroll/settings lag, whole-row transcript copy hover, blank notes full-canvas click-to-type, dark/light theme synchronization, native menu bar icon contrast, and live interface language switching.
- Remove the legacy Classic UI and optimize the release binary and bundled runtime footprint.

## 0.5.0 — setup and model choice

- Start in the system-selected language and let users switch between English and Simplified Chinese directly in the setup guide.
- Add three interface text sizes, plus click-outside dismissal for Settings. The transcript size remains separately adjustable.
- Recommend 8-bit Qwen3-ASR-1.7B for up to 8 GB of RAM and BF16 above 8 GB. Download or import either pinned model after installation and switch in Settings when idle. Existing installations keep their active model.

## 0.4.9 — recording import

- Import MP3, M4A or WAV audio for local transcription, playback, export and automatic second pass.
- Add an optional model preload and memory test. Show installed RAM and stop recognition at 90% of that capacity while retaining audio.
- Link to GitHub source and releases from About.

## 0.4.8 — installer preview

- Prepare a self-contained Apple Silicon DMG with first-run model download and explicit unnotarized-preview labeling.
- Pin the CPython archive by official URL/SHA-256 and preparation wheels by URL/size/SHA-256; install offline after verification.
- Bundle the tested Qwen3-ASR application runtime without unused SciPy/GCC libraries, packaging tools, test data or bytecode. Keep full development dependencies separate.
- Include exact runtime/native dependency inventories, embedded-component notices and required MPL source files.
- Add inside-out native signing, optional Developer ID/notarization tooling, DMG round-trip signature checks and a private-data release checker.

## 0.4.7

- Add conservative Chinese repetition cleanup to the existing filler toggle for current and archived second-pass transcripts.
- Share reading cleanup between the UI, copy and manual TXT/Markdown/SRT exports. Keep stored model text, original-pass repetition behavior, timestamps and audio unchanged.
- Apply the filter to existing meetings immediately, with no extra model or transcription run.

## 0.4.6

- Keep transcript-history choices inside the application window instead of using a detached native tracking menu; collapse the list when the app loses focus.
- Remove the “Review needed” suffix from the second-pass selector and generated export headings.
- Allow repeated second passes after completion or a stop/failure. Each new run snapshots the current language, terms and background, including the last uncommitted term.
- Preserve previous passes in transcript history, including their settings and partial results; make history selectable and exportable. Keep the last complete transcript visible during a new run or after a failure.
- Keep resume/retry distinct from starting over, reject callbacks from superseded runs, and atomically preserve history before queueing new work.

## 0.4.5

- Use a single main-window scene, disable automatic window tabbing/restoration, and handle Dock/Finder reopen without creating another window.
- Detect severe repetition loops and token-limit truncation in both live and second-pass recognition. Retry the same audio without terminology/context; if necessary retry shorter windows with a mild repetition penalty. Keep raw attempts locally and reject results that still fail the check. This is a quality heuristic, not an accuracy guarantee.
- Organize recordings by date, meeting title and a stable short ID. Keep full WAV tracks visible, exports in `Transcripts/`, and working files in hidden `.localverbatim/`.
- Migrate legacy UUID folders without rewriting audio. Update folder names after title edits once recording/transcription is idle; preserve paused passes, transcripts, deletion and storage migration.

## 0.4.4

- Rename the app to LocalVerbatim, with 本地逐字稿 as its Chinese name.
- Update UI, menus, notifications, permission descriptions, application/executable names, Swift target, build scripts and bilingual documentation.
- Retain the historical bundle identifier, default data directory, existing custom paths and legacy development environment overrides. Existing meetings, recordings, models and preferences are reused without data migration.

## 0.4.3 — source preparation

- Original green waveform/card icon with editable source artwork.
- Improved Chinese/English field labels, control sizing and settings alignment.
- Prepared a clean source tree, bilingual README/install/developer guides, Apache-2.0 licensing and third-party attribution.

## 0.4.2

- Stop and resume second-pass transcription; retain recordings, original text and completed results.
- Preserve a stopped task across application restarts.

## 0.4.1

- Expanded hit areas for meeting rows, settings categories and related controls.

## 0.4.0

- Chinese/English UI, settings, themes, global shortcuts and recording diagnostics.
- Comma-separated terminology chips, filler display toggle, sticky transcript/notes tabs and separate reading positions.
- Storage migration and first-run model download/import.

## 0.3.x

- Reusable terminology templates and automatic second-pass transcription.
- Recoverable deletion of meetings and their recordings.

## 0.1–0.2

- Local microphone/system audio recording and Qwen3-ASR transcription.
- Transcript export, crash recovery, vocabulary hints and overlap cleanup.
