# Clipboard 1.0.0

Clipboard is a free, MIT-licensed clipboard manager for macOS, based on Maccy 2.8.0. This is the first release of the fork.

- Search and reuse copied text, images, and file references in a scalable popup with a resizable preview.
- Keep reusable text and code snippets separately from clipboard history and pins.
- Keep unlimited history by default or set count and age limits. See item counts and disk usage in Storage settings.
- Browse a paged SQLite history. A separate image worker creates thumbnails and previews, with bounded memory caches and preview files that survive restarts.
- Find screenshots by descriptive names. Image OCR is unavailable.

## Installation

`Clipboard-1.0.0.dmg` supports macOS 14 Sonoma and later on Apple silicon and Intel. Download the DMG and `Clipboard-1.0.0.dmg.sha256` into the same folder, then run `shasum -a 256 -c Clipboard-1.0.0.dmg.sha256` there. Open the verified DMG and drag Clipboard to Applications.

The app and embedded worker are ad hoc signed. The download has no Developer ID signature or Apple notarization, so Gatekeeper may block the first launch. Review Apple’s per-app instructions for software you trust. Keep Gatekeeper enabled. [Apple Support](https://support.apple.com/en-us/102445)

Clipboard stores history locally. Grant Accessibility in System Settings if you want Clipboard to paste directly into another app.

See the [README](../README.md) for shortcuts, privacy settings, source builds, and known limitations. This is a personal project shared with the community on a best-effort basis.
