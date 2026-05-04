[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repoRoot 'src\FixDrivesProg.psm1') -Force

$script:Passed = 0
$script:Failed = 0

function Assert-True {
    param(
        [bool] $Condition,
        [string] $Message
    )

    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param(
        $Expected,
        $Actual,
        [string] $Message
    )

    if ($Expected -ne $Actual) {
        throw "$Message Expected '$Expected', got '$Actual'."
    }
}

function It {
    param(
        [string] $Name,
        [scriptblock] $Body
    )

    try {
        & $Body
        $script:Passed += 1
        Write-Host "[PASS] $Name"
    }
    catch {
        $script:Failed += 1
        Write-Host "[FAIL] $Name"
        Write-Host "       $($_.Exception.Message)"
    }
}

It 'normalizes drive letters' {
    Assert-Equal 'F' (ConvertTo-NormalizedDriveLetter -DriveLetter 'f:') 'Drive normalization failed.'
}

It 'uses NTFS online scan without dismount flags' {
    $plan = Get-ChkdskRepairPlan -DriveLetter F -FileSystem NTFS
    Assert-True ($plan.Arguments -contains '/scan') 'NTFS plan must use /scan.'
    Assert-True ($plan.Arguments -contains '/perf') 'NTFS plan must use /perf for speed.'
    Assert-True ($plan.Arguments -notcontains '/x') 'Plan must never force dismount.'
    Assert-True ($plan.Arguments -notcontains '/spotfix') 'Plan must not run offline spotfix.'
    Assert-Equal $false $plan.AllowsDismount 'Plan should forbid dismount.'
}

It 'uses exFAT fix without mutually exclusive markclean or forced dismount' {
    $plan = Get-ChkdskRepairPlan -DriveLetter F -FileSystem exFAT
    Assert-Equal 1 @($plan.ScanArguments).Count 'exFAT scan should be read-only drive scan.'
    Assert-True ($plan.Arguments -contains '/f') 'exFAT plan must use /f.'
    Assert-True ($plan.Arguments -notcontains '/markclean') 'exFAT repair must not combine mutually exclusive /f and /markclean.'
    Assert-True ($plan.Arguments -notcontains '/x') 'Plan must never force dismount.'
    Assert-True ($plan.Arguments -notcontains '/offlinescanandfix') 'Plan must not run offline repair.'
    Assert-Equal $true $plan.PreservesLostChains 'Default exFAT plan should preserve lost chains.'
}

It 'supports explicit fast orphan-chain freeing without changing dismount policy' {
    $plan = Get-ChkdskRepairPlan -DriveLetter F -FileSystem exFAT -FreeOrphanedChains
    Assert-True ($plan.Arguments -contains '/freeorphanedchains') 'Fast plan should include /freeorphanedchains.'
    Assert-Equal $false $plan.PreservesLostChains 'Fast plan should report that chains are not preserved.'
    Assert-Equal $false $plan.AllowsDismount 'Fast plan still must forbid dismount.'
}

It 'C drive wrapper delegates to the shared runner with DriveLetter C' {
    $wrapperPath = Join-Path $repoRoot 'Invoke-CDriveRepair.ps1'
    Assert-True (Test-Path -LiteralPath $wrapperPath) 'C drive wrapper should exist.'
    $wrapper = Get-Content -Raw -LiteralPath $wrapperPath
    Assert-True ($wrapper -match 'Invoke-FDriveRepair\.ps1') 'C drive wrapper should reuse the shared runner.'
    Assert-True ($wrapper -match "DriveLetter\s*=\s*'C'") 'C drive wrapper should target DriveLetter C.'
    Assert-True ($wrapper -match "Enable-OnlineScanService -Name 'VSS'") 'C drive wrapper should enable VSS before scan.'
    Assert-True ($wrapper -match "Enable-OnlineScanService -Name 'swprv'") 'C drive wrapper should enable swprv before scan.'
}

It 'auto-refuses dismount prompts' {
    $answered = @{}
    $answer = Get-AutoAnswerForBuffer -OutputBuffer 'Would you like to force a dismount on this volume? (Y/N)' -AlreadyAnswered $answered
    Assert-Equal 'N' $answer.Text 'Dismount prompt must be refused.'
}

It 'auto-refuses offline scheduling prompts' {
    $answered = @{}
    $answer = Get-AutoAnswerForBuffer -OutputBuffer 'next time the system restarts? (Y/N)' -AlreadyAnswered $answered
    Assert-Equal 'N' $answer.Text 'Offline schedule prompt must be refused.'
}

It 'auto-preserves lost chains by converting them to files' {
    $answered = @{}
    $answer = Get-AutoAnswerForBuffer -OutputBuffer 'Convert lost chains to files (Y/N)?' -AlreadyAnswered $answered
    Assert-Equal 'Y' $answer.Text 'Lost-chain prompt should preserve recoverable data.'
}

It 'extracts restart arguments from a quoted command line' {
    $restart = Get-RestartCommandFromProcessInfo -ExecutablePath 'C:\Program Files\AutoHotkey\v2\AutoHotkey64.exe' -CommandLine '"C:\Program Files\AutoHotkey\v2\AutoHotkey64.exe" "F:\study\Platforms\windows\autohotkey\mymainahk\current.ahk"'
    Assert-Equal 'C:\Program Files\AutoHotkey\v2\AutoHotkey64.exe' $restart.FilePath 'Restart executable mismatch.'
    Assert-Equal '"F:\study\Platforms\windows\autohotkey\mymainahk\current.ahk"' $restart.ArgumentList 'Restart arguments mismatch.'
}

It 'parses Sysinternals handle output' {
    $sample = 'powershell.exe     pid: 12780  type: File            58: F:\Downloads\'
    $handles = Convert-HandleOutput -Output $sample
    Assert-Equal 1 @($handles).Count 'Handle output count mismatch.'
    Assert-Equal 'powershell.exe' $handles[0].Name 'Handle process name mismatch.'
    Assert-Equal 12780 $handles[0].Pid 'Handle PID mismatch.'
    Assert-Equal 'F:\Downloads\' $handles[0].Path 'Handle path mismatch.'
}

It 'parses clean chkdsk output' {
    $summary = Convert-ChkdskOutputToSummary -Output 'Windows has scanned the file system and found no problems. No further action is required.' -ExitCode 0
    Assert-Equal 'Clean' $summary.Status 'Clean output should parse as Clean.'
    Assert-Equal 1 @($summary.CleanLines).Count 'Clean line count mismatch.'
}

It 'parses fixed chkdsk output' {
    $summary = Convert-ChkdskOutputToSummary -Output 'Windows has made corrections to the file system.' -ExitCode 0
    Assert-Equal 'Fixed' $summary.Status 'Fix output should parse as Fixed.'
    Assert-Equal 1 @($summary.FixedLines).Count 'Fixed line count mismatch.'
}

It 'does not treat zero recovered files as a fix' {
    $summary = Convert-ChkdskOutputToSummary -Output "0 unindexed files recovered to lost and found.`r`nWindows has scanned the file system and found no problems.`r`nNo further action is required." -ExitCode 0
    Assert-Equal 'Clean' $summary.Status 'Zero recovered files should not be reported as a fix.'
    Assert-Equal 0 @($summary.FixedLines).Count 'Zero recovered files should not appear in fixed lines.'
}

It 'parses found corruption from read-only chkdsk output' {
    $summary = Convert-ChkdskOutputToSummary -Output 'Corruption was found while examining the volume bitmap.' -ExitCode 1
    Assert-Equal 'NeedsAttention' $summary.Status 'Read-only corruption output should need attention because exit code is non-zero.'
    Assert-Equal 1 @($summary.FoundLines).Count 'Found line count mismatch.'
}

It 'splits carriage-return progress from corruption lines' {
    $summary = Convert-ChkdskOutputToSummary -Output "41 percent completed...`rCorruption was found while examining the volume bitmap." -ExitCode 1
    Assert-Equal 1 @($summary.FoundLines).Count 'Carriage-return progress should not merge into the corruption line.'
    Assert-Equal 'Corruption was found while examining the volume bitmap.' $summary.FoundLines[0] 'Corruption line should be clean.'
}

It 'parses no-dismount blocked output as needs attention' {
    $summary = Convert-ChkdskOutputToSummary -Output 'Cannot lock current drive. Chkdsk cannot continue.' -ExitCode 1 -AutoAnswers @([pscustomobject]@{ Text = 'N'; Reason = 'dismount forbidden by request' })
    Assert-Equal 'NeedsAttention' $summary.Status 'Blocked output should need attention.'
    Assert-Equal $true $summary.DismountRefused 'Dismount refusal should be detected.'
}

It 'parses final clean verification output' {
    $summary = Convert-ChkdskOutputToSummary -Output 'Windows has scanned the file system and found no problems. No further action is required.' -ExitCode 0
    Assert-Equal 'Clean' $summary.Status 'Clean verification output should parse as Clean.'
}

if ($script:Failed -gt 0) {
    throw "$script:Failed test(s) failed; $script:Passed passed."
}

Write-Host "All tests passed: $script:Passed"
