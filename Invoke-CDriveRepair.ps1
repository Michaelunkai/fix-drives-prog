[CmdletBinding()]
param(
    [string] $ReportDirectory = (Join-Path $env:TEMP 'FixDrivesProgReports'),

    [switch] $WhatIfPlan,

    [switch] $NoReleaseDriveUsers
)

$ErrorActionPreference = 'Stop'

function Enable-OnlineScanService {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Name
    )

    $service = Get-CimInstance Win32_Service -Filter ("Name='{0}'" -f $Name) -ErrorAction Stop
    if ($service.StartMode -eq 'Disabled') {
        Write-Host "Enabling $($service.DisplayName) service for NTFS online scan."
        Set-Service -Name $Name -StartupType Manual
    }

    $current = Get-Service -Name $Name -ErrorAction Stop
    if ($current.Status -ne 'Running') {
        Write-Host "Starting $($current.DisplayName) service for NTFS online scan."
        Start-Service -Name $Name -ErrorAction Stop
    }
}

Enable-OnlineScanService -Name 'VSS'
Enable-OnlineScanService -Name 'swprv'

$fDriveRunner = Join-Path $PSScriptRoot 'Invoke-FDriveRepair.ps1'
$parameters = @{
    DriveLetter     = 'C'
    ReportDirectory = $ReportDirectory
}

if ($WhatIfPlan) { $parameters.WhatIfPlan = $true }
if ($NoReleaseDriveUsers) { $parameters.NoReleaseDriveUsers = $true }

& $fDriveRunner @parameters
exit $LASTEXITCODE
