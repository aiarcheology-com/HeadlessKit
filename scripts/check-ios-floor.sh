#!/bin/bash
# Builds the app-facing products for the iOS Simulator in Debug, where the kit's code compiles, at
# the package's own deployment target (Package.swift's iOS floor): an API newer than the floor
# fails here rather than in an adopter's build.
#
#   scripts/check-ios-floor.sh [derived data directory]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
derived="${1:-$(mktemp -d)}"
cd "$root"
# A product scheme can report success without compiling the package test bundle.
echo "Building app products and package tests for the iOS Simulator (Debug)"
xcodebuild build-for-testing -scheme HeadlessKit-Package -destination 'generic/platform=iOS Simulator' \
	-configuration Debug -derivedDataPath "$derived" -quiet CODE_SIGNING_ALLOWED=NO
test -f "$derived/Build/Products/Debug-iphonesimulator/HeadlessKitTests.xctest/HeadlessKitTests"
echo "The app-facing products and test bundle build for iOS at the package's floor."
