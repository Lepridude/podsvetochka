#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -f "$tmp/main.swift"; rmdir "$tmp"' EXIT
# Run the shipping controller with deterministic Bluetooth and clock doubles.
{
    cat Tests/Doubles.swift
    sed -n '/^final class Lights:/,/^struct Panel:/p' Luma.swift | sed '$d'
    cat Tests/Scenarios.swift Tests/Regression.swift Tests/Effects.swift
} > "$tmp/main.swift"
swift -swift-version 5 "$tmp/main.swift"
