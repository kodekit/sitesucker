# SiteSpool

A native macOS app that downloads websites for offline use. Swift, AppKit, SwiftUI and WebKit, no third-party code.

SiteSpool is an independent project inspired by SiteSucker. It contains none of SiteSucker's code or artwork and isn't affiliated with it.

## Requirements

macOS 15 or later. Built and tested on macOS 26 Tahoe, Intel (x86_64). To build: Xcode 26 or its Command Line Tools.

## Build

```bash
scripts/build-app.sh
```

This creates `dist/SiteSpool.app` and `dist/SiteSpool.dmg` for the processor of the Mac you build on. Drag the app to Applications.

The app isn't notarized, because that needs a paid Apple Developer account. A copy you build yourself opens normally. macOS blocks a **downloaded** copy the first time: open it once, then choose System Settings › Privacy & Security › Open Anyway.

## Documentation

- [GUIDE.md](GUIDE.md): using the app
- [CLAUDE.md](CLAUDE.md): architecture and development
- [CHANGELOG.md](CHANGELOG.md): versions
