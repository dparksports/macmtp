#!/bin/sh
# What has to pass before anything is committed or released.
#
# Runs on any Mac with Swift 6 or later (Command Line Tools or Xcode). No phone is needed: the
# protocol tests talk to a simulated Android phone, and the only thing asked of the real USB
# bus is a read of the I/O Registry, which opens nothing.

set -eu
cd "$(dirname "$0")/.."

step() {
    printf '\n== %s\n' "$1"
}

step "Environment"
swift --version 2>&1 | head -1
sw_vers
printf 'developer tools: %s\n' "$(xcode-select -p)"

step "Build, debug"
swift build

step "Test, debug build"
swift test

step "Build, release"
swift build -c release

step "Test, release build"
# What ships is the release build, and the two aren't the same: one defect the debug tests
# never showed aborted the release build on its first transaction, so both get tested.
swift test -c release

printf '\nAll checks passed.\n'
