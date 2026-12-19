#!/usr/bin/env bash
# Stage and verify the public installer; never run it on the image builder.
set -euo pipefail
umask 022
[[ ${LLAP_VERSION:?} =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
stage=/opt/llap/release
base=https://github.com/LLM-API-Proxy/llap/releases/download/$LLAP_VERSION
install -d -m 0755 "$stage"
cd -- "$stage"
for asset in release-signing.pub.asc SHA256SUMS SHA256SUMS.sig install.sh; do
  curl --disable -fsSL --proto '=https' --proto-redir '=https' --retry 3 -o "$asset" "$base/$asset"
done
bash /opt/llap/verify-release.sh "$stage"
printf '%s\n' "$LLAP_VERSION" > VERSION
