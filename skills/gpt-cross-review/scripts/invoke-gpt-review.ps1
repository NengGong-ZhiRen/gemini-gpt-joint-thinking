<#
.SYNOPSIS
  Invoke local bundled OpenAI Codex CLI (ChatGPT Pro subscription) for independent cross-AI review and symmetric debate.

.DESCRIPTION
  v2.1.3 hardening:
  - Unified single-read input snapshot: reads brief/attachments raw bytes once in memory and stages
    all submitted images before hashing, guaranteeing byte-identical materials across stdin payload,
    status JSON, and manifest start-attempt (-ExpectedSubmittedSig).
  - Never overwrites frozen start-attempt materials_submitted on finish; propagates exit 2 (STALE)
    when upstream dependencies OR submitted input files mutate mid-flight, and exit 3 (SUPERSEDED)
    when superseded by a newer concurrent retry without clobbering the newer attempt's output.
  - Supports optional -RunId for explicit caller correlation while preserving auto-generated defaults.
  - Forbids -ResumeSessionId on blind/initial rounds (debate-r1, review single-shot modes) and neutral synthesize.
  - Validates submitted images across ALL rounds (r1, review, r2, r3, synthesize) against manifest.
  - Derives default -OutputFile inside manifest run directory when -ManifestFile is set and -OutputFile is omitted;
    pre-checks output containment, slot conflicts, and -DryRunPayloadFile collisions BEFORE starting Codex.
  - Best-effort recovery from RUNNING to FAILED if post-start exception occurs (never overwrites STALE/SUPERSEDED).
  - Provider-aware path resolution (safe under interactive Set-Location).
  - PS 5.1 & PS 7 compatible Store OpenAI.Codex Appx lookup (Get-AppxPackage + AppModel registry fallback)
    and PATH .exe-priority / .cmd wrapper resolution.
  - Anchored ChatGPT login check (supports stderr & stdout) and CODEX_API_KEY billing guard.
  - Explicit web_search=disabled by default (web_search=live when -WebSearch is set).
  - Async stdin writing with broken-pipe detection, shared wall-clock deadline, process-tree kill fallback,
    bounded 2s cleanup drain, and outer try/finally temp cleanup.
  - Pure ASCII script source for Windows PowerShell 5.1 and PowerShell 7 compatibility.
#>
[CmdletBinding()]
param(
    [string]$BriefFile,
    [string]$Prompt,
    [ValidateSet('research', 'layout', 'circuit', 'general', 'debate-r1', 'debate-r2', 'debate-r3', 'synthesize', 'custom')]
    [string]$Mode = 'research',
    [ValidateSet('', 'none', 'general', 'research', 'circuit', 'layout')]
    [string]$Domain = '',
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
    [switch]$DryRun,
    [string]$DryRunPayloadFile,
    [string]$DebateId,
    [string]$ManifestFile,
    [ValidateSet('', 'precommit', 'r1', 'r2', 'r3', 'review', 'synthesize')]
    [string]$Round = '',
    [string]$RunId,
    [string]$CodexPath,
    [switch]$PreferPathCodex
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$resumeParamBound = $PSBoundParameters.ContainsKey('ResumeSessionId')
$domainParamBound = $PSBoundParameters.ContainsKey('Domain')
$roundParamBound = $PSBoundParameters.ContainsKey('Round')

$Mode = $Mode.ToLowerInvariant()
$Domain = if ($Domain) { $Domain.ToLowerInvariant() } else { '' }
$ReasoningEffort = $ReasoningEffort.ToLowerInvariant()
$ServiceTier = $ServiceTier.ToLowerInvariant()
$Sandbox = $Sandbox.ToLowerInvariant()
$Round = if ($Round) { $Round.ToLowerInvariant() } else { '' }

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::InputEncoding = $utf8NoBom
    [Console]::OutputEncoding = $utf8NoBom
} catch {
    # Safe on console-less / redirected hosts
}
$OutputEncoding = $utf8NoBom

function Resolve-ProviderPath {
    param([string]$InputPath)
    if ([string]::IsNullOrWhiteSpace($InputPath)) { return '' }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InputPath)
}

function Test-IsPathInsideDir {
    param([string]$BaseDir, [string]$CandidatePath)
    $baseFull = [System.IO.Path]::GetFullPath($BaseDir).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $candFull = [System.IO.Path]::GetFullPath($CandidatePath)
    return $candFull.StartsWith($baseFull, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-OptionalProperty {
    param([object]$Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Test-IsStrictUuid {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return ($Value -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
}

function Test-IsDisallowedReportPath {
    param([string]$FilePath)
    $leaf = (Split-Path -Leaf $FilePath).ToLowerInvariant()
    if ($leaf -eq 'manifest.json') { return $true }
    if ($leaf -match '\.tmp\.') { return $true }
    if ($leaf.EndsWith('.raw.log') -or $leaf.EndsWith('.raw.jsonl') -or $leaf.EndsWith('.status.json') -or $leaf.EndsWith('.log')) {
        return $true
    }
    return $false
}

function Get-Sha256HexFile {
    param([string]$FilePath)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $bytes = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Get-Sha256HexBytes {
    param([AllowEmptyCollection()][byte[]]$Bytes)
    $buf = if ($null -eq $Bytes) { New-Object byte[] 0 } else { $Bytes }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($buf)
        return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Decode-Utf8Bytes {
    param([AllowEmptyCollection()][byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        return $utf8NoBom.GetString($Bytes, 3, $Bytes.Length - 3)
    }
    return $utf8NoBom.GetString($Bytes)
}

function Get-SubmittedSignatureFromItems {
    param(
        [string]$BriefSha,
        [object[]]$AttMeta,
        [object[]]$ImgMeta
    )
    $list = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($BriefSha)) { $list.Add("brief:$($BriefSha.ToLowerInvariant())") }
    foreach ($am in @($AttMeta)) {
        if ($null -eq $am) { continue }
        $s = ([string](Get-OptionalProperty -Obj $am -Name 'sha256')).ToLowerInvariant()
        if ($s) { $list.Add("attachment:$s") }
    }
    foreach ($im in @($ImgMeta)) {
        if ($null -eq $im) { continue }
        $s = ([string](Get-OptionalProperty -Obj $im -Name 'sha256')).ToLowerInvariant()
        if ($s) { $list.Add("image:$s") }
    }
    if ($list.Count -eq 0) { return '' }
    $arr = [string[]]$list.ToArray()
    [Array]::Sort($arr, [System.StringComparer]::Ordinal)
    return ($arr -join '|')
}

function Test-AttemptAlreadySuperseded {
    param(
        [string]$TargetManifestPath,
        [string]$TargetRunId
    )
    if ([string]::IsNullOrWhiteSpace($TargetManifestPath) -or [string]::IsNullOrWhiteSpace($TargetRunId)) { return $false }
    try {
        if (-not (Test-Path -LiteralPath $TargetManifestPath)) { return $false }
        $m = [System.IO.File]::ReadAllText($TargetManifestPath, $utf8NoBom) | ConvertFrom-Json
        foreach ($a in @(Get-OptionalProperty -Obj $m -Name 'attempts')) {
            if ($null -eq $a) { continue }
            if ([string](Get-OptionalProperty -Obj $a -Name 'run_id') -eq $TargetRunId) {
                return ([string](Get-OptionalProperty -Obj $a -Name 'status') -eq 'SUPERSEDED')
            }
        }
    } catch {}
    return $false
}

function Get-SafeBacktickFence {
    param([string]$Text)
    $maxRun = 0
    foreach ($m in [regex]::Matches($Text, '`+')) {
        if ($m.Length -gt $maxRun) { $maxRun = $m.Length }
    }
    $len = [Math]::Max(3, $maxRun + 1)
    return ('`' * $len)
}

function Resolve-CodexBinary {
    param(
        [string]$ExplicitPath,
        [bool]$SkipAppx = $false
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        $normExp = Resolve-ProviderPath $ExplicitPath
        if (-not (Test-Path -LiteralPath $normExp)) {
            throw "Specified -CodexPath not found: $(Split-Path -Leaf $normExp)"
        }
        $rp = (Resolve-Path -LiteralPath $normExp).Path
        $ext = [System.IO.Path]::GetExtension($rp).ToLowerInvariant()
        if ($ext -eq '.ps1') {
            throw "Unsupported -CodexPath script type (.ps1); specify codex.exe or codex.cmd."
        }
        $runner = if ($ext -in @('.cmd', '.bat')) { 'cmd' } else { 'direct' }
        return [PSCustomObject]@{ Path = $rp; Source = 'custom'; Runner = $runner }
    }

    if (-not $SkipAppx) {
        try {
            $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue |
                Sort-Object { [Version]$_.Version } -Descending |
                Select-Object -First 1
            if ($pkg -and $pkg.InstallLocation) {
                $bundled = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
                if (Test-Path -LiteralPath $bundled) {
                    return [PSCustomObject]@{ Path = $bundled; Source = 'appx'; Runner = 'direct' }
                }
            }
        } catch {}

        try {
            $regBase = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages'
            if (Test-Path -LiteralPath $regBase) {
                $candidates = New-Object System.Collections.Generic.List[object]
                foreach ($k in (Get-ChildItem -LiteralPath $regBase -ErrorAction SilentlyContinue)) {
                    if ($k.PSChildName -like 'OpenAI.Codex_*') {
                        $props = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
                        $root = Get-OptionalProperty -Obj $props -Name 'PackageRootFolder'
                        if ($root) {
                            $exe = Join-Path ([string]$root) 'app\resources\codex.exe'
                            if (Test-Path -LiteralPath $exe) {
                                $verMatch = [regex]::Match($k.PSChildName, '^OpenAI\.Codex_([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)_')
                                $verObj = if ($verMatch.Success) { [Version]$verMatch.Groups[1].Value } else { [Version]'0.0.0.0' }
                                $candidates.Add([PSCustomObject]@{ Version = $verObj; Path = $exe })
                            }
                        }
                    }
                }
                $best = $candidates | Sort-Object Version -Descending | Select-Object -First 1
                if ($null -ne $best) {
                    return [PSCustomObject]@{ Path = $best.Path; Source = 'appx'; Runner = 'direct' }
                }
            }
        } catch {}
    }

    $cmds = @(Get-Command codex -CommandType Application -All -ErrorAction SilentlyContinue)
    $exeCmd = $cmds | Where-Object { $_.Source -and ([System.IO.Path]::GetExtension($_.Source).ToLowerInvariant() -eq '.exe') } | Select-Object -First 1
    if ($null -ne $exeCmd) {
        return [PSCustomObject]@{ Path = $exeCmd.Source; Source = 'path'; Runner = 'direct' }
    }
    $cmdShim = $cmds | Where-Object { $_.Source -and ([System.IO.Path]::GetExtension($_.Source).ToLowerInvariant() -in @('.cmd', '.bat')) } | Select-Object -First 1
    if ($null -ne $cmdShim) {
        return [PSCustomObject]@{ Path = $cmdShim.Source; Source = 'path'; Runner = 'cmd' }
    }

    throw "Cannot locate codex.exe. Install the OpenAI Codex Windows app or @openai/codex CLI first."
}

function Expand-PathInputs {
    param([string[]]$Items, [string]$ListFile)
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $Items) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $rawTrim = $entry.Trim().Trim('"')
        if ($rawTrim.Contains(';') -and (-not (Test-Path -LiteralPath (Resolve-ProviderPath $rawTrim)))) {
            foreach ($piece in ($rawTrim -split ';')) {
                $trimmed = $piece.Trim().Trim('"')
                if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                    $result.Add((Resolve-ProviderPath $trimmed))
                }
            }
        } else {
            $result.Add((Resolve-ProviderPath $rawTrim))
        }
    }
    if ($ListFile) {
        $normList = Resolve-ProviderPath $ListFile
        if (-not (Test-Path -LiteralPath $normList)) {
            throw "List file not found: $(Split-Path -Leaf $normList)"
        }
        $lines = [System.IO.File]::ReadAllLines((Resolve-Path -LiteralPath $normList).Path, $utf8NoBom)
        foreach ($line in $lines) {
            $trimmed = $line.Trim().Trim('"')
            if (-not [string]::IsNullOrWhiteSpace($trimmed) -and -not $trimmed.StartsWith('#')) {
                $result.Add((Resolve-ProviderPath $trimmed))
            }
        }
    }
    return @($result)
}

function Get-TaggedBlock {
    param([string]$RawText, [string]$StartMarker, [string]$EndMarker)
    $sIdx = $RawText.IndexOf($StartMarker, [System.StringComparison]::Ordinal)
    $eIdx = if ($sIdx -ge 0) { $RawText.IndexOf($EndMarker, $sIdx + $StartMarker.Length, [System.StringComparison]::Ordinal) } else { -1 }
    if ($sIdx -ge 0 -and $eIdx -gt $sIdx) {
        $innerStart = $sIdx + $StartMarker.Length
        return $RawText.Substring($innerStart, $eIdx - $innerStart).Trim()
    }
    return ''
}

function Get-ModePreamble {
    param([string]$SelectedMode, [string]$SelectedDomain)
    $domainForPrompt = if ($SelectedMode -eq 'synthesize') { '' } else { $SelectedDomain }
    if ($SelectedMode -eq 'custom' -and [string]::IsNullOrWhiteSpace($domainForPrompt)) { return '' }
    $promptsPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'references\review-prompts.md'
    if (-not (Test-Path -LiteralPath $promptsPath)) {
        throw "Required prompt template file not found: references\review-prompts.md"
    }
    $raw = [System.IO.File]::ReadAllText($promptsPath, $utf8NoBom)
    $blocks = New-Object System.Collections.Generic.List[string]

    if ($SelectedMode -ne 'custom') {
        $specific = Get-TaggedBlock -RawText $raw -StartMarker "<!-- MODE:$SelectedMode -->" -EndMarker "<!-- END:$SelectedMode -->"
        if ([string]::IsNullOrWhiteSpace($specific)) {
            throw "Required prompt block '<!-- MODE:$SelectedMode -->' is missing or empty in references\review-prompts.md."
        }
        $blocks.Add($specific)
    }

    if (-not [string]::IsNullOrWhiteSpace($domainForPrompt)) {
        $domainBlock = Get-TaggedBlock -RawText $raw -StartMarker "<!-- DOMAIN:$domainForPrompt -->" -EndMarker "<!-- END:DOMAIN:$domainForPrompt -->"
        if ([string]::IsNullOrWhiteSpace($domainBlock)) {
            throw "Required domain checklist block '<!-- DOMAIN:$domainForPrompt -->' is missing or empty in references\review-prompts.md."
        }
        $blocks.Add($domainBlock)
    }

    if ($SelectedMode -ne 'custom' -and $SelectedMode -ne 'synthesize') {
        $shared = Get-TaggedBlock -RawText $raw -StartMarker '<!-- MODE:shared-rules -->' -EndMarker '<!-- END:shared-rules -->'
        if ([string]::IsNullOrWhiteSpace($shared)) {
            throw "Required prompt block '<!-- MODE:shared-rules -->' is missing or empty in references\review-prompts.md."
        }
        $blocks.Add($shared)
    }

    return [string]::Join("`n`n", $blocks)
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
            if ($backslashes -gt 0) { [void]$sb.Append('\', $backslashes * 2); $backslashes = 0 }
            [void]$sb.Append('\"')
        } else {
            if ($backslashes -gt 0) { [void]$sb.Append('\', $backslashes); $backslashes = 0 }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\', $backslashes * 2) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Stop-ProcessTreeSafe {
    param([System.Diagnostics.Process]$Proc, [int]$WaitBudgetMs = 2000)
    $killExit = -1
    try {
        $global:LASTEXITCODE = 0
        & taskkill.exe /T /F /PID $Proc.Id 2>$null | Out-Null
        $killExit = $LASTEXITCODE
    } catch { $killExit = -1 }
    try {
        if (-not $Proc.HasExited) {
            if ($PSVersionTable.PSVersion.Major -ge 6) {
                try { $Proc.Kill($true) } catch { try { $Proc.Kill() } catch {} }
            } else {
                try { $Proc.Kill() } catch {}
            }
        }
    } catch {}
    try { [void]$Proc.WaitForExit([Math]::Max(200, $WaitBudgetMs)) } catch {}
    return ($Proc.HasExited -and ($killExit -eq 0 -or $Proc.HasExited))
}

function Invoke-ProcessCaptured {
    param(
        [string]$FilePath,
        [string]$Runner = 'direct',
        [string[]]$Arguments,
        [string]$StdinText,
        [int]$TimeoutSeconds
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($Runner -eq 'cmd') {
        $psi.FileName = $env:ComSpec
        $cmdLine = (Escape-WindowsArg $FilePath) + ' ' + (($Arguments | ForEach-Object { Escape-WindowsArg $_ }) -join ' ')
        $psi.Arguments = '/d /s /c "' + $cmdLine + '"'
    } else {
        $psi.FileName = $FilePath
        $psi.Arguments = (($Arguments | ForEach-Object { Escape-WindowsArg $_ }) -join ' ')
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = ($null -ne $StdinText)
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    $timeoutMs = [Math]::Max(1, $TimeoutSeconds) * 1000
    $deadlineSw = [System.Diagnostics.Stopwatch]::StartNew()

    if (-not $proc.Start()) {
        $proc.Dispose()
        throw "Failed to start Codex process."
    }

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    $timedOut = $false
    $stdinWriteFailed = $false
    $writeTask = $null

    try {
        if ($null -ne $StdinText) {
            $stdinBytes = $utf8NoBom.GetBytes($StdinText)
            if ($stdinBytes.Length -gt 0) {
                $writeTask = $proc.StandardInput.BaseStream.WriteAsync($stdinBytes, 0, $stdinBytes.Length)
                $remMs = [int][Math]::Max(0, $timeoutMs - $deadlineSw.ElapsedMilliseconds)
                $writeDone = $false
                try {
                    $writeDone = $writeTask.Wait($remMs)
                    if ($writeDone -and $writeTask.IsFaulted) { $stdinWriteFailed = $true }
                } catch {
                    $stdinWriteFailed = $true
                    $writeDone = $true
                }
                if (-not $writeDone) {
                    $timedOut = $true
                    $null = Stop-ProcessTreeSafe -Proc $proc -WaitBudgetMs 1500
                    try { $proc.StandardInput.Close() } catch {}
                    try { [void]$writeTask.Wait(500) } catch {}
                } else {
                    try { $proc.StandardInput.BaseStream.Flush() } catch { $stdinWriteFailed = $true }
                    try { $proc.StandardInput.Close() } catch {}
                }
            } else {
                try { $proc.StandardInput.Close() } catch {}
            }
        }

        if (-not $timedOut) {
            $remMs = [int][Math]::Max(0, $timeoutMs - $deadlineSw.ElapsedMilliseconds)
            if ($remMs -le 0 -or (-not $proc.WaitForExit($remMs))) {
                $timedOut = $true
                $null = Stop-ProcessTreeSafe -Proc $proc -WaitBudgetMs 1500
            }
        }

        $drainSw = [System.Diagnostics.Stopwatch]::StartNew()
        $drainBudget = 2000
        $remDrain = [int][Math]::Max(100, $drainBudget - $drainSw.ElapsedMilliseconds)
        try { [void]$stdoutTask.Wait($remDrain) } catch {}
        $remDrain = [int][Math]::Max(100, $drainBudget - $drainSw.ElapsedMilliseconds)
        try { [void]$stderrTask.Wait($remDrain) } catch {}

        $outRaw = if ($stdoutTask.IsCompleted -and -not $stdoutTask.IsFaulted) { $stdoutTask.Result } else { '' }
        $errRaw = if ($stderrTask.IsCompleted -and -not $stderrTask.IsFaulted) { $stderrTask.Result } else { '' }
        $exitCode = if ($timedOut) { 124 } else { $proc.ExitCode }
    } finally {
        if ($null -ne $writeTask -and $writeTask.IsFaulted) { $null = $writeTask.Exception }
        $proc.Dispose()
    }

    $outLines = if ([string]::IsNullOrEmpty($outRaw)) { @() } else { $outRaw -split "`r?`n" }
    $errLines = if ([string]::IsNullOrEmpty($errRaw)) { @() } else { $errRaw -split "`r?`n" }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        TimedOut = $timedOut
        StdinWriteFailed = $stdinWriteFailed
        StdoutLines = @($outLines)
        StderrLines = @($errLines)
    }
}

function Parse-CleanCodexVersion {
    param([string[]]$StdoutLines)
    foreach ($ln in $StdoutLines) {
        $t = $ln.Trim()
        if ([string]::IsNullOrWhiteSpace($t)) { continue }
        $m = [regex]::Match($t, 'codex[- ]cli\s+[0-9A-Za-z._\-]+')
        if ($m.Success) { return $m.Value }
        if ($t -match '^[A-Za-z0-9._\-\s]{1,64}$') { return $t }
    }
    return 'unknown'
}

# 1. Validate Mode <-> Round consistency, explicit ResumeSessionId, blind-round resume ban, and zero-API-billing guard
$inferredRound = switch ($Mode) {
    'debate-r1' { 'r1' }
    'debate-r2' { 'r2' }
    'debate-r3' { 'r3' }
    'synthesize' { 'synthesize' }
    default { 'review' }
}
$effectiveRound = if ($roundParamBound -and $Round) { $Round } else { $inferredRound }
if ($roundParamBound -and $Round) {
    if ($Mode -in @('debate-r1', 'debate-r2', 'debate-r3', 'synthesize') -and ($Round -ne $inferredRound)) {
        throw "MODE_ROUND_CONFLICT: -Mode '$Mode' requires round '$inferredRound', got '$Round'."
    }
    if ($Mode -in @('research', 'layout', 'circuit', 'general') -and ($Round -ne 'review')) {
        throw "MODE_ROUND_CONFLICT: single-shot -Mode '$Mode' requires round 'review', got '$Round'."
    }
}

if ($resumeParamBound) {
    if (-not (Test-IsStrictUuid -Value $ResumeSessionId)) {
        throw "INVALID_RESUME_SESSION_UUID: -ResumeSessionId must be a strict non-empty UUID."
    }
    # P0-2: Blind first rounds and neutral synthesis MUST start a fresh session (never reuse historical thread!)
    if ($Mode -in @('debate-r1', 'research', 'layout', 'circuit', 'general', 'synthesize') -or $effectiveRound -in @('r1', 'precommit', 'review', 'synthesize')) {
        throw "RESUME_FORBIDDEN_ON_BLIND_ROUND: -ResumeSessionId is not allowed for mode '$Mode' (round '$effectiveRound'). Start a fresh session."
    }
}

if (-not [string]::IsNullOrWhiteSpace($env:CODEX_API_KEY)) {
    throw "BLOCKED: CODEX_API_KEY environment variable is set. Unset CODEX_API_KEY before running so codex exec cannot silently bill an API key instead of your ChatGPT subscription."
}

# 2. Outer try/finally covering unified input snapshot (single-read text + staged images),
#    pre-flight gate, atomic start-attempt, execution, manifest record, and guaranteed temp cleanup
$runId = if (-not [string]::IsNullOrWhiteSpace($RunId)) { $RunId.Trim() } else { (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6)) }
$stageDir = Join-Path $env:TEMP "gpt-cross-review-stage-$runId"
$stagedTempDirCreated = $false
$tempOutputFile = ''
$publishedFormalOutput = $false
$startedInManifest = $false
$finalizedInManifest = $false
$resolvedManifest = $null
$manifestScript = Join-Path $PSScriptRoot 'debate-manifest.ps1'

try {
    # Validate and freeze ALL inputs ONCE before gate / start-attempt / Codex
    $briefContent = ''
    $briefShaFull = ''
    $resolvedBrief = $null
    if ($BriefFile) {
        $normBrief = Resolve-ProviderPath $BriefFile
        if (-not (Test-Path -LiteralPath $normBrief)) {
            throw "BriefFile not found: $(Split-Path -Leaf $normBrief)"
        }
        $resolvedBrief = (Resolve-Path -LiteralPath $normBrief).Path
        $briefRawBytes = [System.IO.File]::ReadAllBytes($resolvedBrief)
        $briefShaFull = Get-Sha256HexBytes -Bytes $briefRawBytes
        $briefContent = Decode-Utf8Bytes -Bytes $briefRawBytes
    }

    $attachInputs = @(Expand-PathInputs -Items $AttachFile -ListFile $AttachListFile)
    $attachedMeta = New-Object System.Collections.Generic.List[object]
    $attachedBlocks = New-Object System.Collections.Generic.List[string]
    $resolvedAttachPaths = New-Object System.Collections.Generic.List[string]
    $substantiveAttachCount = 0
    foreach ($att in $attachInputs) {
        if (-not (Test-Path -LiteralPath $att)) {
            throw "AttachFile not found: $(Split-Path -Leaf $att)"
        }
        $rp = (Resolve-Path -LiteralPath $att).Path
        $resolvedAttachPaths.Add($rp)
        $attRawBytes = [System.IO.File]::ReadAllBytes($rp)
        $shaFull = Get-Sha256HexBytes -Bytes $attRawBytes
        $txt = Decode-Utf8Bytes -Bytes $attRawBytes
        if (-not [string]::IsNullOrWhiteSpace($txt)) { $substantiveAttachCount++ }
        $bytes = [int64]$attRawBytes.Length
        $sha12 = $shaFull.Substring(0, 12)
        $leaf = Split-Path -Leaf $rp
        $fence = Get-SafeBacktickFence -Text $txt
        $attachedMeta.Add([PSCustomObject][ordered]@{ name = $leaf; bytes = $bytes; sha256_12 = $sha12; sha256 = $shaFull })
        $attachedBlocks.Add("### Attached File: $leaf (bytes=$bytes, sha256=$sha12)`n${fence}text`n$txt`n${fence}")
    }

    $imageInputs = @(Expand-PathInputs -Items $Image -ListFile $ImageListFile)
    $resolvedImageOrigPaths = New-Object System.Collections.Generic.List[string]
    $resolvedImages = New-Object System.Collections.Generic.List[string]
    $imageMeta = New-Object System.Collections.Generic.List[object]
    $imgIdx = 0
    foreach ($img in $imageInputs) {
        if (-not (Test-Path -LiteralPath $img)) {
            throw "Image file not found: $(Split-Path -Leaf $img)"
        }
        $rp = (Resolve-Path -LiteralPath $img).Path
        $resolvedImageOrigPaths.Add($rp)
        if (-not $stagedTempDirCreated) {
            New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
            $stagedTempDirCreated = $true
        }
        $ext = [System.IO.Path]::GetExtension($rp)
        $stagedPath = Join-Path $stageDir ("img_$imgIdx$ext")
        Copy-Item -LiteralPath $rp -Destination $stagedPath -Force
        $resolvedImages.Add($stagedPath)
        $stagedItem = Get-Item -LiteralPath $stagedPath
        $shaFull = Get-Sha256HexFile -FilePath $stagedPath
        $imageMeta.Add([PSCustomObject][ordered]@{ name = (Split-Path -Leaf $rp); bytes = [int64]$stagedItem.Length; sha256_12 = $shaFull.Substring(0, 12); sha256 = $shaFull })
        $imgIdx++
    }

    $expectedSubmittedSig = Get-SubmittedSignatureFromItems -BriefSha $briefShaFull -AttMeta @($attachedMeta.ToArray()) -ImgMeta @($imageMeta.ToArray())

    $hasSubstantivePrompt = -not [string]::IsNullOrWhiteSpace($Prompt)
    $hasSubstantiveBrief = -not [string]::IsNullOrWhiteSpace($briefContent)
    $hasSubstantiveAttachments = ($substantiveAttachCount -gt 0)
    if (-not ($hasSubstantivePrompt -or $hasSubstantiveBrief -or $hasSubstantiveAttachments)) {
        throw "No substantive input after expanding arguments and list files. Provide non-empty -BriefFile, -Prompt, or non-empty -AttachFile / -AttachListFile."
    }

    # 3. Resolve optional manifest metadata, build gate params, and run pre-flight gate
    $manifestDir = $null
    $manifestObj = $null
    $manifestSummaryBlock = ''
    $gateParamsBase = $null

    if ($ManifestFile) {
        $normMan = Resolve-ProviderPath $ManifestFile
        if (-not (Test-Path -LiteralPath $normMan)) {
            throw "ManifestFile not found: $(Split-Path -Leaf $normMan)"
        }
        $resolvedManifest = (Resolve-Path -LiteralPath $normMan).Path
        $manifestDir = Split-Path -Parent $resolvedManifest
        $manifestObj = [System.IO.File]::ReadAllText($resolvedManifest, $utf8NoBom) | ConvertFrom-Json
        $mDebateId = [string](Get-OptionalProperty -Obj $manifestObj -Name 'debate_id')
        if ($DebateId -and ($DebateId -ne $mDebateId)) {
            throw "DEBATE_ID_MISMATCH: provided DebateId does not match manifest."
        }
        if (-not $DebateId) { $DebateId = $mDebateId }

        $mDomain = [string](Get-OptionalProperty -Obj $manifestObj -Name 'domain')
        if ($domainParamBound -and $Domain -and ($Domain -ne 'none') -and ($Mode -ne 'synthesize') -and $mDomain -and ($Domain -ne $mDomain)) {
            throw "DOMAIN_MISMATCH_WITH_MANIFEST: provided -Domain '$Domain' conflicts with manifest domain '$mDomain'."
        }
        if ((-not $domainParamBound) -and ($Mode -in @('debate-r1', 'debate-r2', 'debate-r3', 'synthesize'))) {
            if ($mDomain -in @('general', 'research', 'circuit', 'layout')) { $Domain = $mDomain }
        }

        if (-not (Test-Path -LiteralPath $manifestScript)) {
            throw "Manifest helper script not found: debate-manifest.ps1"
        }

        $gateParamsBase = @{
            ManifestFile = $resolvedManifest
            DebateId = $DebateId
            Role = 'gpt'
            Stage = $effectiveRound
        }
        if ($resumeParamBound) { $gateParamsBase['ResumeSessionId'] = $ResumeSessionId }
        if ($resolvedBrief) { $gateParamsBase['SubmittedBriefFile'] = $resolvedBrief }
        if ($resolvedAttachPaths.Count -gt 0) { $gateParamsBase['SubmittedAttachFile'] = @($resolvedAttachPaths.ToArray()) }
        # Pass submitted images on ALL rounds (r1, review, r2, r3, synthesize)!
        if ($resolvedImageOrigPaths.Count -gt 0) { $gateParamsBase['SubmittedImage'] = @($resolvedImageOrigPaths.ToArray()) }

        if ($effectiveRound -in @('r1', 'review')) {
            $gateParamsBase['VerifySubmitted'] = $true
        } elseif ($effectiveRound -in @('r2', 'r3', 'synthesize')) {
            $gateParamsBase['VerifyCandidates'] = $true
            $candList = New-Object System.Collections.Generic.List[string]
            if ($resolvedBrief) { $candList.Add($resolvedBrief) }
            foreach ($ap in $resolvedAttachPaths) { $candList.Add($ap) }
            if ($candList.Count -gt 0) { $gateParamsBase['CandidateFile'] = @($candList.ToArray()) }
        } elseif ($resumeParamBound) {
            $gateParamsBase['Stage'] = 'resume'
        }

        # Fast pre-flight read-only gate check BEFORE touching Codex or DryRun
        $preCheckParams = @{}
        foreach ($k in $gateParamsBase.Keys) { $preCheckParams[$k] = $gateParamsBase[$k] }
        $preCheckParams['Action'] = 'check-gate'
        $global:LASTEXITCODE = 0
        $gateOut = & $manifestScript @preCheckParams
        if ($LASTEXITCODE -ne 0) {
            $gateSummary = ($gateOut | ForEach-Object { [string]$_ }) -join '; '
            throw "MANIFEST GATE BLOCKED ($effectiveRound): $gateSummary"
        }

        if ($Mode -eq 'synthesize') {
            $global:LASTEXITCODE = 0
            $inspOut = & $manifestScript -Action inspect -ManifestFile $resolvedManifest -DebateId $DebateId
            $inspMap = @{}
            foreach ($il in @($inspOut)) {
                $s = [string]$il
                $eqIdx = $s.IndexOf('=')
                if ($eqIdx -gt 0) { $inspMap[$s.Substring(0, $eqIdx)] = $s.Substring($eqIdx + 1) }
            }
            $isoToken = if ($inspMap.ContainsKey('R1_ISOLATION_STATUS')) { $inspMap['R1_ISOLATION_STATUS'] } else { 'R1_ISOLATION_UNVERIFIED' }
            $mWf = [string](Get-OptionalProperty -Obj $manifestObj -Name 'workflow')
            $mEarlyRaw = Get-OptionalProperty -Obj $manifestObj -Name 'early_stop_r3'
            $mEarly = ($mEarlyRaw -is [bool] -and $mEarlyRaw)
            $mEarlyReason = [string](Get-OptionalProperty -Obj $manifestObj -Name 'early_stop_reason')
            $selObj = Get-OptionalProperty -Obj $manifestObj -Name 'selected'
            $slotLines = New-Object System.Collections.Generic.List[string]
            if ($null -ne $selObj) {
                foreach ($sp in $selObj.PSObject.Properties) {
                    $sst = [string](Get-OptionalProperty -Obj $sp.Value -Name 'status')
                    $snm = [string](Get-OptionalProperty -Obj $sp.Value -Name 'name')
                    $ssha = [string](Get-OptionalProperty -Obj $sp.Value -Name 'sha256_12')
                    if ($sst -eq 'OK') { $slotLines.Add("- $($sp.Name): $snm (sha256=$ssha)") }
                }
            }
            $metaLines = New-Object System.Collections.Generic.List[string]
            $metaLines.Add("## Debate Manifest Metadata (Verified)")
            $metaLines.Add("DEBATE_ID=$DebateId")
            $metaLines.Add("WORKFLOW=$mWf")
            $metaLines.Add("DOMAIN=$mDomain")
            $metaLines.Add("EARLY_STOP_R3=$mEarly")
            $metaLines.Add("EARLY_STOP_REASON=$mEarlyReason")
            $metaLines.Add("R1_ISOLATION_STATUS=$isoToken")
            if ($inspMap.ContainsKey('UNCONFIRMED_READ_ATTEMPTS')) { $metaLines.Add("UNCONFIRMED_READ_ATTEMPTS=$($inspMap['UNCONFIRMED_READ_ATTEMPTS'])") }
            if ($inspMap.ContainsKey('UNCONFIRMED_READ_ITEMS')) { $metaLines.Add("UNCONFIRMED_READ_ITEMS=$($inspMap['UNCONFIRMED_READ_ITEMS'])") }
            if ($inspMap.ContainsKey('AMBIGUOUS_READ_CONFIRMATIONS')) { $metaLines.Add("AMBIGUOUS_READ_CONFIRMATIONS=$($inspMap['AMBIGUOUS_READ_CONFIRMATIONS'])") }
            $metaLines.Add("VERIFIED_SLOTS:")
            foreach ($sl in $slotLines) { $metaLines.Add($sl) }
            $manifestSummaryBlock = ($metaLines -join "`n")
        }
    }

    # Resolve effective domain (respecting explicit -Domain none!)
    $effectiveDomain = ''
    if ($domainParamBound) {
        $effectiveDomain = if ($Domain -eq 'none') { '' } else { $Domain }
    } elseif ($Domain -and $Domain -ne 'none') {
        $effectiveDomain = $Domain
    } elseif ($Mode -in @('general', 'research', 'circuit', 'layout')) {
        $effectiveDomain = $Mode
    }

    $preamble = ''
    if ((-not $resumeParamBound) -or $Mode -in @('debate-r2', 'debate-r3', 'synthesize')) {
        $preamble = Get-ModePreamble -SelectedMode $Mode -SelectedDomain $effectiveDomain
    }

    # 4. Prepare provider-normalized output/status/rawlog/dryrun paths & ALL collision/containment checks BEFORE Codex
    if (-not $OutputFile) {
        if ($resolvedManifest) {
            # Derive default output inside manifest run directory (gpt/) so it never spills to %TEMP% or fails containment!
            $defaultOutDir = Join-Path $manifestDir 'gpt'
            if (-not (Test-Path -LiteralPath $defaultOutDir)) { New-Item -ItemType Directory -Force -Path $defaultOutDir | Out-Null }
            $OutputFile = Join-Path $defaultOutDir "gpt-$effectiveRound-$runId.md"
        } else {
            $defaultOutDir = Join-Path $env:TEMP 'gpt-cross-review'
            if (-not (Test-Path -LiteralPath $defaultOutDir)) { New-Item -ItemType Directory -Force -Path $defaultOutDir | Out-Null }
            $OutputFile = Join-Path $defaultOutDir "gpt-review-$runId.md"
        }
    } else {
        $OutputFile = Resolve-ProviderPath $OutputFile
        if ($resolvedManifest) {
            if (Test-IsDisallowedReportPath -FilePath $OutputFile) {
                throw "DISALLOWED_OUTPUT_PATH: refusing disallowed report artifact name '$(Split-Path -Leaf $OutputFile)' when using -ManifestFile."
            }
            # Pre-check RunDir containment BEFORE starting Codex or locking RUNNING!
            if (-not (Test-IsPathInsideDir -BaseDir $manifestDir -CandidatePath $OutputFile)) {
                throw "OUTPUT_OUTSIDE_RUN_DIR: -OutputFile must be inside the debate run directory when -ManifestFile is specified."
            }
            # Pre-check active slot path exclusivity BEFORE starting Codex
            $selObjPre = Get-OptionalProperty -Obj $manifestObj -Name 'selected'
            $mySlotKey = "gpt:$effectiveRound"
            if ($null -ne $selObjPre) {
                foreach ($sp in $selObjPre.PSObject.Properties) {
                    if ($sp.Name -eq $mySlotKey) { continue }
                    if ([string](Get-OptionalProperty -Obj $sp.Value -Name 'status') -eq 'OK') {
                        $otherRel = [string](Get-OptionalProperty -Obj $sp.Value -Name 'rel_path')
                        if ($otherRel) {
                            $otherFull = [System.IO.Path]::GetFullPath((Join-Path $manifestDir ($otherRel.Replace('/', [System.IO.Path]::DirectorySeparatorChar))))
                            if ($otherFull -ieq $OutputFile) {
                                throw "DUPLICATE_SLOT_OUTPUT_PATH: -OutputFile collides with active slot '$($sp.Name)'."
                            }
                        }
                    }
                }
            }
        }
    }

    $tempOutputFile = "$OutputFile.tmp.$runId"
    $StatusFile = if ($StatusFile) { Resolve-ProviderPath $StatusFile } else { [System.IO.Path]::ChangeExtension($OutputFile, '.status.json') }
    $RawLogFile = if ($RawLogFile) { Resolve-ProviderPath $RawLogFile } else { [System.IO.Path]::ChangeExtension($OutputFile, '.raw.log') }
    $resolvedDryRunPayload = if ($DryRunPayloadFile) { Resolve-ProviderPath $DryRunPayloadFile } else { '' }

    if (($OutputFile -ieq $StatusFile) -or ($OutputFile -ieq $RawLogFile) -or ($StatusFile -ieq $RawLogFile)) {
        throw "OUTPUT_PATH_COLLISION: -OutputFile, -StatusFile, and -RawLogFile must resolve to distinct paths."
    }

    $inputPathSet = New-Object System.Collections.Generic.List[string]
    if ($resolvedBrief) { $inputPathSet.Add($resolvedBrief) }
    foreach ($ap in $resolvedAttachPaths) { $inputPathSet.Add($ap) }
    foreach ($ip in $resolvedImageOrigPaths) { $inputPathSet.Add($ip) }
    if ($resolvedManifest) { $inputPathSet.Add($resolvedManifest) }
    if ($AttachListFile) { $inputPathSet.Add((Resolve-ProviderPath $AttachListFile)) }
    if ($ImageListFile) { $inputPathSet.Add((Resolve-ProviderPath $ImageListFile)) }

    foreach ($inp in $inputPathSet) {
        if (($OutputFile -ieq $inp) -or ($StatusFile -ieq $inp) -or ($RawLogFile -ieq $inp)) {
            throw "OUTPUT_INPUT_COLLISION: output/status/rawlog path collides with an input or manifest file."
        }
        if ($resolvedDryRunPayload -and ($resolvedDryRunPayload -ieq $inp)) {
            throw "DRYRUN_PAYLOAD_PATH_COLLISION: -DryRunPayloadFile collides with an input or manifest file."
        }
    }
    if ($resolvedDryRunPayload -and (($resolvedDryRunPayload -ieq $OutputFile) -or ($resolvedDryRunPayload -ieq $StatusFile) -or ($resolvedDryRunPayload -ieq $RawLogFile))) {
        throw "DRYRUN_PAYLOAD_PATH_COLLISION: -DryRunPayloadFile collides with output/status/rawlog path."
    }

    if (-not $DryRun) {
        foreach ($targetFile in @($OutputFile, $StatusFile)) {
            $pDir = Split-Path -Parent $targetFile
            if ($pDir -and -not (Test-Path -LiteralPath $pDir)) { New-Item -ItemType Directory -Force -Path $pDir | Out-Null }
        }
        if ($SaveRawLog.IsPresent) {
            $rDir = Split-Path -Parent $RawLogFile
            if ($rDir -and -not (Test-Path -LiteralPath $rDir)) { New-Item -ItemType Directory -Force -Path $rDir | Out-Null }
        }
    }

    if ($WorkDir) {
        $normWork = Resolve-ProviderPath $WorkDir
        if (-not (Test-Path -LiteralPath $normWork)) { New-Item -ItemType Directory -Force -Path $normWork | Out-Null }
        $resolvedWorkDir = (Resolve-Path -LiteralPath $normWork).Path
    } elseif ($resolvedBrief) {
        $resolvedWorkDir = Split-Path -Parent $resolvedBrief
    } else {
        $fallbackWork = Join-Path $env:TEMP 'gpt-cross-review-work'
        if (-not (Test-Path -LiteralPath $fallbackWork)) { New-Item -ItemType Directory -Force -Path $fallbackWork | Out-Null }
        $resolvedWorkDir = $fallbackWork
    }

    # 5. Resolve Codex binary and verify anchored ChatGPT subscription login
    $codexInfo = Resolve-CodexBinary -ExplicitPath $CodexPath -SkipAppx $PreferPathCodex.IsPresent
    $codexBin = $codexInfo.Path
    $codexSource = $codexInfo.Source
    $codexRunner = $codexInfo.Runner

    $verRes = Invoke-ProcessCaptured -FilePath $codexBin -Runner $codexRunner -Arguments @('--version') -StdinText $null -TimeoutSeconds 15
    $codexVersion = Parse-CleanCodexVersion -StdoutLines $verRes.StdoutLines

    $loginRes = Invoke-ProcessCaptured -FilePath $codexBin -Runner $codexRunner -Arguments @('login', 'status') -StdinText $null -TimeoutSeconds 15
    # Official codex-cli 0.177.x writes 'Logged in using ChatGPT' to stderr (some builds use stdout)
    $loginCombined = (($loginRes.StdoutLines + $loginRes.StderrLines) -join "`n")
    if ($loginRes.ExitCode -ne 0 -or ($loginCombined -cnotmatch '(?m)^\s*Logged in using ChatGPT\b')) {
        throw "BLOCKED: Codex must be authenticated via ChatGPT subscription ('Logged in using ChatGPT'). Observed exit=$($loginRes.ExitCode)."
    }

    # 6. Build payload from frozen in-memory snapshot, handle DryRun, and run atomic start-attempt

    $parts = New-Object System.Collections.Generic.List[string]
    if ($preamble) { $parts.Add($preamble) }
    if ($manifestSummaryBlock) { $parts.Add($manifestSummaryBlock) }
    if ($hasSubstantivePrompt) { $parts.Add("## Task / Specific Questions`n$Prompt") }
    if ($hasSubstantiveBrief) {
        $briefName = Split-Path -Leaf $resolvedBrief
        $parts.Add("## Primary Brief ($briefName)`n$briefContent")
    }
    if ($attachedBlocks.Count -gt 0) {
        $manifestLines = $attachedMeta | ForEach-Object { "- $($_.name) ($($_.bytes) bytes, sha256=$($_.sha256_12))" }
        $parts.Add("## Inline Attached Materials (All Verified & Injected)`n" + ($manifestLines -join "`n") + "`n`n" + ($attachedBlocks -join "`n`n"))
    }
    $payload = [string]::Join("`n`n---`n`n", $parts)

    if (Test-Path -LiteralPath $tempOutputFile) { Remove-Item -LiteralPath $tempOutputFile -Force }

    $webSearchMode = if ($WebSearch.IsPresent) { 'live' } else { 'disabled' }
    $isResume = $resumeParamBound

    $cliArgs = New-Object System.Collections.Generic.List[string]
    $cliArgs.Add('exec')
    if ($isResume) { $cliArgs.Add('resume') }
    if (-not $UseUserConfig) { $cliArgs.Add('--ignore-user-config') }
    $cliArgs.Add('--skip-git-repo-check')

    if (-not $isResume) {
        if (-not $KeepSession) { $cliArgs.Add('--ephemeral') }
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
    $cliArgs.Add('-c')
    $cliArgs.Add("web_search=$webSearchMode")

    foreach ($imgPath in $resolvedImages) {
        $cliArgs.Add('-i')
        $cliArgs.Add($imgPath)
    }

    $cliArgs.Add('--json')
    $cliArgs.Add('-o')
    $cliArgs.Add($tempOutputFile)
    if ($isResume) { $cliArgs.Add($ResumeSessionId) }
    $cliArgs.Add('-')

    $effectiveSandbox = if ($isResume) { 'inherited-unknown' } else { $Sandbox }
    $effectiveAllowDirRead = if ($isResume) { 'inherited-unknown' } else { $AllowDirRead.IsPresent }
    $effectiveWorkDirName = if ($isResume) { 'inherited-unknown' } else { Split-Path -Leaf $resolvedWorkDir }
    $effectiveEphemeral = if ($isResume) { 'inherited-unknown' } else { -not $KeepSession.IsPresent }
    $effectiveServiceTier = if ($isResume -and $ServiceTier -eq 'default') { 'inherited-unknown' } else { $ServiceTier }
    $unverifiedList = New-Object System.Collections.Generic.List[string]
    if ($isResume) {
        foreach ($uf in @('sandbox', 'allow_dir_read', 'workdir', 'ephemeral')) { $unverifiedList.Add($uf) }
        if ($ServiceTier -eq 'default') { $unverifiedList.Add('service_tier') }
    }

    if ($DryRun) {
        if ($resolvedDryRunPayload) {
            $dpParent = Split-Path -Parent $resolvedDryRunPayload
            if ($dpParent -and -not (Test-Path -LiteralPath $dpParent)) {
                New-Item -ItemType Directory -Force -Path $dpParent | Out-Null
            }
            [System.IO.File]::WriteAllText($resolvedDryRunPayload, $payload, $utf8NoBom)
        }
        Write-Output "STATUS=DRY_RUN"
        Write-Output "RUN_ID=$runId"
        if ($DebateId) { Write-Output "DEBATE_ID=$DebateId" }
        Write-Output "CODEX_SOURCE=$codexSource"
        Write-Output "CODEX_VERSION=$codexVersion"
        Write-Output "LOGIN=Logged in using ChatGPT"
        Write-Output "MODE=$Mode"
        Write-Output "DOMAIN=$effectiveDomain"
        Write-Output "MODEL=$Model"
        Write-Output "REASONING_EFFORT=$ReasoningEffort"
        Write-Output "REQUESTED_SERVICE_TIER=$ServiceTier"
        Write-Output "EFFECTIVE_SERVICE_TIER=$effectiveServiceTier"
        Write-Output "WEB_SEARCH_MODE=$webSearchMode"
        Write-Output "RESUME_REQUESTED=$isResume"
        Write-Output "REQUESTED_SANDBOX=$Sandbox"
        Write-Output "EFFECTIVE_SANDBOX=$effectiveSandbox"
        Write-Output "REQUESTED_ALLOW_DIR_READ=$($AllowDirRead.IsPresent)"
        Write-Output "EFFECTIVE_ALLOW_DIR_READ=$effectiveAllowDirRead"
        Write-Output "REQUESTED_WORKDIR=$resolvedWorkDir"
        Write-Output "EFFECTIVE_WORKDIR=$(if ($isResume) { 'inherited-unknown' } else { $resolvedWorkDir })"
        Write-Output "EFFECTIVE_EPHEMERAL=$effectiveEphemeral"
        Write-Output "OUTPUT_FILE=$OutputFile"
        Write-Output "ATTACHED_COUNT=$($attachedMeta.Count)"
        Write-Output "IMAGES_COUNT=$($resolvedImages.Count)"
        Write-Output "ARGS=$($cliArgs -join ' ')"
        Write-Output "PAYLOAD_CHARS=$($payload.Length)"
        exit 0
    }

    # Atomic lock-check-freeze BEFORE launching Codex (verifies ExpectedSubmittedSig == disk!)
    if ($resolvedManifest) {
        $startParams = @{}
        foreach ($k in $gateParamsBase.Keys) { $startParams[$k] = $gateParamsBase[$k] }
        $startParams['Action'] = 'start-attempt'
        $startParams['Round'] = $effectiveRound
        $startParams['RunId'] = $runId
        $startParams['OutputFile'] = $OutputFile
        if ($expectedSubmittedSig) { $startParams['ExpectedSubmittedSig'] = $expectedSubmittedSig }
        $global:LASTEXITCODE = 0
        $startOut = & $manifestScript @startParams
        if ($LASTEXITCODE -ne 0) {
            throw "MANIFEST START-ATTEMPT BLOCKED ($effectiveRound): $(($startOut | ForEach-Object { [string]$_ }) -join '; ')"
        }
        $startedInManifest = $true
    }

    # 7. Execute Codex with shared deadline
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $execRes = Invoke-ProcessCaptured -FilePath $codexBin -Runner $codexRunner -Arguments @($cliArgs) -StdinText $payload -TimeoutSeconds $TimeoutSec
    $sw.Stop()

    $threadIdsSeen = New-Object System.Collections.Generic.List[string]
    $threadId = ''
    $turnCompleted = $false
    $turnFailed = $false
    $hasCodexErrorEvent = $false
    $usageObj = $null
    $errorCategories = New-Object System.Collections.Generic.List[string]

    foreach ($line in $execRes.StdoutLines) {
        $t = $line.Trim()
        if (-not $t.StartsWith('{')) { continue }
        try {
            $ev = $t | ConvertFrom-Json
            $evType = [string](Get-OptionalProperty -Obj $ev -Name 'type')
            switch ($evType) {
                'thread.started' {
                    $tid = Get-OptionalProperty -Obj $ev -Name 'thread_id'
                    if ($null -ne $tid -and -not [string]::IsNullOrWhiteSpace([string]$tid)) {
                        $tidStr = [string]$tid
                        if ($threadIdsSeen -notcontains $tidStr) { $threadIdsSeen.Add($tidStr) }
                        $threadId = $tidStr
                    }
                }
                'turn.completed' {
                    $turnCompleted = $true
                    $u = Get-OptionalProperty -Obj $ev -Name 'usage'
                    if ($null -ne $u) { $usageObj = $u }
                }
                'turn.failed' { $turnFailed = $true }
                'error' { $hasCodexErrorEvent = $true }
            }
        } catch {}
    }

    $conflictingThreadId = ($threadIdsSeen.Count -gt 1)
    if ($conflictingThreadId) { $errorCategories.Add('CONFLICTING_THREAD_ID') }

    $tempExists = Test-Path -LiteralPath $tempOutputFile
    $finalText = ''
    if ($tempExists) { $finalText = [System.IO.File]::ReadAllText($tempOutputFile, $utf8NoBom) }
    $hasNonEmptyOutput = (-not [string]::IsNullOrWhiteSpace($finalText))

    $resumeMismatch = $false
    if ($isResume) {
        if ([string]::IsNullOrWhiteSpace($threadId)) {
            $resumeMismatch = $true
            $errorCategories.Add('MISSING_THREAD_ID_ON_RESUME')
        } elseif ($conflictingThreadId -or ($threadId -ne $ResumeSessionId)) {
            $resumeMismatch = $true
            $errorCategories.Add('RESUME_THREAD_MISMATCH')
        }
    }

    if ($execRes.TimedOut) { $errorCategories.Add('PROCESS_TIMEOUT') }
    if ($execRes.StdinWriteFailed) { $errorCategories.Add('STDIN_WRITE_FAILED') }
    if ((-not $execRes.TimedOut) -and ($execRes.ExitCode -ne 0)) { $errorCategories.Add('NONZERO_EXIT') }
    if ($turnFailed) { $errorCategories.Add('TURN_FAILED') }
    if ($hasCodexErrorEvent -and (-not $turnCompleted -or $turnFailed -or $execRes.ExitCode -ne 0)) { $errorCategories.Add('CODEX_ERROR_EVENT') }
    if (-not $turnCompleted) { $errorCategories.Add('MISSING_TURN_COMPLETED') }
    if (-not $tempExists) { $errorCategories.Add('MISSING_OUTPUT_FILE') }
    elseif (-not $hasNonEmptyOutput) { $errorCategories.Add('EMPTY_OUTPUT') }

    $isOk = (
        (-not $execRes.TimedOut) -and
        (-not $execRes.StdinWriteFailed) -and
        (-not $conflictingThreadId) -and
        ($execRes.ExitCode -eq 0) -and
        $turnCompleted -and
        (-not $turnFailed) -and
        (-not $resumeMismatch) -and
        $hasNonEmptyOutput
    )

    $failureStage = 'completed'
    if (-not $isOk) {
        if ($execRes.TimedOut) { $failureStage = 'exec_timeout' }
        elseif ($execRes.StdinWriteFailed) { $failureStage = 'stdin_write' }
        elseif ($execRes.ExitCode -ne 0) { $failureStage = 'process_exit' }
        elseif ($resumeMismatch -or $conflictingThreadId) { $failureStage = 'resume_validation' }
        elseif ($turnFailed -or (-not $turnCompleted)) { $failureStage = 'event_validation' }
        else { $failureStage = 'output_validation' }
    }

    $outBytes = [int64]0
    $outSha12 = ''
    $publishedTargetPath = $OutputFile
    if ($isOk) {
        if ($resolvedManifest -and (Test-AttemptAlreadySuperseded -TargetManifestPath $resolvedManifest -TargetRunId $runId) -and (Test-Path -LiteralPath $OutputFile)) {
            $outDir = Split-Path -Parent $OutputFile
            $outStem = [System.IO.Path]::GetFileNameWithoutExtension($OutputFile)
            $outExt = [System.IO.Path]::GetExtension($OutputFile)
            $publishedTargetPath = Join-Path $outDir "${outStem}.superseded-${runId}${outExt}"
        }
        Move-Item -LiteralPath $tempOutputFile -Destination $publishedTargetPath -Force
        $publishedFormalOutput = $true
        $outItem = Get-Item -LiteralPath $publishedTargetPath
        $outBytes = [int64]$outItem.Length
        $outSha12 = (Get-Sha256HexFile -FilePath $publishedTargetPath).Substring(0, 12)
    }

    $validThreadUuid = Test-IsStrictUuid -Value $threadId
    $resumable = ($isOk -and ($KeepSession.IsPresent -or $isResume) -and $validThreadUuid)
    $sessionNote = ''
    if ($isOk -and $KeepSession.IsPresent -and (-not $isResume)) {
        if ([string]::IsNullOrWhiteSpace($threadId)) {
            $sessionNote = 'missing_thread_id_not_resumable_replay_full_materials_next_round'
        } elseif (-not $validThreadUuid) {
            $sessionNote = 'invalid_thread_id_format_not_resumable'
        }
    }

    # Finalize in manifest: NEVER re-pass -Submitted* (preserves frozen start-attempt snapshot!);
    # exit 2 == STALE (upstream OR input file changed mid-flight), exit 3 == SUPERSEDED by newer retry!
    $isStale = $false
    $isSuperseded = $false
    $supersededBy = ''
    if ($resolvedManifest) {
        $recParams = @{
            Action = 'record'
            ManifestFile = $resolvedManifest
            DebateId = $DebateId
            Role = 'gpt'
            Round = $effectiveRound
            Status = if ($isOk) { 'OK' } else { 'FAILED' }
            RunId = $runId
            StatusFile = $StatusFile
        }
        if ($isOk) { $recParams['OutputFile'] = $publishedTargetPath }
        if ($validThreadUuid) { $recParams['SessionId'] = $threadId }
        if ($resumable) { $recParams['Resumable'] = $true }
        if (-not $isOk) { $recParams['ErrorCategory'] = ($errorCategories -join ',') }
        $global:LASTEXITCODE = 0
        $recOut = & $manifestScript @recParams
        $recCode = $LASTEXITCODE
        $recMap = @{}
        foreach ($rl in @($recOut)) {
            $s = [string]$rl
            $eqIdx = $s.IndexOf('=')
            if ($eqIdx -gt 0) { $recMap[$s.Substring(0, $eqIdx)] = $s.Substring($eqIdx + 1) }
        }
        $finalizedInManifest = $true
        if ($recCode -eq 2) {
            $isStale = $true
            $isOk = $false
            $resumable = $false
            $manErrCat = if ($recMap.ContainsKey('ERROR_CATEGORY') -and $recMap['ERROR_CATEGORY']) { $recMap['ERROR_CATEGORY'] } else { '' }
            if ($manErrCat -match 'stale_input_') {
                $failureStage = 'input_material_stale'
                $errorCategories.Add('STALE_INPUT_MATERIAL_CHANGED')
            }
            if ($manErrCat -match 'stale_upstream_') {
                if ($failureStage -eq 'completed') { $failureStage = 'dependency_stale' }
                $errorCategories.Add('STALE_UPSTREAM_CHANGED')
            }
            if ($failureStage -eq 'completed') {
                $failureStage = 'dependency_stale'
                $errorCategories.Add('STALE_UPSTREAM_CHANGED')
            }
        } elseif ($recCode -eq 3) {
            $isSuperseded = $true
            $isOk = $false
            $resumable = $false
            $supersededBy = if ($recMap.ContainsKey('SUPERSEDED_BY')) { $recMap['SUPERSEDED_BY'] } else { '' }
            $failureStage = 'attempt_superseded'
            $errorCategories.Add('SUPERSEDED_BY_NEWER_ATTEMPT')
        } elseif ($recCode -ne 0) {
            $finalizedInManifest = $false
            throw "MANIFEST_RECORD_FINAL_FAILED: $(($recOut | ForEach-Object { [string]$_ }) -join '; ')"
        }
    }

    $elapsedSec = [Math]::Round($sw.Elapsed.TotalSeconds, 1)

    $usageSafe = $null
    $inTokens = $null
    $cachedTokens = $null
    $outTokens = $null
    if ($null -ne $usageObj) {
        $uMap = [ordered]@{}
        $inTokens = Get-OptionalProperty -Obj $usageObj -Name 'input_tokens'
        $cachedTokens = Get-OptionalProperty -Obj $usageObj -Name 'cached_input_tokens'
        $outTokens = Get-OptionalProperty -Obj $usageObj -Name 'output_tokens'
        if ($null -ne $inTokens) { $uMap['input_tokens'] = $inTokens }
        if ($null -ne $cachedTokens) { $uMap['cached_input_tokens'] = $cachedTokens }
        if ($null -ne $outTokens) { $uMap['output_tokens'] = $outTokens }
        if ($uMap.Count -gt 0) { $usageSafe = [PSCustomObject]$uMap }
    }

    $finalStatusLabel = if ($isOk) { 'OK' } elseif ($isStale) { 'STALE' } elseif ($isSuperseded) { 'SUPERSEDED' } else { 'FAILED' }
    $finalExitCode = if ($isOk) { 0 } elseif ($isStale) { 2 } elseif ($isSuperseded) { 3 } elseif ($execRes.ExitCode -ne 0) { $execRes.ExitCode } else { 1 }

    $statusObj = [PSCustomObject][ordered]@{
        status = $finalStatusLabel
        stage = $failureStage
        run_id = $runId
        debate_id = if ($DebateId) { $DebateId } else { '' }
        round = $effectiveRound
        exit_code = $finalExitCode
        timed_out = $execRes.TimedOut
        codex_source = $codexSource
        codex_version = $codexVersion
        mode = $Mode
        domain = $effectiveDomain
        model = $Model
        reasoning_effort = $ReasoningEffort
        service_tier = $ServiceTier
        requested_config = [PSCustomObject][ordered]@{
            sandbox = $Sandbox
            allow_dir_read = $AllowDirRead.IsPresent
            service_tier = $ServiceTier
            web_search = $webSearchMode
            keep_session = $KeepSession.IsPresent
            resume_requested = $isResume
        }
        effective_config = [PSCustomObject][ordered]@{
            sandbox = $effectiveSandbox
            allow_dir_read = $effectiveAllowDirRead
            service_tier = $effectiveServiceTier
            web_search = $webSearchMode
            ephemeral = $effectiveEphemeral
            workdir_name = if ($isOk) { $effectiveWorkDirName } else { '' }
            unverified_inherited_fields = @($unverifiedList.ToArray())
        }
        session_id = if ($validThreadUuid -and $isOk) { $threadId } else { '' }
        resumable = $resumable
        session_note = $sessionNote
        superseded_by = $supersededBy
        turn_completed = $turnCompleted
        turn_failed = $turnFailed
        output_name = if ($isOk) { Split-Path -Leaf $publishedTargetPath } else { '' }
        archived_stale_name = if ($isStale -and $publishedFormalOutput) { Split-Path -Leaf $publishedTargetPath } else { '' }
        archived_superseded_name = if ($isSuperseded -and $publishedFormalOutput) { Split-Path -Leaf $publishedTargetPath } else { '' }
        output_bytes = if ($isOk) { $outBytes } else { [int64]0 }
        output_sha256_12 = if ($isOk) { $outSha12 } else { '' }
        attached_files = @($attachedMeta.ToArray())
        images = @($imageMeta.ToArray())
        usage = $usageSafe
        elapsed_sec = $elapsedSec
        raw_log_saved = $SaveRawLog.IsPresent
        error_categories = @($errorCategories.ToArray())
    }
    $statusJson = ConvertTo-Json -InputObject $statusObj -Depth 6
    [System.IO.File]::WriteAllText($StatusFile, $statusJson, $utf8NoBom)

    if ($SaveRawLog.IsPresent) {
        $rawText = "=== STDERR ===`r`n" + ($execRes.StderrLines -join "`r`n") + "`r`n=== STDOUT JSONL ===`r`n" + ($execRes.StdoutLines -join "`r`n")
        [System.IO.File]::WriteAllText($RawLogFile, $rawText, $utf8NoBom)
    }

    Write-Output "STATUS=$finalStatusLabel"
    Write-Output "STAGE=$failureStage"
    Write-Output "RUN_ID=$runId"
    if ($DebateId) { Write-Output "DEBATE_ID=$DebateId" }
    Write-Output "EXIT_CODE=$finalExitCode"
    Write-Output "CODEX_VERSION=$codexVersion"
    Write-Output "MODE=$Mode"
    Write-Output "DOMAIN=$effectiveDomain"
    Write-Output "MODEL=$Model"
    Write-Output "REASONING_EFFORT=$ReasoningEffort"
    Write-Output "EFFECTIVE_SERVICE_TIER=$effectiveServiceTier"
    Write-Output "WEB_SEARCH_MODE=$webSearchMode"
    Write-Output "EFFECTIVE_SANDBOX=$effectiveSandbox"
    Write-Output "SESSION_ID=$(if ($validThreadUuid -and $isOk) { $threadId } else { '' })"
    Write-Output "RESUMABLE=$resumable"
    if ($sessionNote) { Write-Output "SESSION_NOTE=$sessionNote" }
    if ($supersededBy) { Write-Output "SUPERSEDED_BY=$supersededBy" }
    Write-Output "TURN_COMPLETED=$turnCompleted"
    if ($null -ne $inTokens) { Write-Output "INPUT_TOKENS=$inTokens" }
    if ($null -ne $cachedTokens) { Write-Output "CACHED_INPUT_TOKENS=$cachedTokens" }
    if ($null -ne $outTokens) { Write-Output "OUTPUT_TOKENS=$outTokens" }
    Write-Output "ATTACHED_COUNT=$($attachedMeta.Count)"
    Write-Output "IMAGES_COUNT=$($imageMeta.Count)"
    Write-Output "OUTPUT_FILE=$(if ($isOk) { $publishedTargetPath } else { '' })"
    if ($isStale -and $publishedFormalOutput) { Write-Output "ARCHIVED_STALE_FILE=$publishedTargetPath" }
    if ($isSuperseded -and $publishedFormalOutput) { Write-Output "ARCHIVED_SUPERSEDED_FILE=$publishedTargetPath" }
    Write-Output ("OUTPUT_BYTES=" + $(if ($isOk) { $outBytes } else { 0 }))
    if ($isOk -or $SaveRawLog.IsPresent) {
        Write-Output "STATUS_FILE=$StatusFile"
    } else {
        Write-Output "STATUS_FILE_NAME=$(Split-Path -Leaf $StatusFile)"
    }
    Write-Output "RAW_LOG_SAVED=$($SaveRawLog.IsPresent)"
    if ($SaveRawLog.IsPresent) { Write-Output "RAW_LOG_FILE=$RawLogFile" }
    Write-Output "ELAPSED_SEC=$elapsedSec"

    if (-not $isOk) {
        Write-Output ("ERROR_CATEGORIES=" + ($errorCategories -join '|'))
        exit $finalExitCode
    }
} catch {
    # Best-effort escape from RUNNING state if an unexpected exception occurs after start-attempt
    if ($startedInManifest -and (-not $finalizedInManifest) -and $resolvedManifest) {
        try {
            $global:LASTEXITCODE = 0
            $null = & $manifestScript -Action record -ManifestFile $resolvedManifest -DebateId $DebateId -Role gpt -Round $effectiveRound -Status FAILED -RunId $runId -ErrorCategory 'POST_START_EXCEPTION'
        } catch {}
    }
    throw
} finally {
    if ($stagedTempDirCreated -and (Test-Path -LiteralPath $stageDir)) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ((-not $publishedFormalOutput) -and $tempOutputFile -and (Test-Path -LiteralPath $tempOutputFile)) {
        Remove-Item -LiteralPath $tempOutputFile -Force -ErrorAction SilentlyContinue
    }
}
