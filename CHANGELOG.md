# Changelog

Every pull request raises the version (`make bump`) and adds a section here for it, written for
people who use the app.

## 0.1.1 (2026-11-30)

* Android Explorer has an icon: a phone on a USB cable with a folder on its screen, in the
  Dock, Finder and About.
* On macOS 26 and later the window uses Liquid Glass: a floating sidebar, a toolbar the files
  scroll under, and glass for the copy progress and the drop label.
* The sidebar names the phone in bold above its storages, and the used-space bar stays visible
  on the selected storage.
* The window you see before a phone is connected shows three numbered steps for getting it
  to share its files, and says it's already looking for one.
* A phone that's plugged in but set to webcam, USB tethering, MIDI or charging only is named
  on the welcome screen, with the one setting to change.
* Press Space (or ⌘Y) to preview a file in Quick Look, as in Finder. The preview follows the
  selection while it's open, and a file you've already previewed opens instantly.
* When another app has the phone, the window names it. If it's macOS's photo import service,
  which can't be quit like an app, it shows the Terminal command that frees the phone.
* Big folders open much faster: the phone describes a whole folder at once instead of one file
  at a time, the way Android File Transfer does.
* Copying shows its speed and roughly how long is left.
* Dragging files over the window names the folder they'll be copied to.
* Dates read like Finder's (“Today at 14:03”), and a storage that's nearly full shows an
  orange bar rather than a red one.
* Safari web archives (`.webarchive`) from the phone are shown in Finder instead of opened,
  since they can run scripts.
* Files copied from the phone are marked as downloads as soon as copying starts, so one left
  behind by a crash or force quit is still checked by macOS before it opens.
* A phone that reports impossibly large files no longer crashes Android Explorer when copying
  starts.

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
