# 仅在本机执行。新密钥库及 Windows 加密文件必须放在仓库外。
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$KeyDirectory,
    [string]$BackupFile,
    [string]$LegacyAndroid,
    [string]$BuildTools,
    [string]$Staging,
    [string]$Output,
    [string]$ApkHash,
    [string]$SetupHash,
    [string]$ZipHash
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$oldCert='45276a032cd56ef896a82940749d393bd3d8f73f563200321a149c1dc921693a'
$newCert='4067d512115b2e1651531ca6b81d6e6dcb0f2c4dde9b3a401fa39526b53804ba'
$vault=Join-Path $KeyDirectory 'AllOne.p12'
$protected=Join-Path $KeyDirectory 'AllOne.dpapi'
$helper=Join-Path $PSScriptRoot 'LocalUpdate.java'
$public=Join-Path $PSScriptRoot 'update-public.txt'
$apkName='AllOne-v2.1.0.apk'
$setupName='AllOne_Setup_v2.1.0.exe'
$zipName='AllOne-v2.1.0-Windows.zip'

function Invoke-ApkTool {
    & java -jar $jar @args
    if ($LASTEXITCODE -ne 0) { throw 'apksigner failed' }
}

function Assert-FileDigest([string]$File,[string]$Expected) {
    if ($Expected -notmatch '^[a-f0-9]{64}$' -or (Get-FileHash -LiteralPath $File).Hash -ne $Expected) {
        throw "SHA-256 mismatch: $File"
    }
}

if (!$BackupFile) {
    $jar=Join-Path $BuildTools 'lib\apksigner.jar'
    $inputApk=Join-Path $Staging 'intermediate.apk'
    $inputZip=Join-Path $Staging $zipName
    $inputExe=Join-Path $Staging $setupName
    Assert-FileDigest $inputApk $ApkHash
    Assert-FileDigest $inputZip $ZipHash
    Assert-FileDigest $inputExe $SetupHash
    $manifest=& (Join-Path $BuildTools 'aapt2.exe') dump badging $inputApk
    if ($LASTEXITCODE -ne 0 -or !$manifest[0].StartsWith("package: name='com.allone.allone' versionCode='10' versionName='2.1.0' ")) {
        throw 'Wrong package or version'
    }
    Invoke-ApkTool verify $inputApk
    $legacyFile=Join-Path $LegacyAndroid 'allone-release.jks'
    $props=@{}
    foreach ($line in [IO.File]::ReadAllLines((Join-Path $LegacyAndroid 'key.properties'))) {
        if ($line -match '^\s*(storePassword|keyAlias|keyPassword)\s*=\s*(.+)$') {
            $props[$Matches[1]]=$Matches[2].Trim()
        }
    }
    if ($props.Count -ne 3) { throw 'Legacy key configuration incomplete' }
    $root=(New-Item -ItemType Directory -Path $Output).FullName
    $apk=Join-Path $root $apkName
    $zip=Join-Path $root $zipName
    $exe=Join-Path $root $setupName
    Copy-Item -LiteralPath $inputExe -Destination $exe
    Copy-Item -LiteralPath $inputZip -Destination $zip
    Assert-FileDigest $exe $SetupHash
    Assert-FileDigest $zip $ZipHash
}

Add-Type -AssemblyName System.Security
$secret=[Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($protected),$null,[Security.Cryptography.DataProtectionScope]::CurrentUser)
try {
    $env:ALLONE_LOCAL_PASS=[Convert]::ToBase64String($secret)
    $info=& java $helper info $vault
    if ($LASTEXITCODE -ne 0 -or $info[0] -cne ([IO.File]::ReadAllText($public)).Trim() -or $info[1] -ne $newCert) {
        throw 'Local signing key mismatch'
    }
    if ($BackupFile) {
        & java $helper backup $vault $public $BackupFile
        if ($LASTEXITCODE -ne 0) { throw 'Backup failed' }
        return
    }
    $env:ALLONE_OLD_STORE=$props.storePassword
    $env:ALLONE_OLD_KEY=$props.keyPassword
    $legacyInfo=& keytool '-J-Duser.language=en' '-J-Duser.country=US' -list -v -keystore $legacyFile -storepass:env ALLONE_OLD_STORE -alias $props.keyAlias 2>$null | Out-String
    if ($LASTEXITCODE -ne 0 -or [regex]::Match($legacyInfo,'SHA256:\s*([a-fA-F0-9:]{95})').Groups[1].Value.Replace(':','') -ne $oldCert) {
        throw 'Legacy signing key mismatch'
    }
    $old=@('--ks',$legacyFile,'--ks-key-alias',$props.keyAlias,'--ks-pass','env:ALLONE_OLD_STORE','--key-pass','env:ALLONE_OLD_KEY')
    $new=@('--ks',$vault,'--ks-key-alias','allone-v2','--ks-pass','env:ALLONE_LOCAL_PASS','--key-pass','env:ALLONE_LOCAL_PASS')
    $lineage=Join-Path $root 'lineage.bin'
    # Android checks PERMISSION for the existing AndroidX receiver permission on upgrade (-112).
    $declared=@(& (Join-Path $BuildTools 'aapt2.exe') dump permissions $inputApk | Where-Object { $_ -match '^permission:' })
    if ($LASTEXITCODE -ne 0 -or $declared.Count -ne 1 -or $declared[0].Trim() -ne 'permission: com.allone.allone.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION') {
        throw 'Review any custom signature permission before signing'
    }
    Invoke-ApkTool rotate --out $lineage --old-signer @old --set-installed-data true --set-shared-uid false --set-permission true --set-rollback false --set-auth false --new-signer @new
    Assert-FileDigest $inputApk $ApkHash
    Invoke-ApkTool sign --rotation-min-sdk-version 33 --lineage $lineage @old --next-signer @new --out $apk $inputApk
    $chain=(Invoke-ApkTool lineage --in $apk --print-certs) -join [Environment]::NewLine
    $legacySection=($chain -split 'Signer #2 in lineage')[0]
    if ($legacySection -notmatch $oldCert -or $legacySection -notmatch 'Has permission capability\s*:\s*true' -or $legacySection -notmatch 'Has installed data capability\s*:\s*true' -or $legacySection -notmatch 'Has rollback capability\s*:\s*false') {
        throw 'Unexpected signing lineage capabilities'
    }
    foreach ($api in 32,33,36) {
        $expected=if ($api -eq 32) { $oldCert } else { $newCert }
        $verification=Invoke-ApkTool verify --verbose --print-certs --min-sdk-version $api --max-sdk-version $api $apk
        $digests=@(foreach ($line in $verification) {
            if ($line -match '^Signer #1 certificate SHA-256 digest: ([a-f0-9]{64})$') { $Matches[1] }
            if ($line -match '^Signer \(minSdkVersion=(\d+), maxSdkVersion=(\d+)\) certificate SHA-256 digest: ([a-f0-9]{64})$') {
                if ($api -ge [int]$Matches[1] -and $api -le [int]$Matches[2]) { $Matches[3] }
            }
        })
        if ($verification -notcontains 'Number of signers: 1' -or $digests.Count -ne 1 -or $digests[0] -ne $expected) {
            throw "Unexpected APK signer for API $api"
        }
        Write-Host "Verified API $api $expected"
    }
    & java $helper sign $vault $public $apk $exe $zip
    if ($LASTEXITCODE -ne 0) { throw 'Update signing failed' }
    Get-FileHash -LiteralPath $apk,$exe,$zip | ForEach-Object {
        "$($_.Hash.ToLowerInvariant())  $([IO.Path]::GetFileName($_.Path))"
    } | Set-Content (Join-Path $root 'SHA256SUMS.txt') -Encoding ascii
} finally {
    [Array]::Clear($secret,0,$secret.Length)
    Remove-Item Env:ALLONE_LOCAL_PASS,Env:ALLONE_OLD_STORE,Env:ALLONE_OLD_KEY -ErrorAction SilentlyContinue
    if (!$BackupFile) { $props.Clear() }
}
