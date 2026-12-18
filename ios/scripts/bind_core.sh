#!/bin/sh
# 0.9.6 runs concord, the Rust Core, inside the Network Extension. CI builds
# it for aarch64-apple-ios into ios/Core/libconcord.a, which the extension
# links with -lconcord, and which its bridging header includes as concord.h.
set -eu

variant="${1:?usage: bind_core.sh app|lowmem}"
case "$variant" in
  app | lowmem) ;;
  *) echo "error: unknown Core variant $variant" >&2; exit 1 ;;
esac

root="$(cd "$(dirname "$0")/../.." && pwd)"
core="$root/ios/Core"

if [ ! -f "$core/libconcord.a" ]; then
  echo "error: $core/libconcord.a is missing." >&2
  echo "Build it with: cargo build --release --target aarch64-apple-ios -p concord-ios" >&2
  echo "and copy target/aarch64-apple-ios/release/libconcord.a to ios/Core/." >&2
  exit 1
fi

if [ ! -f "$core/concord.h" ]; then
  echo "error: $core/concord.h is missing." >&2
  exit 1
fi

exit 0
