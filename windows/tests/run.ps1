# Run the layout tests. No administrator rights, the keyboard is not touched.
#   windows\tests\run.ps1 [-AutoHotkey path\to\AutoHotkey64.exe]
param([string]$AutoHotkey = $env:AHK_EXE)

$ErrorActionPreference = 'Stop'
if (-not $AutoHotkey) {
    $AutoHotkey = @(
        "$env:ProgramW6432\keyboard-like-mac\AutoHotkey64.exe"
        "$env:ProgramW6432\AutoHotkey\v2\AutoHotkey64.exe"
        "$env:LOCALAPPDATA\Programs\AutoHotkey\v2\AutoHotkey64.exe"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $AutoHotkey) { throw 'AutoHotkey v2 not found; pass -AutoHotkey or set AHK_EXE.' }

# AutoHotkey is a GUI program, so both outputs go to files: errors
# (/ErrorStdOut sends them to stderr) and the report.
$report = New-TemporaryFile
$errors = New-TemporaryFile
$process = Start-Process $AutoHotkey -PassThru -NoNewWindow -RedirectStandardError $errors `
    -ArgumentList '/ErrorStdOut', "`"$PSScriptRoot\run.ahk`"", "`"$report`""
$null = $process.Handle    # keeps ExitCode available
if (-not $process.WaitForExit(30000)) {
    $process.Kill()
    throw 'The tests hang (is AutoHotkey showing a dialog?).'
}
Get-Content $errors, $report
Remove-Item $errors, $report
exit $process.ExitCode
