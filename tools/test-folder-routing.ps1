param([Parameter(Mandatory = $true)][string] $Executable)

$ErrorActionPreference = 'Stop'
$exe = (Resolve-Path -LiteralPath $Executable).Path
$program = [IO.Path]::GetFileName($exe)

function Invoke-FolderControl([string] $Command, [int] $Expected = 0) {
    $process = Start-Process -FilePath $exe -ArgumentList $Command -WindowStyle Hidden -PassThru
    try {
        if (-not $process.WaitForExit(6000)) {
            $process.Kill()
            throw "$Command timed out."
        }
        if ($process.ExitCode -ne $Expected) {
            throw "$Command returned $($process.ExitCode). Expected $Expected. Run this check in a clean Windows test account."
        }
    } finally {
        $process.Dispose()
    }
}

function Find-BetterExplorer([string] $Folder) {
    Get-CimInstance Win32_Process -Filter "Name = '$program'" | Where-Object {
        $_.ExecutablePath -ieq $exe -and $_.CommandLine -like "*$Folder*"
    } | ForEach-Object {
        $process = Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue
        if ($process -and $process.MainWindowHandle -ne [IntPtr]::Zero) { $process }
    }
}

function Find-FileExplorer([string] $Folder) {
    foreach ($window in $shell.Windows()) {
        try {
            if ([IO.Path]::GetFileName($window.FullName) -ieq 'explorer.exe' -and
                $window.LocationURL -and ([uri] $window.LocationURL).LocalPath -ieq $Folder) {
                $window
            }
        } catch { }
    }
}

function Wait-ForWindow([scriptblock] $Find, [string] $Action) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $windows = @(& $Find)
        if ($windows.Count) {
            Write-Host "$Action opened the expected window in $($timer.ElapsedMilliseconds) ms."
            return $windows[0]
        }
        Start-Sleep -Milliseconds 50
    } while ($timer.ElapsedMilliseconds -lt 10000)
    throw "$Action did not open the expected window."
}

Invoke-FolderControl '--folder-manager-state' 2
$root = Join-Path ([IO.Path]::GetTempPath()) ('BetterExplorer-folder-routing-' + [guid]::NewGuid())
$folders = @('default', 'open', 'explore', 'native', 'restored') | ForEach-Object { Join-Path $root $_ }
$shell = New-Object -ComObject Shell.Application
try {
    foreach ($folder in $folders) { $null = [IO.Directory]::CreateDirectory($folder) }
    Invoke-FolderControl '--folder-manager-on'
    Invoke-FolderControl '--folder-manager-state'
    foreach ($index in 0..2) {
        $folder = $folders[$index]
        $verb = @('', 'open', 'explore')[$index]
        $shell.ShellExecute($folder, '', '', $verb, 1)
        $process = Wait-ForWindow { Find-BetterExplorer $folder } "Shell verb '$([IO.Path]::GetFileName($folder))'"
        $null = $process.CloseMainWindow()
    }

    Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('"' + $folders[3] + '"')
    $window = Wait-ForWindow { Find-FileExplorer $folders[3] } 'Direct File Explorer launch'
    $window.Quit()

    Invoke-FolderControl '--folder-manager-off'
    Invoke-FolderControl '--folder-manager-state' 2
    $shell.ShellExecute($folders[4], '', '', 'open', 1)
    $window = Wait-ForWindow { Find-FileExplorer $folders[4] } 'Shell open after restoring the native handler'
    $window.Quit()
} finally {
    try {
        Invoke-FolderControl '--folder-manager-off'
    } finally {
        foreach ($folder in $folders) {
            Find-BetterExplorer $folder | ForEach-Object { $null = $_.CloseMainWindow() }
            Find-FileExplorer $folder | ForEach-Object { $_.Quit() }
            if ([IO.Directory]::Exists($folder)) { [IO.Directory]::Delete($folder) }
        }
        if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root) }
    }
}
