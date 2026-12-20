#!/bin/bash
# Checks that a Release product carries nothing of HeadlessKit.
#
#   scripts/check-footprint.sh <product> [--control <product>] [--string <text>]...
#                              [--dsym-dir <dir>]... [--allow-no-dsym <file name>]...
#
# <product> is an .app, an .xcarchive (its app and its dSYMs), a directory, or a single Mach-O
# file. Every Mach-O inside it (dSYM bundles excluded) is checked for:
#   symbols  defined symbols that name a kit module (nm -U, raw and demangled), read from the
#            file's dSYM when every architecture's UUID has one, because a Release product is
#            usually stripped;
#   imports  imported NWListener / nw_listener symbols (nm -u; plain nm -U hides imports). Printed
#            but not judged: another dependency may use NWListener too (for example
#            swift-nio-transport-services), so only an app known to link nothing else can
#            require 0, as check-example-footprint.sh does;
#   modules  strings naming a kit module (strings -a, the whole file), which survive stripping;
#   strings  the kit's own endpoint path, Headless/endpoint.json (HeadlessEndpoint.defaultFile),
#            and each --string, for example an adopter's own endpoint path. Swift keeps literals
#            of 16 bytes or more in the binary; shorter ones become immediates and are invisible
#            to this count.
#
# The product passes when its symbols, modules and string counts are 0. With --control
# <product>, the same counts are taken from a Debug build, and every one of them, imports
# included, must be above 0: a counter that sees nothing in a build that does contain the kit
# proves nothing about the Release build. The kit's endpoint path is the exception: an app that
# publishes to its own file may never reference it, so its control count is printed, not judged.
#
# Fails closed. A stripped Mach-O whose dSYMs do not cover every architecture fails, since its
# symbols cannot be counted. Every architecture of a universal file is read and judged on its own.
# Run the check on an .xcarchive, or on a build product beside its
# dSYMs. A prebuilt third-party binary that ships without a dSYM can be named with
# --allow-no-dsym; its imports and strings are still counted, and the output marks it. Any tool
# failure stops the check.
#
# Exit status: 0 pass, 1 footprint found or the control saw nothing, 2 usage or inspection error.
set -euo pipefail

# Kit module names, the host launcher's included (an app never links it, so any is a leak), mangled (`$s11HeadlessKit…`, `11HeadlessKit5RouteV` in reflection strings) or
# demangled (`HeadlessKit.Route`, `module descriptor HeadlessKit`), matched as whole words so
# `MyHeadlessKitty` does not count. `HeadlessKitUIKit` has its own alternative: the word boundary
# keeps `HeadlessKitUI` from matching inside it.
readonly kit_pattern='(11HeadlessKit|20HeadlessKitTransport|16HeadlessScenario|13HeadlessKitUI|16HeadlessKitUIKit|17HeadlessKitProbes|25HeadlessSimulatorLauncher)|(^|[^A-Za-z0-9_])(HeadlessKit|HeadlessKitTransport|HeadlessScenario|HeadlessKitUI|HeadlessKitUIKit|HeadlessKitProbes|HeadlessSimulatorLauncher)([^A-Za-z0-9_]|$)'
# The endpoint path the kit declares (HeadlessEndpoint in Sources/HeadlessKitTransport), always
# counted. Keep the two in step: SourceGateTests has no reach here, so a rename there makes the
# control's count 0 and the check fails closed.
readonly kit_endpoint_string='Headless/endpoint.json'
readonly import_pattern='NWListener|nw_listener'

usage() {
	sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//' >&2
	exit 2
}

die() {
	echo "error: $*" >&2
	exit 2
}

product=""
control=""
strings_to_find=("$kit_endpoint_string")
dsym_dirs=()
allowed_without_dsym=()
while (( $# > 0 )); do
	case "$1" in
		--control) [[ $# -ge 2 ]] || usage; control="$2"; shift 2 ;;
		--string)
			[[ $# -ge 2 && -n "$2" ]] || usage
			# The kit's own path is already counted; passing it again changes nothing.
			[[ "$2" == "$kit_endpoint_string" ]] || strings_to_find+=("$2")
			shift 2 ;;
		--dsym-dir) [[ $# -ge 2 ]] || usage; dsym_dirs+=("$2"); shift 2 ;;
		--allow-no-dsym) [[ $# -ge 2 && -n "$2" ]] || usage; allowed_without_dsym+=("$2"); shift 2 ;;
		-h|--help) usage ;;
		-*) die "unknown option $1" ;;
		*) [[ -z "$product" ]] || die "one product only (got '$product' and '$1')"; product="$1"; shift ;;
	esac
done
[[ -n "$product" ]] || usage

for tool in nm strings lipo dwarfdump swift-demangle; do
	xcrun --find "$tool" >/dev/null 2>&1 || die "xcrun cannot find $tool; install Xcode or its command-line tools."
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Runs a command with its output in a file; any failure stops the check with the tool's message.
# Usage: run_to <output file> <command…>. Stdin passes through.
run_to() {
	local out="$1"; shift
	if ! "$@" > "$out" 2> "$work/stderr"; then
		echo "error: '$*' failed:" >&2
		head -n 5 "$work/stderr" >&2
		exit 2
	fi
}

# Counts the lines of a file matching a pattern. grep exits 1 for no match, which is a result;
# anything above is an error. Runs in a command substitution, so the caller checks the status.
count_in() {
	local flag="$1" pattern="$2" file="$3" n rc=0
	n="$(grep -c "$flag" -- "$pattern" "$file")" || rc=$?
	(( rc <= 1 )) || return 2
	echo "$n"
}

is_allowed_without_dsym() {
	local name
	for name in "${allowed_without_dsym[@]+"${allowed_without_dsym[@]}"}"; do
		[[ "$name" == "$(basename "$1")" ]] && return 0
	done
	return 1
}

# The path to scan for a product: an archive's single app, or the product itself.
scan_root() {
	local path="${1%/}"
	[[ -e "$path" ]] || die "no such product: $path"
	if [[ "$path" == *.xcarchive ]]; then
		local apps=("$path"/Products/Applications/*.app)
		[[ -d "${apps[0]}" && ${#apps[@]} -eq 1 ]] || die "$path: expected exactly one app in Products/Applications"
		echo "${apps[0]}"
	else
		echo "$path"
	fi
}

# Default dSYM directories for a product, one per line: an archive's dSYMs; for a build product,
# the directory it sits in (where Xcode writes App.app.dSYM) and, for a directory, itself.
default_dsym_dirs() {
	local path="${1%/}"
	if [[ "$path" == *.xcarchive ]]; then
		echo "$path/dSYMs"
		return
	fi
	dirname "$path"
	[[ ! -d "$path" ]] || echo "$path"
}

# Writes "UUID<TAB>DWARF path" for every dSYM directly under the given directories.
index_dsyms() {
	local out="$1"; shift
	: > "$out"
	local dir dsym dwarf
	for dir in "$@"; do
		[[ -d "$dir" ]] || continue
		run_to "$work/dsym-bundles" find "$dir" -maxdepth 1 -name '*.dSYM' -print0
		while IFS= read -r -d '' dsym; do
			[[ -d "$dsym/Contents/Resources/DWARF" ]] || continue
			run_to "$work/dwarf-files" find "$dsym/Contents/Resources/DWARF" -type f -print0
			while IFS= read -r -d '' dwarf; do
				run_to "$work/uuids" xcrun dwarfdump --uuid "$dwarf"
				awk -v p="$dwarf" '$1 == "UUID:" { print $2 "\t" p }' "$work/uuids" >> "$out"
			done < "$work/dwarf-files"
		done < "$work/dsym-bundles"
	done
}

# Writes every Mach-O file under a path (or the path itself), NUL-separated. dSYM bundles are
# debug information, not payload, and are skipped.
list_machos() {
	local root="$1" out="$2" file
	: > "$out"
	run_to "$work/all-files" find "$root" -name '*.dSYM' -prune -o -type f -size +0 -print0
	while IFS= read -r -d '' file; do
		run_to "$work/mime" file -b --mime-type "$file"
		[[ "$(head -n 1 "$work/mime")" != application/x-mach-binary ]] || printf '%s\0' "$file" >> "$out"
	done < "$work/all-files"
}

# Writes to $3 the dSYM DWARF files covering every architecture UUID of a Mach-O, one per line;
# leaves it empty when any architecture has no dSYM or the file has no UUID.
covering_dsyms() {
	local macho="$1" index="$2" out="$3" uuid match
	: > "$out"
	run_to "$work/macho-uuids" xcrun dwarfdump --uuid "$macho"
	awk '$1 == "UUID:" { print $2 }' "$work/macho-uuids" > "$work/uuid-list"
	: > "$work/covering"
	while IFS= read -r uuid; do
		match="$(awk -F '\t' -v u="$uuid" '$1 == u { print $2; exit }' "$index")"
		[[ -n "$match" ]] || return 0
		echo "$match" >> "$work/covering"
	done < "$work/uuid-list"
	sort -u "$work/covering" > "$out"
}

# Counts one product. Prints one line per Mach-O and writes "<name> <count>" totals to $2.
# Sets `unreadable` to the number of stripped Mach-Os whose symbols could not be counted.
# Called outside any `if`, so `set -e` stays in force for every step.
unreadable=0
measure() {
	local label="$1" totals="$2" root="$3"; shift 3
	local index="$work/$label.dsyms" machos="$work/$label.machos"
	index_dsyms "$index" "$@"
	list_machos "$root" "$machos"
	local count
	count="$(tr -cd '\0' < "$machos" | wc -c | tr -d ' ')"
	(( count > 0 )) || die "$label: no Mach-O file found under $root"

	local total_symbols=0 total_imports=0 total_modules=0 i
	local total_strings=()
	for i in "${!strings_to_find[@]}"; do total_strings[i]=0; done
	unreadable=0

	echo "$label: $root ($count Mach-O files)"
	local macho name dsym arch stripped macho_archs dsym_archs note symbols imports modules non_external n line
	while IFS= read -r -d '' macho; do
		note=""
		# nm reads only the host architecture of a universal file unless told otherwise, so every
		# read below names each architecture in turn.
		run_to "$work/macho-archs" xcrun lipo -archs "$macho"
		read -r -a macho_archs < "$work/macho-archs"
		(( ${#macho_archs[@]} > 0 )) || die "lipo found no architecture in $macho"
		covering_dsyms "$macho" "$index" "$work/dsyms"
		: > "$work/symbols"
		: > "$work/imports"
		if [[ -s "$work/dsyms" ]]; then
			note=" (symbols from dSYM)"
			while IFS= read -r dsym; do
				run_to "$work/dsym-archs" xcrun lipo -archs "$dsym"
				read -r -a dsym_archs < "$work/dsym-archs"
				for arch in "${dsym_archs[@]}"; do
					run_to "$work/part" xcrun nm -U -j -arch "$arch" "$dsym"
					cat "$work/part" >> "$work/symbols"
				done
			done < "$work/dsyms"
		else
			stripped=0
			for arch in "${macho_archs[@]}"; do
				run_to "$work/part" xcrun nm -U -j -arch "$arch" "$macho"
				cat "$work/part" >> "$work/symbols"
				# A stripped slice keeps no local symbols; one unstripped slice must not vouch for another.
				run_to "$work/all-symbols" xcrun nm -m -arch "$arch" "$macho"
				non_external="$(count_in -E 'non-external' "$work/all-symbols")"
				(( non_external > 0 )) || stripped=1
			done
			if (( stripped == 1 )); then
				if is_allowed_without_dsym "$macho"; then
					note=" (stripped, no dSYM, allowed: symbols not counted)"
				else
					note=" (STRIPPED, no dSYM: symbols cannot be counted)"
					unreadable=$(( unreadable + 1 ))
				fi
			fi
		fi
		for arch in "${macho_archs[@]}"; do
			run_to "$work/part" xcrun nm -u -j -arch "$arch" "$macho"
			cat "$work/part" >> "$work/imports"
		done
		run_to "$work/demangled" xcrun swift-demangle < "$work/symbols"
		paste "$work/symbols" "$work/demangled" > "$work/paired"
		symbols="$(count_in -E "$kit_pattern" "$work/paired")"
		imports="$(count_in -E "$import_pattern" "$work/imports")"
		run_to "$work/strings" xcrun strings -a "$macho"
		modules="$(count_in -E "$kit_pattern" "$work/strings")"

		name="${macho#"$root"/}"
		[[ "$macho" != "$root" ]] || name="$(basename "$macho")"
		line="  $name: symbols $symbols, imports $imports, modules $modules"
		for i in "${!strings_to_find[@]}"; do
			n="$(count_in -F "${strings_to_find[i]}" "$work/strings")"
			line+=", \"${strings_to_find[i]}\" $n"
			total_strings[i]=$(( total_strings[i] + n ))
		done
		echo "$line$note"
		total_symbols=$(( total_symbols + symbols ))
		total_imports=$(( total_imports + imports ))
		total_modules=$(( total_modules + modules ))
	done < "$machos"

	{
		echo "symbols $total_symbols"
		echo "imports $total_imports"
		echo "modules $total_modules"
		for i in "${!strings_to_find[@]}"; do
			echo "string:${strings_to_find[i]} ${total_strings[i]}"
		done
	} > "$totals"
	sed 's/^/  total /' "$totals"
}

status=0

release_dsyms=()
while IFS= read -r dir; do release_dsyms+=("$dir"); done < <(default_dsym_dirs "$product")
release_dsyms+=("${dsym_dirs[@]+"${dsym_dirs[@]}"}")
release_root="$(scan_root "$product")"
measure release "$work/release.totals" "$release_root" "${release_dsyms[@]}"
if (( unreadable > 0 )); then
	echo "FAIL: $unreadable stripped Mach-O file(s) have no dSYM for every architecture. Check the .xcarchive, pass --dsym-dir, or name a third-party binary with --allow-no-dsym." >&2
	status=1
fi
# Each totals line is "<name> <count>"; a string's name may contain spaces, the count is last.
# Imports are reported, not judged (see the header).
if awk '$1 != "imports" && $NF != 0 { found = 1 } END { exit found ? 0 : 1 }' "$work/release.totals"; then
	echo "FAIL: the product carries HeadlessKit (symbols, modules and strings must be 0)." >&2
	status=1
fi

if [[ -n "$control" ]]; then
	control_dsyms=()
	while IFS= read -r dir; do control_dsyms+=("$dir"); done < <(default_dsym_dirs "$control")
	control_root="$(scan_root "$control")"
	measure control "$work/control.totals" "$control_root" "${control_dsyms[@]}"
	if awk -v own="string:$kit_endpoint_string" '$1 != own && $NF == 0 { found = 1 } END { exit found ? 0 : 1 }' "$work/control.totals"; then
		echo "FAIL: the control saw 0 in at least one count, so this check cannot see the kit there." >&2
		status=1
	fi
fi

if (( status == 0 )); then
	echo "PASS: no HeadlessKit footprint${control:+ (control above 0 in every judged count)}."
fi
exit "$status"
