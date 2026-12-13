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
} finally {
    $env:TMPDIR, $env:TEMP, $env:TMP = $previous
    if ($IsMacOS) {
        foreach ($dir in [IO.Directory]::EnumerateDirectories($work.FullName, 'install-*')) {
            if ([IO.Directory]::Exists([IO.Path]::Combine($dir, 'image'))) {
                [IO.File]::Delete($installer)
                throw "Eject the image before removing $($work.FullName)"
            }
        }
    }
    [System.IO.Directory]::Delete($work.FullName, $true)
}
exit $status
