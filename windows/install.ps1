# keyboard-like-mac for Windows: opens the graphical installer.
#   irm https://raw.githubusercontent.com/AnVa/keyboard-like-mac/main/windows/install.ps1 | iex
# Run from a checkout (.\install.ps1), it uses the files next to it.
# Everything runs inside a script block: with "irm | iex" nothing is left in,
# or closes, your PowerShell window.

& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'    # makes downloads much faster
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    # Keep $files in step with the files the installer copies (CopyFiles in
    # lib\setup.ahk) and with what it includes.
    # CI reads $ahkVersion and $ahkSha256 from this file with a regular
    # expression (.github/workflows/tests.yml): keep both lines as they are,
    # in single quotes.
    $base = 'https://raw.githubusercontent.com/AnVa/keyboard-like-mac/main/windows'
    $files = 'keyboard-like-mac.ahk', 'installer.ahk', 'lib/common.ahk',
        'lib/keys.ahk', 'lib/layout.ahk', 'lib/keytest.ahk', 'lib/setup.ahk', 'lib/keymap.ahk', 'icon.ico'
    $ahkVersion = '2.0.35'
    $ahkSha256 = 'd7f5b40cfadcdab20cf3f1534d0a27bc7cc1a269731e4c4dad8525ca018f1e45'

    if (-not [Environment]::Is64BitOperatingSystem) {
        throw 'keyboard-like-mac needs 64-bit Windows.'
    }

    # A new folder each time, so nothing left there earlier gets run.
    $work = Join-Path $env:TEMP "keyboard-like-mac-$([guid]::NewGuid())"
    $null = New-Item -ItemType Directory -Force "$work\lib"

    # $PSScriptRoot is empty when the script comes from "irm | iex".
    if ($PSScriptRoot -and (Test-Path "$PSScriptRoot\installer.ahk")) {
        $source = $PSScriptRoot
    } else {
        Write-Host 'Downloading keyboard-like-mac...'
        foreach ($file in $files) {
            Invoke-WebRequest "$base/$file" -OutFile "$work\$file" -UseBasicParsing
        }
        $source = $work
    }

    # An AutoHotkey v2 that is here already: our own copy, or a normal install.
    $ahk = @(
        "$env:ProgramW6432\keyboard-like-mac\AutoHotkey64.exe"
        "$env:ProgramW6432\AutoHotkey\v2\AutoHotkey64.exe"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1

    if (-not $ahk) {
        # The portable version: the installer copies it into the program folder.
        Write-Host "Downloading AutoHotkey $ahkVersion..."
        $zip = "$work\AutoHotkey.zip"
        $url = "https://github.com/AutoHotkey/AutoHotkey/releases/download/v$ahkVersion/AutoHotkey_$ahkVersion.zip"
        Invoke-WebRequest $url -OutFile $zip -UseBasicParsing
        if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $ahkSha256) {
            throw 'The AutoHotkey download does not match its checksum.'
        }
        Expand-Archive $zip -DestinationPath "$work\ahk"
        $ahk = "$work\ahk\AutoHotkey64.exe"
    }

    Write-Host 'Opening the installer...'
    # The installer asks for administrator rights itself. This script ends
    # here; the temporary folder stays, as the installer runs from it.
    Start-Process $ahk -ArgumentList "`"$source\installer.ahk`""
}
