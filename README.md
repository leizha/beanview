# Beanview

A native macOS browser for local photos and videos. Open a folder, search its subfolders, and scrub video previews right in the grid.

![Beanview showing a folder of landscape illustrations](Docs/grid.png)

## Install with Homebrew

Requires macOS 14 Sonoma or newer and a Swift 6 or newer toolchain. Check with `swift --version`. If the developer tools are missing, run `xcode-select --install` first.

```sh
brew install leizha/tap/beanview leizha/tap/beanview-app
```

The [Homebrew tap](https://github.com/leizha/homebrew-tap) builds Beanview locally and installs FFmpeg. The first build can take a few minutes. Run `beanview` to reopen the last folder chosen in the app. Passing a folder launches a separate instance without changing that preference.

Open **Beanview** from Applications or run `beanview ~/Pictures`. The formula builds the app. The companion cask adds a link at `/Applications/Beanview.app` that follows upgrades. It leaves any existing app at that path untouched.

If you already installed the formula, add just the Applications link with a current version of Homebrew.

```sh
brew install --cask leizha/tap/beanview-app
```

## Update or uninstall

Update with `brew upgrade beanview`. To uninstall, remove the cask first, then the formula if it is still installed.

```sh
brew uninstall --cask beanview-app
brew list --formula beanview >/dev/null 2>&1 && brew uninstall beanview
```

Uninstalling leaves the preview cache in `~/Library/Caches/Beanview`. If you previously created a manual link in `~/Applications`, remove that link separately.

## Build from a checkout

```sh
brew install ffmpeg
./build.sh
open .build/Beanview.app
swift test
```

The build is ad hoc signed for local use. Open `Package.swift` in Xcode for development. To try the launcher from the checkout, run `./Scripts/beanview ~/Pictures`.

## Browse

- Drop a folder onto Beanview or press ⌘O to choose one. Beanview remembers it for next launch.
- Select a folder for its immediate media. Press ⌘F to search by filename across the entire root. Clear the search to return to the selected folder.
- Sort by name or modification date. Drag the toolbar slider or use − and + to change preview size. The button beside − switches between original proportions and square crops. Zoom snaps to 1–12 columns. Resizing the window keeps the column count and scales tiles to fill the available width. Hover for filenames.
- Move horizontally across videos to scrub. Click a tile to view an image or autoplay a video in the same window. Use ← and → to move through the current grid in sort order. Hold either arrow to browse cached previews and release to load the selected image or play the video. Press Esc or click Back to return to the grid. Playback uses AVKit and requires a macOS-supported codec and container.
- Press ⌘R to rescan and retry failed previews.

<details>
<summary>Single-image view</summary>

![An illustration open in the Beanview viewer](Docs/detail.png)

</details>

## Storage and background work

Beanview scans the top level first, then the whole tree. Hidden entries, packages, symlinks and the app's cache are skipped. FSEvents triggers a background rescan, coalescing changes during a scan. Large or frequently changing trees can take time to reconcile.

A Swift actor owns the SQLite connection and groups files and pending preview jobs by folder. Preview updates refresh the grid only for files in the current listing. A shared background queue runs two to six jobs based on CPU count. Each job hashes source bytes with SHA-256 and generates a JPEG thumbnail. Videos appear after the first frame, and separate jobs fill in the remaining nine frames. The selected folder has priority. The grid reads decoded thumbnails through a bounded memory cache. A video with too few frames or missing duration metadata may show repeated frames.

The index and preview files live in `~/Library/Caches/Beanview`. Removing an original does not automatically purge its cached thumbnails. To clear all cached content and paths, quit Beanview and remove that cache directory.

## License

Copyright © 2026 Lei Zhao

Beanview is licensed under the [GNU General Public License, version 3 only](LICENSE) (`GPL-3.0-only`).
