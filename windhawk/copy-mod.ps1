# Copy the single-file mod for pasting into Windhawk's local editor.
$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot 'winguard-taskbar-net.wh.cpp'
Set-Clipboard -Value ([IO.File]::ReadAllText($source, [Text.Encoding]::UTF8))
Write-Host 'Mod source copied. Paste it into a new local Windhawk mod, compile and enable.'
