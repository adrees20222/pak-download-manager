# Run by the normal desktop process only after startup and registration.
# Do not execute the legacy uninstaller or trust registry-supplied paths.
$ErrorActionPreference = 'Stop'
$legacy = Join-Path $env:LOCALAPPDATA 'Programs\Pak Download Manager'
$old = Join-Path $legacy 'pak_download_manager.exe'
$new = Join-Path $PSScriptRoot 'pak_download_manager.exe'
$hostExe = Join-Path $PSScriptRoot 'pak-nmhost.exe'
if ($legacy -eq $PSScriptRoot -or !(Test-Path -LiteralPath $old -PathType Leaf)) { return }
if (([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return }
foreach ($path in @((Join-Path $env:LOCALAPPDATA 'Programs'), $legacy, $old)) {
    if ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
}
$info = (Get-Item -LiteralPath $old).VersionInfo
if ($info.ProductName -ne 'pak_download_manager' -or $info.OriginalFilename -ne 'pak_download_manager.exe' -or
    $info.ProductVersion -notmatch '^1\.[0-7]\.\d+(\+\d+)?$' -or [version]($info.ProductVersion.Split('+')[0]) -gt [version]'1.7.3') { return }
if (!(Test-Path -LiteralPath $hostExe -PathType Leaf) -or !(Test-Path -LiteralPath $new -PathType Leaf)) { return }
foreach ($browser in @('Google\Chrome','Microsoft\Edge','BraveSoftware\Brave-Browser','Mozilla')) {
    $key = Get-Item -LiteralPath "HKCU:\Software\$browser\NativeMessagingHosts\com.pakdm.host"
    $manifest = Get-Content -LiteralPath $key.GetValue('') -Raw | ConvertFrom-Json
    if ($manifest.name -ne 'com.pakdm.host' -or $manifest.path -ne $hostExe) { return }
}
if (Get-Process -Name 'pak_download_manager','pak-nmhost' -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -in @($old, (Join-Path $legacy 'pak-nmhost.exe')) }) { return }
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$cmd = Get-ItemPropertyValue -LiteralPath $run -Name PakDownloadManager -ErrorAction SilentlyContinue
if ($cmd -in @("""$old"" --minimized", """$old""", $old)) {
    Set-ItemProperty -LiteralPath $run -Name PakDownloadManager -Value """$new"" --minimized"
}
# Only relocate shortcuts targeting this exact old executable.
$shell = New-Object -ComObject WScript.Shell
foreach ($known in @('DesktopDirectory','Programs')) {
    $root = [Environment]::GetFolderPath($known)
    if (!$root) { continue }
    foreach ($name in @('Pak Download Manager.lnk','Pak Download Manager\Pak Download Manager.lnk')) {
        $path = Join-Path $root $name
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $link = $shell.CreateShortcut($path)
            if ($link.TargetPath -eq $old) {
                $link.TargetPath = $new
                $link.WorkingDirectory = $PSScriptRoot
                $link.Save()
            }
        }
    }
}
# Keep rollback possible if retirement is interrupted. Never recurse into custom data.
$files = @('pak-nmhost.exe','flutter_windows.dll','pak_ffi.dll','desktop_multi_window_plugin.dll',
    'flutter_inappwebview_windows_plugin.dll','WebView2Loader.dll','native_assets.json',
    'com.pakdm.host.firefox.json','com.pakdm.host.chromium.json','com.pakdm.host.json',
    'data\app.so','data\icudtl.dat','pak_download_manager.exe')
$backup = Join-Path $legacy ('.retire-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($backup)
$moved = @()
try {
    foreach ($name in $files) {
        $file = Join-Path $legacy $name
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        if (((Get-Item -LiteralPath $file -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            ((Get-Item -LiteralPath (Split-Path -Parent $file) -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        $to = Join-Path $backup (Split-Path -Leaf $file)
        [IO.File]::Move($file, $to)
        $moved += ${ original = $file; temporary = $to }
    }
    $uninstall = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{8F3B9A12-4D7E-4C1A-9E2B-1A2B3C4D5E6F}_is1'
    if ((Test-Path -LiteralPath $uninstall) -and
        (Get-ItemPropertyValue -LiteralPath $uninstall -Name InstallLocation).TrimEnd('\') -eq $legacy) {
        Remove-Item -LiteralPath $uninstall -Force
    }
} catch {
    foreach ($entry in $moved) { [IO.File]::Move($entry.temporary, $entry.original) }
    throw
}
foreach ($entry in $moved) { [IO.File]::Delete($entry.temporary) }
[IO.Directory]::Delete($backup, $false)
