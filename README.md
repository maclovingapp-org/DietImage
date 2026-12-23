<p align="center">
  <a href="https://macloving.app/apps/dietimage"><img src="Docs/icon.png" width="128" height="128" alt="Diet Image app icon"></a>
</p>

<h1 align="center">Diet Image for Mac</h1>

<p align="center"><strong>Make images smaller without making them worse.</strong></p>

<p align="center">
  <img alt="macOS: 26+" src="https://img.shields.io/badge/macOS-26%2B-1f6feb">
  <img alt="Mac: Apple silicon" src="https://img.shields.io/badge/Mac-Apple%20silicon-444">
  <img alt="License: GPL-3.0" src="https://img.shields.io/badge/License-GPL--3.0-2ea043">
  <img alt="Price: Free" src="https://img.shields.io/badge/Price-Free-8957e5">
</p>

<p align="center">
  <a href="https://macloving.app/download/dietimage"><strong>Download</strong></a> ·
  <a href="https://macloving.app/apps/dietimage">Website</a> ·
  <a href="#features">Features</a> ·
  <a href="#questions">Questions</a> ·
  <a href="https://macloving.app/support">Support</a>
</p>

Shrink images for sharing or the web, and know every result was checked before it replaced anything.

<!-- screenshot: Docs/screenshot-light.png and Docs/screenshot-dark.png go here once they exist -->

## What it does

Diet Image is an image optimizer for your Mac. Drop images or whole folders on the window or the Dock icon, and it keeps a new version only when that version is valid and actually smaller.

It's for anyone who sends, uploads or publishes a lot of images, from people sharing screenshots to web developers cleaning up a site's assets.

Use it to:

- Send photos and screenshots without large attachments
- Cut the weight of a website's images
- Get past a form's upload limit
- Share photos without revealing where they were taken

## Features

- **Best of several engines:** Each image is tried with several optimizers, and the smallest valid result wins.
- **Verified results:** Every output is decoded and checked on its own before it's accepted.
- **Three presets:** Lossless leaves pixels alone, Balanced trims gently, and Smallest compresses hard.
- **Nine formats:** JPEG, PNG, GIF, SVG, WebP, AVIF, HEIC, TIFF and JPEG XL, and animated GIF and WebP stay animated.
- **Size and format:** Fit a limit in KB or MB, or convert to JPG, PNG, WebP or JPEG XL.
- **Safe with originals:** Replace with recovery, save beside the original, or export to a folder.
- **Metadata control:** Keep or remove location, camera details, comments and copyright separately.
- **Mac integrations:** Finder Quick Action, Share menu, Services, Shortcuts, AppleScript and a command-line tool.

## Install

1. [Download Diet Image](https://macloving.app/download/dietimage) from macloving.app.
2. Open the disk image and drag Diet Image to Applications.
3. Open it. Diet Image checks macloving.app for updates and installs them when you agree.

The download is signed and notarized by Apple. It's free, with no Macloving account.

## Requirements

- macOS 26 or later
- A Mac with Apple silicon

## Privacy

- **Network:** Only checks macloving.app for updates, which you can turn off in Settings.
- **Your data:** Your images are optimized on your Mac and never uploaded. Originals kept for recovery stay in the app's sandboxed folder. There are no accounts, analytics or telemetry.

Read the full [privacy policy](https://macloving.app/privacy).

## Questions

### How long can I get an original back?

By default the recovery store keeps originals for 7 days, up to 2 GB in total. You can change both limits in Settings.

### Will Balanced change how my images look?

It's lossy, so pixels do change, but results must pass a strict similarity check. Smallest allows more loss, and visible changes are possible.

### Does Lossless work on every format?

No. AVIF and HEIC have no lossless option here, so Lossless skips them. Animated JPEG XL is skipped too.

### Can I compare before and after?

Yes. The inspector has split, before, after and difference views.

## Build from source

You need Xcode 27 or later.

```bash
git clone https://github.com/maclovingapp-org/DietImage.git
cd DietImage
open DietImage.xcodeproj
```

Pick the **DietImage** scheme, choose your own team under Signing & Capabilities, and press Run.

[Docs/DEVELOPMENT.md](Docs/DEVELOPMENT.md) explains how the code is laid out and tested.

## Help and contributing

- Found a bug or have an idea? [Open an issue](https://github.com/maclovingapp-org/DietImage/issues).
- Want to send a change? Read [CONTRIBUTING.md](CONTRIBUTING.md) first.
- Found a security problem? Please report it privately. [SECURITY.md](SECURITY.md) explains how.

## More free Mac apps from Macloving

- [LyricVdo](https://github.com/maclovingapp-org/LyricVdo): Turn a song, its words and a few pictures into a lyric video.
- [Metadata Kit](https://github.com/maclovingapp-org/MetadataKit): Fix the dates on your photos and videos, in batches.
- [Pixelift AI](https://macloving.app/apps/pixeliftai): Makes photos and videos larger and sharper with AI models that run on your Mac's GPU.
- [ReelPull](https://macloving.app/apps/reelpull): Paste a link, pull the video home.

See [all apps](https://macloving.app/apps).

## License

Diet Image is released under the [GPL-3.0 license](LICENSE). Third-party parts keep their own licenses.

The Macloving and Diet Image names, logos and icons are not covered by that license. Please use your own if you publish a changed version.

© 2026 Macloving, a Space Cherries LLC product.
