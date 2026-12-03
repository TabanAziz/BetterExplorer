#Requires -Version 5.1

[CmdletBinding()]
param(
    [switch] $StartMenuShortcut,
    [switch] $Quiet,
    [switch] $QueryOptions,
    [switch] $ValidateOnly,
    [ValidateSet('WindowsExplorer', 'BetterExplorer')]
    [string] $WinE,
    [ValidateSet('WindowsExplorer', 'BetterExplorer')]
    [string] $FolderManager,
    [ValidateNotNullOrEmpty()]
    [string] $TestRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'install-common.ps1')

$install = {
    if (Test-Path -LiteralPath $paths.Programs) { Assert-PlainDirectory $paths.Programs }

    $previous = Read-InstalledPayload $paths.Application
    $shortcutHash = $null
    if ($previous) {
        $shortcutHash = Get-InstalledShortcutHash $paths.Shortcut $previous.shortcut_sha256
    }

    $executable = Join-Path $paths.Application 'BetterExplorer.exe'
    $previousWinE = Get-InstalledWinEState $executable $previous $TestRoot
    $enableWinE = $WinE -eq 'BetterExplorer' -or (-not $WinE -and $previous -and $previousWinE.Enabled)
    if (-not $TestRoot -and $WinE -and (Test-OtherWinERegistration $executable)) {
        $message = 'Win+E is managed by another copy of BetterExplorer. Turn it off in that copy to change it here.'
        if ($enableWinE) { throw $message }
        Write-Warning $message
    }
    $createShortcut = $addShortcut -and -not $shortcutHash
    if ($createShortcut -and (Test-Path -LiteralPath $paths.Shortcut)) {
        throw "A separate item already occupies the Start Menu shortcut path $($paths.Shortcut)."
    }
    if ($createShortcut) { Assert-PlainDirectory (Split-Path -Parent $paths.Shortcut) }
    if ($ValidateOnly) { return }

    $null = [IO.Directory]::CreateDirectory($paths.Programs)
    Assert-PlainDirectory $paths.Programs

    $id = [guid]::NewGuid().ToString('N')
    $stage = Join-Path $paths.Programs ".BetterExplorer-new-$id"
    $backup = Join-Path $paths.Programs ".BetterExplorer-old-$id"
    $record = $script:BetterExplorerInstallManifest
    $shortcutStage = $null
    $retired = [Collections.Generic.List[string]]::new()
    $deployed = [Collections.Generic.List[string]]::new()
    $shortcutMoved = $false
    $winEPauseAttempted = $false
    $winEChangeAttempted = $false
    $completed = $false
    $cleanupStage = $true
    $null = New-Item -ItemType Directory -Path $stage
    try {
        foreach ($name in $script:BetterExplorerPayload) {
            $destination = Join-Path $stage $name
            [IO.File]::Copy((Join-Path $PSScriptRoot $name), $destination)
            if ((Get-OwnedFileHash $destination) -cne $bundle.files.PSObject.Properties[$name].Value) {
                throw "The staged copy of $name did not match the package checksum."
            }
        }

        if ($createShortcut) {
            $shortcutDirectory = Split-Path -Parent $paths.Shortcut
            $shortcutStage = Join-Path $shortcutDirectory ".BetterExplorer-new-$id.lnk"
            $shell = New-Object -ComObject WScript.Shell
            $link = $shell.CreateShortcut($shortcutStage)
            $link.TargetPath = Join-Path $paths.Application 'BetterExplorer.exe'
            $link.WorkingDirectory = $paths.Application
            $link.Description = 'BetterExplorer'
            $link.Save()
            $shortcutHash = Get-OwnedFileHash $shortcutStage
        }
        $manifest = [ordered] @{
            product = 'BetterExplorer'
            schema = 1
            version = $bundle.version
            files = $bundle.files
            shortcut_sha256 = $shortcutHash
            win_e_cli = 1
            folder_manager_cli = 1
        }
        $pending = [ordered] @{
            product = $manifest.product
            schema = $manifest.schema
            version = if ($previous) { $previous.version } else { $manifest.version }
            files = if ($previous) { $previous.files } else { $manifest.files }
            pending_files = $bundle.files
            shortcut_sha256 = $shortcutHash
            win_e_cli = $manifest.win_e_cli
            folder_manager_cli = $manifest.folder_manager_cli
        }
        $stagedRecord = Join-Path $stage $record
        $installedRecord = Join-Path $paths.Application $record
        Write-PayloadManifest $pending $stagedRecord

        if ($previousWinE.Enabled -and $previousWinE.CanControl) {
            $winEPauseAttempted = $true
            $null = Invoke-WinEControl $executable '--win-e-pause'
        }
        $null = [IO.Directory]::CreateDirectory($paths.Application)
        Assert-PlainDirectory $paths.Application
        $null = New-Item -ItemType Directory -Path $backup
        # Record both sets of hashes before replacing files so a later Setup can resume.
        if ($previous) {
            [IO.File]::Replace($stagedRecord, $installedRecord, (Join-Path $backup $record))
            $retired.Add($record)
        } else {
            [IO.File]::Move($stagedRecord, $installedRecord)
        }
        $deployed.Add($record)

        # A process can hold the folder as its working directory during the update.
        foreach ($name in $script:BetterExplorerPayload) {
            $target = Join-Path $paths.Application $name
            if (Get-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue) {
                if (-not $previous) { throw "A file appeared at $target while Setup was running. Run Setup again." }
                if ((Get-OwnedFileHash $target) -cne $previous.files.PSObject.Properties[$name].Value) {
                    throw "$target changed while Setup was running. Run Setup again."
                }
                [IO.File]::Move($target, (Join-Path $backup $name))
                $retired.Add($name)
            }
            [IO.File]::Move((Join-Path $stage $name), $target)
            $deployed.Add($name)
        }
        if (-not $TestRoot -and ($enableWinE -or $previousWinE.Enabled)) {
            $command = if (-not $enableWinE) { '--win-e-off' }
                elseif ($winEPauseAttempted -and -not $WinE) { '--win-e-resume' }
                else { '--win-e-on-setup' }
            $winEChangeAttempted = $true
            $null = Invoke-WinEControl $executable $command
        }
        if ($createShortcut) {
            [IO.File]::Move($shortcutStage, $paths.Shortcut)
            $shortcutMoved = $true
        }
        Write-PayloadManifest $manifest $stagedRecord
        if ($FolderManager -or $previous) {
            $command = switch ($FolderManager) {
                'BetterExplorer' { '--folder-manager-on' }
                'WindowsExplorer' { '--folder-manager-off' }
                default { '--folder-manager-upgrade' }
            }
            $null = Invoke-FolderManagerControl $executable $executable $command $lockRoot
        }
        try {
            [IO.File]::Replace($stagedRecord, $installedRecord, [System.Management.Automation.Language.NullString]::Value)
        } catch {
            Write-Warning "The files are installed, but Setup could not finalize its file record. Run Setup again to finish. $($_.Exception.Message)"
        }
        $completed = $true
    } catch {
        $failure = $_
        if ($winEChangeAttempted) {
            try {
                $command = if ($previousWinE.Enabled) { '--win-e-pause' } else { '--win-e-off' }
                $null = Invoke-WinEControl $executable $command
            } catch {
                Write-Warning "Could not stop the new BetterExplorer Win+E listener. $($_.Exception.Message)"
            }
        }
        try {
            if ($shortcutMoved -and (Get-InstalledShortcutHash $paths.Shortcut $shortcutHash)) {
                [IO.File]::Delete($paths.Shortcut)
            }
        } catch {
            $cleanupStage = $false
            Write-Warning "Could not restore the shortcut. $($_.Exception.Message)"
        }
        $payloadRestored = $true
        foreach ($name in $script:BetterExplorerPayload) {
            try {
                $target = Join-Path $paths.Application $name
                $oldFile = Join-Path $backup $name
                if ($deployed.Contains($name)) { [IO.File]::Move($target, (Join-Path $stage $name)) }
                if ($retired.Contains($name)) { [IO.File]::Move($oldFile, $target) }
            } catch {
                $payloadRestored = $false
                $cleanupStage = $false
                Write-Warning "Could not restore $name. Backup files remain in $backup. $($_.Exception.Message)"
            }
        }
        # Keep the pending record if the payload is still a mixture of both releases.
        if ($payloadRestored -and $deployed.Contains($record)) {
            try {
                if ($retired.Contains($record)) {
                    [IO.File]::Replace((Join-Path $backup $record), $installedRecord, [System.Management.Automation.Language.NullString]::Value)
                } else {
                    [IO.File]::Delete($installedRecord)
                }
            } catch {
                $cleanupStage = $false
                Write-Warning "Could not restore the installation record. Backup files remain in $backup. $($_.Exception.Message)"
            }
        }
        if ($previousWinE.Enabled -and ($winEPauseAttempted -or $winEChangeAttempted)) {
            try {
                Restore-InstalledWinE $executable ($previousWinE.CanControl -and $cleanupStage)
            } catch {
                Write-Warning "Could not restore the previous BetterExplorer Win+E setting. $($_.Exception.Message)"
            }
        }
        throw $failure
    } finally {
        if ($cleanupStage) { Remove-PayloadStage $stage }
        if ($completed -or $cleanupStage) { Remove-PayloadStage $backup }
        if ($shortcutStage -and [IO.File]::Exists($shortcutStage)) { [IO.File]::Delete($shortcutStage) }
    }

    if (-not $TestRoot -and $enableWinE) {
        try {
            $logonCommand = if ($WinE -eq 'BetterExplorer') { '--win-e-logon' }
                else { '--win-e-logon-upgrade' }
            $null = Invoke-WinEControl $executable $logonCommand
        } catch {
            Write-Warning 'Could not register the Win+E sign-in task. Open BetterExplorer Settings and select BetterExplorer to retry.'
        }
    }
    Write-Host "Installed BetterExplorer $($bundle.version) in $($paths.Application)."
}

$paths = Get-InstallLocations $TestRoot
$bundle = Read-PayloadManifest -Directory $PSScriptRoot -Name 'bundle-manifest.json'
$lockRoot = if ($TestRoot) { $paths.Programs }

if ($QueryOptions) {
    Invoke-InstallLock -TestRoot $lockRoot -Action {
        $installedExecutable = Join-Path $paths.Application 'BetterExplorer.exe'
        $bundleExecutable = Join-Path $PSScriptRoot 'BetterExplorer.exe'
        $installed = Read-InstalledPayload $paths.Application
        $winEState = if (-not $TestRoot -and (Test-OtherWinERegistration $installedExecutable)) { 'other' }
            elseif ((Get-InstalledWinEState $installedExecutable $installed $TestRoot).Enabled) { 'enabled' }
            else { 'available' }
        $folderState = Invoke-FolderManagerControl $bundleExecutable $installedExecutable '--folder-manager-state' $lockRoot
        $shortcutState = if ($installed -and (Get-InstalledShortcutHash $paths.Shortcut $installed.shortcut_sha256)) { 'installed' }
            elseif (Test-Path -LiteralPath $paths.Shortcut) { 'other' }
            else { 'available' }
        Write-Output $winEState, $folderState, $shortcutState
    }
    return
}

$addShortcut = $StartMenuShortcut.IsPresent
Invoke-InstallLock $install -TestRoot $lockRoot
