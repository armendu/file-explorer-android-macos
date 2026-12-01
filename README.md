<p align="center"><img src="Assets/Logo.svg" width="128" height="128" alt=""></p>

# Android Explorer

Browse an Android phone or tablet from your Mac over a USB cable, the way Windows does. No
Android File Transfer, no adb, no drivers: it talks MTP to the phone directly.

- See every storage on the device and move through its folders.
- Copy files and folders to the phone by dragging them in, or with **Copy Files to Device…** (⌘U).
- Copy to the Mac with **Copy to Mac…** (⌥⌘C), or drag a file out.
- Preview a file with Space or ⌘Y, as in Finder.
- New folders, rename and delete, with progress and Cancel for long operations.
- Files from the phone are treated as downloads, and anything that could run code is shown in
  Finder instead of opened.

## Installing

Download the DMG from [Releases](https://github.com/armendu/file-explorer-android-macos/releases),
open it and drag Android Explorer to Applications. It isn't signed with an Apple Developer ID, so
macOS blocks it the first time: open it once, then allow it in **System Settings › Privacy &
Security › Open Anyway**.

Requires macOS 14 or later.

## Connecting a phone

1. Connect it with a USB cable and unlock it.
2. In the USB notification, choose **File transfer**.
3. Quit Android File Transfer, OpenMTP or Image Capture if they're open: only one app can talk
   to the phone at a time.

## Building

```sh
make release   # build/Android Explorer.app
make test      # unit tests, no phone needed
make           # every other target
```

Needs Xcode 16 or later (for Swift 6). See [CLAUDE.md](CLAUDE.md) for how the project works.
