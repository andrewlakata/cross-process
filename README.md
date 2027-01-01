<p align="left"><img src="Tools/AppIcon-rounded.png" width="108" alt="Cross Process icon"></p>

# Cross Process

A beautiful, simple, open-source RAW photo editor and library manager. 

Editing your photos should feel fast, lightweight, and seamless. Your personal collections should be handled in a non-destructive way, and not locked in to proprietary formats or libraries.

Legacy software and professional tools are often overkill, sluggish, and suffer from decades of feature bloat, most of which goes unused. Open source platforms are full-featured and great technical alternatives, but lack the interface and user experience refinement that make daily use fast and seamless.

Cross Process aims to bridge that gap, creating a platform that edits photos in a non-destructive way on an open source platform that you own. The interface is lightweight, focused, customizable, and built on system UI standards.

## Installation

Get Cross Process directly from [crossprocess.app](https://www.crossprocess.app), or download the latest release directly from [GitHub Releases](https://github.com/andrewlakata/cross-process/releases/latest).

## Features

- **Library:** your own folders, ratings and picks.
  - Collections and smart collections
  - Virtual copies
  - Rate and star images
  - Add custom metadata like title, caption, and keywords.
- **Import:** directly from a card or camera into organized folders.
  - Automatic organization by year, month and day
  - Custom folder and file names
  - JPG+RAW stacking
- **Develop:** a fast Metal pipeline with the essential controls.
  - Non-destructive: edits live in XMP sidecars; the raw is never touched.
  - Presets save repeatable actions.
  - Looks: Standard, Color Film and B&W Film built in, or bring your own. Convert profiles from other applications with the included python script. 
  - White balance
  - Basic tone and exposure
  - Color
  - Highlights & Shadows
  - Tone Curve
  - Selective Color
  - Split Toning
  - Sharpening
  - Noise Reduction
  - Lens Corrections
  - Grain
  - Crop & Straighten
- **Export:** JPEG, HEIC or TIFF.
	- Simple batch export to handle large outputs. 
	- Custom dimensions
	- Compression adjustment 

## Requirements

macOS 14 Sonoma or later, on Apple silicon. Building needs Xcode 27 or later.

## Building

```bash
git clone --recursive https://github.com/andrewlakata/cross-process.git
cd cross-process
Tools/build_app.sh && open ".build/Cross Process.app"
```

Or run it straight from the package with `swift run -c release CrossProcess [folder]`.

To pack the app into a disk image, with the usual window for dragging it to Applications:

```bash
Tools/build_app.sh && Tools/make_dmg.sh   # .build/Cross Process.dmg
```

`render` is the same pipeline on the command line, raw in and 16-bit TIFF out:

```bash
swift build -c release --product render
.build/release/render photo.NEF out.tif                                 # Display P3
.build/release/render photo.NEF out.tif --exposure 0.5 --contrast 20
.build/release/render photo.NEF out.tif --wb 5200,8                     # temperature, tint (or a preset name)
.build/release/render photo.NEF out.tif --pick 0.4,0.8,0.2,0.1          # white balance from a neutral area
.build/release/render photo.NEF out.tif --look ~/path/to/converted-look # a converted look profile
.build/release/render photo.NEF out.tif --baseline                      # LibRaw reference, linear
```

## Releasing

Releases are signed with a Developer ID, notarized, and published as GitHub Releases. The app checks `appcast.xml` on `main` through [Sparkle](https://sparkle-project.org) and offers each new one.

```bash
Tools/release.sh                                       # dist/Cross Process-<version>.dmg, notarized
RELEASE_NOTES=$'First change\nSecond change' Tools/publish.sh   # GitHub Release and update feed
```

Raise the version and build number in `Tools/build_app.sh` first. The signing certificate, the notarization login and Sparkle's private key stay in the keychain, never in this repository.

## Testing

```bash
swift test
CROSS_PROCESS_SAMPLE_RAW=/path/to/photo.NEF swift test   # also runs the raw decode tests
```

Raw files, renders and paid profiles never go in this repository; `.gitignore` blocks the common ones.

## Project layout

```
Package.swift          opens in Xcode as-is
Sources/
  CLibRaw/             plain C API over LibRaw (Swift never sees LibRaw's C++)
  RawDecode/           raw decoding: one sequential read, decode from memory
  ColorPipeline/       Metal pipeline: kernels, colour math, display transform, looks
  Lenses/              lens corrections: a Nikon raw's own distortion record, and Lensfun's database
  Sidecar/             edits, XMP sidecars, the folder index, collections, folder watching
  Import/              import from a card, camera or folder into dated folders
  CrossProcess/        the SwiftUI app
  render/              command-line tool: raw in, 16-bit TIFF out
Tests/                 Swift Testing suites
ThirdParty/LibRaw/     git submodule
Tools/                 build_app.sh (the app bundle), make_dmg.sh (the disk image),
                       release.sh and publish.sh (signed releases and the update feed),
                       make_icon.swift, make_lensfun.py,
                       convert_profile.py (look profiles to .cube + JSON)
```

## Acknowledgements

Open-source raw editing is made possible by the great work of numerous generous projects:

- [LibRaw](https://www.libraw.org) reads the raw files, from hundreds of cameras. It grew out of Dave Coffin's [dcraw](https://www.dechifro.org/dcraw/), the program that opened raw formats to everyone. Used under the LGPL 2.1.
- [Lensfun](https://lensfun.github.io) provides the lens database behind the distortion, vignetting and chromatic aberration corrections, gathered by its community over many years. Converted by `Tools/make_lensfun.py` and used under CC BY-SA 3.0.
- [darktable](https://www.darktable.org): the film grain follows its grain module, and its handling of XMP sidecars guided ours, so edits travel between the two.
- Troy Sobotka's [AgX](https://github.com/sobotka/AgX) is the model for the display transform, which takes scene light to the screen without harsh clipping or skewed hues.
- The [ACES](https://acescentral.com) reference gamut compression keeps vivid colours inside sRGB on export.
- Björn Ottosson's [OKLab](https://bottosson.github.io/posts/oklab/) is the colour space behind the looks, vibrance and split toning.
- [Sparkle](https://sparkle-project.org) checks for and installs updates. Used under the MIT License.
- The [ExifTool](https://exiftool.org) and [pixls.us](https://pixls.us) communities worked out the Nikon lens data the lens corrections read.

## License

GPL 3.0 or later; see [LICENSE](LICENSE). LibRaw is used under the LGPL 2.1 and Sparkle under the MIT License. The lens database in `Sources/Lenses/Data/lensfun.json` is under Lensfun's CC BY-SA 3.0 (see `LENSFUN-LICENSE.txt` beside it).
