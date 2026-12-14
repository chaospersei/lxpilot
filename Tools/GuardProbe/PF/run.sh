#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -module-cache-path "$work/modules" main.swift -o "$work/probe"
"$work/probe" "$@"
