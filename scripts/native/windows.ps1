# Embedded in the signed stage and run by Windows PowerShell with -NoProfile.
# No part of the payload path or descriptor is evaluated as PowerShell code.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules')
$path = $env:RHUN_NATIVE_PATH
$format = $env:RHUN_NATIVE_FORMAT
$mode = $env:RHUN_NATIVE_MODE
$publisher = $env:RHUN_NATIVE_PUBLISHER
$digest = $env:RHUN_NATIVE_SHA256
$env:RHUN_NATIVE_PATH = $env:RHUN_NATIVE_FORMAT = $env:RHUN_NATIVE_MODE = $null
$env:RHUN_NATIVE_PUBLISHER = $env:RHUN_NATIVE_SHA256 = $null

function Start-Installer {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.UseShellExecute = $false
    $start.WorkingDirectory = [Environment]::SystemDirectory
    if ($format -ceq 'msi') {
        $start.FileName = [IO.Path]::Combine([Environment]::SystemDirectory, 'msiexec.exe')
        $start.Arguments = '/i "' + $path + '" /norestart'
    } else {
        $start.FileName = $path
    }
    while ($true) {
        if ([IO.File]::Exists($path + '.cancel')) { return 3 }
        try {
            $child = [Diagnostics.Process]::Start($start)
            break
        } catch {
            $errorCode = $_.Exception.GetBaseException().NativeErrorCode
            if ($errorCode -eq 1223) {
                [Console]::Error.WriteLine('Windows elevation cancelled (1223).')
                return 3
            }
            # Let Windows show its own consent prompt only when the EXE
            # requires elevation. MSI handles elevation via Windows Installer.
            if ($errorCode -ne 740 -or $format -cne 'exe' -or $start.UseShellExecute) {
                throw
            }
            $start.UseShellExecute = $true
            $start.Verb = 'runas'
        }
    }
    if ($null -eq $child) { return 2 }
    try {
        $child.WaitForExit()
        $code = $child.ExitCode
        [Console]::Error.WriteLine("Native installer exited with code $code.")
        if ($code -eq 0) { return 0 }
        if ($code -in 1223, 1602) { return 3 }
        # Only Windows Installer defines these as successful reboot statuses.
        if ($format -ceq 'msi' -and $code -in 1641, 3010) { return 5 }
        return 2
    } finally {
        $child.Dispose()
    }
}

$status = 1
$check = 'inputs'
$file = $sha = $null
try {
    if ($mode -cnotin 'verify', 'launch' -or $format -cnotin 'exe', 'msi' -or
        $path -notmatch '\A[A-Z]:\\[^:"\x00-\x1f]+\z' -or
        [IO.Path]::GetExtension($path) -cne ".$format" -or
        $publisher -cnotmatch '\A[a-f0-9]{64}\z' -or $digest -cnotmatch '\A[a-f0-9]{64}\z') {
        throw 'Invalid handoff'
    }
    # Reject concurrent writers and replacement while checking both the
    # descriptor digest and the certificate returned by Windows trust policy.
    $check = 'read lock'
    $file = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Unexpected reparse point'
    }
    $check = 'SHA-256'
    $sha = [Security.Cryptography.SHA256]::Create()
    if ([BitConverter]::ToString($sha.ComputeHash($file)).Replace('-', '') -ne $digest) {
        throw 'Payload changed'
    }
    $check = 'Authenticode'
    $signature = Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $path
    if ($signature.Status -ne 'Valid' -or $null -eq $signature.SignerCertificate) {
        throw 'Untrusted signature'
    }
    $check = 'signing certificate'
    $leaf = $sha.ComputeHash($signature.SignerCertificate.RawData)
    if ([BitConverter]::ToString($leaf).Replace('-', '') -ne $publisher) {
        throw 'Unexpected publisher'
    }
    [Console]::Error.WriteLine('Authenticode signature and publisher certificate verified.')
    if ($mode -ceq 'launch') {
        $status = 2
        $status = Start-Installer
    } else {
        $status = 0
    }
} catch {
    if ($status -eq 1) {
        [Console]::Error.WriteLine("Windows payload or publisher verification failed ($check).")
    } else {
        [Console]::Error.WriteLine('Windows could not start or monitor the installer.')
    }
} finally {
    if ($sha) { $sha.Dispose() }
    if ($file) { $file.Dispose() }
}
exit $status
