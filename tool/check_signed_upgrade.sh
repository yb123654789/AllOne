#!/usr/bin/env bash
# 仅对 GitHub 临时模拟器使用发布页的原包，不修改原签名。
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && $(adb get-serialno) == emulator-* ]]
pkg=com.allone.allone
launch() {
  adb shell am start -W -n "$pkg/.MainActivity"
  sleep 8
  adb shell pidof "$pkg"
}
state() { adb shell dumpsys package "$pkg" | tr -d '\r'; }
adb install "$RUNNER_TEMP/legacy.apk"
launch
before=$(state)
grep -F 'versionName=1.4.0' <<< "$before"
first=$(grep -m1 -E 'firstInstallTime=|firstInstallTime:' <<< "$before")
echo "Checking v2.0.0 control"
if output=$(adb install -r "$RUNNER_TEMP/broken.apk" 2>&1); then
  echo "v2.0.0 installed on this OS, skipping the failure control"
else
  printf '%s\n' "$output"
  grep -F 'INSTALL_FAILED_DUPLICATE_PERMISSION' <<< "$output"
  grep -F 'com.allone.allone.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION' <<< "$output"
  grep -F 'versionName=1.4.0' <<< "$(state)"
fi
if [[ ${REPRO_ONLY:-0} == 1 ]]; then exit 0; fi
adb install -r publish/AllOne-v2.0.1.apk
launch
after=$(state)
grep -F 'versionName=2.0.1' <<< "$after"
grep -F "$first" <<< "$after"
adb shell am force-stop "$pkg"
launch
echo 'Signed upgrade and relaunch passed'
