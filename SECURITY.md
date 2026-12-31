# Security Policy

## Reporting a vulnerability

Please report security issues privately through GitHub's
[private vulnerability reporting](https://github.com/aaausar97/switchboard/security/advisories/new)
rather than a public issue. Include the version, macOS version, and steps to reproduce.
You can expect an initial response within a few days.

## Supported versions

Only the latest release receives security fixes.

## Scope notes

Switchboard runs locally and makes network requests only for URLs you ask it to download.
It holds Accessibility, Screen Recording, and Microphone permissions, and launches
`yt-dlp`, `ffmpeg`, and `whisper-cli` from Homebrew locations (`/opt/homebrew/bin`,
`/usr/local/bin`) and the system. Reports about those permissions, downloaded-file
handling, or subprocess execution are in scope.
