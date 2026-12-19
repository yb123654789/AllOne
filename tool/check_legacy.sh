#!/usr/bin/env bash
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL --retry 3 'https://github.com/yb123654789/AllOne/releases/download/v1.4.0/AllOne-v1.4.0.apk' -o "$work/legacy.apk"
echo "6e0608c2148ca841cb257945ff50a56caec5cc33989dd8ed555ceb3f257b1bfb  $work/legacy.apk" | sha256sum -c -
signer=$(find "$ANDROID_HOME/build-tools" -name apksigner | sort -V | tail -1)
cert=$("$signer" verify --verbose --print-certs "$work/legacy.apk" | tee /dev/stderr | awk '/certificate SHA-256 digest:/{if(!seen++)print $NF}')
[[ $cert =~ ^[a-f0-9]{64}$ ]]
[[ $cert == 45276a032cd56ef896a82940749d393bd3d8f73f563200321a149c1dc921693a ]]
echo "1.4.0 SHA-256 certificate $cert"
if [[ -n ${LEGACY_COPY:-} ]]; then cp "$work/legacy.apk" "$LEGACY_COPY"; fi
if [[ -n ${OLD_CERT_SHA256:-} ]]; then [[ $cert == "$OLD_CERT_SHA256" ]]; fi
