Set-StrictMode -Version 2.0

function ConvertTo-NormalizedDriveLetter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z]:?$')]
        [string] $DriveLetter
    )

    return $DriveLetter.TrimEnd(':').ToUpperInvariant()
}

function Test-RunningAsAdministrator {
    [CmdletBinding()]
    param()

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal] $identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-VolumeSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DriveLetter
    )

    $normalizedDrive = ConvertTo-NormalizedDriveLetter -DriveLetter $DriveLetter
    $volume = Get-Volume -DriveLetter $normalizedDrive -ErrorAction Stop
    $logicalDisk = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='{0}:'" -f $normalizedDrive) -ErrorAction Stop

    [pscustomobject]@{
        DriveLetter       = $normalizedDrive
        FileSystem        = [string] $volume.FileSystem
        FileSystemLabel   = [string] $volume.FileSystemLabel
        HealthStatus      = [string] $volume.HealthStatus
        OperationalStatus = ($volume.OperationalStatus -join ', ')
        Size              = [int64] $volume.Size
        SizeRemaining     = [int64] $volume.SizeRemaining
        DriveType         = [int] $logicalDisk.DriveType
        FreeSpace         = [int64] $logicalDisk.FreeSpace
        CapturedAt        = (Get-Date).ToString('o')
    }
}

function Get-ChkdskRepairPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DriveLetter,

        [Parameter(Mandatory = $true)]
        [string] $FileSystem,

        [switch] $FreeOrphanedChains
    )

    $normalizedDrive = ConvertTo-NormalizedDriveLetter -DriveLetter $DriveLetter
    $fileSystemUpper = $FileSystem.ToUpperInvariant()

    if ($fileSystemUpper -eq 'NTFS') {
        return [pscustomobject]@{
            Tool                  = 'chkdsk.exe'
            ScanArguments         = @(("{0}:" -f $normalizedDrive), '/scan', '/perf')
            Arguments             = @(("{0}:" -f $normalizedDrive), '/scan', '/perf')
            Strategy              = 'NTFS online scan and online-capable repair'
            AllowsDismount        = $false
            RefusesOfflinePrompts = $true
            PreservesLostChains   = $true
        }
    }

    if ($fileSystemUpper -in @('FAT', 'FAT32', 'EXFAT')) {
        $arguments = @(("{0}:" -f $normalizedDrive), '/f')
        $preservesLostChains = $true

        if ($FreeOrphanedChains) {
            $arguments += '/freeorphanedchains'
            $preservesLostChains = $false
        }

        return [pscustomobject]@{
            Tool                  = 'chkdsk.exe'
            ScanArguments         = @(("{0}:" -f $normalizedDrive))
            Arguments             = $arguments
            Strategy              = "$fileSystemUpper locked-volume repair without forced dismount"
            AllowsDismount        = $false
            RefusesOfflinePrompts = $true
            PreservesLostChains   = $preservesLostChains
        }
    }

    throw "Unsupported filesystem '$FileSystem' on drive $normalizedDrive. Supported no-dismount strategies: NTFS, FAT, FAT32, exFAT."
}

function New-RepairReportPaths {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $ReportDirectory,

        [Parameter(Mandatory = $true)]
        [string] $DriveLetter
    )

    $normalizedDrive = ConvertTo-NormalizedDriveLetter -DriveLetter $DriveLetter
    New-Item -ItemType Directory -Path $ReportDirectory -Force | Out-Null

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    [pscustomobject]@{
        Text = Join-Path $ReportDirectory ("FixDrivesProg-{0}-{1}.log" -f $normalizedDrive, $stamp)
        Json = Join-Path $ReportDirectory ("FixDrivesProg-{0}-{1}.json" -f $normalizedDrive, $stamp)
    }
}

function Get-CurrentProcessAncestry {
    [CmdletBinding()]
    param()

    $ids = [System.Collections.Generic.List[int]]::new()
    $nextProcessId = $PID

    while ($nextProcessId -and -not $ids.Contains([int] $nextProcessId)) {
        $ids.Add([int] $nextProcessId)
        $process = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $nextProcessId) -ErrorAction SilentlyContinue
        if ($null -eq $process -or -not $process.ParentProcessId) {
            break
        }

        $nextProcessId = [int] $process.ParentProcessId
    }

    return @($ids.ToArray())
}

function Get-RestartCommandFromProcessInfo {
    [CmdletBinding()]
    param(
        [string] $ExecutablePath,
        [string] $CommandLine
    )

    if ([string]::IsNullOrWhiteSpace($ExecutablePath) -or -not (Test-Path -LiteralPath $ExecutablePath)) {
        return $null
    }

    $arguments = ''
    $trimmedCommandLine = [string] $CommandLine
    $trimmedCommandLine = $trimmedCommandLine.Trim()

    if ($trimmedCommandLine.StartsWith('"')) {
        $closingQuote = $trimmedCommandLine.IndexOf('"', 1)
        if ($closingQuote -ge 0 -and $trimmedCommandLine.Length -gt ($closingQuote + 1)) {
            $arguments = $trimmedCommandLine.Substring($closingQuote + 1).Trim()
        }
    }
    elseif ($trimmedCommandLine.Length -gt $ExecutablePath.Length -and $trimmedCommandLine.StartsWith($ExecutablePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        $arguments = $trimmedCommandLine.Substring($ExecutablePath.Length).Trim()
    }

    [pscustomobject]@{
        FilePath     = $ExecutablePath
        ArgumentList = $arguments
    }
}

function Get-DriveReferencingProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DriveLetter
    )

    $normalizedDrive = ConvertTo-NormalizedDriveLetter -DriveLetter $DriveLetter
    $driveRoot = "{0}:\" -f $normalizedDrive
    $driveRootPattern = [regex]::Escape($driveRoot)
    $safeProcessNamesToIgnore = @(
        'System',
        'Idle',
        'Registry',
        'smss.exe',
        'csrss.exe',
        'wininit.exe',
        'winlogon.exe',
        'services.exe',
        'lsass.exe',
        'svchost.exe',
        'fontdrvhost.exe',
        'dwm.exe',
        'explorer.exe',
        'chkdsk.exe'
    )
    $currentTree = @(Get-CurrentProcessAncestry)

    Get-CimInstance Win32_Process | Where-Object {
        $processId = [int] $_.ProcessId
        if ($currentTree -contains $processId) {
            return $false
        }

        if ($safeProcessNamesToIgnore -contains $_.Name) {
            return $false
        }

        $executablePath = [string] $_.ExecutablePath
        $commandLine = [string] $_.CommandLine
        $executableOnDrive = -not [string]::IsNullOrWhiteSpace($executablePath) -and $executablePath.StartsWith($driveRoot, [System.StringComparison]::OrdinalIgnoreCase)
        $scriptOnDrive = -not [string]::IsNullOrWhiteSpace($commandLine) -and $commandLine -match ("(?i)(^|\s|`")" + $driveRootPattern + ".*\.(ahk|ps1|psm1|py|js|cmd|bat|exe)(`"|\s|$)")

        return ($executableOnDrive -or $scriptOnDrive)
    } | Select-Object ProcessId, Name, ExecutablePath, CommandLine
}

function Stop-DriveReferencingProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DriveLetter
    )

    $targets = @(Get-DriveReferencingProcess -DriveLetter $DriveLetter)
    $records = [System.Collections.Generic.List[object]]::new()

    foreach ($target in $targets) {
        $restartCommand = Get-RestartCommandFromProcessInfo -ExecutablePath $target.ExecutablePath -CommandLine $target.CommandLine
        $record = [pscustomobject]@{
            ProcessId      = [int] $target.ProcessId
            Name           = [string] $target.Name
            ExecutablePath = [string] $target.ExecutablePath
            CommandLine    = [string] $target.CommandLine
            RestartCommand = $restartCommand
            Stopped        = $false
            StopError      = $null
            Restarted      = $false
            RestartError   = $null
        }

        try {
            $process = Get-Process -Id $record.ProcessId -ErrorAction Stop
            if ($process.MainWindowHandle -ne 0) {
                [void] $process.CloseMainWindow()
                Start-Sleep -Seconds 3
            }

            if (Get-Process -Id $record.ProcessId -ErrorAction SilentlyContinue) {
                Stop-Process -Id $record.ProcessId -Force -ErrorAction Stop
            }

            $record.Stopped = $true
        }
        catch {
            $record.StopError = $_.Exception.Message
        }

        $records.Add($record)
    }

    return @($records.ToArray())
}

function Start-ReleasedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object[]] $ReleasedProcesses
    )

    foreach ($record in @($ReleasedProcesses)) {
        if (-not $record.Stopped -or $null -eq $record.RestartCommand) {
            continue
        }

        try {
            if ([string]::IsNullOrWhiteSpace($record.RestartCommand.ArgumentList)) {
                Start-Process -FilePath $record.RestartCommand.FilePath -WindowStyle Hidden | Out-Null
            }
            else {
                Start-Process -FilePath $record.RestartCommand.FilePath -ArgumentList $record.RestartCommand.ArgumentList -WindowStyle Hidden | Out-Null
            }
            $record.Restarted = $true
        }
        catch {
            $record.RestartError = $_.Exception.Message
        }
    }
}

function Get-SysinternalsHandlePath {
    [CmdletBinding()]
    param()

    $toolDirectory = Join-Path $env:TEMP 'SysinternalsHandle'
    $handlePath = Join-Path $toolDirectory 'handle64.exe'

    if (Test-Path -LiteralPath $handlePath) {
        return $handlePath
    }

    New-Item -ItemType Directory -Path $toolDirectory -Force | Out-Null
    $zipPath = Join-Path $toolDirectory 'Handle.zip'
    Invoke-WebRequest -Uri 'https://download.sysinternals.com/files/Handle.zip' -OutFile $zipPath
    Expand-Archive -LiteralPath $zipPath -DestinationPath $toolDirectory -Force
    Unblock-File -LiteralPath $handlePath -ErrorAction SilentlyContinue

    return $handlePath
}

function Convert-HandleOutput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Output
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $pattern = '^(?<Name>.+?)\s+pid:\s*(?<Pid>\d+)\s+type:\s*(?<Type>\S+)\s+(?<Handle>[0-9A-Fa-f]+):\s+(?<Path>.+)$'

    foreach ($line in ([regex]::Split($Output, "(`r`n|`n|`r)+") | ForEach-Object { $_.Trim() })) {
        if ($line -match $pattern) {
            $items.Add([pscustomobject]@{
                Name   = $Matches.Name.Trim()
                Pid    = [int] $Matches.Pid
                Type   = $Matches.Type.Trim()
                Handle = $Matches.Handle.Trim()
                Path   = $Matches.Path.Trim()
            })
        }
    }

    return @($items.ToArray())
}

function Get-DriveHandleReport {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $DriveLetter
    )

    $normalizedDrive = ConvertTo-NormalizedDriveLetter -DriveLetter $DriveLetter
    $handlePath = Get-SysinternalsHandlePath
    $output = & $handlePath -accepteula ("{0}:" -f $normalizedDrive) 2>&1 | Out-String

    [pscustomobject]@{
        ToolPath = $handlePath
        Raw      = $output
        Handles  = @(Convert-HandleOutput -Output $output)
    }
}

function Get-AutoAnswerForBuffer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $OutputBuffer,

        [Parameter(Mandatory = $true)]
        [hashtable] $AlreadyAnswered
    )

    $lower = $OutputBuffer.ToLowerInvariant()

    if (-not $AlreadyAnswered.ContainsKey('dismount') -and ($lower -match 'force.*dismount' -or $lower -match 'dismount.*volume')) {
        $AlreadyAnswered['dismount'] = $true
        return [pscustomobject]@{
            Text   = 'N'
            Reason = 'dismount forbidden by request'
        }
    }

    if (-not $AlreadyAnswered.ContainsKey('schedule') -and ($lower -match 'next time.*restart' -or $lower -match 'schedule.*checked')) {
        $AlreadyAnswered['schedule'] = $true
        return [pscustomobject]@{
            Text   = 'N'
            Reason = 'offline or reboot repair forbidden by request'
        }
    }

    if (-not $AlreadyAnswered.ContainsKey('lostChains') -and $lower -match 'convert lost chains to files') {
        $AlreadyAnswered['lostChains'] = $true
        return [pscustomobject]@{
            Text   = 'Y'
            Reason = 'preserve recoverable orphaned chain data as FILE*.CHK'
        }
    }

    return $null
}

function Convert-ChkdskOutputToSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Output,

        [int] $ExitCode = 0,

        [object[]] $AutoAnswers = @()
    )

    $lines = [regex]::Split($Output, "(`r`n|`n|`r)+") |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_.Length -gt 0 }
    $fixedPatterns = @(
        'Windows has made corrections',
        'correcting errors',
        'recovering',
        'deleted invalid',
        'convert lost chains',
        'freeing',
        'marking volume clean'
    )
    $foundPatterns = @(
        'Windows found errors',
        'Corruption was found',
        'found problems',
        'Run CHKDSK with the /F'
    )
    $remainingPatterns = @(
        'cannot continue',
        'could not',
        'failed',
        'run chkdsk again',
        'spotfix',
        'offline',
        'force a dismount',
        'in use by another process',
        'cannot lock',
        'mutually exclusive'
    )
    $cleanPatterns = @(
        'found no problems',
        'no further action is required',
        'has scanned the file system and found no problems'
    )

    $fixedLineList = [System.Collections.Generic.List[string]]::new()
    $foundLineList = [System.Collections.Generic.List[string]]::new()
    $remainingLineList = [System.Collections.Generic.List[string]]::new()
    $cleanLineList = [System.Collections.Generic.List[string]]::new()

    foreach ($line in $lines) {
        foreach ($pattern in $fixedPatterns) {
            if ($line -match $pattern) {
                $fixedLineList.Add($line)
                break
            }
        }

        foreach ($pattern in $foundPatterns) {
            if ($line -match $pattern) {
                $foundLineList.Add($line)
                break
            }
        }

        foreach ($pattern in $remainingPatterns) {
            if ($line -match $pattern) {
                $remainingLineList.Add($line)
                break
            }
        }

        foreach ($pattern in $cleanPatterns) {
            if ($line -match $pattern) {
                $cleanLineList.Add($line)
                break
            }
        }
    }

    $fixedLines = @($fixedLineList.ToArray())
    $foundLines = @($foundLineList.ToArray())
    $remainingLines = @($remainingLineList.ToArray())
    $cleanLines = @($cleanLineList.ToArray())
    $fixedCount = @($fixedLines).Count
    $foundCount = @($foundLines).Count
    $remainingCount = @($remainingLines).Count
    $cleanCount = @($cleanLines).Count
    $dismountRefused = @($AutoAnswers | Where-Object { $_.Reason -match 'dismount' }).Count -gt 0
    $offlineRefused = @($AutoAnswers | Where-Object { $_.Reason -match 'offline|reboot' }).Count -gt 0

    $status = 'Completed'
    if ($ExitCode -ne 0 -or $dismountRefused -or $offlineRefused -or $remainingCount -gt 0) {
        $status = 'NeedsAttention'
    }
    elseif ($fixedCount -gt 0) {
        $status = 'Fixed'
    }
    elseif ($foundCount -gt 0) {
        $status = 'Found'
    }
    elseif ($cleanCount -gt 0) {
        $status = 'Clean'
    }

    [pscustomobject]@{
        Status          = $status
        ExitCode        = $ExitCode
        FoundLines      = [string[]] @($foundLines)
        FixedLines      = [string[]] @($fixedLines)
        RemainingLines  = [string[]] @($remainingLines)
        CleanLines      = [string[]] @($cleanLines)
        AutoAnswers     = [object[]] @($AutoAnswers | Where-Object { $null -ne $_ })
        DismountRefused = $dismountRefused
        OfflineRefused  = $offlineRefused
        OutputLineCount = @($lines).Count
    }
}

function Invoke-StreamingProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $FileName,

        [Parameter(Mandatory = $true)]
        [string[]] $Arguments,

        [Parameter(Mandatory = $true)]
        [string] $LogPath
    )

    $escapedArguments = @($Arguments | ForEach-Object {
        if ($_ -match '[\s"]') {
            '"' + ($_ -replace '"', '\"') + '"'
        }
        else {
            $_
        }
    })

    $processStartInfo = New-Object System.Diagnostics.ProcessStartInfo
    $processStartInfo.FileName = $FileName
    $processStartInfo.Arguments = ($escapedArguments -join ' ')
    $processStartInfo.UseShellExecute = $false
    $processStartInfo.RedirectStandardOutput = $true
    $processStartInfo.RedirectStandardError = $true
    $processStartInfo.RedirectStandardInput = $true
    $processStartInfo.CreateNoWindow = $true
    $processStartInfo.WorkingDirectory = $env:TEMP

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $processStartInfo

    $outputBuilder = [System.Text.StringBuilder]::new()
    $promptBuffer = [System.Text.StringBuilder]::new()
    $answered = @{}
    $autoAnswers = [System.Collections.Generic.List[object]]::new()

    $logWriter = [System.IO.StreamWriter]::new($LogPath, $false, [System.Text.Encoding]::UTF8)
    try {
        $startMessage = "[start] {0} {1}" -f $FileName, ($Arguments -join ' ')
        Write-Host $startMessage
        $logWriter.WriteLine($startMessage)

        if (-not $process.Start()) {
            throw "Failed to start $FileName."
        }

        while (($codePoint = $process.StandardOutput.Read()) -ge 0) {
            $character = [char] $codePoint
            [void] $outputBuilder.Append($character)
            [void] $promptBuffer.Append($character)
            Write-Host -NoNewline $character
            $logWriter.Write($character)
            $logWriter.Flush()

            if ($promptBuffer.Length -gt 1200) {
                [void] $promptBuffer.Remove(0, $promptBuffer.Length - 1200)
            }

            $answer = Get-AutoAnswerForBuffer -OutputBuffer $promptBuffer.ToString() -AlreadyAnswered $answered
            if ($null -ne $answer) {
                $autoAnswers.Add([pscustomobject]@{
                    Text      = $answer.Text
                    Reason    = $answer.Reason
                    Timestamp = (Get-Date).ToString('o')
                })
                $process.StandardInput.WriteLine($answer.Text)
                $process.StandardInput.Flush()
                $message = "`r`n[auto-answer] $($answer.Text) - $($answer.Reason)`r`n"
                [void] $outputBuilder.Append($message)
                Write-Host -NoNewline $message
                $logWriter.Write($message)
                $logWriter.Flush()
            }
        }

        $errorText = $process.StandardError.ReadToEnd()
        if ($errorText) {
            [void] $outputBuilder.AppendLine($errorText)
            Write-Host $errorText
            $logWriter.WriteLine($errorText)
        }

        $process.WaitForExit()
        $exitMessage = "[exit] code $($process.ExitCode)"
        Write-Host $exitMessage
        $logWriter.WriteLine($exitMessage)

        [pscustomobject]@{
            ExitCode    = $process.ExitCode
            Output      = $outputBuilder.ToString()
            AutoAnswers = @($autoAnswers)
        }
    }
    finally {
        $logWriter.Dispose()
        $process.Dispose()
    }
}

function Invoke-DriveRepairApp {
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

    $normalizedDrive = ConvertTo-NormalizedDriveLetter -DriveLetter $DriveLetter
    $startedAt = Get-Date

    Write-Host "FixDrivesProg no-dismount repair run"
    Write-Host "Drive: $normalizedDrive`:"
    Write-Host "Started: $($startedAt.ToString('o'))"

    if (-not (Test-RunningAsAdministrator)) {
        throw 'This app must run as Administrator so Windows can repair drive metadata.'
    }

    $before = Get-VolumeSnapshot -DriveLetter $normalizedDrive
    $plan = Get-ChkdskRepairPlan -DriveLetter $normalizedDrive -FileSystem $before.FileSystem -FreeOrphanedChains:$FreeOrphanedChains
    $paths = New-RepairReportPaths -ReportDirectory $ReportDirectory -DriveLetter $normalizedDrive

    Write-Host "Filesystem: $($before.FileSystem)"
    Write-Host "Before health: $($before.HealthStatus) / $($before.OperationalStatus)"
    Write-Host "Strategy: $($plan.Strategy)"
    Write-Host "Report log: $($paths.Text)"
    Write-Host "Report json: $($paths.Json)"
    Write-Host "Dismount policy: forbidden; offline prompts will be answered N."

    $shouldReleaseDriveUsers = $true
    if ($NoReleaseDriveUsers) {
        $shouldReleaseDriveUsers = $false
    }
    if ($ReleaseDriveUsers) {
        $shouldReleaseDriveUsers = $true
    }
    Write-Host "Drive-user release policy: $(if ($shouldReleaseDriveUsers) { "enabled by default for restartable $normalizedDrive`:-backed processes" } else { 'disabled by caller' })"

    if ($WhatIfPlan) {
        $plan | ConvertTo-Json -Depth 6
        return
    }

    $originalLocation = Get-Location
    $releasedProcesses = @()
    $attemptResults = [System.Collections.Generic.List[object]]::new()
    $scanRun = $null
    $scanSummary = $null
    $verificationRun = $null
    $verificationSummary = $null
    $run = $null
    $summary = $null
    $handleReport = $null
    $handleReportError = $null

    try {
        Set-Location $env:TEMP
        if ($before.FileSystem.ToUpperInvariant() -ne 'NTFS') {
            $scanLogPath = $paths.Text -replace '\.log$', '-scan.log'
            Write-Host ''
            Write-Host 'Starting no-dismount read-only scan to identify corruption before repair.'
            $scanRun = Invoke-StreamingProcess -FileName $plan.Tool -Arguments $plan.ScanArguments -LogPath $scanLogPath
            $scanSummary = Convert-ChkdskOutputToSummary -Output $scanRun.Output -ExitCode $scanRun.ExitCode -AutoAnswers $scanRun.AutoAnswers
            $attemptResults.Add([pscustomobject]@{
                Attempt     = 0
                Kind        = 'ReadOnlyScan'
                ExitCode    = $scanRun.ExitCode
                Summary     = $scanSummary
                ReleasedAny = $false
                LogPath     = $scanLogPath
            })
        }

        $run = Invoke-StreamingProcess -FileName $plan.Tool -Arguments $plan.Arguments -LogPath $paths.Text
        $summary = Convert-ChkdskOutputToSummary -Output $run.Output -ExitCode $run.ExitCode -AutoAnswers $run.AutoAnswers
        $attemptResults.Add([pscustomobject]@{
            Attempt     = 1
            Kind        = 'Repair'
            ExitCode    = $run.ExitCode
            Summary     = $summary
            ReleasedAny = $false
        })

        if ($shouldReleaseDriveUsers -and $summary.DismountRefused) {
            Write-Host ''
            Write-Host "Volume is in use and no-dismount repair was blocked. Releasing restartable $normalizedDrive`:-backed processes, then retrying once."
            $releasedProcesses = @(Stop-DriveReferencingProcess -DriveLetter $normalizedDrive)
            if ($releasedProcesses.Count -gt 0) {
                Write-Host 'Temporarily stopped processes:'
                $releasedProcesses | ForEach-Object { Write-Host " - $($_.Name) [$($_.ProcessId)] stopped=$($_.Stopped)" }
            }
            else {
                Write-Host 'No restartable F-backed processes were found to stop.'
            }

            $retryLogPath = $paths.Text -replace '\.log$', '-retry.log'
            $run = Invoke-StreamingProcess -FileName $plan.Tool -Arguments $plan.Arguments -LogPath $retryLogPath
            $summary = Convert-ChkdskOutputToSummary -Output $run.Output -ExitCode $run.ExitCode -AutoAnswers $run.AutoAnswers
            $attemptResults.Add([pscustomobject]@{
                Attempt     = 2
                Kind        = 'RepairAfterRelease'
                ExitCode    = $run.ExitCode
                Summary     = $summary
                ReleasedAny = $releasedProcesses.Count -gt 0
                LogPath     = $retryLogPath
            })
        }

        $ntfsOnlineScanSucceeded = (
            $before.FileSystem.ToUpperInvariant() -eq 'NTFS' -and
            $summary.ExitCode -eq 0 -and
            @($summary.FoundLines).Count -eq 0 -and
            @($summary.RemainingLines).Count -eq 0 -and
            -not $summary.DismountRefused -and
            -not $summary.OfflineRefused
        )

        if ($ntfsOnlineScanSucceeded) {
            Write-Host ''
            Write-Host 'NTFS online scan completed successfully; using that no-dismount scan as final verification.'
            $verificationSummary = $summary
            $attemptResults.Add([pscustomobject]@{
                Attempt     = 9
                Kind        = 'OnlineScanIsVerification'
                ExitCode    = $summary.ExitCode
                Summary     = $verificationSummary
                ReleasedAny = $releasedProcesses.Count -gt 0
                LogPath     = $paths.Text
            })
        }
        else {
            $verificationLogPath = $paths.Text -replace '\.log$', '-verify.log'
            Write-Host ''
            Write-Host 'Starting final no-dismount verification scan.'
            $verificationRun = Invoke-StreamingProcess -FileName $plan.Tool -Arguments $plan.ScanArguments -LogPath $verificationLogPath
            $verificationSummary = Convert-ChkdskOutputToSummary -Output $verificationRun.Output -ExitCode $verificationRun.ExitCode -AutoAnswers $verificationRun.AutoAnswers
            $attemptResults.Add([pscustomobject]@{
                Attempt     = 9
                Kind        = 'FinalVerificationScan'
                ExitCode    = $verificationRun.ExitCode
                Summary     = $verificationSummary
                ReleasedAny = $releasedProcesses.Count -gt 0
                LogPath     = $verificationLogPath
            })
        }

        if ($summary.DismountRefused) {
            Write-Host ''
            Write-Host 'Collecting remaining open handles on the target drive.'
            try {
                $handleReport = Get-DriveHandleReport -DriveLetter $normalizedDrive
            }
            catch {
                $handleReportError = $_.Exception.Message
                Write-Host "Handle collection failed: $handleReportError"
            }
        }
    }
    finally {
        if ($releasedProcesses.Count -gt 0) {
            Start-ReleasedProcess -ReleasedProcesses $releasedProcesses
        }
        Set-Location $originalLocation
    }

    $after = Get-VolumeSnapshot -DriveLetter $normalizedDrive

    $result = [pscustomobject]@{
        App              = 'FixDrivesProg'
        DriveLetter      = $normalizedDrive
        StartedAt        = $startedAt.ToString('o')
        FinishedAt       = (Get-Date).ToString('o')
        Before           = $before
        After            = $after
        Plan             = $plan
        ScanSummary      = $scanSummary
        VerificationSummary = $verificationSummary
        Summary          = $summary
        Attempts         = @($attemptResults.ToArray())
        ReleasedProcesses = @($releasedProcesses)
        RemainingHandles = if ($null -ne $handleReport) { @($handleReport.Handles) } else { @() }
        HandleReportError = $handleReportError
        LogPath          = $paths.Text
        JsonPath         = $paths.Json
        NoDismountKept   = ($plan.Arguments -notcontains '/x' -and $plan.Arguments -notcontains '/spotfix' -and $plan.Arguments -notcontains '/offlinescanandfix')
        OfflineRepairRun = $false
        FixedAndVerified = (
            $null -ne $verificationSummary -and
            $verificationSummary.ExitCode -eq 0 -and
            @($verificationSummary.FoundLines).Count -eq 0 -and
            @($verificationSummary.RemainingLines).Count -eq 0 -and
            -not $verificationSummary.DismountRefused -and
            -not $verificationSummary.OfflineRefused -and
            -not $summary.DismountRefused
        )
    }

    $result | ConvertTo-Json -Depth 8 | Set-Content -Path $paths.Json -Encoding UTF8

    Write-Host ''
    Write-Host 'FINAL SUMMARY'
    Write-Host "Status: $($summary.Status)"
    Write-Host "Before: $($before.HealthStatus) / $($before.OperationalStatus)"
    Write-Host "After:  $($after.HealthStatus) / $($after.OperationalStatus)"
    Write-Host "Exit code: $($summary.ExitCode)"
    Write-Host "Fixed and verified: $($result.FixedAndVerified)"

    $foundSummaryLines = @()
    if ($null -ne $scanSummary) {
        $foundSummaryLines = @($scanSummary.FoundLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    $fixedSummaryLines = @($summary.FixedLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $remainingSummaryLines = @($summary.RemainingLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $autoAnswerSummaryLines = @($summary.AutoAnswers | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Text'] })

    if ($foundSummaryLines.Count -gt 0) {
        Write-Host 'Corruption found by no-dismount scan:'
        $foundSummaryLines | ForEach-Object { Write-Host " - $_" }
    }
    elseif ($null -ne $scanSummary) {
        Write-Host 'Corruption found by no-dismount scan: none detected in scan output.'
    }

    if ($fixedSummaryLines.Count -gt 0) {
        Write-Host 'Fixed or changed lines reported by Windows:'
        $fixedSummaryLines | ForEach-Object { Write-Host " - $_" }
    }
    else {
        Write-Host 'Fixed or changed lines reported by Windows: none detected in output.'
    }

    if ($null -ne $verificationSummary) {
        $verificationFoundLines = @($verificationSummary.FoundLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $verificationCleanLines = @($verificationSummary.CleanLines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($verificationFoundLines.Count -gt 0) {
            Write-Host 'Final verification still found errors:'
            $verificationFoundLines | ForEach-Object { Write-Host " - $_" }
        }
        elseif ($verificationCleanLines.Count -gt 0) {
            Write-Host 'Final verification scan reported clean:'
            $verificationCleanLines | ForEach-Object { Write-Host " - $_" }
        }
        else {
            Write-Host "Final verification status: $($verificationSummary.Status)"
        }
    }

    if ($remainingSummaryLines.Count -gt 0) {
        Write-Host 'Remaining warnings or no-dismount limitations:'
        $remainingSummaryLines | ForEach-Object { Write-Host " - $_" }
    }
    else {
        Write-Host 'Remaining warnings or no-dismount limitations: none detected in output.'
    }

    if ($autoAnswerSummaryLines.Count -gt 0) {
        Write-Host 'Automatic safety answers:'
        $autoAnswerSummaryLines | ForEach-Object { Write-Host " - $($_.Text): $($_.Reason)" }
    }

    if ($null -ne $handleReport -and @($handleReport.Handles).Count -gt 0) {
        Write-Host 'Remaining open handles keeping the drive in use:'
        $handleReport.Handles |
            Select-Object -First 30 |
            ForEach-Object { Write-Host " - $($_.Name) [$($_.Pid)] $($_.Path)" }
    }
    elseif ($handleReportError) {
        Write-Host "Remaining-handle report: failed to collect ($handleReportError)"
    }

    Write-Host "Saved text log: $($paths.Text)"
    Write-Host "Saved JSON report: $($paths.Json)"

    return $result
}

Export-ModuleMember -Function ConvertTo-NormalizedDriveLetter, Test-RunningAsAdministrator, Get-VolumeSnapshot, Get-ChkdskRepairPlan, New-RepairReportPaths, Get-CurrentProcessAncestry, Get-RestartCommandFromProcessInfo, Get-DriveReferencingProcess, Stop-DriveReferencingProcess, Start-ReleasedProcess, Get-SysinternalsHandlePath, Convert-HandleOutput, Get-DriveHandleReport, Get-AutoAnswerForBuffer, Convert-ChkdskOutputToSummary, Invoke-StreamingProcess, Invoke-DriveRepairApp
