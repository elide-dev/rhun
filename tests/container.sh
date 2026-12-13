#!/bin/sh
set -eu
signed=${1:-build/signed}
arch=$(docker info --format '{{.Architecture}}')
case "$arch" in
  arm64|aarch64) arch=arm64 ;;
  amd64|x86_64) arch=amd64 ;;
  *) echo "Unsupported Docker host: $arch" >&2; exit 1 ;;
esac
version=$(awk 'NR==1{print $2}' examples/elide.rhun)
payload="build/assets/$version/elide.linux-$arch.zip"
sh build/rhun.exe --verify "$signed/release.gpg" "$signed/elide-install.exe"
docker run --rm --network none --read-only --cap-drop ALL \
  --security-opt no-new-privileges --user "$(id -u):$(id -g)" \
  --tmpfs /tmp:exec,size=4g --env HOME=/tmp \
  -v "$PWD/$signed/elide-install.exe:/input/installer.exe:ro" \
  -v "$PWD/examples/elide.rhun:/input/release.rhun:ro" \
  -v "$PWD/$payload:/input/payload.zip:ro" \
  -v "$PWD/tests/container.py:/input/test.py:ro" \
  python:3.13-slim-bookworm python -I /input/test.py
