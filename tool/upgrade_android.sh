#!/usr/bin/env bash
# 仅在 GitHub 的一次性模拟器中执行。三个 APK 都由同次运行的临时证书签名。
set -euo pipefail
[[ ${GITHUB_ACTIONS:-} == true && $(adb get-serialno) == emulator-* ]]
package=com.allone.allone
start_app() {
  adb shell am start -W -n "$package/.MainActivity"
  sleep 7
  adb shell pidof "$package"
}
read_package() { adb shell dumpsys package "$package" | tr -d '\r'; }
adb install "$RUNNER_TEMP/legacy-test.apk"
start_app
before=$(read_package)
grep -F 'versionName=1.4.0' <<< "$before"
first=$(grep -m1 -E 'firstInstallTime=|firstInstallTime:' <<< "$before")
adb install -r "$RUNNER_TEMP/prior-test.apk"
start_app
prior=$(read_package)
grep -F 'versionName=2.0.1' <<< "$prior"
grep -F "$first" <<< "$prior"
adb install -r build/app/outputs/flutter-apk/app-release.apk
start_app
after=$(read_package)
grep -F 'versionName=2.1.0' <<< "$after"
grep -F 'versionCode=10 ' <<< "$after"
grep -F "$first" <<< "$after"
adb shell am force-stop "$package"
start_app
echo 'Android 16 test keys: 1.4.0 -> 2.0.1 -> 2.1.0 in-place install and restart passed'
