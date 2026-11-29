# Changelog

Every pull request raises the version (`make bump`) and adds a section here for it, written for
people who use the app.

## 0.1.1 (2026-11-30)

* Safari web archives (`.webarchive`) from the phone are shown in Finder instead of opened,
  since they can run scripts.
* Files copied from the phone are marked as downloads as soon as copying starts, so one left
  behind by a crash or force quit is still checked by macOS before it opens.

## 0.1.0 (2026-11-29)

The first version.

* Browse an Android phone or tablet connected by USB, with no Android File Transfer and no adb:
  every storage in the sidebar, folders with back, forward and enclosing-folder navigation.
* Copy files and folders to the phone by dragging them in or with **Copy Files to Device…**
  (⌘U). Copy them to the Mac with **Copy to Mac…** (⌥⌘C), or drag a single file out.
* New folders, rename and delete, with a progress bar and a Cancel button (or Esc) for
  anything that takes a while.
* Files from the phone are treated as downloads: macOS checks them before they first open,
  and anything that could run code is shown in Finder instead of opened.
* **Eject** (⌘E) hands the phone to another app until you unplug it or click Connect Again.
