#!/bin/bash
# Runs `swift test` and fails unless it ran at least MIN_TESTS tests with none skipped.
# A green run that executed nothing, or skipped a test, proves nothing.
set -euo pipefail

min_tests="${MIN_TESTS:-143}"
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

swift test 2>&1 | tee "$log"

# XCTest prints one summary per bundle and then the total; the last one is the total.
executed="$(grep -Eo 'Executed [0-9]+ tests?' "$log" | tail -n 1 | grep -Eo '[0-9]+' || true)"
if [[ -z "$executed" ]]; then
	echo "error: no XCTest summary found; the tests did not run." >&2
	exit 1
fi
if (( executed < min_tests )); then
	echo "error: ran $executed tests, expected at least $min_tests." >&2
	exit 1
fi
if grep -qE '[0-9]+ tests? skipped' "$log"; then
	echo "error: tests were skipped:" >&2
	grep -E '[0-9]+ tests? skipped' "$log" >&2
	exit 1
fi
echo "Ran $executed tests, none skipped."
