# Changelog

## 2.2.0

### Added
- Dictation language picker (English, auto-detect, and 12 more) and model picker for any `ggml-*.bin` in `~/.whisper/models`.
- Launch at Login menu toggle.
- Option-Tab live preview: the selected window refreshes about 3x per second, others about once per 1.25 s.
- GitHub Actions CI (typecheck, regression tests, build + signature check, secret scan) and a release workflow that attaches `Switchboard.zip`.
- `LICENSE` (MIT), `SECURITY.md`.

### Fixed
- Security: direct downloads could write outside `~/Downloads/Switchboard` through a crafted `Content-Disposition` filename or URL path.
- Direct downloads that return an HTTP error (404, 403, ...) are no longer saved as audio files.
- yt-dlp partial and intermediate files are kept in a scratch directory and removed on cancel or failure.
- Cancelling a download and starting another could deliver the old result into the new download.
- Dictation could hang forever if `whisper-cli` filled its output pipe; the "Transcription failed" notice was hidden immediately.
- Quitting during a system-audio recording could leave a corrupt `.m4a`; the file is now finalized first.
- Data races in the downloader, dictation, recorder, and thumbnail cache.
- Guarded a forced Accessibility cast; CUA Driver is excluded from Option-Tab by bundle identity.

### Performance
- System-audio capture no longer renders a full-display 60 fps video stream (now 2x2 at 1 fps).
- Thumbnail refresh enumerates windows once per pass instead of once per window, and no longer re-encodes each capture as TIFF.
- Thumbnail cache is bounded, pruned, and emptied after 60 s idle.
- Mouse-move events are ignored while the switcher is hidden; the menu-bar timer runs only while recording.

### Known limitations
- Ad-hoc signed, not notarized: first launch needs right-click > Open, and permissions may reset after a rebuild.
