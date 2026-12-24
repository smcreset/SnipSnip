# SnipSnip

A macOS menu bar app for keeping bits of data (text, images, audio, PDFs and other files) and copying them back when you need them.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/library-dark.png">
  <img src="docs/library-light.png" alt="The library window: cards with previews of saved text, images, audio and a PDF, and color-coded folders in the sidebar">
</picture>

- **Library window:** previews, search, type filters, and color-coded folders you can drag snippets into
- **Menu bar drawer:** click the scissors to find a recent snippet and copy it. Right-click for a menu with Quit

Snippets are copied back in their original format.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/drawer-dark.png">
  <img src="docs/drawer-light.png" width="380" alt="The menu bar drawer: recent snippets with a search field, type filters and a Copy button on each">
</picture>

## Download

Requires macOS 26 or later, on an Apple silicon or Intel Mac.

1. Download the zip from the [latest release](https://github.com/smcreset/SnipSnip/releases/latest), open it, and move SnipSnip to your Applications folder.
2. Open SnipSnip. macOS will block it the first time, because the app isn't notarized by Apple.
3. Go to System Settings > Privacy & Security, scroll down, and choose **Open Anyway** next to the message about SnipSnip.

If you'd rather not do that, you can build it yourself.

## Build it yourself

Run `./make-app.sh` to build `build/SnipSnip.app` (needs Xcode).

- `Sources/SnipSnip`: the app
- `Sources/SnipSnipCore`: storage, search, previews and clipboard code
- `AppIcon.icon`: the app icon, which opens in Icon Composer
- `Sources/snip`: a small command for the same library, run with `swift run snip`
- `swift test` runs the tests
- `./make-release.sh` packs the zip for a release

Snippets are kept in `~/Library/Application Support/SnipSnip`. Set `SNIP_FOLDER` to use another folder while testing.

MIT licensed. See `LICENSE` and `ACKNOWLEDGEMENTS.txt`.
