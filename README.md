<div align="center">

<img src="Resources/Brand/AppIcon.svg" width="96" alt="LucidRec icon">

# LucidRec

**Private, offline meeting recorder and Mandarin / English / Cantonese transcriber for Apple Silicon Macs.**

`Apple Silicon` · `macOS 15+` · `Qwen3-ASR-1.7B (MLX)` · `Apache-2.0`

**[Download v0.6.2 DMG](https://github.com/JALin2000/LucidRec/releases/download/v0.6.2/LucidRec-0.6.2-mac-arm64.dmg)** (~115 MB) · [Release Notes](https://github.com/JALin2000/LucidRec/releases/tag/v0.6.2) · [简体中文](README.zh-CN.md)

</div>

> [!IMPORTANT]
> **First launch on macOS 15+:** Open the DMG and drag **LucidRec** to **Applications**. Because this free, open-source build is not notarized with a paid Apple Developer account, macOS may show **“LucidRec.app” Not Opened** on first launch. Click **Done** (do **not** click **Move to Bin**), then allow it once using either method:
>
> 1. **System Settings (easiest):** Open **System Settings → Privacy & Security**, scroll to **Security**, click **Open Anyway**, and confirm with your Mac password. [Apple’s guide](https://support.apple.com/en-us/102445)
> 2. **Terminal (one line):**
>
>    ```sh
>    xattr -dr com.apple.quarantine /Applications/LucidRec.app
>    ```

---

LucidRec records your microphone and computer audio into separate local tracks, transcribes everything on-device with MLX, and keeps your recordings, transcripts, and meeting notes organized in one clean offline workspace—no meeting bots, no cloud uploads, no subscriptions.

## Highlights

- **Flexible Recording, Same-Meeting Resume & Media Import**
  - Capture **Both** (microphone + computer audio in separate WAV tracks), **Mic only**, or **System only** with no meeting bot.
  - Stop and **Resume recording** in the same meeting anytime (even after relaunching) to append audio and transcript seamlessly onto one combined timeline.
  - Import existing **audio or video** files (`mp4`, `mov`, `m4v`, `mp3`, `m4a`, `wav`, `aac`, `flac`, `aiff`, `caf`) via the **Import** button or by **dragging and dropping** directly onto the window or any folder—audio is stripped automatically without duplicating large video files.
- **100% On-Device Multilingual AI (`Qwen3-ASR-1.7B` via MLX)**
  - Supports **Mandarin, English, Cantonese, and mixed-language** conversations (auto-detect or lock to a specific language).
  - Choose between **Standard (BF16, 4.08 GB)** and **Compact (8-bit, 2.47 GB)**, switchable anytime right from the footer bar.
  - **Smart Download Routing:** Automatically chooses between Hugging Face and the China mirror (`hf-mirror.com`), with fallback if one source is unreachable.
- **Live Draft + Fast Batched Second Pass + Precise Timestamps**
  - Streams an incremental draft while recording, then runs a batched parallel second pass over the full recording with improved context, silence gating, and spoken-repeat cleanup.
  - Original transcripts and earlier second passes are **always preserved** so you can switch and compare anytime.
  - Optional **Precise Timestamps add-on** (`Qwen3-ForcedAligner-0.6B`, ~1.28 GB) aligns sentence boundaries so clicking any line plays **just that sentence** (with an in-place Stop button).
- **Terminology Templates, Notes & Unlimited Nested Folders**
  - Save reusable terminology and meeting background templates, edit terms anytime, and get a gentle prompt to re-run the second pass with your updates.
  - Organize meetings into **unlimited nested folders** reflected directly on disk, with drag-and-drop filing, Finder reveal, full-canvas meeting notes, lossless filler/repetition reduction, and `TXT` / `Markdown` / `SRT` export.
- **Safe Memory Guard & Native macOS Polish**
  - Adjustable **memory safety limit** (default 75%, editable from Settings or the footer bar). If memory hits the cap, transcription pauses smoothly while **recording keeps saving uninterrupted**.
  - Guided 4-step setup, instant English / Simplified Chinese switching, Light / Dark / System themes, customizable global shortcuts, menu bar controls, and optional Dock hiding for shortcut-started recordings.

## Quick Start

1. **Install** — Open the DMG and drag **LucidRec** to **Applications** (Python and MLX are bundled).
2. **Walk through the 4-step setup** — Pick your interface & default speech language, download a speech model, optionally add the precise timestamps pack, and grant **Microphone** and **Screen & System Audio Recording** permissions.
3. **Record or drop a file** — Run the quick 10-second audio check, then start recording—or drag any audio/video file straight into the window.

### Upgrading from LocalVerbatim / LocalScribe

Your existing recordings, folders, transcripts, notes, downloaded models, and settings are **preserved automatically** (LucidRec continues using the same local data directory). Simply quit the old app, drag **LucidRec** to **Applications**, and remove the old `.app` bundle. Because the app name changed on an unnotarized build, macOS may ask you to re-allow Microphone / Screen & System Audio Recording once in **System Settings → Privacy & Security**.

## Global Shortcuts

| Action | Default Shortcut |
|---|---|
| Start recording | `⌃⌥R` (`Control + Option + R`) |
| Stop recording | `⌃⌥S` (`Control + Option + S`) |
| Show main window | `⌃⌥L` (`Control + Option + L`) |

Customize shortcuts or enable **Hide the Dock icon for shortcut-started recordings** in **Settings → Shortcuts**.

## Requirements

| Item | Requirement |
|---|---|
| **Mac & OS** | Apple Silicon Mac, macOS 15 or later |
| **Memory** | 16 GB recommended (8 GB works with the 8-bit model). Adjustable memory cap defaults to 75% in **Settings → Performance & memory**. |
| **Storage** | 6 GB+ for the app and speech model, ~1.28 GB for optional precise timestamps, ~230 MB/hour for dual-track 16 kHz PCM16 recordings |
| **Network** | Required only when downloading models; recording and transcription are 100% offline |

## How Files Are Stored

Meetings live as clean, self-contained folders inside your recordings library (and mirror any nested folders you create in the sidebar):

```text
Recordings/
└── Optional Folder/
    └── YYYY-MM-DD HH-MM · Meeting Title [ID]/
        ├── microphone.wav          # Full microphone track (or imported.wav for imports)
        ├── system.wav              # Full computer audio track
        ├── Transcripts/            # Auto-exported TXT, Markdown, and SRT
        └── .localverbatim/         # Metadata, notes, chunks, and second-pass history
```

## Good to Know

- **Track labels, not speaker diarization:** `Me` and `Participants` correspond to microphone vs. computer audio. Single-track imported audio/video shows timestamps without a speaker label.
- **Headphones recommended:** Acoustic echo cancellation is not built in yet, so headphones keep computer playback out of your microphone track.
- **Intentionally offline:** Cloud sync, calendar hooks, and auto-updaters are intentionally omitted so your meetings stay strictly on your Mac.

## Feedback & Issues

Found a bug, have a feature idea, or ran into something annoying? Just open an **[Issue](https://github.com/JALin2000/LucidRec/issues)** in English or Chinese.

No need for a strict template or exhaustive reproduction steps—describe what happened in plain words or drop in a screenshot, and we'll take it from there. The only ask: **please do not attach private meeting recordings or real transcripts** to public issues.

## Build from Source & Docs

```sh
git clone https://github.com/JALin2000/LucidRec.git && cd LucidRec
bash setup.command
open LucidRec.app
```

| Guide | Link |
|---|---|
| Install, permissions, upgrade & uninstall | [docs/INSTALL.md](docs/INSTALL.md) · [中文版](docs/INSTALL.zh-CN.md) |
| Build, test & DMG packaging | [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) · [中文版](docs/DEVELOPMENT.zh-CN.md) |
| Local data & network behavior | [docs/PRIVACY.md](docs/PRIVACY.md) |
| Release history | [CHANGELOG.md](CHANGELOG.md) |

## License

Original code, documentation, and icon artwork are licensed under [Apache-2.0](LICENSE) (see [NOTICE](NOTICE)). Bundled third-party packages and Qwen3-ASR weights retain their own licenses in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Pull requests and ideas are always welcome ([CONTRIBUTING.md](CONTRIBUTING.md) · [SECURITY.md](SECURITY.md)).
