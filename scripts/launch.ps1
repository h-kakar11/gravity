<#
.SYNOPSIS
  One-click launcher behind Gravity.cmd: builds whatever is missing or out of date, then opens Gravity.

.DESCRIPTION
  Each stage is skipped when its output is newer than its inputs, so a normal launch just starts the app.
  Stages: vcpkg -> C++ core (mediatool-core.exe) -> Python downloader venv -> frontend + Tauri shell.
  The first run builds everything (10-20 minutes) and then adds Gravity shortcuts to the Desktop and Start menu;
  right-click the Start menu one and choose "Pin to taskbar". After a `git pull`, launching again rebuilds
  whatever changed. Pass -Shortcuts to recreate the shortcuts (e.g. after moving the folder).

  Toolchain: see docs/development.md. Nothing is installed for you; a missing tool is named with its winget command.
#>
[CmdletBinding()]
param([switch]$Shortcuts)

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
Set-Location $root

function Newest([string[]]$Paths) {
    $t = [datetime]::MinValue
    foreach ($p in $Paths) {
        if (-not (Test-Path $p)) { continue }
        $item = Get-Item $p
        $files = if ($item.PSIsContainer) { Get-ChildItem $p -Recurse -File -ErrorAction SilentlyContinue } else { @($item) }
        foreach ($f in $files) { if ($f.LastWriteTime -gt $t) { $t = $f.LastWriteTime } }
    }
    $t
}
function Stale([string]$Output, [string[]]$Inputs) {
    -not (Test-Path $Output) -or (Newest $Inputs) -gt (Get-Item $Output).LastWriteTime
}
function Run([string]$Exe, [string[]]$Arguments, [string]$Dir = $root) {
    Push-Location $Dir
    try {
        & $Exe @Arguments
        if ($LASTEXITCODE -ne 0) { throw "'$Exe $($Arguments -join ' ')' failed (exit code $LASTEXITCODE)." }
    } finally { Pop-Location }
}

try {
    # Tools installed by winget since this shell started are in the registry PATH but not in ours.
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')

    $tools = [ordered]@{
        git    = 'winget install Git.Git'
        node   = 'winget install OpenJS.NodeJS.LTS'
        python = 'winget install Python.Python.3.13'
        cmake  = 'winget install Kitware.CMake'
        ninja  = 'winget install Ninja-build.Ninja'
        'g++'  = 'winget install BrechtSanders.WinLibs.POSIX.UCRT'
        cargo  = 'winget install Rustlang.Rustup, then: rustup toolchain install stable-x86_64-pc-windows-gnu; rustup default stable-x86_64-pc-windows-gnu'
    }
    $missing = $tools.Keys | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) }
    if ($missing) {
        Write-Host "Gravity can't build yet. Missing: $($missing -join ', ')`n" -ForegroundColor Yellow
        foreach ($m in $missing) { Write-Host "  $m  ->  $($tools[$m])" }
        Write-Host "`nInstall them (details in docs/development.md), then launch Gravity again."
        throw 'Missing build tools.'
    }

    # vcpkg (gitignored, so a fresh clone has none)
    $vcpkg = Join-Path $root 'third_party\vcpkg'
    if (-not (Test-Path (Join-Path $vcpkg 'vcpkg.exe'))) {
        Write-Host 'Setting up vcpkg (first run)...'
        if (-not (Test-Path (Join-Path $vcpkg 'bootstrap-vcpkg.bat'))) { Run git @('clone', 'https://github.com/microsoft/vcpkg.git', $vcpkg) }
        Run cmd @('/c', 'bootstrap-vcpkg.bat', '-disableMetrics') $vcpkg
    }

    # C++ core
    $buildDir = Join-Path $root 'build\windows-mingw-release'
    $core = Join-Path $buildDir 'app\core\mediatool-core.exe'
    if (Stale $core @('CMakeLists.txt', 'CMakePresets.json', 'vcpkg.json', 'core', 'engines', 'app\core')) {
        Write-Host 'Building the C++ core (first run takes a few minutes)...'
        if (-not (Test-Path (Join-Path $buildDir 'CMakeCache.txt'))) { Run cmake @('--preset', 'windows-mingw-release') }
        Run cmake @('--build', '--preset', 'windows-mingw-release')
    }

    # Python downloader venv
    $venvPython = Join-Path $root 'python\downloader\.venv\Scripts\python.exe'
    $requirements = Join-Path $root 'python\downloader\requirements.txt'
    $venvStamp = Join-Path $root 'python\downloader\.venv\.requirements-installed'
    if (-not (Test-Path $venvPython)) {
        Write-Host 'Creating the downloader Python environment...'
        Run python @('-m', 'venv', 'python\downloader\.venv')
    }
    if (Stale $venvStamp @($requirements)) {
        Run $venvPython @('-m', 'pip', 'install', '--disable-pip-version-check', '-r', $requirements)
        New-Item -ItemType File -Force $venvStamp | Out-Null
    }

    # Frontend + Tauri shell
    foreach ($dir in 'app\frontend', 'app\desktop') {
        $stamp = Join-Path $root "$dir\node_modules\.package-lock.json"
        if (Stale $stamp @((Join-Path $root "$dir\package-lock.json"))) {
            Write-Host "Installing $dir dependencies..."
            Run npm @('install', '--no-audit', '--no-fund') (Join-Path $root $dir)
            if (Test-Path $stamp) { (Get-Item $stamp).LastWriteTime = Get-Date }  # npm leaves it alone when nothing changed
        }
    }
    $app = Join-Path $root 'app\desktop\src-tauri\target\release\gravity-desktop.exe'
    $appInputs = @('app\frontend\src', 'app\frontend\index.html', 'app\frontend\package.json', 'app\frontend\vite.config.ts',
                   'app\desktop\src-tauri\src', 'app\desktop\src-tauri\Cargo.toml', 'app\desktop\src-tauri\tauri.conf.json',
                   'app\desktop\src-tauri\capabilities', 'app\desktop\src-tauri\icons')
    if (Stale $app $appInputs) {
        Write-Host 'Building the Gravity app (first run takes several minutes)...'
        Run npm @('run', 'tauri', 'build', '--', '--no-bundle') (Join-Path $root 'app\desktop')
    }
    if (-not (Test-Path $app)) { throw "Build finished but '$app' is missing." }

    # Shortcuts (Desktop + Start menu), created once the build works
    $startMenu = Join-Path ([Environment]::GetFolderPath('Programs')) 'Gravity.lnk'
    if ($Shortcuts -or -not (Test-Path $startMenu)) {
        $sh = New-Object -ComObject WScript.Shell
        foreach ($link in $startMenu, (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Gravity.lnk')) {
            $s = $sh.CreateShortcut($link)
            $s.TargetPath = (Get-Command powershell.exe).Source
            $s.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -File `"$PSCommandPath`""
            $s.WorkingDirectory = $root
            $s.IconLocation = Join-Path $root 'app\desktop\src-tauri\icons\icon.ico'
            $s.WindowStyle = 7
            $s.Description = 'Gravity media downloader, converter and compressor'
            $s.Save()
        }
        Write-Host 'Added a Gravity shortcut to the Start menu and Desktop. Press Win, type Gravity, right-click it, Pin to taskbar.'
    }

    Write-Host 'Starting Gravity...'
    $env:MEDIATOOL_CORE_PATH = $core
    $env:MEDIATOOL_PYTHON_PATH = $venvPython
    $env:MEDIATOOL_DOWNLOADER_SCRIPT = Join-Path $root 'python\downloader\downloader.py'
    Start-Process -FilePath $app -WorkingDirectory $root
}
catch {
    Write-Host "`n$($_.Exception.Message)" -ForegroundColor Red
    Read-Host 'Press Enter to close'
    exit 1
}
