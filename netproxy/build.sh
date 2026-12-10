#!/bin/bash
# Build the orbs' network, both ends, from go.mod's pinned gvisor-tap-vsock, into netproxy/bin/:
#   vmpal-netproxy  this Mac's daemon (launchd/vmpal-netproxy.plist runs it)
#   gvforwarder     the guest's end, for Linux arm64 (golden/build.sh copies it into the golden VM)
# Needs Go (brew install go). Runs the filter's tests first.
set -euo pipefail
cd "$(dirname "$0")"
go test ./...
mkdir -p bin
go build -trimpath -o bin/vmpal-netproxy .
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o bin/gvforwarder \
  github.com/containers/gvisor-tap-vsock/cmd/vm
echo "built: $(ls bin | tr '\n' ' ')(gvisor-tap-vsock $(go list -m -f '{{.Version}}' github.com/containers/gvisor-tap-vsock))"
