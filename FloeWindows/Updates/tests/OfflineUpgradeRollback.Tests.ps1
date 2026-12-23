#requires -Version 7
[CmdletBinding()]
param([string]$Python = "python")
$ErrorActionPreference = "Stop"
& $Python "$PSScriptRoot/../../Qualification/ota.py"
if ($LASTEXITCODE) { throw "Offline upgrade, rollback or integrity test failed." }
