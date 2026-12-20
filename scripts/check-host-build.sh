#!/bin/bash
# Builds the kit with `swift build -c release`, with and without the HeadlessHost trait, and checks
# the compiled objects: with the trait, a release build keeps the client, the server and the
# scenario runner, as host tools need, and the `headless` executable carries the launcher and
# answers; without it, the kit's modules define nothing and the executable says why it cannot run.
#
#   scripts/check-host-build.sh [scratch directory]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="${1:-$(mktemp -d)}"
mkdir -p "$scratch"
scratch="$(cd "$scratch" && pwd)"
modules=(HeadlessKit HeadlessKitTransport HeadlessScenario HeadlessKitUI HeadlessKitUIKit HeadlessKitProbes HeadlessSimulatorLauncher)
status=0

# Prints the objects of one module under a bin path, for either SwiftPM build system.
objects() {
	find "$1" -maxdepth 3 \( -name "$2.o" -o -path "*/$2.build/*.o" \) -type f
}

# Counts the defined symbols in a module's objects whose demangled name matches a pattern. A tool
# failure stops the script; grep's "no match" (status 1) is a count of 0.
count_defined() {
	local bin="$1" module="$2" pattern="$3" object total=0 n rc
	objects "$bin" "$module" > "$scratch/objects" || { echo "error: listing $module's objects failed" >&2; exit 2; }
	[[ -s "$scratch/objects" ]] || { echo "error: no objects for $module under $bin" >&2; exit 2; }
	while IFS= read -r object; do
		xcrun nm -U -j "$object" > "$scratch/symbols" || { echo "error: nm failed on $object" >&2; exit 2; }
		xcrun swift-demangle < "$scratch/symbols" > "$scratch/demangled" || { echo "error: swift-demangle failed" >&2; exit 2; }
		rc=0
		n="$(grep -cE "$pattern" "$scratch/demangled")" || rc=$?
		(( rc <= 1 )) || { echo "error: grep failed" >&2; exit 2; }
		total=$(( total + n ))
	done < "$scratch/objects"
	echo "$total"
}

for variant in trait plain; do
	args=(-c release --package-path "$root" --scratch-path "$scratch/$variant")
	[[ "$variant" == plain ]] || args+=(--traits HeadlessHost)
	echo "swift build ${args[*]}"
	swift build "${args[@]}" > "$scratch/$variant.log" 2>&1 || { tail -n 40 "$scratch/$variant.log" >&2; exit 2; }
	bin="$(swift build "${args[@]}" --show-bin-path)"

	tool="$bin/headless"
	[[ -x "$tool" ]] || { echo "error: no headless executable at $tool" >&2; exit 2; }
	if [[ "$variant" == trait ]]; then
		for check in "HeadlessKitTransport HeadlessClient" "HeadlessKitTransport HeadlessServer" "HeadlessScenario ScenarioRunner" "HeadlessScenario HeadlessRouteLint"; do
			read -r module type <<< "$check"
			n="$(count_defined "$bin" "$module" "$type")" || exit 2
			echo "  with the trait: $module defines $n symbols naming $type"
			(( n > 0 )) || { echo "FAIL: $type is missing from a HeadlessHost release build." >&2; status=1; }
		done
		# The launcher's witness is the executable that uses it: its code must be linked in.
		xcrun nm -U -j "$tool" > "$scratch/symbols" || { echo "error: nm failed on $tool" >&2; exit 2; }
		xcrun swift-demangle < "$scratch/symbols" > "$scratch/demangled" || { echo "error: swift-demangle failed" >&2; exit 2; }
		rc=0
		n="$(grep -cE 'HeadlessSimulatorLauncher[.]' "$scratch/demangled")" || rc=$?
		(( rc <= 1 )) || { echo "error: grep failed" >&2; exit 2; }
		echo "  with the trait: headless defines $n symbols naming HeadlessSimulatorLauncher"
		(( n > 0 )) || { echo "FAIL: the headless executable does not carry the launcher." >&2; status=1; }
		# From the scratch directory: help needs no headless.json; an unknown command is a usage error.
		rc=0
		(cd "$scratch" && "$tool" --help) > "$scratch/help.out" 2>&1 || rc=$?
		echo "  with the trait: headless --help exits $rc"
		(( rc == 0 )) || { cat "$scratch/help.out" >&2; echo "FAIL: headless --help did not exit 0." >&2; status=1; }
		rc=0
		(cd "$scratch" && "$tool" frobnicate) > "$scratch/usage.out" 2>&1 || rc=$?
		echo "  with the trait: headless frobnicate exits $rc"
		(( rc == 64 )) || { cat "$scratch/usage.out" >&2; echo "FAIL: an unknown command did not exit 64." >&2; status=1; }
	else
		rc=0
		"$tool" > /dev/null 2> "$scratch/plain.err" || rc=$?
		echo "  without the trait: headless exits $rc"
		if (( rc != 1 )) || ! grep -q "build with --traits HeadlessHost" "$scratch/plain.err"; then
			cat "$scratch/plain.err" >&2
			echo "FAIL: headless without the trait must exit 1 and name the trait." >&2
			status=1
		fi
		for module in "${modules[@]}"; do
			n="$(count_defined "$bin" "$module" '(^|[^A-Za-z0-9_])(HeadlessKit|HeadlessKitTransport|HeadlessScenario|HeadlessKitUI|HeadlessKitUIKit|HeadlessKitProbes|HeadlessSimulatorLauncher)[.]|module descriptor')" || exit 2
			echo "  without the trait: $module defines $n kit symbols"
			(( n == 0 )) || { echo "FAIL: $module is not empty in a plain release build." >&2; status=1; }
		done
	fi
done

(( status != 0 )) || echo "PASS: the trait keeps the host code; without it the modules are empty."
exit "$status"
