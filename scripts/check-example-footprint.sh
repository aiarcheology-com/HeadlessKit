#!/bin/bash
# Builds an example iOS app (Examples/CounterApp, or Examples/UIKitCounterApp) for the Simulator in
# Debug and in Release, and runs check-footprint.sh on the Release app (its dSYM beside it) with the
# Debug app as the control. It passes only when the Release build carries nothing of the kit,
# imports no NWListener, and the Debug build shows every counter above 0 and symbols from every
# module the app links, directly or through its in-app product: HeadlessKitUI for CounterApp,
# HeadlessKitUIKit for UIKitCounterApp. Every Mach-O in the app is read, so a Debug build's
# <example>.debug.dylib counts too.
# HeadlessScenario is a host product an app does not link; check-host-build.sh shows it empty in
# a release build without the HeadlessHost trait.
#
#   scripts/check-example-footprint.sh [example] [derived data directory]
# [example] is CounterApp (the default) or UIKitCounterApp. A first argument with a "/" in it is
# the derived data directory, for CounterApp; any other name that is not an example is a usage
# error (exit 2), never taken for a directory.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
example=CounterApp
case "${1:-}" in
	CounterApp) shift; wiring=HeadlessKitUI ;;
	UIKitCounterApp) example="$1"; shift; wiring=HeadlessKitUIKit ;;
	ProbesApp) example="$1"; shift; wiring=HeadlessKitUI ;;
	"" | */*) wiring=HeadlessKitUI ;;
	*)
		examples="$(cd "$root/Examples" && for project in */*.xcodeproj; do printf ' %s' "${project%%/*}"; done)"
		echo "error: '$1' is not an example; the examples are:$examples (a derived data directory needs a \"/\" in it)" >&2
		exit 2
		;;
esac
derived="${1:-$(mktemp -d)/DerivedData}"
mkdir -p "$derived"
derived="$(cd "$derived" && pwd)"   # the builds run from the example's directory
products="$derived/Build/Products"

for configuration in Debug Release; do
	echo "Building $example ($configuration)..."
	log="$derived/build-$configuration.log"
	if ! (cd "$root/Examples/$example" && xcodebuild build \
		-project "$example.xcodeproj" \
		-scheme "$example" \
		-configuration "$configuration" \
		-destination 'generic/platform=iOS Simulator' \
		-derivedDataPath "$derived" > "$log" 2>&1); then
		tail -n 40 "$log" >&2
		echo "error: the $configuration build failed; full log: $log" >&2
		exit 2
	fi
done

"$root/scripts/check-footprint.sh" "$products/Release-iphonesimulator/$example.app" \
	--control "$products/Debug-iphonesimulator/$example.app" | tee "$derived/footprint.txt"

# The example links nothing but the kit, so here any NWListener import is the kit's.
grep -m 1 '^  total imports ' "$derived/footprint.txt" | grep -q ' 0$' \
	|| { echo "FAIL: the Release example imports NWListener; only the kit could have brought it." >&2; exit 1; }

# Each module must show in the Debug build, so that the Release zero covers it too. Mangled module
# prefixes (`$s13HeadlessKitUI…`) name exactly one module each.
# Every Mach-O in the app: a Debug build keeps the code in <example>.debug.dylib.
: > "$derived/debug-symbols"
while IFS= read -r -d '' file; do
	[[ "$(file -b "$file")" == Mach-O* ]] || continue
	xcrun nm -U -j "$file" >> "$derived/debug-symbols"
done < <(find "$products/Debug-iphonesimulator/$example.app" -type f -print0)
modules=(HeadlessKit HeadlessKitTransport "$wiring")
if [[ "$example" == ProbesApp ]]; then
	modules+=(HeadlessKitProbes)
	xcrun swiftc -O -swift-version 6 "$root/Sources/HeadlessKitProbes/ProbeMarkers.swift" \
		"$root/Tests/HeadlessKitTests/Fixtures/ReleaseMarkers/main.swift" -o "$derived/check-markers"
	"$derived/check-markers"
	echo "PASS: Release probes skip their arguments."
fi
for module in "${modules[@]}"; do
	rc=0
	n="$(grep -c "\$s${#module}$module" "$derived/debug-symbols")" || rc=$?
	(( rc <= 1 )) || { echo "error: grep failed" >&2; exit 2; }
	echo "control: $module defines $n symbols"
	(( n > 0 )) || { echo "FAIL: the Debug example has no $module symbols, so the Release zero does not cover it." >&2; exit 1; }
done

# The kit's endpoint path is printed but not judged in a control (check-footprint.sh). Each example
# links an in-app product that references it, so here it must show.
grep -A 20 '^control:' "$derived/footprint.txt" | grep -m 1 '^  total string:Headless/endpoint.json ' | grep -qv ' 0$' \
	|| { echo "FAIL: the Debug example does not carry the kit's endpoint path, so its Release zero proves nothing." >&2; exit 1; }
