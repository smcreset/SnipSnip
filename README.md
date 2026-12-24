# SnipSnip

A macOS menu bar app for keeping bits of data (text, images, audio, PDFs and other files) and copying them back when you need them. Requires macOS 26 or later.

- **Library window:** previews, search, type filters, and color-coded folders you can drag snippets into
- **Menu bar drawer:** click the scissors to find a recent snippet and copy it. Right-click for a menu with Quit

Snippets are copied back in their original format.

Run `./make-app.sh` to build `build/SnipSnip.app` (needs Xcode).

- `Sources/SnipSnip`: the app
- `Sources/SnipSnipCore`: storage, search, previews and clipboard code
- `Sources/snip`: a small command for the same library, run with `swift run snip`
- `swift test` runs the tests

Snippets are kept in `~/Library/Application Support/SnipSnip`. Set `SNIP_FOLDER` to use another folder while testing.

MIT licensed. See `LICENSE` and `ACKNOWLEDGEMENTS.txt`.
