# 仅限 GitHub 临时 Windows 虚拟机。不得在有用户数据的设备执行。
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw '仅允许隔离运行器' }
$root = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'AllOneData'
if (Test-Path $root) { throw '已有数据，拒绝执行' }
$legacy = "$env:RUNNER_TEMP\legacy.exe"
Invoke-WebRequest 'https://github.com/yb123654789/AllOne/releases/download/v1.4.0/AllOne_Setup_v1.4.0.exe' -OutFile $legacy
if ((Get-FileHash $legacy).Hash -ne 'fdf9ce893e88d9821efbc7857bd157188b2a0d01752dd189d1ce4c771c658acb') { throw '旧安装包校验失败' }
function Install-AllOneCandidate($installer, $launch) {
  $job = Start-Process -WindowStyle Hidden $installer -ArgumentList "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /ALLONELAUNCH=$launch" -PassThru
  if (-not $job.WaitForExit(90000) -or $job.ExitCode -ne 0) { throw '安装失败' }
}
Install-AllOneCandidate $legacy 0
$hashes = @{}
foreach ($module in 'diary','notes','todo','ledger','habit','calendar','schedule','quest','settings') {
  $dir = Join-Path $root "$module\smoke"
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  foreach ($leaf in 'sample.json','attachment.bin') {
    $path = Join-Path $dir $leaf
    Set-Content -Path $path -Value ('{"module":"' + $module + '"}') -Encoding utf8
    $hashes[$path] = (Get-FileHash $path).Hash
  }
}
$compiler = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
if (-not (Test-Path $compiler)) { $compiler = "$env:ProgramFiles\Inno Setup 6\ISCC.exe" }
if (-not (Test-Path $compiler)) {
  choco install innosetup --no-progress -y
  $compiler = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe"
}
& $compiler '/DMyAppVersion=2.0.1' 'installer\AllOne_setup.iss'
if ($LASTEXITCODE -ne 0) { throw '安装器编译失败' }
Install-AllOneCandidate (Resolve-Path 'installer\output\AllOne_Setup_v2.0.1.exe').Path 1
for ($i=0; $i -lt 45 -and -not (Test-Path "$root\.schema"); $i++) { Start-Sleep 1 }
if (-not (Test-Path "$root\.schema")) { throw '应用未重启或未完成首次迁移' }
foreach ($path in $hashes.Keys) {
  if ((Get-FileHash $path).Hash -ne $hashes[$path]) { throw '文件内容改变' }
}
if (-not (Test-Path "$root.recovery")) { throw '缺少恢复点' }
Write-Host '1.4.0 -> 2.0.1 upgrade: 18 files preserved, launch and checkpoint passed.'
