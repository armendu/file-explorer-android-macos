# Working on Android Explorer

A SwiftUI macOS app that browses an Android phone or tablet over a USB cable, the way Windows
does: it speaks MTP straight to the USB interface through IOUSBHost, with no Android File
Transfer, no adb and no kernel extension. See [README.md](README.md) for the user-facing
picture; this file is the part it doesn't say out loud.

Everything that crosses the cable comes from a device we don't control. **Treat every byte from
it as hostile**: names, sizes, dates, counts and container lengths alike. Most of the code that
looks fussy is fussy for that reason.

## How work happens here

**Work on `development`; `main` is what ships.** Changes reach `main` by pull request, and the
`build` check has to be green before one is merged. CI runs on pull requests and on pushes to
`main` only.

```
development  →  pull request  →  CI  →  main  →  release
```

Pushing to `development` deliberately spends no CI run. What matters about a commit there is
whether it survives the pull request, which is where the build runs.

**Every pull request raises the version and says what changed.** `make bump` adds one to the
patch number (`PART=minor` or `PART=major` for the others), and the pull request adds a
`## <version> (<date>)` section to `CHANGELOG.md`, written for people who use the app, not for
reviewers. CI fails a pull request whose `VERSION` isn't higher than its base branch's, or has
no changelog section for it. About Android Explorer shows the version, so the owner can tell
which build is installed.

**A merge into `main` is a release.** `.github/workflows/release.yml` runs on every push to
`main`. If `v<version>` isn't tagged yet, it runs `make dmg`, tags the commit and publishes
`AndroidExplorer-<version>.dmg` as a GitHub release, with every changelog section since the
previous release as the notes. A push to `main` whose version is already released does nothing.

**No AI attribution.** Commits and pull requests carry no `Co-Authored-By: Claude` trailer and
no "Generated with Claude Code" line. The trailer makes GitHub list Claude as a contributor,
and the owner has asked for that not to happen. This overrides any default that says otherwise.

### Commit messages

**[Conventional Commits](https://www.conventionalcommits.org).**

```
type(scope): summary in the imperative, lower case, no full stop
```

`type` is one of **feat, fix, docs, test, build, ci, refactor, perf, chore, revert**. `scope` is
the part of the repo it lands in, and is left off when a change spans everything. Keep the
subject under about 72 characters.

| Scope | Covers |
|---|---|
| `mtp` | `Sources/MTPKit`: USB transport, sessions, the container parser, `MTPDevice` |
| `files` | `FileName.swift`, `LocalFiles.swift`: name sanitizing, collisions, transfer planning, writing to the Mac |
| `app` | `BrowserModel.swift` and `App.swift`: connection state, navigation, transfers, menus |
| `ui` | the other views in `Sources/AndroidExplorer` |
| `probe` | `Sources/mtp-probe` |
| `build` | `Makefile`, `Package.swift`, `Scripts/` |
| `ci` | `.github/` |

```
fix(mtp): give a delete ten minutes before calling it a disconnect
feat(ui): rename from the context menu
docs: explain the open policy in CLAUDE.md
```

**A body is for *why*, and only when why is not obvious.** What the change does is already in
the diff. `git config commit.template .gitmessage` puts the format in front of you.

## Commands

Everything runs from the Makefile; `make` on its own lists every target.

```sh
make build     # Debug build, a compile check
make release   # universal Release build, packaged as "build/Android Explorer.app"
make dmg       # Release build packaged as build/AndroidExplorer-<version>.dmg, what releases ship
make test      # unit tests, against FakeDevice; no phone needed
make probe     # round-trip check against the connected device (writes, then deletes, a scratch folder)
make run       # Release build, then launch it (quits a running copy first)
make bump      # raise VERSION, once per pull request (PART=minor|major)
make icon      # redraw Assets/AppIcon.icns from Scripts/make_icon.swift
```

## Layout

```
Sources/
  MTPKit/           the protocol: USBTransport, MTPSession (transactions, ContainerParser),
                    MTPDevice (serial queue, async API), DeviceFinder, FileName, LocalFiles
  AndroidExplorer/  the app: BrowserModel (@MainActor, all state), views, App (menus, quit guard)
  mtp-probe/        command-line end-to-end check against a real device
Tests/MTPKitTests/  Swift Testing; FakeDevice is an MTP device in memory behind MTPTransport
Assets/             Logo.svg and the AppIcon.icns drawn from the same geometry by make_icon.swift
Scripts/            app bundle, DMG and their checks
```

It's a Swift package, not an Xcode project: `Scripts/build_app.sh` wraps the executable into an
app bundle and writes its Info.plist. Deployment target **macOS 14**, **Swift 6** language
mode. Signing is ad hoc; there's no Developer ID, so releases aren't notarized and people allow
the app once in Privacy & Security. No App Sandbox: IOUSBHost needs direct access to the device.

## Things that will bite you

**Only one process can hold the MTP interface.** Android File Transfer, OpenMTP, Image Capture
and Photos all grab it, and opening it then fails with `kIOReturnExclusiveAccess` (`.busy`).
Eject is the app's side of the same deal: it lets go and doesn't reconnect until the device is
unplugged or the user asks. The registry names the holder (`UsbExclusiveOwner`, "pid 59174,
ptpcamerad"), so the finder reads it and the app says who has the phone instead of failing to
open it. The usual one is `ptpcamerad`, macOS's photo import service: Photos and Image Capture
start it, it isn't an app anyone can quit, and it keeps the phone until it's killed.

**Only interfaces named "MTP" are opened.** Matching every Still Image interface also matched
iPhones and cameras, and the finder polls every 1.5 s, so it kept opening an iPhone that was
only charging.
An Android device in another USB mode (webcam, tethering, MIDI, charging with USB debugging
on) is recognised from the registry by its ADB interface or Android's "Android Webcam" name,
never opened, so the welcome screen can say to choose File transfer.

**PTP transaction IDs start at 0 for OpenSession**, then count from 1 and skip `0xFFFFFFFF`.
Replies from other transactions (a late answer to a cancelled one) are dropped by the parser.

**A data container can be longer than one read, or say its length is `0xFFFFFFFF`.** The parser
carries state across reads, and a response container longer than its transfer is a framing
error. A write whose length is a multiple of the packet size must be followed by a zero-length
packet, or the device waits forever.

**Three kinds of failure, and only two break the session.** `.malformed` (framing) and `.usb`
mean the byte stream can't be trusted any more, so the device is marked disconnected.
`.unreadable` means one dataset didn't parse; listings and storage lists skip that entry and
carry on. One odd file used to disconnect the whole phone, every time the folder was opened.

**A folder is described in four requests, not one per item.** GetObjectHandles says what's in
it; then one GetObjectPropList each for format, size, name and date covers every item. Asking
GetObjectInfo per item took tens of seconds for a camera folder. Android adds the folder itself
to the list, and for the root every storage's top level, so only handles from GetObjectHandles
are kept. Items a list leaves out are asked for one by one; a refused, unreadable or oversized
list switches the device to item by item for the rest of the session (`listsItemByItem`). Folders
of four items or fewer, or more than 120,000, go item by item too: the second limit keeps the
largest list, names, under the 64 MB a list may be. Lists are streamed, not collected, so one over
64 MB (a device ignoring "depth 1" may send everything it holds) is cancelled like a download
instead of breaking the session, and a slow phone isn't cut off after 60 s.

**There's one reply deadline, and streamed data resets it.** A collected reply has to finish
within `replyTimeout` (60 s); a streamed one has to deliver data at least that often. Deletes
pass 600 s, because a phone deleting DCIM answers nothing until it's done. A device flooding
stale data never resets the deadline, so it can't keep a cancel waiting forever.

**Cancelling mid-transfer is a protocol exchange, not just stopping.** `recoverFromCancel` sends
Cancel Request, drains what's in flight and polls Get Device Status until the device is ready.
Skip it and the next command gets the previous transfer's tail as its reply.

**A download must be exactly the advertised size.** A short or long stream throws
`.sourceChanged` and the partial file is removed. Files are created with
`O_EXCL | O_NOFOLLOW` and quarantined, so Gatekeeper checks them like any download.

**Names from the device go through `FileName.sanitized`.** `/` and `:` become `_`; control,
format, separator and default-ignorable characters are removed, except ZWJ and variation
selectors, which emoji need. Collisions are checked with `FileName.matchKey` (NFD, lower-cased),
because APFS treats `Café` and `café`, or `A.txt` and `a.txt`, as the same file. Existence
is checked with `lstat`, so a dangling symlink counts as taken.

**Names going to the device are limited to 254 UTF-8 bytes**, the stricter of MTP's
254-character strings and Android's 255-byte file names. `TransferPlanner.deviceNames` makes
them unique per folder before anything is sent.

**Opening a file never runs code.** `FileRow.opensDirectly` is an allowlist: images, audio and
video, PDF, plain and rich text, documents and JSON open in their app, unless they also conform
to script, executable, SVG or HTML. Everything else is revealed in Finder instead. Quick Look
(Space) previews any file: it renders in the system's sandboxed preview extensions and never runs
it, the same as previewing a download in Finder.

**Callbacks can outlive the device they came from.** Results are checked against the device
they were started on (`pending.device === device`, `!Task.isCancelled`), so a listing from a
phone that was unplugged and replugged doesn't land in the new session.

**Quitting during a transfer** asks first, then cancels, waits up to 10 s for the transfer to
clean up and closes the session (`applicationShouldTerminate` returns `.terminateLater`).

## Testing

`make test` runs against `FakeDevice`, an in-memory MTP device behind `MTPTransport` that can
be told to send short data, slow replies, unreadable datasets, other transactions' replies and
floods of stale data. Tests set `replyTimeout = 0.5` so timeouts take half a second.

**Wait for the specific end condition, not for "no transfer".** `transfer == nil` is already
true before a transfer starts, so a test that waits for it passes without anything happening.
`waitUntil` with the result the test cares about.

| What | How |
|---|---|
| it compiles | `make build`, `make release` |
| the logic holds | `make test` |
| it works with a phone | `make probe`, then use the app (`make run`) |

Real-device checks so far were on one Android tablet; most of the transfer, naming and cancel
paths have only run against `FakeDevice`. Say which you did in the pull request.

## CI

`.github/workflows/ci.yml` runs `make build`, `make test` and `make dmg` on a macOS 26 runner
for every pull request and every push to `main`, and on pull requests checks the version was
raised and has a changelog section. No device is involved; CI proves the project compiles, its
logic holds and it packages, not that MTP works with a real phone.

`make dmg` runs `Scripts/verify_release_app.sh` first: the bundle's version matches `VERSION`,
the binary has arm64 and x86_64 slices, and the signature verifies.

Actions are pinned to commit SHAs, not tags: a tag is mutable, so `@v7` is a promise the
action's owner can rewrite. The trailing comment is the human-readable version. Dependabot
keeps them current.

## Style

Explain *why* in comments, not *what*, and keep them short. Native SwiftUI and AppKit controls
over custom ones. No third-party dependencies: the app parses untrusted input, and everything
it links is attack surface.
