# AllOne 构建指南

本文件说明如何在不同平台上构建 / 运行 AllOne。

## 0. 环境准备

| 工具 | 用途 | 版本要求 |
|------|------|----------|
| Flutter SDK | 编译与运行 | 3.47+（含 Dart 3.13） |
| Android SDK | 构建 Android 包 | API 21+ |
| Visual Studio | 构建 Windows 桌面 | 2022，含"C++ 桌面开发"工作负载 |
| macOS + Xcode | 构建 iOS / iPadOS | 仅需在 Mac 上编译 iOS |

## 1. 获取依赖

```bash
flutter pub get
```

## 2. 运行调试

```bash
# 在已连接的设备 / 模拟器运行（优先使用真机以获得完整功能）
flutter run

# Chrome 快速预览（开发期，无需 Android SDK / VS）
flutter run -d chrome

# 指定 Windows 桌面
flutter run -d windows

# 指定 Android 设备
flutter run -d <device-id>
```

## 3. 打包发布

下面是 Flutter 原生构建命令。**直接执行这些命令生成的包未经过发布流水线的签名轮换、验签与升级验收，不能拿来替换正在使用的正式版。** 2.1.0 候选包的签名步骤见第 5.6 节和第 7 节。

```bash
# Android APK
flutter build apk --release
# Android App Bundle（上架应用商店）
flutter build appbundle --release

# Windows 桌面（免安装版）
flutter build windows --release
# 产物位于 build/windows/x64/runner/Release/

# iOS（需在 macOS 上执行）
flutter build ios --release
```

## 4. 测试

```bash
flutter test          # 运行单元测试（模型序列化 / 逻辑）
flutter analyze       # 静态分析
```

## 5. 常见问题

### 5.1 首次运行 Windows 报错缺少工具链
需要安装 Visual Studio 2022，并勾选 **"使用 C++ 的桌面开发"** 工作负载
（含 Windows 11 SDK 与 MSVC 工具链）。

### 5.2 Android 构建报错 "Unable to locate Android SDK"
- 安装 Android Studio 或命令行 `cmdline-tools`；
- 或在 `flutter config --android-sdk <路径>` 指定 SDK 位置。

### 5.3 iOS 构建
- 必须在 macOS + Xcode 上执行；
- `flutter config --enable-ios` 并确保 `flutter doctor` 中 iOS 项通过。

### 5.4 地图底图与离线瓦片

- **在线底图**：默认 **Esri 世界街道图**，可在「设置 → 地图底图」切换
  （Esri 街道 / Esri 影像 / 高德 / 腾讯 / OSM）。
  为什么不用 OSM 官方做默认：`tile.openstreetmap.org` 在国内常被 DNS 污染 /
  直连超时，地图会**整块空白**。实测未开代理时 OSM / Carto / OpenTopoMap 全部超时。
  高德 / 腾讯使用 **GCJ-02** 坐标，与 GPS 的 WGS-84 有几十米偏移（仅影响显示位置）。
- **离线瓦片**：把标准 XYZ 瓦片放入 `AllOneData/map_tiles/{z}/{x}/{y}.png`，
  应用会**优先使用本地瓦片**，缺失才回退在线源。项目不内置地图数据。
- **定位**：使用系统定位（手机 GPS），**不需要网络**；权限被拒时会明确提示。

### 5.5 Windows 构建必须在纯英文路径下

路径含中文时 Flutter 的 Windows 工具链会报
`Unable to read file ... app.dill`（路径按 GBK 解释而实际是 UTF-8）。
实测 8.3 短路径与目录联接（junction）都绕不过去 —— Flutter 内部仍会解析出真实路径。
建议工程放在纯英文路径（如 `C:\VScode\SoftwareDevelopment\AllOne`）。

### 5.6 Android 签名迁移

2.1.0+10 正式候选包沿用本机签名流程。新密钥保留在项目外的 Windows 加密目录。禁止把密钥、DPAPI 文件、离线备份或密码加入 Git、上传到工作流或写入日志。后续版本必须沿用这套密钥。

1. 从已审核的提交运行 [本机签名构建](../.github/workflows/local-signing.yml)。云端读取 [更新公钥](../tool/update-public.txt) 并分别编译。Android 中间包只使用一次性证书，不能直接安装。Windows 作业从 1.4.0 经 2.0.1 覆盖到 2.1.0。
2. 同时核对提交、工作流运行号和三个 Actions 压缩包的 SHA-256。将 Windows 两个文件解压至暂存目录。按 00、01 的顺序以二进制拼接两个解压后的分片，命名为 `intermediate.apk`。从对应的两份构建日志独立取得原始 APK、EXE、ZIP 三个 SHA-256。
3. 使用 JDK 17、Android Build Tools 36 和 PowerShell 运行 [本机签名脚本](../tool/Sign-Local.ps1)。`$keys` 指向本机的密钥目录，`$legacy` 是保留旧版配置的 android 目录，`$dest` 必须是尚不存在的新目录。脚本会核对原始文件、包名、版本、两张证书与更新公钥。任一步出错均需丢弃未完成的候选包。

```powershell
./tool/Sign-Local.ps1 -KeyDirectory $keys -LegacyAndroid $legacy -BuildTools $tools -Staging $stage -Output $dest -ApkHash $apkHash -SetupHash $exeHash -ZipHash $zipHash
```

4. 新 Android 证书的 SHA-256 为 `4067d512115b2e1651531ca6b81d6e6dcb0f2c4dde9b3a401fa39526b53804ba`。旧证书只保留迁移已有数据所需的轮换能力。API 32 及以下仍依赖已公开的旧签名，不能仅凭该证书确认来源。API 33 起验证新证书。三件安装文件分别附带 Ed25519 更新签名，Windows 的 .sig 用于应用内校验，不代表系统 Authenticode 签名。
5. 首次覆盖前使用 `./tool/Sign-Local.ps1 -KeyDirectory $keys -BackupFile $usbFile`，在本机控制台设置独立密码。目标应为可拔出的离线介质上的新文件。脚本写入加密 PKCS12 后重新读取并逐项核对。请分开存放密码与介质，保留旧密钥库及说明。仅复制 DPAPI 文件无法保证重装系统后恢复。
6. 备份、实机升级和发布审批完成前不得推送正式标签或发布。交付内容仅包括 APK、EXE、ZIP、对应的三个 .sig 和 SHA256SUMS.txt。

以下为可选的托管签名流程。本次未使用，不要为了启用该流程而重新生成密钥或上传本机密钥库。

旧密钥已经公开，不可继续作为新版本唯一的信任依据。不要将密钥或密码提交到仓库。正式发布前在离线环境备份新密钥，用已发布的 1.4.0 APK 和独立保存的新证书核对 SHA-256 指纹。在 GitHub 的受保护环境 `release` 配置两组 Secrets，前缀为 `OLD_` 和 `NEW_`，每组包含 `JKS_BASE64`、`PASS`、`ALIAS`、`CERT_SHA256`（十六进制无冒号）以及可选的独立 `KEY_PASS`。

构建脚本以 API 33 为轮换起点，旧系统仍需旧签名。候选包必须在隔离设备上从正式 1.4.0 原地升级并核对数据。密钥已外泄的旧设备仍有风险。历史提交中的材料不会因从分支删除而失效。

### 5.7 托管签名环境准备（可选）

请用受信任的离线位置保存两套 Android 签名材料和独立更新签名种子。不要把它们放在项目内，不要通过聊天、日志或普通附件传递。新密钥和旧密钥均须由项目所有者保管。旧签名指纹可与已发布的 [1.4.0 APK](https://github.com/yb123654789/AllOne/releases/tag/v1.4.0) 交叉核对。

| 项目 | SHA-256 |
| --- | --- |
| 正式 1.4.0 APK | 6e0608c2148ca841cb257945ff50a56caec5cc33989dd8ed555ceb3f257b1bfb |
| 正式 1.4.0 签名证书 | 45276a032cd56ef896a82940749d393bd3d8f73f563200321a149c1dc921693a |

仅首次建立新凭据时运行下面的命令。若已有新密钥，请沿用已有凭据。示例使用已准备好的加密移动盘和仓库外目录。keytool 会交互式要求设置密码。

```powershell
keytool -genkeypair -keystore E:\AllOneKeys\new.jks -storetype JKS -alias allone-v2 -keyalg RSA -keysize 3072 -validity 10000 -dname "CN=AllOne"
keytool -list -v -keystore E:\AllOneKeys\new.jks -alias allone-v2
dart run tool/sign_update.dart generate E:\AllOneKeys\update.seed
```

在 GitHub 中配置环境和变量时，先限制 release 环境的发布权限和受信任分支、标签。配置前请检查待运行工作流的提交版本。

| 名称 | 位置 | 内容 |
| --- | --- | --- |
| UPDATE_PUBLIC_KEY | 仓库 Actions Variable | 上述命令输出的公钥，去掉变量名前缀 |
| UPDATE_PRIVATE_SEED | release 环境 Secret | update.seed 的 Base64 文本，不再二次编码 |
| OLD_JKS_BASE64、NEW_JKS_BASE64 | release 环境 Secrets | 对各个密钥库的文件字节进行 Base64 编码 |
| OLD_ALIAS、NEW_ALIAS | 同上 | 对应密钥别名 |
| OLD_PASS、NEW_PASS | 同上 | 各自的密钥库密码 |
| OLD_KEY_PASS、NEW_KEY_PASS | 同上 | 密钥密码与库密码不同才需要填写 |
| OLD_CERT_SHA256、NEW_CERT_SHA256 | 同上 | 证书 SHA-256，去掉冒号，转为小写 |

生成新版本后保留密钥和对照指纹。更新公钥嵌入客户端，不能在普通版本迭代时任意更换。旧 Android 签名私钥已经外泄，旧证书不能作为更新包的唯一校验依据。

## 6. 数据与验证

- 使用开发数据目录运行测试。避免在真实用户目录中试装开发包。
- 运行 `flutter analyze` 和 `flutter test --reporter expanded`。另用 `flutter test tool/storage_benchmark.dart` 测试独立临时目录中的一万条记录和 32 MiB 附件。
- [开发分支检查](../.github/workflows/flutter-test.yml)检查 Git 跟踪的路径。发现常见密钥文件或本地签名目录时会报告失败。此检查不扫描文件内容，无法撤回已经公开的材料。
- [候选版测试](../.github/workflows/candidate.yml)按 1.4.0 → 2.0.1 → 2.1.0 的顺序覆盖安装。两个历史安装包均先按固定 SHA-256 校验。
- Windows 在干净的 GitHub 托管虚拟机中核对安装版本、18 个测试文件的哈希值、启动后的迁移标志及恢复点目录。测试数据覆盖八个模块和设置，每处一份 JSON 和一份二进制样本。
- Android 将历史 APK 和开发版用同一组临时轮换证书重新签名，在 Android 16 模拟器检查版本、首次安装时间、启动和强制停止后的重启。此流程不验证正式私钥，也未逐条核对手机内的数据。
- 在受控测试机上使用官方 1.4.0 和有正式签名的候选包。逐项检查记录列表、排序、附件、设置、更新提示、冷启动与二次启动。取消更新或者签名不匹配时应继续使用原版，不要卸载。

## 7. 发布与更新

正式发布前按第 5.6 节在本机完成签名。以下涉及受保护环境和自动草稿的步骤仅适用于托管签名。

1. 确认项目版本与 Android 构建号递增。安装包脚本的版本在流水线中从 pubspec.yaml 提取。
2. 确认受保护环境已有发布凭据。通过手动构建检查平台产物，手动构建本身不面向用户发布。
3. 使用与版本一致的标签才会触发统一草稿流程。两端构建全部成功后，校验三个产物和各自的 Ed25519 签名，生成 SHA256SUMS 并汇总到同一份草稿。草稿需经项目所有者验收后发布。
4. 正式渠道只读取最新稳定发布。构建时显式指定 `--dart-define=ALLONE_PREVIEW=true` 才会同时检查预发布列表。测试发布使用独立的三段数字版本号，并在 GitHub 标记为预发布。
5. 旧版 1.4.0 无法补装新版的独立验签逻辑。首次升级时需通过可信发布来源核对安装包；2.0.0 及以后的更新器才会自行验签、建立恢复点并启动安装。
