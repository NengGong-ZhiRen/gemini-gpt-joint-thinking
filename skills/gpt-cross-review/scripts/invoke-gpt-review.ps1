<#
.SYNOPSIS
  Invoke local bundled OpenAI Codex CLI (ChatGPT Pro subscription) for independent cross-AI review and symmetric debate.

.DESCRIPTION
  v2 hardening:
  - Defaults to gpt-6.3-astra + reasoning effort max + service_tier fast.
  - Dynamically resolves the latest OpenAI.Codex Appx bundled codex.exe (falls back to PATH).
  - Enforces ChatGPT subscription login and blocks silent CODEX_API_KEY billing leaks.
  - Supports inline text file injection (-AttachFile / -AttachListFile) so reviews never suffer silent sandbox read failures.
  - Safe multi-file passing under Windows PowerShell 5.1 -File (semicolon-delimited strings or list files) and comma-safe image staging.
  - Runs codex exec with --json and atomic temp-to-final output publishing (requires ExitCode==0, turn.completed, non-empty output).
  - Enforces strict UUID validation and thread_id matching on resume, plus wall-clock timeout with process-tree kill.
  - Pure ASCII script source to prevent PowerShell 5.1 UTF-8-without-BOM parser bugs.
#>
[CmdletBinding()]
param(
    [string]$BriefFile,
    [string]$Prompt,
    [ValidateSet('research', 'layout', 'circuit', 'general', 'debate-r1', 'debate-r2', 'debate-r3', 'synthesize', 'custom')]
    [string]$Mode = 'research',
    [string[]]$AttachFile = @(),
    [string]$AttachListFile,
    [string[]]$Image = @(),
    [string]$ImageListFile,
    [string]$Model = 'gpt-6.3-astra',
    [ValidateSet('low', 'medium', 'high', 'xhigh', 'max', 'ultra')]
    [string]$ReasoningEffort = 'max',
    [ValidateSet('fast', 'default')]
    [string]$ServiceTier = 'fast',
    [ValidateSet('read-only', 'workspace-write')]
    [string]$Sandbox = 'read-only',
    [string]$WorkDir,
    [string]$OutputFile,
    [string]$StatusFile,
    [string]$RawLogFile,
    [switch]$KeepSession,
    [string]$ResumeSessionId,
    [switch]$AllowDirRead,
    [switch]$WebSearch,
    [switch]$UseUserConfig,
    [int]$TimeoutSec = 900,
    [switch]$SaveRawLog,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[Console]::InputEncoding = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom
$OutputEncoding = $utf8NoBom

function Resolve-CodexBinary {
    $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue |
        Sort-Object { [Version]$_.Version } -Descending |
        Select-Object -First 1
    if ($pkg -and $pkg.InstallLocation) {
        $bundled = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
        if (Test-Path -LiteralPath $bundled) {
            return $bundled
        }
    }
    $cmd = Get-Command codex -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) {
        return $cmd.Source
    }
    throw "Cannot locate codex.exe. Install the OpenAI Codex Windows app or @openai/codex CLI first."
}

function Expand-PathInputs {
    param(
        [string[]]$Items,
        [string]$ListFile
    )
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $Items) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        # Support semicolon-separated paths when invoked via powershell.exe -File
        foreach ($piece in ($entry -split ';')) {
            $trimmed = $piece.Trim().Trim('"')
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                $result.Add($trimmed)
            }
        }
    }
    if ($ListFile) {
        if (-not (Test-Path -LiteralPath $ListFile)) {
            throw "List file not found: $ListFile"
        }
        $lines = [System.IO.File]::ReadAllLines((Resolve-Path -LiteralPath $ListFile).Path, $utf8NoBom)
        foreach ($line in $lines) {
            $trimmed = $line.Trim().Trim('"')
            if (-not [string]::IsNullOrWhiteSpace($trimmed) -and -not $trimmed.StartsWith('#')) {
                $result.Add($trimmed)
            }
        }
    }
    return @($result)
}

function Get-PromptBlock {
    param(
        [string]$RawText,
        [string]$MarkerName
    )
    $startMarker = "<!-- MODE:$MarkerName -->"
    $endMarker = "<!-- END:$MarkerName -->"
    $sIdx = $RawText.IndexOf($startMarker)
    $eIdx = $RawText.IndexOf($endMarker)
    if ($sIdx -ge 0 -and $eIdx -gt $sIdx) {
        $innerStart = $sIdx + $startMarker.Length
        return $RawText.Substring($innerStart, $eIdx - $innerStart).Trim()
    }
    return ''
}

function Get-ModePreamble {
    param([string]$SelectedMode)
    if ($SelectedMode -eq 'custom') { return '' }
    $promptsPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'references\review-prompts.md'
    if (Test-Path -LiteralPath $promptsPath) {
        $raw = [System.IO.File]::ReadAllText($promptsPath, $utf8NoBom)
        $shared = Get-PromptBlock -RawText $raw -MarkerName 'shared-rules'
        $specific = Get-PromptBlock -RawText $raw -MarkerName $SelectedMode
        $blocks = New-Object System.Collections.Generic.List[string]
        if ($specific) { $blocks.Add($specific) }
        if ($shared -and $SelectedMode -ne 'synthesize') { $blocks.Add($shared) }
        if ($blocks.Count -gt 0) {
            return [string]::Join("`n`n", $blocks)
        }
    }
    return "You are a rigorous, falsification-first independent reviewer. Distinguish facts, constraints, inferences, and guesses; zero blockers is valid; respond in Chinese."
}

function Escape-WindowsArg {
    param([string]$Arg)
    if ($null -eq $Arg) { return '""' }
    if ($Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $ch = $Arg[$i]
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            if ($backslashes -gt 0) {
                [void]$sb.Append('\', $backslashes * 2)
                $backslashes = 0
            }
            [void]$sb.Append('\"')
        } else {
            if ($backslashes -gt 0) {
                [void]$sb.Append('\', $backslashes)
                $backslashes = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) {
        [void]$sb.Append('\', $backslashes * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-ProcessCaptured {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [string]$StdinText,
        [int]$TimeoutSeconds
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($Arguments | ForEach-Object { Escape-WindowsArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = ($null -ne $StdinText)
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    if (-not $proc.Start()) {
        throw "Failed to start process: $FilePath"
    }

    # Pure .NET Task async draining (avoids PowerShell 5.1 runspace deadlock on DataReceived scriptblocks)
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    if ($null -ne $StdinText) {
        $writer = New-Object System.IO.StreamWriter($proc.StandardInput.BaseStream, $utf8NoBom)
        $writer.Write($StdinText)
        $writer.Flush()
        $writer.Close()
    }

    $timedOut = $false
    $timeoutMs = [Math]::Max(1, $TimeoutSeconds) * 1000
    if (-not $proc.WaitForExit($timeoutMs)) {
        $timedOut = $true
        try {
            & taskkill.exe /T /F /PID $proc.Id 2>$null | Out-Null
        } catch {
            try { $proc.Kill() } catch {}
        }
        $proc.WaitForExit(5000) | Out-Null
    }

    [void]$stdoutTask.Wait(5000)
    [void]$stderrTask.Wait(5000)
    $outRaw = if ($stdoutTask.IsCompleted -and -not $stdoutTask.IsFaulted) { $stdoutTask.Result } else { '' }
    $errRaw = if ($stderrTask.IsCompleted -and -not $stderrTask.IsFaulted) { $stderrTask.Result } else { '' }
    $exitCode = if ($timedOut) { 124 } else { $proc.ExitCode }

    $proc.Dispose()

    $outLines = if ([string]::IsNullOrEmpty($outRaw)) { @() } else { $outRaw -split "`r?`n" }
    $errLines = if ([string]::IsNullOrEmpty($errRaw)) { @() } else { $errRaw -split "`r?`n" }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        TimedOut = $timedOut
        StdoutLines = @($outLines)
        StderrLines = @($errLines)
    }
}

# 1. Validate basic inputs
if (-not $BriefFile -and -not $Prompt -and ($AttachFile.Count -eq 0) -and -not $AttachListFile) {
    throw "Provide at least -BriefFile, -Prompt, -AttachFile, or -AttachListFile."
}

if ($ResumeSessionId) {
    if ($ResumeSessionId -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') {
        throw "ResumeSessionId must be a strict UUID (got: '$ResumeSessionId'). Refusing to risk silent new-session fallback."
    }
}

# 2. Enforce zero-API-billing guard BEFORE touching Codex
if (-not [string]::IsNullOrWhiteSpace($env:CODEX_API_KEY)) {
    throw "BLOCKED: CODEX_API_KEY environment variable is set. Unset CODEX_API_KEY before running so codex exec cannot silently bill an API key instead of your ChatGPT Pro subscription."
}

$codexBin = Resolve-CodexBinary

# Check version and strict ChatGPT login status
$verRes = Invoke-ProcessCaptured -FilePath $codexBin -Arguments @('--version') -StdinText $null -TimeoutSeconds 15
$codexVersion = (($verRes.StdoutLines + $verRes.StderrLines) -join ' ').Trim()

$loginRes = Invoke-ProcessCaptured -FilePath $codexBin -Arguments @('login', 'status') -StdinText $null -TimeoutSeconds 15
$loginText = (($loginRes.StdoutLines + $loginRes.StderrLines) -join ' ').Trim()
if ($loginRes.ExitCode -ne 0 -or $loginText -notmatch 'Logged in using ChatGPT') {
    throw "BLOCKED: Codex must be authenticated via ChatGPT subscription ('Logged in using ChatGPT'). Observed exit=$($loginRes.ExitCode), output='$loginText'."
}

# 3. Validate and load BriefFile + Inline AttachFiles
$briefContent = ''
$resolvedBrief = $null
if ($BriefFile) {
    if (-not (Test-Path -LiteralPath $BriefFile)) {
        throw "BriefFile not found: $BriefFile"
    }
    $resolvedBrief = (Resolve-Path -LiteralPath $BriefFile).Path
    $briefContent = [System.IO.File]::ReadAllText($resolvedBrief, $utf8NoBom)
}

$attachInputs = Expand-PathInputs -Items $AttachFile -ListFile $AttachListFile
$attachedMeta = New-Object System.Collections.Generic.List[object]
$attachedBlocks = New-Object System.Collections.Generic.List[string]
foreach ($att in $attachInputs) {
    if (-not (Test-Path -LiteralPath $att)) {
        throw "AttachFile not found: $att"
    }
    $rp = (Resolve-Path -LiteralPath $att).Path
    $txt = [System.IO.File]::ReadAllText($rp, $utf8NoBom)
    $bytes = $utf8NoBom.GetByteCount($txt)
    $sha = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash($utf8NoBom.GetBytes($txt))
    ).Replace('-', '').Substring(0, 12).ToLowerInvariant()
    $leaf = Split-Path -Leaf $rp
    $attachedMeta.Add([PSCustomObject]@{ path = $rp; name = $leaf; bytes = $bytes; sha256_12 = $sha })
    $attachedBlocks.Add("### Attached File: $leaf (bytes=$bytes, sha256=$sha)`n``````text`n$txt`n``````")
}

# 4. Prepare run paths and comma-safe image staging
$runId = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6))
if (-not $OutputFile) {
    $defaultOutDir = Join-Path $env:TEMP 'gpt-cross-review'
    New-Item -ItemType Directory -Force -Path $defaultOutDir | Out-Null
    $OutputFile = Join-Path $defaultOutDir "gpt-review-$runId.md"
} else {
    $outParent = Split-Path -Parent $OutputFile
    if ($outParent -and -not (Test-Path -LiteralPath $outParent)) {
        New-Item -ItemType Directory -Force -Path $outParent | Out-Null
    }
}

if (-not $StatusFile) {
    $StatusFile = [System.IO.Path]::ChangeExtension($OutputFile, '.status.json')
}
if (-not $RawLogFile) {
    $RawLogFile = [System.IO.Path]::ChangeExtension($OutputFile, '.raw.log')
}

$stageDir = Join-Path $env:TEMP "gpt-cross-review-stage-$runId"
$stagedTempDirCreated = $false

$imageInputs = Expand-PathInputs -Items $Image -ListFile $ImageListFile
$resolvedImages = New-Object System.Collections.Generic.List[string]
$imageMeta = New-Object System.Collections.Generic.List[string]
$imgIdx = 0
foreach ($img in $imageInputs) {
    if (-not (Test-Path -LiteralPath $img)) {
        throw "Image file not found: $img"
    }
    $rp = (Resolve-Path -LiteralPath $img).Path
    $imageMeta.Add($rp)
    if ($rp.Contains(',')) {
        # Codex 0.177.x splits -i paths on commas; stage a comma-free temp copy
        if (-not $stagedTempDirCreated) {
            New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
            $stagedTempDirCreated = $true
        }
        $ext = [System.IO.Path]::GetExtension($rp)
        $stagedPath = Join-Path $stageDir ("img_$imgIdx$ext")
        Copy-Item -LiteralPath $rp -Destination $stagedPath -Force
        $resolvedImages.Add($stagedPath)
    } else {
        $resolvedImages.Add($rp)
    }
    $imgIdx++
}

# Resolve WorkDir
if ($WorkDir) {
    if (-not (Test-Path -LiteralPath $WorkDir)) {
        New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
    }
    $resolvedWorkDir = (Resolve-Path -LiteralPath $WorkDir).Path
} elseif ($resolvedBrief) {
    $resolvedWorkDir = Split-Path -Parent $resolvedBrief
} else {
    $fallbackWork = Join-Path $env:TEMP 'gpt-cross-review-work'
    New-Item -ItemType Directory -Force -Path $fallbackWork | Out-Null
    $resolvedWorkDir = $fallbackWork
}

# 5. Build stdin payload
$parts = New-Object System.Collections.Generic.List[string]
if (-not $ResumeSessionId -or $Mode -in @('debate-r2', 'debate-r3', 'synthesize')) {
    $preamble = Get-ModePreamble -SelectedMode $Mode
    if ($preamble) { $parts.Add($preamble) }
}
if ($Prompt) {
    $parts.Add("## Task / Specific Questions`n$Prompt")
}
if ($briefContent) {
    $briefName = Split-Path -Leaf $resolvedBrief
    $parts.Add("## Primary Brief ($briefName)`n$briefContent")
}
if ($attachedBlocks.Count -gt 0) {
    $manifestLines = $attachedMeta | ForEach-Object { "- $($_.name) ($($_.bytes) bytes, sha256=$($_.sha256_12))" }
    $parts.Add("## Inline Attached Materials (All Verified & Injected)`n" + ($manifestLines -join "`n") + "`n`n" + ($attachedBlocks -join "`n`n"))
}
$payload = [string]::Join("`n`n---`n`n", $parts)

# 6. Assemble CLI arguments (atomic temp output + --json)
$tempOutputFile = "$OutputFile.tmp.$runId"
if (Test-Path -LiteralPath $tempOutputFile) {
    Remove-Item -LiteralPath $tempOutputFile -Force
}

$cliArgs = New-Object System.Collections.Generic.List[string]
$cliArgs.Add('exec')

if ($ResumeSessionId) {
    $cliArgs.Add('resume')
}

if (-not $UseUserConfig) {
    $cliArgs.Add('--ignore-user-config')
}
$cliArgs.Add('--skip-git-repo-check')

if (-not $ResumeSessionId) {
    if (-not $KeepSession) {
        $cliArgs.Add('--ephemeral')
    }
    $cliArgs.Add('-s')
    $cliArgs.Add($Sandbox)
    $cliArgs.Add('-C')
    $cliArgs.Add($resolvedWorkDir)
    if ($AllowDirRead) {
        $cliArgs.Add('-c')
        $cliArgs.Add('windows.sandbox=elevated')
    }
}

$cliArgs.Add('-m')
$cliArgs.Add($Model)
$cliArgs.Add('-c')
$cliArgs.Add("model_reasoning_effort=$ReasoningEffort")
if ($ServiceTier -eq 'fast') {
    $cliArgs.Add('-c')
    $cliArgs.Add('service_tier=fast')
}
$cliArgs.Add('-c')
$cliArgs.Add('approval_policy=never')
if ($WebSearch) {
    $cliArgs.Add('-c')
    $cliArgs.Add('web_search=live')
}

foreach ($imgPath in $resolvedImages) {
    $cliArgs.Add('-i')
    $cliArgs.Add($imgPath)
}

$cliArgs.Add('--json')
$cliArgs.Add('-o')
$cliArgs.Add($tempOutputFile)

if ($ResumeSessionId) {
    $cliArgs.Add($ResumeSessionId)
}
$cliArgs.Add('-')

if ($DryRun) {
    Write-Output "STATUS=DRY_RUN"
    Write-Output "RUN_ID=$runId"
    Write-Output "CODEX_BIN=$codexBin"
    Write-Output "CODEX_VERSION=$codexVersion"
    Write-Output "LOGIN=$loginText"
    Write-Output "MODE=$Mode"
    Write-Output "MODEL=$Model"
    Write-Output "REASONING_EFFORT=$ReasoningEffort"
    Write-Output "SERVICE_TIER=$ServiceTier"
    Write-Output "SANDBOX=$Sandbox"
    Write-Output "ALLOW_DIR_READ=$($AllowDirRead.IsPresent)"
    Write-Output "WORKDIR=$resolvedWorkDir"
    Write-Output "OUTPUT_FILE=$OutputFile"
    Write-Output "ATTACHED_COUNT=$($attachedMeta.Count)"
    Write-Output "IMAGES_COUNT=$($resolvedImages.Count)"
    Write-Output "ARGS=$($cliArgs -join ' ')"
    Write-Output "PAYLOAD_CHARS=$($payload.Length)"
    if ($stagedTempDirCreated -and (Test-Path -LiteralPath $stageDir)) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    exit 0
}

# 7. Execute Codex with timeout and parse JSONL events
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$execRes = $null
try {
    $execRes = Invoke-ProcessCaptured -FilePath $codexBin -Arguments @($cliArgs) -StdinText $payload -TimeoutSeconds $TimeoutSec
} finally {
    $sw.Stop()
    if ($stagedTempDirCreated -and (Test-Path -LiteralPath $stageDir)) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$threadId = ''
$turnCompleted = $false
$turnFailed = $false
$errorMessages = New-Object System.Collections.Generic.List[string]
$usageObj = $null

foreach ($line in $execRes.StdoutLines) {
    $t = $line.Trim()
    if (-not $t.StartsWith('{')) { continue }
    try {
        $ev = $t | ConvertFrom-Json
        switch ($ev.type) {
            'thread.started' {
                if ($ev.thread_id) { $threadId = [string]$ev.thread_id }
            }
            'turn.completed' {
                $turnCompleted = $true
                if ($ev.usage) { $usageObj = $ev.usage }
            }
            'turn.failed' {
                $turnFailed = $true
                if ($ev.error -and $ev.error.message) { $errorMessages.Add([string]$ev.error.message) }
                else { $errorMessages.Add('turn.failed') }
            }
            'error' {
                if ($ev.message) { $errorMessages.Add([string]$ev.message) }
            }
        }
    } catch {
        # Ignore non-JSON lines
    }
}

$tempExists = Test-Path -LiteralPath $tempOutputFile
$finalText = ''
if ($tempExists) {
    $finalText = [System.IO.File]::ReadAllText($tempOutputFile, $utf8NoBom)
}
$hasNonEmptyOutput = (-not [string]::IsNullOrWhiteSpace($finalText))

$resumeMismatch = $false
if ($ResumeSessionId -and $threadId -and ($threadId -ne $ResumeSessionId)) {
    $resumeMismatch = $true
    $errorMessages.Add("Resume thread mismatch: expected=$ResumeSessionId actual=$threadId")
}

$isOk = (
    (-not $execRes.TimedOut) -and
    ($execRes.ExitCode -eq 0) -and
    $turnCompleted -and
    (-not $turnFailed) -and
    (-not $resumeMismatch) -and
    $hasNonEmptyOutput
)

$outBytes = 0
if ($isOk) {
    Move-Item -LiteralPath $tempOutputFile -Destination $OutputFile -Force
    $outBytes = (Get-Item -LiteralPath $OutputFile).Length
} else {
    if ($tempExists) {
        Remove-Item -LiteralPath $tempOutputFile -Force -ErrorAction SilentlyContinue
    }
    if ($execRes.TimedOut) {
        $errorMessages.Add("Timed out after ${TimeoutSec}s")
    }
    if (-not $turnCompleted) {
        $errorMessages.Add("Missing turn.completed event")
    }
    if (-not $hasNonEmptyOutput) {
        $errorMessages.Add("Final output message is empty")
    }
}

$resumable = ($isOk -and ($KeepSession.IsPresent -or [bool]$ResumeSessionId) -and (-not [string]::IsNullOrWhiteSpace($threadId)))
$elapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1)

# Write metadata-only status JSON (no sensitive prompt copy)
$statusObj = [PSCustomObject][ordered]@{
    status = if ($isOk) { 'OK' } else { 'FAILED' }
    run_id = $runId
    exit_code = $execRes.ExitCode
    timed_out = $execRes.TimedOut
    codex_bin = $codexBin
    codex_version = $codexVersion
    mode = $Mode
    model = $Model
    reasoning_effort = $ReasoningEffort
    service_tier = $ServiceTier
    sandbox = $Sandbox
    allow_dir_read = $AllowDirRead.IsPresent
    session_id = $threadId
    resumable = $resumable
    turn_completed = $turnCompleted
    output_file = if ($isOk) { $OutputFile } else { '' }
    output_bytes = $outBytes
    attached_files = @($attachedMeta.ToArray())
    images = @($imageMeta.ToArray())
    usage = $usageObj
    elapsed_sec = $elapsedSec
    errors = @($errorMessages.ToArray())
}
$statusJson = ConvertTo-Json -InputObject $statusObj -Depth 6
[System.IO.File]::WriteAllText($StatusFile, $statusJson, $utf8NoBom)

# Write raw diagnostic log only on failure or explicit -SaveRawLog
if ($SaveRawLog -or (-not $isOk)) {
    $rawText = "=== STDERR ===`r`n" + ($execRes.StderrLines -join "`r`n") + "`r`n=== STDOUT JSONL ===`r`n" + ($execRes.StdoutLines -join "`r`n")
    [System.IO.File]::WriteAllText($RawLogFile, $rawText, $utf8NoBom)
}

Write-Output ("STATUS=" + $statusObj.status)
Write-Output "RUN_ID=$runId"
Write-Output "EXIT_CODE=$($execRes.ExitCode)"
Write-Output "CODEX_VERSION=$codexVersion"
Write-Output "MODEL=$Model"
Write-Output "REASONING_EFFORT=$ReasoningEffort"
Write-Output "SERVICE_TIER=$ServiceTier"
Write-Output "SESSION_ID=$threadId"
Write-Output "RESUMABLE=$resumable"
Write-Output "TURN_COMPLETED=$turnCompleted"
if ($usageObj) {
    Write-Output "INPUT_TOKENS=$($usageObj.input_tokens)"
    Write-Output "CACHED_INPUT_TOKENS=$($usageObj.cached_input_tokens)"
    Write-Output "OUTPUT_TOKENS=$($usageObj.output_tokens)"
}
Write-Output "ATTACHED_COUNT=$($attachedMeta.Count)"
Write-Output "OUTPUT_FILE=$(if ($isOk) { $OutputFile } else { '' })"
Write-Output "OUTPUT_BYTES=$outBytes"
Write-Output "STATUS_FILE=$StatusFile"
Write-Output "ELAPSED_SEC=$elapsedSec"

if (-not $isOk) {
    Write-Output "RAW_LOG_FILE=$RawLogFile"
    Write-Output ("ERRORS=" + ($errorMessages -join ' | '))
    if ($execRes.StderrLines.Count -gt 0) {
        Write-Output "=== STDERR TAIL ==="
        $execRes.StderrLines | Select-Object -Last 15 | ForEach-Object { Write-Output $_ }
    }
    exit $(if ($execRes.ExitCode -ne 0) { $execRes.ExitCode } else { 1 })
}
