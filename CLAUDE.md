# SiteSpool: project memory

Native macOS website downloader inspired by SiteSucker Pro. Target: macOS 26 Tahoe on Intel; minimum macOS 15. No third-party dependencies.

## Rules from the owner

- Work on branches and push them. **No pull requests.** One branch per version.
- Test locally or on GitHub runners, with screenshots, before saying something works.
- Keep it simple: no extra dependencies, assets or documents. No app icon until asked.
- Never copy code, text or artwork from SiteSucker. It was used only as a feature reference.

## Layout

- `Sources/SiteSpoolCore`: the engine. Foundation only, Swift 6 mode, **must also build on Linux** (keep Apple-only APIs behind `#if`).
  - `Crawler` (actor): queue by level, redirects, retries, throttling, storing, log. One instance per download.
  - `HTTPClient`: URLSession streaming to disk. Never follows redirects itself, so each hop is checked by `LinkPolicy`.
  - `HTMLScanner`, `CSSRewriter`: byte-based, so unchanged parts of a file stay identical.
  - `Localizer`: runs after the crawl, when final file names are known. Can run again on localized files.
  - `PathMapper`: URL to file path. Handles case, file/folder and length conflicts, and path traversal.
  - `Manifest`: `.sitespool.json` per start host. Needed for updates (ETag) and links of unchanged pages.
- `Sources/SiteSpool`: the app. AppKit `NSDocument` + SwiftUI views, Swift 5 language mode.
  - `DownloadModel` runs a crawler and polls `snapshot()` every 0.4 s.
  - `Web.swift`: hidden WebKit rendering, PDF, login browser, keychain.
- `scripts/build-app.sh`: app and DMG. `scripts/ui-test.sh`: drives the real app and takes screenshots.

## Commands

```bash
swift test
scripts/build-app.sh
scripts/ui-test.sh
```

On Linux only `swift test` works (engine).

## Security decisions to keep

- Everything from a server is untrusted: file names, redirects, manifests.
- Public sites can't lead the crawler to private network addresses.
- The `sitespool:` URL scheme fills in an address but never starts a download.
- Archives, installers and scripts get the quarantine flag.
- The app isn't sandboxed (it writes to any folder the user picks) and has App Transport Security off (http sites).

## CI

`.github/workflows/build.yml` runs on `macos-26-intel`. Put `[ui only]` in a commit message to skip unit tests. Artifacts hold the DMG and screenshots.

The Intel runner's icon agent crash-loops and hangs every app that asks for an icon (actions/runner-images#14751). The workflow disables it, so icons look blank in screenshots. This is not an app bug: TextEdit hangs the same way.
