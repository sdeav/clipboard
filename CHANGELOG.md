# Changelog

## 1.0.0

First Clipboard release, based on Maccy 2.8.0.

- Added a scalable, keyboard-first popup with an integrated resizable preview, selectable history and snippet views, and copy times.
- Added independently managed text and code snippets while retaining pinned history items and their shortcuts.
- Made history unlimited by default and added count and age limits, plus storage statistics.
- Moved history to SQLite with paged access and external payload files. Image processing runs in an on-demand XPC worker with bounded memory caches and a persistent preview cache.
- Added descriptive screenshot names and removed image OCR.
- Prepared an ad hoc-signed universal macOS build, a DMG, and a SHA-256 checksum. The distribution is unnotarized.
