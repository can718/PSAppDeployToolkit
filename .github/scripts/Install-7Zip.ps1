$ErrorActionPreference = 'Stop'

function Test-WindowsInstallerBusy
{
    [CmdletBinding()]
    param()

    $mutex = $null
    $acquired = $false
    try
    {
        if (-not [System.Threading.Mutex]::TryOpenExisting('Global\_MSIExecute', [ref]$mutex))
        {
            return $false
        }

        try
        {
            $acquired = $mutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException]
        {
            $acquired = $true
        }
        return (-not $acquired)
    }
    catch [System.UnauthorizedAccessException]
    {
        Write-Warning 'Cannot inspect the Windows Installer mutex; using the MSI exit code to detect contention.'
        return $false
    }
    finally
    {
        if ($acquired)
        {
            $mutex.ReleaseMutex()
        }
        if ($mutex)
        {
            $mutex.Dispose()
        }
    }
}

$registryPaths = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
$installed = Get-ItemProperty -Path $registryPaths -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -like '*7-Zip*' } | Select-Object -First 1
if ($installed)
{
    Write-Host "7-Zip $($installed.DisplayVersion) is already installed."
    return
}

$architecture = if ([System.Environment]::Is64BitOperatingSystem) { 'x64' } else { 'x32' }
$fileName = "7z2409-$architecture.msi"
$downloadUrl = "https://www.7-zip.org/a/$fileName"
$tempFile = Join-Path $env:TEMP "7zip-$([System.Guid]::NewGuid()).msi"
$retrySeconds = 15
$waitSeconds = 300

try
{
    Write-Host "Downloading 7-Zip from $downloadUrl ..."
    Invoke-WebRequest -Uri $downloadUrl -OutFile $tempFile

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    do
    {
        if (Test-WindowsInstallerBusy)
        {
            Write-Host 'Another MSI installation is running.'
        }
        else
        {
            Write-Host 'Installing 7-Zip silently...'
            $process = Start-Process msiexec.exe -ArgumentList "/i `"$tempFile`" /qn /norestart" -Wait -PassThru
            if ($process.ExitCode -in 0, 3010)
            {
                if ($process.ExitCode -eq 3010)
                {
                    Write-Warning '7-Zip installed successfully; Windows Installer reports that a reboot is required.'
                }
                $env:PATH = [System.Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' + [System.Environment]::GetEnvironmentVariable('PATH', 'User')
                Write-Host '7-Zip installed successfully.'
                return
            }
            if ($process.ExitCode -ne 1618)
            {
                throw "7-Zip installation failed with exit code: $($process.ExitCode)"
            }
            Write-Warning 'Windows Installer returned 1618: another MSI installation is running.'
        }

        $remainingSeconds = [System.Math]::Floor($waitSeconds - $timer.Elapsed.TotalSeconds)
        if ($remainingSeconds -lt 1)
        {
            break
        }
        $delaySeconds = [System.Math]::Min($retrySeconds, $remainingSeconds)
        Write-Host "Retrying 7-Zip installation in $delaySeconds seconds."
        Start-Sleep -Seconds $delaySeconds
    } while ($timer.Elapsed.TotalSeconds -lt $waitSeconds)

    throw "7-Zip installation did not complete within the $waitSeconds-second retry window because Windows Installer was busy (1618)."
}
finally
{
    Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
}