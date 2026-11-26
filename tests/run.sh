#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test_bin=$(mktemp)
trap 'rm -f "$test_bin"' EXIT HUP INT TERM
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -pedantic tests/core.c Probe/ProbeCore.c -o "$test_bin"
"$test_bin"
