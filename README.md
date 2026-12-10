# MacMTP

Move photos and files between an Android phone and a Mac over USB, from a native Mac app.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Overview-dark.svg">
  <img src="Docs/Overview-light.svg" alt="A Mac and an Android phone joined by a USB cable: browsing and downloading one way, dropping files in to upload the other. Around them, four cards: a queue that waits for the phone, new-photos import, plain-language help when the phone won't connect, and a diagnostics report to send in.">
</picture>

MTP is the protocol Android phones already speak over USB for file transfer; cameras use it
too. MacMTP speaks it directly, so nothing is installed on the phone: unlock it, choose file
transfer, and the phone is ready to be read.

## How it fits together

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Layers-dark.svg">
  <img src="Docs/Layers-light.svg" alt="A stack of layers, each talking only to the one below: the Android phone speaking MTP over USB; CUSBTransport, USB through IOKit in C; MTPKit, the engine, with a simulated phone for the tests; TransferKit, the connector and the resumable queue; SupportKit, help, diagnostics and the quirks table; and at the top MacMTP.app and the macmtp command-line tool.">
</picture>

- **MTPKit** — browsing, download, upload, folders, rename, move, delete, and the change
  events a phone sends while it's connected. A hook for per-model quirks (`DeviceQuirks`),
  and a simulated phone that follows Android's own MTP implementation, which is why the
  tests need no hardware.
- **TransferKit** — keeps a session open to whichever phone is attached and runs the queue:
  staged downloads, collision policies, and a queue that's saved and survives a restart.
- **SupportKit** — the help shown when connecting doesn't work, a diagnostics report with
  personal details redacted, a per-model quirks table that only accepts signed updates, and
  the photo index behind "New photos".
- **MacMTP.app and macmtp** — the app and the command-line tool, on those same layers.

## Status

Working, and verified on one real phone: a Samsung SM-A426U1. Over a cable, against that
phone: a session opens, both of its storages are listed, `DCIM/Camera` browses, a 3.5 MB photo
comes across intact with its date preserved, a small file pushed to the phone reads back
byte-for-byte the same and is removed again, and unplugging it is noticed while it happens.

Everything else is tested against the simulated phone, not against hardware. **Other phone
models are unverified.**

Not in this release:

- **A Finder volume.** The phone is browsed inside the app, not in Finder. Mounting it there
  takes an FSKit file-system extension whose entitlements need a Developer ID and Apple's
  approval to sign.
- **Adding imported photos to the Photos library** is written and compiles, but has never
  been run.
- **Dragging a file from the app to Finder.** Files come off the phone through the Download
  button and its folder chooser; they can't be dragged out of the window yet.
- **The app's windows** have been built and launched, but have not yet had a hands-on review.

Releases are marked pre-release until more than one phone has been tried.

## If it doesn't connect

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Docs/Help-dark.svg">
  <img src="Docs/Help-light.svg" alt="Four cards: the phone shares nothing — unlock it and allow access; file transfer is switched off — choose File transfer in the phone's notifications; another app has it — the app names which one, quit it and replug; the phone isn't answering — skip hubs, try another cable or port.">
</picture>

`macmtp scan` gives the same advice from a terminal, and `macmtp diagnostics` writes a report
to send in. The report leaves out serial numbers, home and temporary folders, and the names
of mounted disks; file names stay in, because a problem is usually about them, so read it
before sending it to anyone.

## Getting the app

Each app release has `MacMTP-<version>.zip`. Unzip it and move `MacMTP.app` to Applications.

The app is signed ad hoc, not by Apple, so the first launch needs a nudge: right-click
MacMTP.app and choose Open. For any other phone than the one above, it's worth keeping a copy
of what the app copies off the phone until you've checked it.

## Building and testing

Needs macOS 14 or later and Swift 6 (Command Line Tools or Xcode are both fine).

    Scripts/ci.sh                    # build debug and release, then test: what has to pass before a release
    Scripts/make-app.sh              # MacMTP.app, in the repository's root folder
    Scripts/make-app.sh dist         # the same, without touching the one in the root folder
    swift test                       # the tests on their own

The tests need no phone: they drive MTPKit's simulated Android phone, which behaves the way
Android's own MTP implementation does, down to packet boundaries. One test reads the real USB
registry to check that attached devices are listed; it opens nothing.

`Scripts/make-icon.swift` draws the app icon — a phone, a laptop and two arrows, on Apple's
macOS icon grid — and packs it with `iconutil`; the packed `.icns` is committed, so building
the app doesn't redraw it. The diagrams above live in `Docs/`, in light and dark versions.

## The command-line tool

    swift build -c release --product macmtp

    .build/release/macmtp scan                      What's on the USB bus, and what to do about it
    .build/release/macmtp list                      The top level of the phone
    .build/release/macmtp list DCIM/Camera          The camera's photos
    .build/release/macmtp list --storage "SD card"  The top level of the SD card
    .build/release/macmtp pull DCIM/Camera --to ~/Pictures
    .build/release/macmtp push holiday.mp4 DCIM/Camera
    .build/release/macmtp diagnostics               A report to send when something isn't working
    .build/release/macmtp demo list                 The same, against a simulated phone

`push` and `rm` are the only commands that write to the phone. The phone has to be unlocked
with file transfer switched on, and the first time Android asks whether to allow it.

## Layout

    Sources/CUSBTransport   USB access through IOKit, in C
    Sources/MTPKit          USB device discovery, the MTP engine, the phone session, the simulator
    Sources/TransferKit     Phone connector, transfer queue, saved queue
    Sources/SupportKit      Connection help, diagnostics report, signed quirks table, photo index
    Sources/macmtp-cli      The command-line tool
    Sources/MacMTPApp       The app
    Tests/                  Swift Testing suites for each of the above
    Scripts/                ci.sh, make-app.sh, make-icon.swift
    Docs/                   The diagrams above, light and dark
    Resources/              The app icon

## A note on safety

Only a device that offers a USB Still Image (PTP/MTP) interface is ever opened. Everything else
on the bus, such as keyboards and security keys, is only read from the I/O Registry, and some
of those share vendor IDs with phones, so a device that only offers a keyboard-style interface
is never treated as a phone.

---

Copyright © 2026 Dan Park.
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
