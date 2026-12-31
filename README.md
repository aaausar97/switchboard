# Switchboard

Switchboard is a lightweight macOS menu bar utility for power-user workflows.

**v2.2.0**

## Features

### Window Switcher

- **⌥⇥** — Windows-style Option-Tab switcher with adaptive live thumbnails
- **⌥W** — close the selected window while the switcher is open
- Mouse and keyboard selection for switching windows
- Per-window activation for apps with multiple windows
- **Hide Apps from Option-Tab** submenu to exclude apps (persisted across launches)

### Dictation

Handy-style offline push-to-talk dictation powered by [whisper.cpp](https://github.com/ggerganov/whisper.cpp).

- **Hold ⌥ + Space** anywhere to dictate
- Defaults to the `whisper-small` model (`ggml-small.bin`) — fully offline, no cloud
- Pick the spoken **Language** (English, auto-detect, and 12 more) and the **Model** (any `ggml-*.bin` in `~/.whisper/models`) from the menu
- Compact bottom-center **notification pill** while active:
  - **Listening** — red dot + microphone icon
  - **Transcribing** — yellow dot + text icon
  - **Errors** — short text message (missing setup, permissions, failures) that auto-dismisses
- Transcribed text is pasted into the focused app automatically (⌘V)
- Releasing ⌥ while still holding Space also ends the recording
- Menu shows setup hints only when `whisper-cli` or the model is missing

### Audio

- **Record System Audio** (`⌘R`) — ScreenCaptureKit capture saved to `~/Downloads/Switchboard` as `.m4a`
- **Audio URL downloader** — save audio from a URL into the same folder
  - Media pages (**YouTube**, Vimeo, SoundCloud, Bandcamp, etc.) via [yt-dlp](https://github.com/yt-dlp/yt-dlp) + ffmpeg
  - Direct file links (`.mp3`, `.m4a`, `.wav`, etc.) — no extra tools required
  - **Download from Clipboard** (`⌘D`) — detects a copied URL and shows the host in the menu
  - **Enter URL…** (`⌘⇧D`) — paste or type a link in a dialog with working ⌘V/C/A/X/Z shortcuts
  - Live progress in the menu bar and menu, with cancel support
  - Clear errors for DRM-protected sources (Spotify, Apple Music) and common yt-dlp failures
- **Open Switchboard Folder** — opens `~/Downloads/Switchboard` in Finder

### Menu Bar

- Sections: **WINDOW SWITCHER**, **DICTATION**, **AUDIO**
- Status icon shows recording duration (`⏺ 00:42`) or download progress (`⬇︎ 73%`) while active

## Requirements

- macOS 14.2+
- Swift toolchain / Xcode Command Line Tools
- **Accessibility** — Option-Tab, ⌥ + Space dictation, and window activation
- **Screen Recording** — live window thumbnails and system audio capture
- **Microphone** — offline dictation only (while holding ⌥ + Space)

Switchboard opens without Screen Recording permission, but thumbnails fall back to app icons until it is granted.

## Optional Setup

### Offline Dictation

```sh
brew install whisper-cpp
mkdir -p ~/.whisper/models
curl -L -o ~/.whisper/models/ggml-small.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin
```

Switchboard looks for `whisper-cli` via shared Homebrew-aware tool discovery (`/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`, `/bin`). Models are read from `~/.whisper/models/`; `ggml-small.bin` is the default, and any other `ggml-*.bin` you drop there appears in the **Model** menu. For non-English dictation, use a multilingual model (not a `.en` one).

### Audio URL Downloads

```sh
brew install yt-dlp ffmpeg
```

Direct audio file URLs work without additional tools. Spotify and Apple Music catalog URLs are DRM-protected and cannot be downloaded — Switchboard shows a clear error.

If YouTube downloads break after a platform change:

```sh
brew upgrade yt-dlp
```

## Build

```sh
./build.sh
```

Build, install, sign, and launch:

```sh
./build.sh --launch
```

Default install path: `/Applications/Switchboard.app`

Custom path:

```sh
APP_PATH="$HOME/Applications/Switchboard.app" ./build.sh
```

## Permissions

Grant permissions in **System Settings** on first launch:

| Permission | Used for |
|---|---|
| Accessibility | ⌥⇥ switcher, ⌥ + Space dictation, window activation |
| Screen Recording | Window thumbnails, system audio recording |
| Microphone | Voice capture during dictation |

macOS may require relaunching Switchboard after granting Screen Recording.

Reset Screen Recording during development:

```sh
tccutil reset ScreenCapture com.ausarmundra.switchboard
```

## Project Layout

| Path | Role |
|---|---|
| `Sources/App/` | `main.swift` entry + `AppDelegate`, `MenuBarController` (menu UI, download dialogs), `SwitchboardPermissions`, `SwitchboardTools` (Homebrew-aware CLI/PATH lookup), `AppState` |
| `Sources/Switcher/` | `AltTabManager` (Option-Tab switcher, CGEvent hotkeys, thumbnails, window activation), `ThumbnailCache`, `AltTabSettings` |
| `Sources/Dictation/` | `DictationManager` (record, whisper-cli, paste), `DictationSettings` (language/model), `DictationOverlay` (notification pill) |
| `Sources/Audio/` | `AudioRecorder` (ScreenCaptureKit system audio), `AudioDownloader` (URLSession + yt-dlp) |
| `Tests/` | Regression tests; `bash Tests/ci.sh` runs everything CI runs |
| `Info.plist` | Bundle metadata and permission descriptions |
| `Resources/` | App bundle assets |
| `build.sh` | Build, install, and sign helper (compiles every file under `Sources/`) |
| `.github/workflows/` | `ci.yml` (PRs/main) and `release.yml` (attaches the zip when a release is published) |

Hotkeys (⌥⇥, ⌥ + Space, ⌥W) are handled through a single Accessibility **CGEvent tap** — no Carbon dependency.

## Roadmap

- Additional dictation engines (parakeet, moonshine)
- True live (stream-based) window previews in the switcher
- More menu bar utilities
- First-class Xcode project or Swift Package layout

## Menu extras

- **Launch at Login** toggle (install in `/Applications` first).

## License

MIT. See [LICENSE](LICENSE). Security reports: see [SECURITY.md](SECURITY.md).
