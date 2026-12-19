#!/usr/bin/env bash
# 只使用受保护环境中的发布凭据。临时目录应由调用方清理。
set -euo pipefail
: "${SIGN_DIR:?}" "${OLD_PASS:?}" "${NEW_PASS:?}" "${OLD_ALIAS:?}" "${NEW_ALIAS:?}" "${OLD_CERT_SHA256:?}" "${NEW_CERT_SHA256:?}"
apk=$1
signer="${APKSIGNER:-$(find "$ANDROID_HOME/build-tools" -name apksigner | sort -V | tail -1)}"
old=(--ks "$SIGN_DIR/old.jks" --ks-key-alias "$OLD_ALIAS" --ks-pass env:OLD_PASS --key-pass env:OLD_KEY_PASS)
new=(--ks "$SIGN_DIR/new.jks" --ks-key-alias "$NEW_ALIAS" --ks-pass env:NEW_PASS --key-pass env:NEW_KEY_PASS)
export OLD_KEY_PASS="${OLD_KEY_PASS:-$OLD_PASS}" NEW_KEY_PASS="${NEW_KEY_PASS:-$NEW_PASS}"
"$signer" rotate --out "$SIGN_DIR/lineage" --old-signer "${old[@]}" --set-installed-data true --set-shared-uid false --set-permission true --set-rollback false --set-auth false --new-signer "${new[@]}"
"$signer" sign --rotation-min-sdk-version 33 --lineage "$SIGN_DIR/lineage" \
  "${old[@]}" --next-signer "${new[@]}" --out "$apk.rotated" "$apk"
legacy=$("$signer" lineage --in "$apk.rotated" --print-certs | sed '/Signer #2 in lineage/,$d')
grep -Eq 'Has permission capability *: true' <<< "$legacy"
grep -Eq 'Has installed data capability *: true' <<< "$legacy"
grep -Eq 'Has rollback capability *: false' <<< "$legacy"
for api in 32 33 36; do
  cert=$NEW_CERT_SHA256
  if [[ $api == 32 ]]; then cert=$OLD_CERT_SHA256; fi
  result=$("$signer" verify --verbose --print-certs --min-sdk-version "$api" --max-sdk-version "$api" "$apk.rotated")
  grep -Fiq "certificate SHA-256 digest: $cert" <<< "$result"
  echo "API $api 签名校验通过"
done
mv "$apk.rotated" "$apk"
