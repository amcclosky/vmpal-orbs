#!/bin/sh
# Run in a macOS VM as its account (runner/mac-runner.sh xcode copies it in): installs Xcode from a
# ditto archive of Xcode.app, makes it the active developer directory, accepts its licence, installs
# its first-launch packages, and imports an iOS Simulator runtime. Safe to run again.
#
#   install-xcode.sh <Xcode.app ditto archive | -> <iOS runtime .exportedBundle | ->
# A "-" keeps what's installed.
set -eu
archive=$1 runtime=$2

if [ "$archive" != - ]; then
  echo "xcode: installing /Applications/Xcode.app"
  sudo -n rm -rf /Applications/Xcode.app
  sudo -n ditto -x "$archive" /Applications
  rm -f "$archive"
fi
sudo -n xcode-select -s /Applications/Xcode.app/Contents/Developer
sudo -n xcodebuild -license accept
sudo -n xcodebuild -runFirstLaunch
xcodebuild -version

if [ "$runtime" != - ]; then
  echo "xcode: importing the iOS Simulator runtime $(basename "$runtime")"
  xcodebuild -importPlatform "$runtime"
  rm -rf "$runtime"
fi
xcrun simctl list runtimes
xcrun simctl list devices available | grep -q iPhone || {
  echo "install-xcode.sh: no iPhone simulator is available" >&2
  exit 1
}
