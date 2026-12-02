# Installs lyra-rpc for the current user and starts it at sign-in:
#
#   irm https://raw.githubusercontent.com/lyra-org/lyra-rpc/main/dist/windows/install.ps1 | iex
#
# Pass -Archive to install from a downloaded release archive, or -Uninstall to
# remove lyra-rpc. Uninstalling keeps the config.

param(
    [string]$Archive,
    [switch]$Uninstall
)

# Runs in a child scope so `irm | iex` leaves the caller's preferences alone.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $installDir = Join-Path $env:LOCALAPPDATA 'Programs\lyra-rpc'
    $logDir = Join-Path $env:LOCALAPPDATA 'lyra-rpc'
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\lyra-rpc'

    function Stop-LyraRpc {
        $processes = Get-Process -Name 'lyra-rpcw', 'lyra-rpc' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and $_.Path.StartsWith($installDir, [StringComparison]::OrdinalIgnoreCase) }
        $processes | Stop-Process -Force
        $processes | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
    }

    if ($Uninstall) {
        Stop-LyraRpc
        Remove-ItemProperty -Path $runKey -Name 'lyra-rpc' -ErrorAction SilentlyContinue
        Remove-Item -Path $uninstallKey -Recurse -ErrorAction SilentlyContinue
        Remove-Item -Path $installDir, $logDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "Uninstalled lyra-rpc. Your config in $env:APPDATA\lyra-rpc was kept."
        return
    }

    $temp = Join-Path ([IO.Path]::GetTempPath()) "lyra-rpc-$([guid]::NewGuid())"
    New-Item -ItemType Directory -Path $temp | Out-Null
    try {
        if (-not $Archive) {
            $arch = try {
                [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
            } catch {
                $env:PROCESSOR_ARCHITECTURE
            }
            $target = switch -Regex ($arch) {
                '^(X64|AMD64)$' { 'x86_64' }
                '^(Arm64)$' { 'aarch64' }
                default { throw "lyra-rpc does not support $arch Windows." }
            }

            # Release archives contain lyra-rpc.exe, lyra-rpcw.exe, LICENSE and this script.
            $url = "https://github.com/lyra-org/lyra-rpc/releases/latest/download/lyra-rpc-$target-windows.zip"
            $Archive = Join-Path $temp 'lyra-rpc.zip'
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            Write-Host "Downloading $url"
            Invoke-WebRequest -Uri $url -OutFile $Archive -UseBasicParsing
        }

        $files = Join-Path $temp 'files'
        Expand-Archive -Path $Archive -DestinationPath $files
        Stop-LyraRpc
        New-Item -ItemType Directory -Path $installDir -Force | Out-Null
        Copy-Item -Path (Join-Path $files '*') -Destination $installDir -Recurse -Force
    } finally {
        Remove-Item -Path $temp -Recurse -Force -ErrorAction SilentlyContinue
    }

    $exe = Join-Path $installDir 'lyra-rpcw.exe'
    $version = (& (Join-Path $installDir 'lyra-rpc.exe') --version) -replace '^lyra-rpc\s+', ''
    $uninstallCommand = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" -Uninstall' -f (Join-Path $installDir 'install.ps1')

    # Fresh profiles may lack these keys. Creating an existing key with
    # -Force would delete its values, including other programs' entries.
    foreach ($key in $runKey, $uninstallKey) {
        if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
    }
    New-ItemProperty -Path $runKey -Name 'lyra-rpc' -Value "`"$exe`"" -Force | Out-Null

    # Lists lyra-rpc in Settings > Apps, where it can be uninstalled.
    $strings = @{
        DisplayName     = 'lyra-rpc'
        DisplayVersion  = $version
        Publisher       = 'Lyra'
        InstallLocation = $installDir
        DisplayIcon     = $exe
        UninstallString = $uninstallCommand
    }
    foreach ($entry in $strings.GetEnumerator()) {
        New-ItemProperty -Path $uninstallKey -Name $entry.Key -Value $entry.Value -Force | Out-Null
    }
    foreach ($name in 'NoModify', 'NoRepair') {
        New-ItemProperty -Path $uninstallKey -Name $name -Value 1 -PropertyType DWord -Force | Out-Null
    }

    Start-Process -FilePath $exe -WorkingDirectory $installDir
    Write-Host "Installed lyra-rpc $version. It is running now and starts when you sign in."
    Write-Host "Config: $env:APPDATA\lyra-rpc\config.json"
    Write-Host "Log: $logDir\lyra-rpc.log"
}
