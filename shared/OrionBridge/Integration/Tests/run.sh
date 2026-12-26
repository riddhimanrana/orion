#!/bin/sh
# Compiles the real DataChannelTransport.swift with an in-memory WebRTC stand-in and runs it. Opens no socket.
# Usage: run.sh [path to another DataChannelTransport.swift]
set -eu
here=$(cd "$(dirname "$0")" && pwd)
wrapper=${1:-$here/../DataChannelTransport.swift}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
library() {
    name=$1; shift
    xcrun swiftc -j 2 -swift-version 6 -parse-as-library -emit-library -static -emit-module -module-name "$name" \
        -emit-module-path "$out/$name.swiftmodule" -o "$out/lib$name.a" "$@"
}
library OrionBridge "$here"/../../Sources/OrionBridge/*.swift
library WebRTC "$here/WebRTC.swift"
xcrun swiftc -j 2 -swift-version 6 -parse-as-library -I "$out" -L "$out" -lOrionBridge -lWebRTC \
    "$wrapper" "$here/TransportCheck.swift" -o "$out/check"
"$out/check"
