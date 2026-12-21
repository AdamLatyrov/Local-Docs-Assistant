# Disables Docker Desktop autostart and background update checks for the current user.
# Run after Docker Desktop has been started at least once:
#   powershell -ExecutionPolicy Bypass -File scripts\windows\docker-autostart-off.ps1
$ErrorActionPreference = 'Stop'

$settingsPath = Join-Path $env:APPDATA 'Docker\settings-store.json'
$data = [ordered]@{}
if (Test-Path $settingsPath) {
    try {
        $obj = Get-Content $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($prop in $obj.PSObject.Properties) { $data[$prop.Name] = $prop.Value }
    } catch {
        Write-Warning "Could not parse $settingsPath, recreating it"
    }
}

function Set-Setting([string]$name, $value) {
    $existing = @($data.Keys | Where-Object { $_ -ieq $name })
    if ($existing.Count -gt 0) {
        foreach ($k in $existing) { $data[$k] = $value }
    } else {
        $data[$name] = $value
    }
}

Set-Setting 'AutoStart' $false
Set-Setting 'OpenUIOnStartupDisabled' $true
Set-Setting 'CheckForUpdates' $false
Set-Setting 'AutoDownloadUpdates' $false
Set-Setting 'Updates.AutoCheckForUpdates' $false
Set-Setting 'Updates.AutoDownloadUpdates' $false

New-Item -ItemType Directory -Force -Path (Split-Path $settingsPath) | Out-Null
$json = $data | ConvertTo-Json -Depth 10
# Write UTF-8 without BOM: Windows PowerShell 5.1 adds a BOM with Set-Content.
[IO.File]::WriteAllText($settingsPath, $json, (New-Object System.Text.UTF8Encoding($false)))

$runKey = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
if (Get-ItemProperty -Path $runKey -Name 'Docker Desktop' -ErrorAction SilentlyContinue) {
    Remove-ItemProperty -Path $runKey -Name 'Docker Desktop'
}

Write-Host "Docker Desktop autostart and automatic updates are disabled ($settingsPath)."
