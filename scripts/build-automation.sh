#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the automation daemon (guest/automation, arm64e, iOS SDK) into
# build/guest-automation/idroid-automation, ad hoc signed with its entitlements. The app puts it
# into the root's /usr/libexec at every boot (GuestFiles) and fwprep registers its job.
# The entitlements go into the signature in both forms: iOS's accessibility servers read the
# DER one and refuse a client without it (kAXErrorAPIDisabled). It is built and signed beside
# its place and put there only once both are done.
set -eu
cd "$(dirname "$0")/.."
O=build/guest-automation
mkdir -p "$O"
T="$O/idroid-automation.new"
rm -f "$T"
trap 'rm -f "$T"' EXIT
xcrun -sdk iphoneos clang -arch arm64e -miphoneos-version-min=27.0 -O1 -Wall -fobjc-arc \
  -framework Foundation -framework CoreGraphics guest/automation/idroid-automation.m -o "$T"
codesign -f -s - --generate-entitlement-der --entitlements guest/automation/entitlements.plist "$T"
codesign -d --entitlements - --der "$T" >/dev/null 2>&1 || { echo "build-automation.sh: no DER entitlements in the signature" >&2; exit 1; }
mv "$T" "$O/idroid-automation"
ls -l "$O/idroid-automation"
