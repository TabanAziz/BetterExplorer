#Requires -Version 5.1

param([Parameter(Mandatory = $true)][string] $Executable)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'install-common.ps1')

$exe = (Resolve-Path -LiteralPath $Executable).ProviderPath
$repo = Split-Path -Parent $PSScriptRoot
$temp = (Resolve-Path -LiteralPath ([IO.Path]::GetTempPath())).ProviderPath.TrimEnd('\')
$name = 'BetterExplorer upgrade ' + [char]0xE4 + ' ' + [guid]::NewGuid().ToString('N')
$root = Join-Path $temp $name
$programs = Get-InstallLocations ([IO.Directory]::CreateDirectory($root).FullName)
$bundle = [IO.Directory]::CreateDirectory((Join-Path $root 'Bundle')).FullName
$install = Join-Path $bundle 'install.ps1'
$sourceManifest = Join-Path $bundle 'bundle-manifest.json'
$installedManifest = Join-Path $programs.Application $script:BetterExplorerInstallManifest

function Set-TestPackage([string] $Version, [string] $Readme) {
    [IO.File]::WriteAllText((Join-Path $bundle 'README.md'), $Readme)
    $files = [ordered] @{}
    foreach ($file in $script:BetterExplorerPayload) { $files[$file] = Get-OwnedFileHash (Join-Path $bundle $file) }
    Write-PayloadManifest @{ product = 'BetterExplorer'; schema = 1; version = $Version;
        files = $files; shortcut_sha256 = $null } $sourceManifest
}

try {
    [IO.File]::Copy($exe, (Join-Path $bundle 'BetterExplorer.exe'))
    foreach ($file in 'LICENSE', 'THIRD-PARTY-LICENSES') { [IO.File]::Copy((Join-Path $repo $file), (Join-Path $bundle $file)) }
    foreach ($file in 'install.ps1', 'uninstall.ps1', 'install-common.ps1') {
        [IO.File]::Copy((Join-Path $PSScriptRoot $file), (Join-Path $bundle $file))
    }
    Set-TestPackage '0.1.12' 'Old readme'

    $null = [IO.Directory]::CreateDirectory($programs.Application)
    $unowned = Join-Path $programs.Application 'BetterExplorer.exe'
    [IO.File]::WriteAllText($unowned, 'Unmanaged copy')
    $rejected = $false
    try { & $install -TestRoot $root -ValidateOnly } catch {
        if ($_.Exception.Message -notlike '*no BetterExplorer installation record*') { throw }
        $rejected = $true
    }
    if (-not $rejected -or [IO.File]::ReadAllText($unowned) -cne 'Unmanaged copy') {
        throw 'Setup did not preserve the unmanaged executable.'
    }
    [IO.File]::Delete($unowned)

    & $install -TestRoot $root -StartMenuShortcut -FolderManager BetterExplorer
    $extra = Join-Path $programs.Application 'Personal notes.txt'
    [IO.File]::WriteAllText($extra, 'Keep these notes')
    [IO.File]::Delete((Join-Path $programs.Application 'LICENSE'))
    Set-TestPackage '0.1.13' 'New readme'

    $holder = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -WindowStyle Hidden -PassThru `
        -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 30') -WorkingDirectory $programs.Application
    try {
        & $install -TestRoot $root -ValidateOnly
        & $install -TestRoot $root
        if ($holder.HasExited) { throw 'The working directory fixture did not stay alive through the upgrade.' }
    } finally {
        if (-not $holder.HasExited) { $holder.Kill(); $null = $holder.WaitForExit(5000) }
        $holder.Dispose()
    }
    $installed = Read-PayloadManifest -Directory $programs.Application -Name $script:BetterExplorerInstallManifest
    if ($installed.version -ne '0.1.13' -or [IO.File]::ReadAllText($extra) -cne 'Keep these notes' -or
        -not (Get-InstalledShortcutHash $programs.Shortcut $installed.shortcut_sha256)) {
        throw 'The in-place upgrade failed to preserve the folder or shortcut.'
    }
    $state = & $install -TestRoot $root -QueryOptions
    if ($state.Count -ne 3 -or $state[1] -ne 0 -or $state[2] -ne 'installed') {
        throw 'The folder manager or shortcut changed during the upgrade.'
    }

    Set-TestPackage '0.1.14' 'Do not install this readme'
    $lock = [IO.File]::Open((Join-Path $programs.Application 'install-common.ps1'), 'Open', 'Read', 'Read')
    $failed = $false
    try { & $install -TestRoot $root } catch {
        if ($_.Exception.InnerException -isnot [IO.IOException]) { throw }
        $failed = $true
    } finally { $lock.Dispose() }
    $afterRollback = Read-PayloadManifest -Directory $programs.Application -Name $script:BetterExplorerInstallManifest
    if (-not $failed -or $afterRollback.version -ne '0.1.13' -or
        (Get-ChildItem -LiteralPath $root -Force -Filter '.BetterExplorer-*') -or
        [IO.File]::ReadAllText((Join-Path $programs.Application 'README.md')) -cne 'New readme') {
        throw 'A file sharing failure did not restore the previous installation.'
    }

    # Simulate Setup being interrupted after moving one file but before finishing the update.
    $interrupted = Read-PayloadManifest -Directory $bundle -Name 'bundle-manifest.json'
    $afterRollback | Add-Member -NotePropertyName pending_files -NotePropertyValue $interrupted.files
    Write-PayloadManifest $afterRollback $installedManifest
    $readme = Join-Path $programs.Application 'README.md'
    [IO.File]::WriteAllText($readme, 'Unrelated changes after interruption')
    $rejected = $false
    try { & $install -TestRoot $root -ValidateOnly } catch {
        if ($_.Exception.Message -notlike '*Checksum mismatch*') { throw }
        $rejected = $true
    }
    if (-not $rejected) { throw 'A pending record accepted a file it did not recognize.' }
    [IO.File]::Copy((Join-Path $bundle 'README.md'), $readme, $true)
    [IO.File]::Delete((Join-Path $programs.Application 'LICENSE'))
    Set-TestPackage '0.1.15' 'Readme after retry'
    $null = & $install -TestRoot $root -QueryOptions
    & $install -TestRoot $root
    $retried = Read-PayloadManifest -Directory $programs.Application -Name $script:BetterExplorerInstallManifest
    if ($retried.version -ne '0.1.15' -or [IO.File]::ReadAllText($readme) -cne 'Readme after retry') {
        throw 'Setup did not recover from the interrupted update.'
    }

    & (Join-Path $bundle 'uninstall.ps1') -TestRoot $root
    if ((Test-Path -LiteralPath $installedManifest) -or [IO.File]::ReadAllText($extra) -cne 'Keep these notes') {
        throw 'Uninstall did not preserve the extra file.'
    }
    Write-Host 'Verified in-place upgrade, locked-file rollback, retry after interruption, and preservation of extra files.'
} finally {
    $fixture = Get-Item -LiteralPath $root -Force
    if ($fixture.Parent.FullName -ne $temp -or $fixture.Name -cne $name -or
        ($fixture.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected test directory. Kept $root."
    }
    Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
}
