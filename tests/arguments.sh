#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT

# Stop at the USB boundary, before device discovery, resets or listening.
cat >"$dir/stop.cpp" <<'CPP'
#include <cstdlib>
extern "C" int __wrap_libusb_init(void *) { std::_Exit(99); }
CPP
for tool in capture server; do
    g++ -std=c++20 "supercamera_${tool}.cpp" "$dir/stop.cpp" -o "$dir/$tool" \
        -Wl,--wrap=libusb_init -lusb-1.0 -pthread
done

failures=0
check() {
    local expected=$1 tool=$2 result=0
    shift 2
    "$dir/$tool" "$@" >"$dir/out" 2>&1 || result=$?
    if [[ "$result" != "$expected" ]]; then
        printf '%s (%s) expected exit %s, got %s\n' "$tool" "$*" "$expected" "$result" >&2
        failures=$((failures + 1))
    fi
}

for tool in capture server; do
    for flag in -h --help; do
        check 0 "$tool" "$flag"
        grep -q '^Usage:' "$dir/out"
        check 2 "$tool" "$flag" 1
    done
    check 99 "$tool"
    check 99 "$tool" 1
    check 99 "$tool" 005
    for value in '' 0 -2 5x '1.5' 999999999999999999999; do
        check 2 "$tool" "$value"
    done
    check 2 "$tool" 5 6
done
check 99 server 65535
check 2 server 65536
check 99 capture 65536
check 99 capture 2147483647
check 2 capture 2147483648
test "$failures" = 0
