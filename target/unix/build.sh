#!/bin/sh
# Build the helper for every kind of computer it supports:
#   build.sh OUTDIR
# The same Go version always gives the same files, byte for byte.
set -eu
mkdir -p "$1"
out=$(cd "$1" && pwd)
cd "$(dirname "$0")"
for target in linux/amd64 linux/arm64 linux/arm linux/386 darwin/amd64 darwin/arm64; do
    os=${target%/*} arch=${target#*/}
    CGO_ENABLED=0 GOOS=$os GOARCH=$arch GOARM=6 GOAMD64=v1 \
        go build -trimpath -buildvcs=false -ldflags "-s -w -buildid=" -o "$out/helper-$os-$arch" .
done
