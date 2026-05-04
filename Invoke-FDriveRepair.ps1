[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z]:?$')]
    [string] $DriveLetter = 'F',

    [string] $ReportDirectory = (Join-Path $env:TEMP 'FixDrivesProgReports'),

    [switch] $WhatIfPlan,

    [switch] $FreeOrphanedChains,

    [switch] $ReleaseDriveUsers
)

$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot 'src\FixDrivesProg.psm1'
Import-Module $modulePath -Force

Invoke-DriveRepairApp -DriveLetter $DriveLetter -ReportDirectory $ReportDirectory -WhatIfPlan:$WhatIfPlan -FreeOrphanedChains:$FreeOrphanedChains -ReleaseDriveUsers:$ReleaseDriveUsers
