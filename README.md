# MacMTP

Move photos and files between an Android phone and a Mac over USB, from a native Mac app.

This repository holds the core that the rest is built on: an MTP engine in Swift on top of
IOKit, and a transfer queue on top of that. MTP is the protocol Android phones speak over USB
for file transfer; cameras use it too.

## Status

Working, and tested against a simulated Android phone:

- **MTPKit** finds phones on the USB bus and speaks MTP: browsing, download, upload, folders,
  rename, move, delete, and the change events a phone sends while connected. There is a hook
  for per-model quirks (`DeviceQuirks`).
- **TransferKit** keeps a session open to whichever phone is attached, and runs a queue of
  transfers that waits when the phone is unplugged and carries on when it is back.

**Not yet verified against a real phone over a cable.** The machine this was built on had no
Android device attached, so behaviour with actual hardware is unproven until someone tries it.

The Mac app, the command-line tool and the Finder extension are in progress and aren't here yet.

## Building and testing

Needs macOS 14 or later and Swift 6 (Command Line Tools or Xcode are both fine).

    Scripts/ci.sh      # build debug and release, then test: what has to pass before a release
    swift test         # the tests on their own

The tests need no phone. The protocol and transfer tests run against a simulated Android phone
that behaves the way Android's own MTP implementation does, down to packet boundaries. One test
reads the real USB registry to check that attached devices are listed; it opens nothing.

## Layout

    Sources/CUSBTransport   USB access through IOKit, in C
    Sources/MTPKit          USB device discovery, the MTP engine, the phone session, the simulator
    Sources/TransferKit     Phone connector, transfer queue, saved queue
    Tests/                  Swift Testing suites for each of the above

## A note on safety

Only a device that offers a USB Still Image (PTP/MTP) interface is ever opened. Everything else
on the bus, such as keyboards and security keys, is only read from the I/O Registry, and some
of those share vendor IDs with phones, so a device that only offers a keyboard-style interface
is never treated as a phone.
