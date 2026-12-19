#!/usr/bin/env bash
# Verify the installer against the pinned public release signing key.
set -euo pipefail
cd -- "${1:?public bundle directory required}"
export GNUPGHOME
GNUPGHOME=$(mktemp -d /tmp/llap-gnupg.XXXXXXXX)
trap 'gpgconf --kill all; if [[ $GNUPGHOME =~ ^/tmp/llap-gnupg\.[[:alnum:]]{8}$ && $(realpath -e -- "$GNUPGHOME") == "$GNUPGHOME" ]]; then rm -rf -- "$GNUPGHOME"; fi' EXIT
gpg --batch --import release-signing.pub.asc
gpg --batch --status-fd 1 --verify SHA256SUMS.sig SHA256SUMS \
  | awk -v pin=4F2BBCD92F7AEC826BF4C156D6443D2B4B6AB71F '$2 == "VALIDSIG" && ($3 == pin || $NF == pin) { ok=1 } END { exit !ok }'
awk '$2 == "install.sh" { row=$1; n++ } END { if (n!=1 || length(row)!=64 || row !~ /^[a-fA-F0-9]+$/) exit 1; print row "  install.sh" }' SHA256SUMS \
  | sha256sum --check --strict
