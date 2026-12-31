# Maintenance

Handoff notes for whoever works on Switchboard next. User-facing history lives in `CHANGELOG.md`.

## Checks
- `bash Tests/ci.sh` is the only entry point: regression tests, scratch build + signature check, plist lint, plist/README version match. GitHub Actions runs the same script (`ci.yml` on PRs and `main`, `release.yml` when a release is published).
- Tests compile the real sources under `Sources/` (never copies), so a test can't drift from the code it covers.
- Bump the version in `Info.plist` and the `**vX.Y.Z**` line in `README.md` together; CI and the release workflow fail if they or the release tag disagree.

## Layout
`Sources/App` (entry, menu, permissions, tool lookup), `Sources/Switcher`, `Sources/Dictation`, `Sources/Audio`. `build.sh` compiles every `.swift` under `Sources/`; add files freely.

## Behaviors to preserve
- User exclusions persist under `SwitchboardExcludedApps` and replace defaults when present.
- Window enumeration preserves CGWindow Z-order and does not deduplicate app windows.
- Exact bundle `com.trycua.driver` is excluded from Option-Tab independent of owner-name exclusions; other accessory apps and unknown/nil bundles stay unless the user excluded the owner name.
- Switcher live preview: the selected tile refreshes ~3x/sec, others ~every 1.25 s, only while the switcher is open.

## Threading rules
- `AudioDownloader` state is main-thread only (URLSession delegate queue is main; yt-dlp callbacks hop to main). Callbacks from a cancelled job are ignored by identity.
- Dictation transcription runs on a background queue and touches no manager state; cancellation goes through `TranscriptionJob`.
- `ThumbnailCache` is lock-protected; capture tasks read `windows`/`isShowing` on the main actor.
- Each recording has its own `AudioWriterSession`; append and finish are mutually exclusive under its lock.

## Release
1. Bump version (see Checks), update `CHANGELOG.md`, merge to `main`.
2. Publish a GitHub release tagged `vX.Y.Z`; `release.yml` builds and attaches `Switchboard.zip` and its checksum.
3. Builds are ad-hoc signed. Pending: Developer ID signing + notarization (see the comment in `release.yml`).

## Testing a build locally
Each ad-hoc build is a new identity to macOS. Reset permissions before testing a fresh build:
`tccutil reset Accessibility com.ausarmundra.switchboard` and `tccutil reset ScreenCapture com.ausarmundra.switchboard`, then re-grant. Launch at Login only works from `/Applications`.

## Manual QA checklist (needs permissions, not covered by CI)
- Option-Tab shows windows; ordinary apps and multiple windows of one app are selectable; excluded apps and CUA Driver stay hidden; preferences persist across relaunch.
- Playing video in another window updates in its switcher tile.
- System-audio recording plays from 0:00; quitting mid-recording leaves a valid file.
- Dictation works after changing language and model; Launch at Login toggles.
