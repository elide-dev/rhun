#Requires -Version 7.4
# Use pwsh -NoProfile -File install.ps1 followed by any installer options.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$PSNativeCommandUseErrorActionPreference = $false
$PSNativeCommandArgumentPassing = 'Standard'
$PSDefaultParameterValues = @{}
$previous = $env:TMPDIR, $env:TEMP, $env:TMP
$work = [System.IO.Directory]::CreateTempSubdirectory('installer-')
try {
    $installer = [System.IO.Path]::Combine($work.FullName, 'installer.exe')
    Invoke-WebRequest -Uri '@RHUN_URL@' -OutFile $installer -SslProtocol Tls13 `
        -AllowInsecureRedirect:$false -MaximumRedirection 5 -ConnectionTimeoutSeconds 30 `
        -OperationTimeoutSeconds 300
    if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ne '@RHUN_SHA256@') {
        throw 'Installer SHA-256 mismatch.'
    }
    $env:TMPDIR = $env:TEMP = $env:TMP = $work.FullName
    if ($IsWindows) {
        & $installer @args
    } else {
        [IO.File]::SetUnixFileMode($installer, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        & /bin/sh $installer @args
    }
    $status = $LASTEXITCODE
    # Cosmopolitan 5 returns POSIX wait status to a Win32 parent. Normalize
    # ordinary exit codes only. Preserve Windows faults and control events.
    if ($IsWindows -and $status -ge 256 -and $status -le 65280 -and ($status -band 255) -eq 0) {
        $status = $status -shr 8
    }
} finally {
    $env:TMPDIR, $env:TEMP, $env:TMP = $previous
    if ([IO.Directory]::GetDirectories($work.FullName, 'install-*').Length) {
        [IO.File]::Delete($installer)
        throw "Close the installer and eject any image before removing $($work.FullName)"
    }
    [System.IO.Directory]::Delete($work.FullName, $true)
}
exit $status
