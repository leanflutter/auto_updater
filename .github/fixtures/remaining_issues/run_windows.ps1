param(
    [Parameter(Mandatory)][ValidateSet('x64', 'arm64')][string] $Architecture
)

$ErrorActionPreference = 'Stop'
$workspace = Join-Path $env:RUNNER_TEMP 'remaining-updater-issues'
$project = Join-Path $workspace 'app'
New-Item -ItemType Directory -Force $workspace | Out-Null
flutter create --no-pub --platforms=windows --org dev.leanflutter.remaining --project-name updater_issue_probe $project
if ($LASTEXITCODE -ne 0) { throw 'Flutter project generation failed.' }
@'
name: updater_issue_probe
publish_to: none
version: 1.0.0+1
environment:
  sdk: ^3.14.0
dependencies:
  flutter:
    sdk: flutter
  auto_updater: 2.0.0
  auto_updater_winsparkle: 1.0.0
  ffi: ^2.1.4
  winsparkle: 0.2.0
'@ | Set-Content -Encoding utf8NoBOM (Join-Path $project 'pubspec.yaml')
Copy-Item (Join-Path $PSScriptRoot 'probe.dart') (Join-Path $project 'lib/main.dart')
# Apply the documented cleanup to a fresh Flutter runner, as a consumer must.
$runnerPath = Join-Path $project 'windows/runner/main.cpp'
$runner = Get-Content -Raw $runnerPath
$end = '  ::CoUninitialize();'
if ([regex]::Matches($runner, [regex]::Escape($end)).Count -ne 1) { throw 'Unexpected runner cleanup.' }
$runner.Replace($end, "  window.Destroy();`r`n$end") | Set-Content -Encoding utf8NoBOM $runnerPath

Push-Location $project
try {
    flutter pub get
    if ($LASTEXITCODE -ne 0) { throw 'Public package resolution failed.' }
    Copy-Item 'pubspec.lock' (Join-Path $workspace 'pubspec.lock')
    flutter build windows --release
    if ($LASTEXITCODE -ne 0) { throw 'Release build failed.' }
    $release = (Resolve-Path "build/windows/$Architecture/runner/Release").Path
    $wix = Join-Path $workspace 'wix'
    dotnet tool install wix --version 5.0.2 --tool-path $wix
    if ($LASTEXITCODE -ne 0) { throw 'WiX installation failed.' }
    foreach ($version in @('1.0.0', '2.0.0')) {
        $marker = Join-Path $workspace "version-$version.txt"
        Set-Content $marker $version
        & (Join-Path $wix 'wix.exe') build -arch $Architecture -d "Version=$version" -d "Marker=$marker" `
            (Join-Path $PSScriptRoot 'msi-update.wxs') -o (Join-Path $workspace "fixture-$version.msi")
        if ($LASTEXITCODE -ne 0) { throw "MSI $version build failed." }
    }
    $openssl = Join-Path $env:ProgramFiles 'Git/usr/bin/openssl.exe'
    $key = Join-Path $workspace 'signing-key.pem'
    $public = Join-Path $workspace 'public.der'
    $signature = Join-Path $workspace 'update.sig'
    $env:UPDATER_INSTALLER = Join-Path $workspace 'fixture-2.0.0.msi'
    & $openssl genpkey -algorithm Ed25519 -out $key
    if ($LASTEXITCODE -ne 0) { throw 'Key generation failed.' }
    & $openssl pkey -in $key -pubout -outform DER -out $public
    if ($LASTEXITCODE -ne 0) { throw 'Public key generation failed.' }
    & $openssl pkeyutl -sign -inkey $key -rawin -in $env:UPDATER_INSTALLER -out $signature
    if ($LASTEXITCODE -ne 0) { throw 'MSI signing failed.' }
    $bytes = [IO.File]::ReadAllBytes($public)
    $env:UPDATER_PUBLIC_KEY = [Convert]::ToBase64String($bytes, $bytes.Length - 32, 32)
    $env:UPDATER_SIGNATURE = [Convert]::ToBase64String([IO.File]::ReadAllBytes($signature))
    Remove-Item $key
    $env:UPDATER_CERT = Join-Path $workspace 'cert.pem'
    $env:UPDATER_CERT_KEY = Join-Path $workspace 'cert-key.pem'
    & $openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=127.0.0.1' `
        -addext 'subjectAltName=IP:127.0.0.1' -keyout $env:UPDATER_CERT_KEY -out $env:UPDATER_CERT
    if ($LASTEXITCODE -ne 0) { throw 'TLS certificate generation failed.' }

    $baseline = Join-Path $workspace 'fixture-1.0.0.msi'
    $setup = Start-Process msiexec.exe -PassThru -Wait -ArgumentList ('/i "{0}" /qn /norestart' -f $baseline)
    $installed = Join-Path $env:LOCALAPPDATA 'LeanFlutterRemainingIssues/version.txt'
    if ($setup.ExitCode -ne 0 -or (Get-Content $installed) -ne '1.0.0') { throw 'Baseline MSI installation failed.' }
    $failures = @()
    foreach ($case in @('check-immediate', 'check-delayed', 'feed-404', 'installer-403',
                        'installer-404', 'bad-signature', 'feed-tls', 'installer-tls', 'msi-failure', 'success')) {
        $env:UPDATER_CASE = $case
        $env:UPDATER_MSI_LOG = Join-Path $workspace "$case-msi.log"
        $env:UPDATER_RESULT = Join-Path $workspace "$case.json"
        $stdout = Join-Path $workspace "$case.stdout.log"
        $stderr = Join-Path $workspace "$case.stderr.log"
        $process = Start-Process -WorkingDirectory $release -PassThru (Join-Path $release 'updater_issue_probe.exe') `
            -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        if (!$process.WaitForExit(45000)) { $process.Kill(); $failures += "$case timed out" }
        $process.WaitForExit()
        if (Test-Path $env:UPDATER_RESULT) { Get-Content $env:UPDATER_RESULT }
        Get-Content $stderr -ErrorAction SilentlyContinue
        if ($process.ExitCode -ne 0) { $failures += "$case exited with $($process.ExitCode)" }
        if ($case -eq 'msi-failure') {
            $failedAsExpected = $false
            for ($attempt = 0; $attempt -lt 30; $attempt++) {
                $failedAsExpected = Select-String -LiteralPath $env:UPDATER_MSI_LOG -Pattern 'Installation success or error status: 1603' -Quiet -ErrorAction SilentlyContinue
                if ($failedAsExpected) { break }
                Start-Sleep -Seconds 1
            }
            if (!$failedAsExpected -or (Get-Content $installed) -ne '1.0.0') {
                $failures += 'The failing MSI did not leave the baseline installed with status 1603'
            }
        }
    }
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        $version = Get-Content $installed -ErrorAction SilentlyContinue
        $complete = Select-String -LiteralPath $env:UPDATER_MSI_LOG -Pattern 'Installation success or error status: 0' -Quiet -ErrorAction SilentlyContinue
        if ($version -eq '2.0.0' -and $complete) { break }
        Start-Sleep -Seconds 1
    }
    if ($version -ne '2.0.0' -or !$complete) { $failures += 'MSI upgrade did not finish successfully' }
    if ($failures.Count) { throw ($failures -join '; ') }
    Write-Host "PASS: public packages, native callbacks, installer failures, and MSI 1.0.0 -> 2.0.0 ($Architecture)."
} finally {
    Pop-Location
}
