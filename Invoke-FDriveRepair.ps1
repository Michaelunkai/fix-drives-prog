[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z]:?$')]
    [string] $DriveLetter = 'F',

    [string] $ReportDirectory = (Join-Path $env:TEMP 'FixDrivesProgReports'),

    [switch] $WhatIfPlan,

    [switch] $FreeOrphanedChains,

    [switch] $ReleaseDriveUsers,

    [switch] $NoReleaseDriveUsers
)

$ErrorActionPreference = 'Stop'

if ($env:FIXDRIVESPROG_RELOCATED -ne '1') {
    $runtimeRoot = Join-Path $env:TEMP 'FixDrivesProgRuntime'
    $runtime = Join-Path $runtimeRoot (Get-Date -Format 'yyyyMMdd-HHmmss')
    New-Item -ItemType Directory -Path $runtime -Force | Out-Null
    Copy-Item -LiteralPath $PSCommandPath -Destination $runtime -Force
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'src') -Destination $runtime -Recurse -Force

    $childScript = Join-Path $runtime 'Invoke-FDriveRepair.ps1'
    $childArguments = @(
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        $childScript,
        '-DriveLetter',
        $DriveLetter,
        '-ReportDirectory',
        $ReportDirectory
    )

    if ($WhatIfPlan) { $childArguments += '-WhatIfPlan' }
    if ($FreeOrphanedChains) { $childArguments += '-FreeOrphanedChains' }
    if ($ReleaseDriveUsers) { $childArguments += '-ReleaseDriveUsers' }
    if ($NoReleaseDriveUsers) { $childArguments += '-NoReleaseDriveUsers' }

    Write-Host "Self-relocating runtime to $runtime so the app does not hold $DriveLetter on the target drive."
    $previousMarker = $env:FIXDRIVESPROG_RELOCATED
    try {
        $env:FIXDRIVESPROG_RELOCATED = '1'
        & powershell.exe @childArguments
        exit $LASTEXITCODE
    }
    finally {
        $env:FIXDRIVESPROG_RELOCATED = $previousMarker
    }
}

$modulePath = Join-Path $PSScriptRoot 'src\FixDrivesProg.psm1'
Import-Module $modulePath -Force

Invoke-DriveRepairApp -DriveLetter $DriveLetter -ReportDirectory $ReportDirectory -WhatIfPlan:$WhatIfPlan -FreeOrphanedChains:$FreeOrphanedChains -ReleaseDriveUsers:$ReleaseDriveUsers -NoReleaseDriveUsers:$NoReleaseDriveUsers
