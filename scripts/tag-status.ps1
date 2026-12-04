<#
.SYNOPSIS
  Exit 0: this machine is on the adopted tag. 11: on a newer candidate. 4: on an older tag (git pull).
#>
param([Parameter(Mandatory)][string]$Engine)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$Engine = Resolve-EngineName $Engine
$t = Get-TagRelation $Engine
if ($t.Relation -eq 'same') { exit 0 }
$null = Test-TagAligned $Engine
if ($t.Relation -eq 'candidate') { exit 11 }
exit 4
