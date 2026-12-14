# Beanview

A SwiftUI media browser for macOS 14 or newer. Build with Swift 6. Install ffmpeg and ffprobe in a standard Homebrew location or on PATH.

```sh
./build.sh
open .build/Beanview.app
swift test
```

The build is ad hoc signed for local use. Open Package.swift in Xcode for development.

- Press ⌘O to choose a root folder. Beanview remembers it for next launch.
- Select a folder for its immediate media. Search by filename across the entire root. Clear the search to return to the selected folder.
- Sort by name or modification date. Drag the toolbar slider or use − and + to change preview size. The button beside − switches between original proportions and square crops. Window resizing adds or removes columns while keeping preview size fixed. Hover for filenames.
- Move horizontally across videos to scrub. Click a tile to view an image or autoplay a video in the same window. Use ← and → to move through the current grid in sort order. Hold either arrow to browse cached previews and release to load the selected image or play the video. Press Esc or click Back to return to the grid. Playback uses AVKit and requires a macOS-supported codec and container.
- Press ⌘R to rescan and retry failed previews.

## Storage and background work

Beanview scans the top level first, then the whole tree. Hidden entries, packages, symlinks and the app's cache are skipped. FSEvents triggers a background rescan, coalescing changes during a scan. Large or frequently changing trees can take time to reconcile.

A Swift actor owns the SQLite connection and in-memory index. A shared background queue runs two to six jobs based on CPU count. Each job hashes source bytes with SHA-256 and generates a JPEG thumbnail. Videos appear after the first frame, and separate jobs fill in the remaining nine frames. The selected folder has priority. The grid reads decoded thumbnails through a bounded memory cache. A video with too few frames or missing duration metadata may show repeated frames.

The index and preview files live in `~/Library/Caches/Beanview`. Removing an original does not automatically purge its cached thumbnails. To clear all cached content and paths, quit Beanview and remove that cache directory.
