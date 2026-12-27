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
case "${1:?}" in
  1.4.0) adb install "$RUNNER_TEMP/legacy.apk" ;;
  2.0.0) adb install "$RUNNER_TEMP/broken.apk" ;;
  2.0.1) adb install "$RUNNER_TEMP/prior.apk" ;;
  *) exit 2 ;;
esac
launch
before=$(state)
grep -F "versionName=$1" <<< "$before"
first=$(grep -m1 -E 'firstInstallTime=|firstInstallTime:' <<< "$before")
uid=$(adb shell pm list packages -U "$pkg" | tr -d '\r' | grep -F "package:$pkg uid:")
adb install -r publish/AllOne-v2.1.0.apk
launch
after=$(state)
grep -F 'versionCode=10 ' <<< "$after"
grep -F 'versionName=2.1.0' <<< "$after"
grep -F "$first" <<< "$after"
adb shell pm list packages -U "$pkg" | tr -d '\r' | grep -Fx "$uid"
adb shell am force-stop "$pkg"
launch
echo "Signed upgrade $1 -> 2.1.0; original UID, initial install time and relaunch passed"
