#!/bin/bash
# Builds Examples/CounterApp in Debug and in Release with xcodebuild, which defines DEBUG as it
# does for an app, and runs check-footprint.sh on the Release build with the Debug build as the
# control. It passes only when the Release build carries nothing of the kit or of the app's own
# headless endpoint path, imports no NWListener, and the Debug build shows every counter above 0
# and symbols from every module the app links, directly or through HeadlessKitUI.
# HeadlessScenario is a host product an app does not link; check-host-build.sh shows it empty in
# a release build without the HeadlessHost trait.
#
#   scripts/check-example-footprint.sh [derived data directory]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
derived="${1:-$(mktemp -d)/DerivedData}"
mkdir -p "$derived"
derived="$(cd "$derived" && pwd)"   # the builds run from the example's directory
products="$derived/Build/Products"

for configuration in Debug Release; do
	echo "Building CounterApp ($configuration)..."
	log="$derived/build-$configuration.log"
	if ! (cd "$root/Examples/CounterApp" && xcodebuild build \
		-scheme CounterApp \
		-configuration "$configuration" \
		-destination 'generic/platform=macOS' \
		-derivedDataPath "$derived" > "$log" 2>&1); then
		tail -n 40 "$log" >&2
		echo "error: the $configuration build failed; full log: $log" >&2
		exit 2
	fi
done

"$root/scripts/check-footprint.sh" "$products/Release/CounterApp" \
	--control "$products/Debug/CounterApp" \
	--string "CounterApp/endpoint.json" | tee "$derived/footprint.txt"

# The example links nothing but the kit, so here any NWListener import is the kit's.
grep -m 1 '^  total imports ' "$derived/footprint.txt" | grep -q ' 0$' \
	|| { echo "FAIL: the Release example imports NWListener; only the kit could have brought it." >&2; exit 1; }

# Each module must show in the Debug build, so that the Release zero covers it too. Mangled module
# prefixes (`$s13HeadlessKitUI…`) name exactly one module each.
xcrun nm -U -j "$products/Debug/CounterApp" > "$derived/debug-symbols"
for module in HeadlessKit HeadlessKitTransport HeadlessKitUI; do
	rc=0
	n="$(grep -c "\$s${#module}$module" "$derived/debug-symbols")" || rc=$?
	(( rc <= 1 )) || { echo "error: grep failed" >&2; exit 2; }
	echo "control: $module defines $n symbols"
	(( n > 0 )) || { echo "FAIL: the Debug example has no $module symbols, so the Release zero does not cover it." >&2; exit 1; }
done

# The kit's endpoint path is printed but not judged in a control (check-footprint.sh). CounterApp
# links HeadlessKitUI, which references it, so here it must show.
grep -A 20 '^control:' "$derived/footprint.txt" | grep -m 1 '^  total string:Headless/endpoint.json ' | grep -qv ' 0$' \
	|| { echo "FAIL: the Debug example does not carry the kit's endpoint path, so its Release zero proves nothing." >&2; exit 1; }
