param([Parameter(Mandatory)][string]$Version)

$ErrorActionPreference = 'Stop'
$release = 'build\windows\x64\runner\Release'
$buildArgs = @('tool/flutterw.dart', 'build', 'windows', '--release', "--dart-define=FLUXDO_RELEASE_VERSION=$Version")
if ($env:FLUXDO_UPDATE_REPO) {
    $buildArgs += "--dart-define=FLUXDO_UPDATE_REPO=$($env:FLUXDO_UPDATE_REPO)"
}
dart @buildArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$env:PATH += ";$env:ProgramFiles\LLVM\bin"
dart tool/bridge/check_exports.dart windows x86_64 "$release\native\fluxdo_core.dll"
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$dist = New-Item -Path dist -ItemType Directory -Force
# 从发布目录内部压缩，保证解压后能直接找到应用。
Push-Location -LiteralPath $release
try {
    7z a -tzip "$($dist.FullName)\fluxdo-windows-x86_64.zip" .
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}
& "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe" "/DMyAppVersion=$Version" windows\setup.iss
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
