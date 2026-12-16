<#
.SYNOPSIS
  Deterministic manifest manager and round/synthesis gate checker for gemini-cross-review.

.DESCRIPTION
  v2.1.3 hardening:
  - Enforces mandatory start-attempt + same RunId binding for all dependent rounds
    (r2, r3, review, synthesize) across BOTH GPT and Gemini.
  - Preserves frozen start-attempt materials_submitted and depends_on on completion
    (never overwriting with re-read mutated files); re-verifies source file hashes
    on finish and marks STALE (exit 2) if any submitted input mutated mid-flight.
  - Supports -ExpectedSubmittedSig on start-attempt so in-memory payload, status JSON,
    and manifest snapshot are guaranteed byte-identical.
  - Handles concurrent same-role/same-round retries cleanly: newer start-attempt
    supersedes earlier RUNNING attempt; late earlier completion is archived as
    SUPERSEDED (exit 3) without overwriting the newer selected result.
  - Disambiguates same-basename files across subdirectories (e.g. TT/corner.csv vs
    SS/corner.csv) during read-confirmation audit, rejecting ambiguous bare basenames
    and reporting exact relative paths.
  - Pure ASCII source for Windows PowerShell 5.1 and PowerShell 7 compatibility.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('init', 'start-attempt', 'record', 'add-evidence', 'check-gate', 'mark-early-stop', 'inspect')]
    [string]$Action,

    [string]$RunDir,
    [string]$ManifestFile,
    [string]$DebateId,
    [switch]$Force,
    [switch]$RequireThree,

    [ValidateSet('review', 'debate', 'deep-debate')]
    [string]$Workflow = 'debate',

    [ValidateSet('general', 'research', 'circuit', 'layout')]
    [string]$Domain = 'general',

    [string]$BriefFile,
    [string[]]$AttachFile = @(),
    [string]$AttachListFile,
    [string[]]$Image = @(),
    [string]$ImageListFile,

    [switch]$R1IsolationVerified,
    [string]$GptIsolationMechanism = 'unverified',
    [string]$GeminiIsolationMechanism = 'unverified',

    [ValidateSet('', 'gpt', 'gemini')]
    [string]$Role = '',

    [ValidateSet('', 'precommit', 'r1', 'r2', 'r3', 'review', 'synthesize')]
    [string]$Round = '',

    [ValidateSet('', 'precommit', 'r1', 'r2', 'r3', 'review', 'synthesize', 'resume')]
    [string]$Stage = '',

    [ValidateSet('', 'RUNNING', 'OK', 'FAILED', 'STALE', 'SUPERSEDED')]
    [string]$Status = '',

    [string]$RunId,
    [string]$OutputFile,
    [string]$StatusFile,
    [string]$SessionId,
    [switch]$Resumable,
    [string]$ErrorCategory,

    [string]$SubmittedBriefFile,
    [string[]]$SubmittedAttachFile = @(),
    [string]$SubmittedAttachListFile,
    [string[]]$SubmittedImage = @(),
    [string]$SubmittedImageListFile,
    [string[]]$ConfirmedRead = @(),

    [string]$ResumeSessionId,
    [string[]]$CandidateFile = @(),
    [switch]$VerifySubmitted,
    [switch]$VerifyCandidates,
    [string]$ExpectedSubmittedSig,
    [string]$WriteAttachList,
    [string]$Reason
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Action = $Action.ToLowerInvariant()
$Workflow = $Workflow.ToLowerInvariant()
$Domain = $Domain.ToLowerInvariant()
if ($Role) { $Role = $Role.ToLowerInvariant() }
if ($Round) { $Round = $Round.ToLowerInvariant() }
if ($Stage) { $Stage = $Stage.ToLowerInvariant() }
if ($Status) { $Status = $Status.ToUpperInvariant() }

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

function Get-Prop {
    param(
        [object]$Obj,
        [string]$Name,
        [object]$Default = $null
    )
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $Default
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

function Get-StrictBool {
    param(
        [object]$Obj,
        [string]$Name,
        [bool]$Default = $false
    )
    $val = Get-Prop -Obj $Obj -Name $Name -Default $null
    if ($null -eq $val) { return $Default }
    if ($val -is [bool]) { return $val }
    throw "INVALID_MANIFEST_BOOL_TYPE: field '$Name' must be boolean, got '$($val.GetType().Name)'."
}

function Set-ObjProp {
    param(
        [object]$Obj,
        [string]$Name,
        [object]$Value
    )
    if ($Obj -is [System.Collections.IDictionary]) {
        $Obj[$Name] = $Value
        return
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) {
        $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    } else {
        $Obj.$Name = $Value
    }
}

function Get-Sha256String {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash($utf8NoBom.GetBytes($Text))
        return ([System.BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
}

function Get-Sha256Hex {
    param([string]$FilePath)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $hashBytes = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Get-RelativePathSafe {
    param(
        [string]$BaseDir,
        [string]$TargetPath
    )
    $baseFull = [System.IO.Path]::GetFullPath($BaseDir)
    if (-not $baseFull.EndsWith('\') -and -not $baseFull.EndsWith('/')) {
        $baseFull = $baseFull + [System.IO.Path]::DirectorySeparatorChar
    }
    $targetFull = [System.IO.Path]::GetFullPath($TargetPath)
    $baseRoot = [System.IO.Path]::GetPathRoot($baseFull)
    $targetRoot = [System.IO.Path]::GetPathRoot($targetFull)
    if ($baseRoot -ine $targetRoot) {
        return $targetFull
    }
    $baseUri = New-Object System.Uri($baseFull)
    $targetUri = New-Object System.Uri($targetFull)
    $relUri = $baseUri.MakeRelativeUri($targetUri)
    return [System.Uri]::UnescapeDataString($relUri.ToString())
}

function Test-IsPathInsideDir {
    param(
        [string]$BaseDir,
        [string]$CandidatePath
    )
    $baseFull = [System.IO.Path]::GetFullPath($BaseDir).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $candFull = [System.IO.Path]::GetFullPath($CandidatePath)
    return $candFull.StartsWith($baseFull, [System.StringComparison]::OrdinalIgnoreCase)
}

function Resolve-ManifestPath {
    param(
        [string]$BaseDir,
        [string]$StoredPath
    )
    if ([string]::IsNullOrWhiteSpace($StoredPath)) { return '' }
    if ([System.IO.Path]::IsPathRooted($StoredPath)) {
        return [System.IO.Path]::GetFullPath($StoredPath)
    }
    $normalized = $StoredPath.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
    return [System.IO.Path]::GetFullPath((Join-Path $BaseDir $normalized))
}

function Expand-PathInputs {
    param(
        [string[]]$Items,
        [string]$ListFile
    )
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
        $resolvedList = Resolve-ProviderPath $ListFile
        if (-not (Test-Path -LiteralPath $resolvedList)) {
            throw "List file not found: $(Split-Path -Leaf $resolvedList)"
        }
        $lines = [System.IO.File]::ReadAllLines((Resolve-Path -LiteralPath $resolvedList).Path, $utf8NoBom)
        foreach ($line in $lines) {
            $trimmed = $line.Trim().Trim('"')
            if (-not [string]::IsNullOrWhiteSpace($trimmed) -and -not $trimmed.StartsWith('#')) {
                $result.Add((Resolve-ProviderPath $trimmed))
            }
        }
    }
    return @($result)
}

function New-FileRecord {
    param(
        [string]$BaseDir,
        [string]$FilePath,
        [string]$Kind,
        [string]$AddedAtRound = 'init'
    )
    $normPath = Resolve-ProviderPath $FilePath
    if (-not (Test-Path -LiteralPath $normPath)) {
        throw "Declared $Kind file not found: $(Split-Path -Leaf $normPath)"
    }
    $rp = (Resolve-Path -LiteralPath $normPath).Path
    $item = Get-Item -LiteralPath $rp
    $sha = Get-Sha256Hex -FilePath $rp
    $rel = Get-RelativePathSafe -BaseDir $BaseDir -TargetPath $rp
    return [PSCustomObject][ordered]@{
        kind = $Kind
        rel_path = $rel
        name = $item.Name
        bytes = [int64]$item.Length
        sha256 = $sha
        sha256_12 = $sha.Substring(0, 12)
        added_at_round = $AddedAtRound
    }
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

function Test-IsStrictUuid {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    return ($Value -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
}

function Invoke-WithManifestLock {
    param(
        [string]$TargetManifestPath,
        [scriptblock]$Body
    )
    $lockKey = 'Local\gemini-cross-review-man-' + (Get-Sha256String ($TargetManifestPath.ToLowerInvariant())).Substring(0, 24)
    $mutex = New-Object System.Threading.Mutex($false, $lockKey)
    $acquired = $false
    try {
        try {
            $acquired = $mutex.WaitOne(15000)
        } catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }
        if (-not $acquired) {
            throw "MANIFEST_LOCK_TIMEOUT: could not acquire manifest lock within 15s."
        }
        & $Body
    } finally {
        if ($acquired) {
            try { $mutex.ReleaseMutex() } catch {}
        }
        $mutex.Dispose()
    }
}

function Validate-ManifestStructure {
    param([object]$ManifestObj)
    $sv = [string](Get-Prop -Obj $ManifestObj -Name 'schema_version' -Default '')
    if ($sv -ne '2.1-codex') {
        throw "INVALID_MANIFEST_SCHEMA: expected schema_version '2.1-codex', got '$sv'."
    }
    $wf = [string](Get-Prop -Obj $ManifestObj -Name 'workflow' -Default '')
    if ($wf -notin @('review', 'debate', 'deep-debate')) {
        throw "INVALID_MANIFEST_WORKFLOW: unsupported workflow '$wf'."
    }
    $null = Get-StrictBool -Obj $ManifestObj -Name 'early_stop_r3' -Default $false
    $isoObj = Get-Prop -Obj $ManifestObj -Name 'r1_isolation'
    $null = Get-StrictBool -Obj $isoObj -Name 'verified' -Default $false
    $sessionsObj = Get-Prop -Obj $ManifestObj -Name 'sessions'
    foreach ($rn in @('gpt', 'gemini')) {
        $rs = Get-Prop -Obj $sessionsObj -Name $rn
        if ($null -ne $rs) {
            $null = Get-StrictBool -Obj $rs -Name 'resumable' -Default $false
        }
    }
    $selObj = Get-Prop -Obj $ManifestObj -Name 'selected'
    if ($null -ne $selObj) {
        foreach ($p in $selObj.PSObject.Properties) {
            $null = Get-StrictBool -Obj $p.Value -Name 'resumable' -Default $false
        }
    }
}

function Read-Manifest {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Manifest file not found: $(Split-Path -Leaf $Path)"
    }
    $raw = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).Path, $utf8NoBom)
    $obj = ($raw | ConvertFrom-Json)
    Validate-ManifestStructure -ManifestObj $obj
    return $obj
}

function Write-Manifest {
    param(
        [string]$Path,
        [object]$ManifestObj
    )
    Set-ObjProp -Obj $ManifestObj -Name 'updated_utc' -Value ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
    $json = ConvertTo-Json -InputObject $ManifestObj -Depth 10
    $tmp = "$Path.tmp." + ([Guid]::NewGuid().ToString('N').Substring(0, 8))
    [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Resolve-ManifestTarget {
    if ($ManifestFile) {
        return Resolve-ProviderPath $ManifestFile
    }
    if ($RunDir) {
        return Join-Path (Resolve-ProviderPath $RunDir) 'manifest.json'
    }
    throw "Provide -ManifestFile or -RunDir."
}

function Get-RequiredSynthesisKeys {
    param([object]$ManifestObj)
    $wf = [string](Get-Prop -Obj $ManifestObj -Name 'workflow' -Default 'debate')
    $earlyStop = Get-StrictBool -Obj $ManifestObj -Name 'early_stop_r3' -Default $false
    switch ($wf) {
        'review' { return @('gpt:precommit', 'gemini:review') }
        'debate' { return @('gpt:r1', 'gemini:r1', 'gpt:r2', 'gemini:r2') }
        'deep-debate' {
            if ($earlyStop) { return @('gpt:r1', 'gemini:r1', 'gpt:r2', 'gemini:r2') }
            return @('gpt:r1', 'gemini:r1', 'gpt:r2', 'gemini:r2', 'gpt:r3', 'gemini:r3')
        }
        default { throw "Unsupported workflow in manifest: $wf" }
    }
}

function Get-RequiredUpstreamKeys {
    param(
        [object]$ManifestObj,
        [string]$RoundName
    )
    $wf = [string](Get-Prop -Obj $ManifestObj -Name 'workflow' -Default 'debate')
    switch ($RoundName) {
        'r2' { return @('gpt:r1', 'gemini:r1') }
        'r3' { return @('gpt:r2', 'gemini:r2') }
        'review' {
            if ($wf -eq 'review') { return @('gpt:precommit') }
            return @()
        }
        'synthesize' { return @(Get-RequiredSynthesisKeys -ManifestObj $ManifestObj) }
        default { return @() }
    }
}

function Get-DeclaredMultiset {
    param(
        [object]$ManifestObj,
        [bool]$InitialOnly = $false
    )
    $materials = Get-Prop -Obj $ManifestObj -Name 'materials'
    $list = New-Object System.Collections.Generic.List[string]
    $b = Get-Prop -Obj $materials -Name 'brief'
    if ($null -ne $b) {
        $s = [string](Get-Prop -Obj $b -Name 'sha256' -Default '')
        if ($s) { $list.Add("brief:$s") }
    }
    foreach ($a in @(Get-Prop -Obj $materials -Name 'attachments' -Default @())) {
        if ($null -eq $a) { continue }
        $added = [string](Get-Prop -Obj $a -Name 'added_at_round' -Default 'init')
        if ($InitialOnly -and ($added -ne 'init')) { continue }
        $s = [string](Get-Prop -Obj $a -Name 'sha256' -Default '')
        if ($s) { $list.Add("attachment:$s") }
    }
    foreach ($im in @(Get-Prop -Obj $materials -Name 'images' -Default @())) {
        if ($null -eq $im) { continue }
        $added = [string](Get-Prop -Obj $im -Name 'added_at_round' -Default 'init')
        if ($InitialOnly -and ($added -ne 'init')) { continue }
        $s = [string](Get-Prop -Obj $im -Name 'sha256' -Default '')
        if ($s) { $list.Add("image:$s") }
    }
    return @($list | Sort-Object)
}

function Get-MaterialSignatureList {
    param([object]$AttemptObj)
    $sub = Get-Prop -Obj $AttemptObj -Name 'materials_submitted'
    if ($null -eq $sub) { return @() }
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($m in @($sub)) {
        $k = [string](Get-Prop -Obj $m -Name 'kind' -Default '')
        $s = [string](Get-Prop -Obj $m -Name 'sha256' -Default '')
        if ($k -and $s) { $list.Add("${k}:${s}") }
    }
    return @($list | Sort-Object)
}

function Test-MultisetEqual {
    param(
        [string[]]$Expected,
        [string[]]$Actual
    )
    $e = @($Expected | Sort-Object)
    $a = @($Actual | Sort-Object)
    if ($e.Count -ne $a.Count) { return $false }
    for ($i = 0; $i -lt $e.Count; $i++) {
        if ($e[$i] -ne $a[$i]) { return $false }
    }
    return $true
}

function Add-MultisetDiffFailures {
    param(
        [string]$KindUpper,
        [object[]]$ExpectedItems,
        [string[]]$ActualShas,
        [System.Collections.Generic.List[string]]$Failures
    )
    $expShas = @($ExpectedItems | ForEach-Object { [string]$_.sha256 })
    if (Test-MultisetEqual -Expected $expShas -Actual $ActualShas) { return }

    $addedSpecific = $false
    foreach ($item in $ExpectedItems) {
        if ($ActualShas -notcontains [string]$item.sha256) {
            $Failures.Add("UNSUBMITTED_DECLARED_${KindUpper}:$($item.name)")
            $addedSpecific = $true
        }
    }
    if ($ActualShas.Count -ne $expShas.Count) {
        $Failures.Add("SUBMITTED_${KindUpper}_COUNT_MISMATCH(expected=$($expShas.Count),actual=$($ActualShas.Count))")
        $addedSpecific = $true
    }
    # Always verify exact per-hash multiplicity (catches AAB vs ABB where unique sets & totals match!)
    $expCounts = @{}
    foreach ($s in $expShas) { $expCounts[$s] = if ($expCounts.ContainsKey($s)) { $expCounts[$s] + 1 } else { 1 } }
    $actCounts = @{}
    foreach ($s in $ActualShas) { $actCounts[$s] = if ($actCounts.ContainsKey($s)) { $actCounts[$s] + 1 } else { 1 } }
    $allKeys = @(@($expCounts.Keys) + @($actCounts.Keys) | Select-Object -Unique | Sort-Object)
    $diffs = New-Object System.Collections.Generic.List[string]
    foreach ($k in $allKeys) {
        $ec = if ($expCounts.ContainsKey($k)) { $expCounts[$k] } else { 0 }
        $ac = if ($actCounts.ContainsKey($k)) { $actCounts[$k] } else { 0 }
        if ($ec -ne $ac) {
            $short = if ($k.Length -ge 8) { $k.Substring(0, 8) } else { $k }
            $diffs.Add("${short}(exp=$ec,act=$ac)")
        }
    }
    if ($diffs.Count -gt 0 -or (-not $addedSpecific)) {
        $Failures.Add("SUBMITTED_${KindUpper}_MULTISET_MISMATCH:" + ($diffs -join ','))
    }
}

function Find-AttemptBySlotRunId {
    param(
        [object]$ManifestObj,
        [string]$TargetRunId,
        [string]$TargetRole,
        [string]$TargetRound
    )
    $atts = Get-Prop -Obj $ManifestObj -Name 'attempts'
    if ($null -eq $atts) { return $null }
    foreach ($a in @($atts)) {
        if (([string](Get-Prop -Obj $a -Name 'run_id' -Default '') -eq $TargetRunId) -and
            ([string](Get-Prop -Obj $a -Name 'role' -Default '') -eq $TargetRole) -and
            ([string](Get-Prop -Obj $a -Name 'round' -Default '') -eq $TargetRound)) {
            return $a
        }
    }
    return $null
}

function Test-DependsOnMatchesCurrent {
    param(
        [object]$ManifestObj,
        [object]$DependsObj,
        [string[]]$RequiredUpKeys
    )
    $selectedObj = Get-Prop -Obj $ManifestObj -Name 'selected'
    $missingOrChanged = New-Object System.Collections.Generic.List[string]
    if ($RequiredUpKeys.Count -gt 0 -and $null -eq $DependsObj) {
        foreach ($rk in $RequiredUpKeys) { $missingOrChanged.Add("missing_dep_snapshot($rk)") }
        return @($missingOrChanged.ToArray())
    }
    if ($null -ne $DependsObj) {
        foreach ($rk in $RequiredUpKeys) {
            if ($null -eq (Get-Prop -Obj $DependsObj -Name $rk)) {
                $missingOrChanged.Add("missing_dep_snapshot($rk)")
            }
        }
        foreach ($dp in $DependsObj.PSObject.Properties) {
            $upKey = $dp.Name
            $snapRunId = [string](Get-Prop -Obj $dp.Value -Name 'run_id' -Default '')
            $snapSha = [string](Get-Prop -Obj $dp.Value -Name 'sha256' -Default '')
            $curUp = Get-Prop -Obj $selectedObj -Name $upKey
            if ($null -eq $curUp -or ([string](Get-Prop -Obj $curUp -Name 'status' -Default '') -ne 'OK') -or
                ([string](Get-Prop -Obj $curUp -Name 'run_id' -Default '') -ne $snapRunId) -or
                ([string](Get-Prop -Obj $curUp -Name 'sha256' -Default '') -ne $snapSha)) {
                $missingOrChanged.Add("stale_upstream_changed($upKey)")
            }
        }
    }
    return @($missingOrChanged.ToArray())
}

function Get-SubmittedSignature {
    param([object[]]$Records)
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($m in @($Records)) {
        if ($null -eq $m) { continue }
        $k = ([string](Get-Prop -Obj $m -Name 'kind' -Default '')).ToLowerInvariant()
        $s = ([string](Get-Prop -Obj $m -Name 'sha256' -Default '')).ToLowerInvariant()
        if ($k -and $s) { $list.Add("${k}:${s}") }
    }
    if ($list.Count -eq 0) { return '' }
    $arr = [string[]]$list.ToArray()
    [Array]::Sort($arr, [System.StringComparer]::Ordinal)
    return ($arr -join '|')
}

function Test-SubmittedMaterialsMatchDisk {
    param(
        [string]$ManifestDir,
        [object[]]$SubmittedRecords
    )
    $drifts = New-Object System.Collections.Generic.List[string]
    foreach ($rec in @($SubmittedRecords)) {
        if ($null -eq $rec) { continue }
        $rel = [string](Get-Prop -Obj $rec -Name 'rel_path' -Default '')
        $name = [string](Get-Prop -Obj $rec -Name 'name' -Default '')
        $expectedSha = [string](Get-Prop -Obj $rec -Name 'sha256' -Default '')
        if ([string]::IsNullOrWhiteSpace($rel) -or [string]::IsNullOrWhiteSpace($expectedSha)) { continue }
        $label = if ($rel) { $rel } else { $name }
        $full = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath $rel
        if (-not $full -or -not (Test-Path -LiteralPath $full)) {
            $drifts.Add("stale_input_missing($label)")
            continue
        }
        $liveSha = Get-Sha256Hex -FilePath $full
        if ($liveSha -ne $expectedSha) {
            $drifts.Add("stale_input_changed($label)")
        }
    }
    return @($drifts.ToArray())
}

function Test-SelectedSlot {
    param(
        [object]$ManifestObj,
        [string]$ManifestDir,
        [string]$SlotKey
    )
    $selectedObj = Get-Prop -Obj $ManifestObj -Name 'selected'
    $entry = Get-Prop -Obj $selectedObj -Name $SlotKey
    if ($null -eq $entry) {
        return [PSCustomObject]@{ ok = $false; reason = 'missing'; rel_path = ''; full_path = ''; sha256 = ''; run_id = ''; previous_ok_rel_path = '' }
    }
    $st = [string](Get-Prop -Obj $entry -Name 'status' -Default '')
    $runIdVal = [string](Get-Prop -Obj $entry -Name 'run_id' -Default '')
    $prevPath = [string](Get-Prop -Obj $entry -Name 'previous_ok_rel_path' -Default '')
    if ($st -ne 'OK') {
        $errCat = [string](Get-Prop -Obj $entry -Name 'error_category' -Default $st)
        $detail = if ($prevPath) { "failed_latest_attempt($errCat;historical_preserved_not_substituted)" } else { "not_ok(${st}:${errCat})" }
        return [PSCustomObject]@{ ok = $false; reason = $detail; rel_path = ''; full_path = ''; sha256 = ''; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
    }
    $rel = [string](Get-Prop -Obj $entry -Name 'rel_path' -Default '')
    $expectedSha = [string](Get-Prop -Obj $entry -Name 'sha256' -Default '')
    if ([string]::IsNullOrWhiteSpace($rel) -or [string]::IsNullOrWhiteSpace($expectedSha)) {
        return [PSCustomObject]@{ ok = $false; reason = 'incomplete_manifest_entry'; rel_path = $rel; full_path = ''; sha256 = $expectedSha; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
    }
    if (Test-IsDisallowedReportPath -FilePath $rel) {
        return [PSCustomObject]@{ ok = $false; reason = 'disallowed_artifact_type'; rel_path = $rel; full_path = ''; sha256 = $expectedSha; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
    }
    $full = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath $rel
    if (-not (Test-IsPathInsideDir -BaseDir $ManifestDir -CandidatePath $full)) {
        return [PSCustomObject]@{ ok = $false; reason = 'outside_run_dir'; rel_path = $rel; full_path = $full; sha256 = $expectedSha; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
    }
    if (-not (Test-Path -LiteralPath $full)) {
        return [PSCustomObject]@{ ok = $false; reason = 'file_missing_on_disk'; rel_path = $rel; full_path = $full; sha256 = $expectedSha; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
    }
    $liveText = [System.IO.File]::ReadAllText($full, $utf8NoBom)
    if ([string]::IsNullOrWhiteSpace($liveText)) {
        return [PSCustomObject]@{ ok = $false; reason = 'empty_file_on_disk'; rel_path = $rel; full_path = $full; sha256 = $expectedSha; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
    }
    $liveSha = Get-Sha256Hex -FilePath $full
    if ($liveSha -ne $expectedSha) {
        return [PSCustomObject]@{ ok = $false; reason = 'hash_mismatch'; rel_path = $rel; full_path = $full; sha256 = $expectedSha; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
    }

    # Check required upstream dependency snapshot completeness & freshness
    $slotRound = [string](Get-Prop -Obj $entry -Name 'round' -Default '')
    $reqUp = @(Get-RequiredUpstreamKeys -ManifestObj $ManifestObj -RoundName $slotRound)
    $deps = Get-Prop -Obj $entry -Name 'depends_on'
    $att = Find-AttemptBySlotRunId -ManifestObj $ManifestObj -TargetRunId $runIdVal -TargetRole $entry.role -TargetRound $entry.round
    if ($null -eq $att) { throw 'MISSING_ATTEMPT' }
    $changes = @(Test-SubmittedMaterialsMatchDisk -ManifestDir $ManifestDir -SubmittedRecords @($att.materials_submitted))
    if ($changes.Count -gt 0) {
        return [PSCustomObject]@{ ok=$false; reason='input_version_changed'; rel_path=$rel; full_path=$full; sha256=$expectedSha; run_id=$runIdVal; previous_ok_rel_path=$prevPath }
    }
    $depErrs = @(Test-DependsOnMatchesCurrent -ManifestObj $ManifestObj -DependsObj $deps -RequiredUpKeys $reqUp)
    if ($depErrs.Count -gt 0) {
        return [PSCustomObject]@{ ok = $false; reason = ($depErrs -join ','); rel_path = $rel; full_path = $full; sha256 = $expectedSha; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
    }

    return [PSCustomObject]@{ ok = $true; reason = 'ok'; rel_path = $rel; full_path = $full; sha256 = $expectedSha; run_id = $runIdVal; previous_ok_rel_path = $prevPath }
}

function Test-R1MaterialParity {
    param(
        [object]$ManifestObj,
        [object]$G1Check,
        [object]$M1Check,
        [System.Collections.Generic.List[string]]$Failures
    )
    if (-not ($G1Check.ok -and $M1Check.ok)) { return }
    $declaredInitial = @(Get-DeclaredMultiset -ManifestObj $ManifestObj -InitialOnly $true)
    $g1Att = Find-AttemptBySlotRunId -ManifestObj $ManifestObj -TargetRunId $G1Check.run_id -TargetRole 'gpt' -TargetRound 'r1'
    $m1Att = Find-AttemptBySlotRunId -ManifestObj $ManifestObj -TargetRunId $M1Check.run_id -TargetRole 'gemini' -TargetRound 'r1'
    $gSig = @(Get-MaterialSignatureList -AttemptObj $g1Att)
    $mSig = @(Get-MaterialSignatureList -AttemptObj $m1Att)
    if (-not (Test-MultisetEqual -Expected $declaredInitial -Actual $gSig)) {
        $Failures.Add("R1_MATERIAL_MISMATCH:gpt:r1")
    }
    if (-not (Test-MultisetEqual -Expected $declaredInitial -Actual $mSig)) {
        $Failures.Add("R1_MATERIAL_MISMATCH:gemini:r1")
    }
    if (-not (Test-MultisetEqual -Expected $gSig -Actual $mSig)) {
        $Failures.Add("R1_MATERIAL_PARITY_MISMATCH")
    }
}

function Test-SubsequentRoundImages {
    param(
        [object]$ManifestObj,
        [string]$ManifestDir,
        [string[]]$SubmittedImagePaths,
        [System.Collections.Generic.List[string]]$Failures
    )
    if ($SubmittedImagePaths.Count -eq 0) { return }
    $materials = Get-Prop -Obj $ManifestObj -Name 'materials'
    $declaredImgs = @(Get-Prop -Obj $materials -Name 'images' -Default @())

    $allowedByPath = @{}
    $allowedCountByPath = @{}
    foreach ($im in $declaredImgs) {
        $imFull = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath ([string](Get-Prop -Obj $im -Name 'rel_path' -Default ''))
        if ($imFull) {
            $pk = $imFull.ToLowerInvariant()
            $allowedByPath[$pk] = [string]$im.sha256
            $allowedCountByPath[$pk] = if ($allowedCountByPath.ContainsKey($pk)) { $allowedCountByPath[$pk] + 1 } else { 1 }
        }
    }

    $seenCountByPath = @{}
    foreach ($sip in $SubmittedImagePaths) {
        if (-not (Test-Path -LiteralPath $sip)) {
            $Failures.Add("SUBMITTED_IMAGE_NOT_FOUND:$(Split-Path -Leaf $sip)")
            continue
        }
        $rp = (Resolve-Path -LiteralPath $sip).Path
        $pk = $rp.ToLowerInvariant()
        $leaf = Split-Path -Leaf $rp
        if (-not $allowedByPath.ContainsKey($pk)) {
            $Failures.Add("UNREGISTERED_OR_CROSS_DEBATE_IMAGE:$leaf")
            continue
        }
        $liveSha = Get-Sha256Hex -FilePath $rp
        if ($liveSha -ne $allowedByPath[$pk]) {
            $Failures.Add("IMAGE_HASH_MISMATCH:$leaf")
            continue
        }
        $seenCountByPath[$pk] = if ($seenCountByPath.ContainsKey($pk)) { $seenCountByPath[$pk] + 1 } else { 1 }
        if ($seenCountByPath[$pk] -gt $allowedCountByPath[$pk]) {
            $Failures.Add("SUBMITTED_IMAGE_MULTIPLICITY_EXCEEDED:$leaf")
        }
    }
}

function Test-CandidateFileSet {
    param(
        [string[]]$Candidates,
        [hashtable]$AllowedMap,
        [hashtable]$RequiredMap,
        [System.Collections.Generic.List[string]]$Failures
    )
    $candList = @(Expand-PathInputs -Items $Candidates -ListFile '')
    $seenAllowed = @{}
    foreach ($cf in $candList) {
        if (Test-IsDisallowedReportPath -FilePath $cf) {
            $Failures.Add("DISALLOWED_CANDIDATE_ARTIFACT:$(Split-Path -Leaf $cf)")
            continue
        }
        if (-not (Test-Path -LiteralPath $cf)) {
            $Failures.Add("CANDIDATE_FILE_NOT_FOUND:$(Split-Path -Leaf $cf)")
            continue
        }
        $rp = (Resolve-Path -LiteralPath $cf).Path
        $rpKey = $rp.ToLowerInvariant()
        if (-not $AllowedMap.ContainsKey($rpKey)) {
            $Failures.Add("CROSS_DEBATE_OR_UNSELECTED_FILE:$(Split-Path -Leaf $rp)")
            continue
        }
        $liveSha = Get-Sha256Hex -FilePath $rp
        if ($liveSha -ne $AllowedMap[$rpKey]) {
            $Failures.Add("CANDIDATE_HASH_MISMATCH:$(Split-Path -Leaf $rp)")
            continue
        }
        $seenAllowed[$rpKey] = $true
    }
    foreach ($reqLabel in $RequiredMap.Keys) {
        $reqPathKey = [string]$RequiredMap[$reqLabel]
        if (-not $seenAllowed.ContainsKey($reqPathKey)) {
            $Failures.Add("MISSING_REQUIRED_INPUT:$reqLabel")
        }
    }
}

function Get-AttemptReadAudit {
    param([object]$AttemptObj)
    $subList = @(Get-Prop -Obj $AttemptObj -Name 'materials_submitted' -Default @())
    $confList = @(Get-Prop -Obj $AttemptObj -Name 'materials_confirmed_read' -Default @())
    if ($subList.Count -eq 0) {
        return [PSCustomObject]@{ state = 'no_materials'; submitted = 0; confirmed = 0; missing = @(); ambiguous = @() }
    }

    # Count basename frequencies across submitted materials to detect same-name collisions (e.g. TT/c.csv vs SS/c.csv)
    $nameFreq = @{}
    $shaFreq = @{}
    foreach ($s in $subList) {
        if ($null -eq $s) { continue }
        $sn = ([string](Get-Prop -Obj $s -Name 'name' -Default '')).ToLowerInvariant()
        $ss = [string](Get-Prop -Obj $s -Name 'sha256' -Default '')
        if ($sn) { $nameFreq[$sn] = if ($nameFreq.ContainsKey($sn)) { $nameFreq[$sn] + 1 } else { 1 } }
        if ($ss) { $shaFreq[$ss] = if ($shaFreq.ContainsKey($ss)) { $shaFreq[$ss] + 1 } else { 1 } }
    }

    $confByRel = @{}
    $confBareShas = New-Object System.Collections.Generic.HashSet[string]
    $confBareNames = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    $ambiguousList = New-Object System.Collections.Generic.List[string]

    foreach ($c in $confList) {
        if ($null -eq $c) { continue }
        $cr = ([string](Get-Prop -Obj $c -Name 'rel_path' -Default '')).Replace('\', '/')
        $cs = [string](Get-Prop -Obj $c -Name 'sha256' -Default '')
        $cn = [string](Get-Prop -Obj $c -Name 'name' -Default '')
        $rawRef = [string](Get-Prop -Obj $c -Name 'raw_ref' -Default $cn)
        if (-not [string]::IsNullOrWhiteSpace($cr)) {
            $confByRel[$cr.ToLowerInvariant()] = $cs
        } elseif (-not [string]::IsNullOrWhiteSpace($cs)) {
            [void]$confBareShas.Add($cs)
        } elseif (-not [string]::IsNullOrWhiteSpace($cn)) {
            $normRef = $cn.Replace('\', '/').Trim()
            while ($normRef.StartsWith('./')) { $normRef = $normRef.Substring(2) }
            if ($normRef.Contains('/')) {
                $normLow = $normRef.ToLowerInvariant()
                $relHits = New-Object System.Collections.Generic.List[string]
                foreach ($s in $subList) {
                    if ($null -eq $s) { continue }
                    $srLow = ([string](Get-Prop -Obj $s -Name 'rel_path' -Default '')).Replace('\', '/').ToLowerInvariant()
                    if ($srLow -and (($srLow -eq $normLow) -or $srLow.EndsWith('/' + $normLow))) {
                        if ($relHits -notcontains $srLow) { $relHits.Add($srLow) }
                    }
                }
                if ($relHits.Count -eq 1) {
                    $confByRel[$relHits[0]] = ''
                } elseif ($relHits.Count -gt 1) {
                    if ($ambiguousList -notcontains $rawRef) { $ambiguousList.Add($rawRef) }
                }
            } else {
                $normKey = $cn.ToLowerInvariant()
                if ($nameFreq.ContainsKey($normKey) -and $nameFreq[$normKey] -gt 1) {
                    if ($ambiguousList -notcontains $rawRef) { $ambiguousList.Add($rawRef) }
                } else {
                    [void]$confBareNames.Add($cn)
                }
            }
        }
    }

    $matched = 0
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($s in $subList) {
        if ($null -eq $s) { continue }
        $sr = ([string](Get-Prop -Obj $s -Name 'rel_path' -Default '')).Replace('\', '/')
        $ss = [string](Get-Prop -Obj $s -Name 'sha256' -Default '')
        $sn = [string](Get-Prop -Obj $s -Name 'name' -Default '')
        $snLower = $sn.ToLowerInvariant()
        $displayLabel = if ($sr -and ($nameFreq.ContainsKey($snLower) -and $nameFreq[$snLower] -gt 1)) { $sr } elseif ($sr) { $sr } else { $sn }

        $isConfirmed = $false
        if ($sr -and $confByRel.ContainsKey($sr.ToLowerInvariant())) {
            $cSha = $confByRel[$sr.ToLowerInvariant()]
            if ([string]::IsNullOrWhiteSpace($cSha) -or ($cSha -eq $ss)) {
                $isConfirmed = $true
            }
        } elseif ($ss -and $confBareShas.Contains($ss) -and ($shaFreq.ContainsKey($ss) -and $shaFreq[$ss] -eq 1)) {
            $isConfirmed = $true
        } elseif ($sn -and $confBareNames.Contains($sn) -and ($nameFreq.ContainsKey($snLower) -and $nameFreq[$snLower] -eq 1)) {
            $isConfirmed = $true
        }

        if ($isConfirmed) { $matched++ } else { $missing.Add($displayLabel) }
    }
    $st = if ($matched -eq $subList.Count) { 'all' } elseif ($matched -eq 0) { 'none' } else { 'partial' }
    return [PSCustomObject]@{ state = $st; submitted = $subList.Count; confirmed = $matched; missing = @($missing.ToArray()); ambiguous = @($ambiguousList.ToArray()) }
}

function Invoke-GateEvaluation {
    param(
        [object]$ManifestObj,
        [string]$ManifestDir,
        [string]$EvalStage,
        [string]$EvalRole,
        [string]$EvalResumeSessionId,
        [string]$EvalSubmittedBrief,
        [string[]]$EvalSubmittedAttach,
        [string]$EvalSubmittedAttachList,
        [string[]]$EvalSubmittedImage,
        [string]$EvalSubmittedImageList,
        [string[]]$EvalCandidateFile,
        [bool]$EvalVerifySubmitted,
        [bool]$EvalVerifyCandidates,
        [bool]$HasSubmittedAttParam,
        [bool]$HasSubmittedImgParam
    )
    $failures = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    $availableValid = New-Object System.Collections.Generic.List[string]
    $verifiedOutputFiles = New-Object System.Collections.Generic.List[string]

    $isoObj = Get-Prop -Obj $ManifestObj -Name 'r1_isolation'
    $isoVer = Get-StrictBool -Obj $isoObj -Name 'verified' -Default $false
    if (-not $isoVer) { $warnings.Add('R1_ISOLATION_UNVERIFIED') }

    $wf = [string](Get-Prop -Obj $ManifestObj -Name 'workflow' -Default 'debate')
    $manifestDebateId = [string](Get-Prop -Obj $ManifestObj -Name 'debate_id' -Default '')
    $materials = Get-Prop -Obj $ManifestObj -Name 'materials'
    $briefRec = Get-Prop -Obj $materials -Name 'brief'
    $briefFull = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath ([string](Get-Prop -Obj $briefRec -Name 'rel_path' -Default ''))
    $briefExpectedSha = [string](Get-Prop -Obj $briefRec -Name 'sha256' -Default '')
    $briefOk = $false
    if ($briefFull -and (Test-Path -LiteralPath $briefFull)) {
        if ((Get-Sha256Hex -FilePath $briefFull) -eq $briefExpectedSha) {
            $briefOk = $true
        } else {
            $failures.Add("BRIEF_HASH_MISMATCH:$($briefRec.name)")
        }
    } else {
        $failures.Add("MISSING_BRIEF:$($briefRec.name)")
    }

    $declaredAtts = @(Get-Prop -Obj $materials -Name 'attachments' -Default @())
    $declaredImgs = @(Get-Prop -Obj $materials -Name 'images' -Default @())
    $initialAtts = @($declaredAtts | Where-Object { ([string](Get-Prop -Obj $_ -Name 'added_at_round' -Default 'init')) -eq 'init' })
    $initialImgs = @($declaredImgs | Where-Object { ([string](Get-Prop -Obj $_ -Name 'added_at_round' -Default 'init')) -eq 'init' })

    # P0-2: Blind/initial rounds and neutral synthesis MUST NEVER resume a historical session
    if ($EvalResumeSessionId -and ($EvalStage -in @('precommit', 'r1', 'review', 'synthesize'))) {
        $failures.Add("RESUME_FORBIDDEN_ON_STAGE:$EvalStage")
    }

    if ($EvalStage -in @('precommit', 'r1', 'review')) {
        foreach ($a in $initialAtts) {
            $af = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath ([string](Get-Prop -Obj $a -Name 'rel_path' -Default ''))
            if (-not (Test-Path -LiteralPath $af)) { $failures.Add("MISSING_DECLARED_ATTACHMENT:$($a.name)") }
            elseif ((Get-Sha256Hex -FilePath $af) -ne [string]$a.sha256) { $failures.Add("ATTACHMENT_HASH_MISMATCH:$($a.name)") }
        }
        foreach ($im in $initialImgs) {
            $imf = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath ([string](Get-Prop -Obj $im -Name 'rel_path' -Default ''))
            if (-not (Test-Path -LiteralPath $imf)) { $failures.Add("MISSING_DECLARED_IMAGE:$($im.name)") }
            elseif ((Get-Sha256Hex -FilePath $imf) -ne [string]$im.sha256) { $failures.Add("IMAGE_HASH_MISMATCH:$($im.name)") }
        }

        if ($EvalStage -eq 'review' -and $wf -eq 'review') {
            $pre = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey 'gpt:precommit'
            if ($pre.ok) { $availableValid.Add("gpt:precommit=$($pre.rel_path)") }
            else { $failures.Add("MISSING_OR_INVALID:gpt:precommit($($pre.reason))") }
        }

        if ($EvalVerifySubmitted -or $EvalSubmittedBrief -or $HasSubmittedAttParam -or $HasSubmittedImgParam) {
            if ($EvalSubmittedBrief) {
                $sbPath = Resolve-ProviderPath $EvalSubmittedBrief
                if (-not (Test-Path -LiteralPath $sbPath)) { $failures.Add("SUBMITTED_BRIEF_NOT_FOUND") }
                elseif ((Get-Sha256Hex -FilePath (Resolve-Path -LiteralPath $sbPath).Path) -ne $briefExpectedSha) { $failures.Add("SUBMITTED_BRIEF_MISMATCH") }
            } elseif ($EvalVerifySubmitted) {
                $failures.Add("UNSUBMITTED_DECLARED_BRIEF:$($briefRec.name)")
            }

            $subAttPaths = @(Expand-PathInputs -Items $EvalSubmittedAttach -ListFile $EvalSubmittedAttachList)
            $subAttShas = New-Object System.Collections.Generic.List[string]
            foreach ($sap in $subAttPaths) {
                if (Test-Path -LiteralPath $sap) { $subAttShas.Add((Get-Sha256Hex -FilePath (Resolve-Path -LiteralPath $sap).Path)) }
                else { $failures.Add("SUBMITTED_ATTACHMENT_NOT_FOUND:$(Split-Path -Leaf $sap)") }
            }
            $subImgPaths = @(Expand-PathInputs -Items $EvalSubmittedImage -ListFile $EvalSubmittedImageList)
            $subImgShas = New-Object System.Collections.Generic.List[string]
            foreach ($sip in $subImgPaths) {
                if (Test-Path -LiteralPath $sip) { $subImgShas.Add((Get-Sha256Hex -FilePath (Resolve-Path -LiteralPath $sip).Path)) }
                else { $failures.Add("SUBMITTED_IMAGE_NOT_FOUND:$(Split-Path -Leaf $sip)") }
            }

            Add-MultisetDiffFailures -KindUpper 'ATTACHMENT' -ExpectedItems $initialAtts -ActualShas @($subAttShas.ToArray()) -Failures $failures
            Add-MultisetDiffFailures -KindUpper 'IMAGE' -ExpectedItems $initialImgs -ActualShas @($subImgShas.ToArray()) -Failures $failures
        }
    }

    if (($EvalStage -eq 'resume') -or ($EvalResumeSessionId -and ($EvalStage -in @('r2', 'r3')))) {
        $checkRole = if ($EvalRole) { $EvalRole } else { 'gpt' }
        if (-not $EvalResumeSessionId) {
            $failures.Add("MISSING_RESUME_SESSION_ID")
        } elseif (-not (Test-IsStrictUuid -Value $EvalResumeSessionId)) {
            $failures.Add("INVALID_RESUME_SESSION_UUID")
        } else {
            $expectedPriorSlot = if ($EvalStage -eq 'r2') { "${checkRole}:r1" } elseif ($EvalStage -eq 'r3') { "${checkRole}:r2" } else { '' }
            if ($expectedPriorSlot) {
                $selObj = Get-Prop -Obj $ManifestObj -Name 'selected'
                $priorEntry = Get-Prop -Obj $selObj -Name $expectedPriorSlot
                $priorCheck = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey $expectedPriorSlot
                if (-not $priorCheck.ok -or $null -eq $priorEntry) {
                    $failures.Add("SESSION_PRIOR_ROUND_UNAVAILABLE:$expectedPriorSlot")
                } else {
                    $priorId = [string](Get-Prop -Obj $priorEntry -Name 'session_id' -Default '')
                    $priorResumable = Get-StrictBool -Obj $priorEntry -Name 'resumable' -Default $false
                    if ([string]::IsNullOrWhiteSpace($priorId) -or (-not $priorResumable)) {
                        $failures.Add("SESSION_NOT_RESUMABLE:$expectedPriorSlot")
                    } elseif ($priorId -ne $EvalResumeSessionId) {
                        $failures.Add("SESSION_CROSS_DEBATE_OR_MISMATCH:$expectedPriorSlot")
                    }
                }
            } else {
                $sessionsObj = Get-Prop -Obj $ManifestObj -Name 'sessions'
                $roleSess = Get-Prop -Obj $sessionsObj -Name $checkRole
                $boundId = [string](Get-Prop -Obj $roleSess -Name 'session_id' -Default '')
                $boundResumable = Get-StrictBool -Obj $roleSess -Name 'resumable' -Default $false
                $boundDebate = [string](Get-Prop -Obj $roleSess -Name 'debate_id' -Default '')
                if ([string]::IsNullOrWhiteSpace($boundId)) { $failures.Add("SESSION_NOT_BOUND_IN_MANIFEST:$checkRole") }
                elseif ($boundId -ne $EvalResumeSessionId) { $failures.Add("SESSION_CROSS_DEBATE_OR_MISMATCH:$checkRole") }
                elseif (-not $boundResumable) { $failures.Add("SESSION_NOT_RESUMABLE:$checkRole") }
                elseif ($boundDebate -ne $manifestDebateId) { $failures.Add("SESSION_DEBATE_ID_MISMATCH:$checkRole") }
            }
        }
    }

    if ($EvalStage -eq 'r2') {
        $g1 = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey 'gpt:r1'
        $m1 = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey 'gemini:r1'
        if ($g1.ok) { $availableValid.Add("gpt:r1=$($g1.rel_path)") } else { $failures.Add("MISSING_OR_INVALID:gpt:r1($($g1.reason))") }
        if ($m1.ok) { $availableValid.Add("gemini:r1=$($m1.rel_path)") } else { $failures.Add("MISSING_OR_INVALID:gemini:r1($($m1.reason))") }
        Test-R1MaterialParity -ManifestObj $ManifestObj -G1Check $g1 -M1Check $m1 -Failures $failures

        $targetRole = if ($EvalRole) { $EvalRole } else { 'gpt' }
        $oppSlot = if ($targetRole -eq 'gpt') { 'gemini:r1' } else { 'gpt:r1' }
        $oppCheck = if ($targetRole -eq 'gpt') { $m1 } else { $g1 }
        $ownCheck = if ($targetRole -eq 'gpt') { $g1 } else { $m1 }

        if ($g1.ok -and $m1.ok) {
            if ($EvalResumeSessionId) { $verifiedOutputFiles.Add($oppCheck.full_path) }
            else { $verifiedOutputFiles.Add($g1.full_path); $verifiedOutputFiles.Add($m1.full_path) }
        }

        if ($EvalVerifyCandidates -or $EvalCandidateFile.Count -gt 0) {
            $allowedR2 = @{}
            $requiredR2 = @{}
            if ($briefOk) { $allowedR2[$briefFull.ToLowerInvariant()] = $briefExpectedSha }
            foreach ($a in $declaredAtts) {
                $af = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath ([string](Get-Prop -Obj $a -Name 'rel_path' -Default ''))
                if ($af) { $allowedR2[$af.ToLowerInvariant()] = [string]$a.sha256 }
            }
            if ($g1.ok) { $allowedR2[$g1.full_path.ToLowerInvariant()] = $g1.sha256 }
            if ($m1.ok) { $allowedR2[$m1.full_path.ToLowerInvariant()] = $m1.sha256 }
            if ($oppCheck.ok) { $requiredR2[$oppSlot] = $oppCheck.full_path.ToLowerInvariant() }
            if (-not $EvalResumeSessionId) {
                if ($ownCheck.ok) { $requiredR2["${targetRole}:r1"] = $ownCheck.full_path.ToLowerInvariant() }
                if ($briefOk) { $requiredR2['brief'] = $briefFull.ToLowerInvariant() }
            }
            Test-CandidateFileSet -Candidates $EvalCandidateFile -AllowedMap $allowedR2 -RequiredMap $requiredR2 -Failures $failures
        }

        # P0-3: Validate any images passed in R2 (omission allowed; unregistered or modified images rejected!)
        $subImgR2 = @(Expand-PathInputs -Items $EvalSubmittedImage -ListFile $EvalSubmittedImageList)
        Test-SubsequentRoundImages -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SubmittedImagePaths $subImgR2 -Failures $failures
    }

    if ($EvalStage -eq 'r3') {
        $g2 = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey 'gpt:r2'
        $m2 = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey 'gemini:r2'
        if ($g2.ok) { $availableValid.Add("gpt:r2=$($g2.rel_path)") } else { $failures.Add("MISSING_OR_INVALID:gpt:r2($($g2.reason))") }
        if ($m2.ok) { $availableValid.Add("gemini:r2=$($m2.rel_path)") } else { $failures.Add("MISSING_OR_INVALID:gemini:r2($($m2.reason))") }

        $targetRole = if ($EvalRole) { $EvalRole } else { 'gpt' }
        $oppSlot = if ($targetRole -eq 'gpt') { 'gemini:r2' } else { 'gpt:r2' }
        $oppCheck = if ($targetRole -eq 'gpt') { $m2 } else { $g2 }
        $ownCheck = if ($targetRole -eq 'gpt') { $g2 } else { $m2 }

        if ($g2.ok -and $m2.ok) {
            if ($EvalResumeSessionId) { $verifiedOutputFiles.Add($oppCheck.full_path) }
            else { $verifiedOutputFiles.Add($g2.full_path); $verifiedOutputFiles.Add($m2.full_path) }
        }

        if ($EvalVerifyCandidates -or $EvalCandidateFile.Count -gt 0) {
            $allowedR3 = @{}
            $requiredR3 = @{}
            if ($briefOk) { $allowedR3[$briefFull.ToLowerInvariant()] = $briefExpectedSha }
            foreach ($a in $declaredAtts) {
                $af = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath ([string](Get-Prop -Obj $a -Name 'rel_path' -Default ''))
                if ($af) { $allowedR3[$af.ToLowerInvariant()] = [string]$a.sha256 }
            }
            $g1Opt = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey 'gpt:r1'
            $m1Opt = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey 'gemini:r1'
            if ($g1Opt.ok) { $allowedR3[$g1Opt.full_path.ToLowerInvariant()] = $g1Opt.sha256 }
            if ($m1Opt.ok) { $allowedR3[$m1Opt.full_path.ToLowerInvariant()] = $m1Opt.sha256 }
            if ($g2.ok) { $allowedR3[$g2.full_path.ToLowerInvariant()] = $g2.sha256 }
            if ($m2.ok) { $allowedR3[$m2.full_path.ToLowerInvariant()] = $m2.sha256 }
            if ($oppCheck.ok) { $requiredR3[$oppSlot] = $oppCheck.full_path.ToLowerInvariant() }
            if (-not $EvalResumeSessionId -and $ownCheck.ok) {
                $requiredR3["${targetRole}:r2"] = $ownCheck.full_path.ToLowerInvariant()
            }
            Test-CandidateFileSet -Candidates $EvalCandidateFile -AllowedMap $allowedR3 -RequiredMap $requiredR3 -Failures $failures
        }

        $subImgR3 = @(Expand-PathInputs -Items $EvalSubmittedImage -ListFile $EvalSubmittedImageList)
        Test-SubsequentRoundImages -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SubmittedImagePaths $subImgR3 -Failures $failures
    }

    if ($EvalStage -eq 'synthesize') {
        $reqKeys = @(Get-RequiredSynthesisKeys -ManifestObj $ManifestObj)
        $allowedSyn = @{}
        $requiredSyn = @{}
        $slotResults = @{}
        foreach ($rk in $reqKeys) {
            $chk = Test-SelectedSlot -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SlotKey $rk
            $slotResults[$rk] = $chk
            if ($chk.ok) {
                $availableValid.Add("${rk}=$($chk.rel_path)")
                $verifiedOutputFiles.Add($chk.full_path)
                $allowedSyn[$chk.full_path.ToLowerInvariant()] = $chk.sha256
                $requiredSyn[$rk] = $chk.full_path.ToLowerInvariant()
            } else {
                $failures.Add("MISSING_OR_INVALID:${rk}($($chk.reason))")
            }
        }
        if ($briefOk) {
            $allowedSyn[$briefFull.ToLowerInvariant()] = $briefExpectedSha
            if ($EvalVerifyCandidates) { $requiredSyn['brief'] = $briefFull.ToLowerInvariant() }
        }
        foreach ($a in $declaredAtts) {
            $af = Resolve-ManifestPath -BaseDir $ManifestDir -StoredPath ([string](Get-Prop -Obj $a -Name 'rel_path' -Default ''))
            if ($af) { $allowedSyn[$af.ToLowerInvariant()] = [string]$a.sha256 }
        }

        # P1-1: Verify R1/review material parity even at synthesize time
        if ($wf -eq 'review' -and $slotResults['gpt:precommit'].ok -and $slotResults['gemini:review'].ok) {
            $declInit = @(Get-DeclaredMultiset -ManifestObj $ManifestObj -InitialOnly $true)
            $pAtt = Find-AttemptBySlotRunId -ManifestObj $ManifestObj -TargetRunId $slotResults['gpt:precommit'].run_id -TargetRole 'gpt' -TargetRound 'precommit'
            $rAtt = Find-AttemptBySlotRunId -ManifestObj $ManifestObj -TargetRunId $slotResults['gemini:review'].run_id -TargetRole 'gemini' -TargetRound 'review'
            $pSig = @(Get-MaterialSignatureList -AttemptObj $pAtt)
            $rSig = @(Get-MaterialSignatureList -AttemptObj $rAtt)
            if (-not (Test-MultisetEqual -Expected $declInit -Actual $pSig)) { $failures.Add("REVIEW_MATERIAL_MISMATCH:gpt:precommit") }
            if (-not (Test-MultisetEqual -Expected $declInit -Actual $rSig)) { $failures.Add("REVIEW_MATERIAL_MISMATCH:gemini:review") }
        } elseif ($wf -in @('debate', 'deep-debate') -and $slotResults.ContainsKey('gpt:r1') -and $slotResults.ContainsKey('gemini:r1')) {
            Test-R1MaterialParity -ManifestObj $ManifestObj -G1Check $slotResults['gpt:r1'] -M1Check $slotResults['gemini:r1'] -Failures $failures
        }

        if ($EvalVerifyCandidates -or $EvalCandidateFile.Count -gt 0) {
            Test-CandidateFileSet -Candidates $EvalCandidateFile -AllowedMap $allowedSyn -RequiredMap $requiredSyn -Failures $failures
        }

        # P0-3: Validate any images passed at synthesis (catches silent hash swap / foreign images!)
        $subImgSyn = @(Expand-PathInputs -Items $EvalSubmittedImage -ListFile $EvalSubmittedImageList)
        Test-SubsequentRoundImages -ManifestObj $ManifestObj -ManifestDir $ManifestDir -SubmittedImagePaths $subImgSyn -Failures $failures
    }

    return [PSCustomObject]@{
        Passed = ($failures.Count -eq 0)
        Failures = @($failures.ToArray())
        Warnings = @($warnings.ToArray())
        AvailableValid = @($availableValid.ToArray())
        VerifiedOutputFiles = @($verifiedOutputFiles.ToArray())
        IsolationVerified = $isoVer
        DeclaredAttachmentsCount = $declaredAtts.Count
        DeclaredImagesCount = $declaredImgs.Count
        BriefFullPath = $briefFull
    }
}

function Build-UpstreamSnapshot {
    param(
        [object]$ManifestObj,
        [string]$RoundName
    )
    $upKeys = @(Get-RequiredUpstreamKeys -ManifestObj $ManifestObj -RoundName $RoundName)
    if ($upKeys.Count -eq 0) { return $null }
    $selectedObj = Get-Prop -Obj $ManifestObj -Name 'selected'
    $depMap = [ordered]@{}
    foreach ($uk in $upKeys) {
        $ue = Get-Prop -Obj $selectedObj -Name $uk
        if ($null -ne $ue -and [string](Get-Prop -Obj $ue -Name 'status' -Default '') -eq 'OK') {
            $depMap[$uk] = [PSCustomObject][ordered]@{
                role = [string](Get-Prop -Obj $ue -Name 'role' -Default '')
                round = [string](Get-Prop -Obj $ue -Name 'round' -Default '')
                run_id = [string](Get-Prop -Obj $ue -Name 'run_id' -Default '')
                sha256 = [string](Get-Prop -Obj $ue -Name 'sha256' -Default '')
                rel_path = [string](Get-Prop -Obj $ue -Name 'rel_path' -Default '')
            }
        }
    }
    if ($depMap.Count -eq 0) { return $null }
    return [PSCustomObject]$depMap
}

# ==============================================================================
# ACTION: init
# ==============================================================================
if ($Action -eq 'init') {
    if (-not $RunDir -and $ManifestFile) {
        $RunDir = Split-Path -Parent (Resolve-ProviderPath $ManifestFile)
    }
    if (-not $RunDir) { throw "Action 'init' requires -RunDir (or -ManifestFile)." }
    if (-not $BriefFile) { throw "Action 'init' requires -BriefFile." }
    $resolvedRunDirTarget = Resolve-ProviderPath $RunDir
    $resolvedBriefTarget = Resolve-ProviderPath $BriefFile
    if (-not (Test-Path -LiteralPath $resolvedBriefTarget)) {
        throw "BriefFile not found: $(Split-Path -Leaf $resolvedBriefTarget)"
    }
    $briefFull = (Resolve-Path -LiteralPath $resolvedBriefTarget).Path
    if ([string]::IsNullOrWhiteSpace([System.IO.File]::ReadAllText($briefFull, $utf8NoBom))) {
        throw "BriefFile is empty or whitespace-only: $(Split-Path -Leaf $briefFull)"
    }

    if (-not (Test-Path -LiteralPath $resolvedRunDirTarget)) {
        New-Item -ItemType Directory -Force -Path $resolvedRunDirTarget | Out-Null
    }
    $resolvedRunDir = (Resolve-Path -LiteralPath $resolvedRunDirTarget).Path
    foreach ($sub in @('input', 'gpt', 'gemini')) {
        $subPath = Join-Path $resolvedRunDir $sub
        if (-not (Test-Path -LiteralPath $subPath)) { New-Item -ItemType Directory -Force -Path $subPath | Out-Null }
    }

    $manifestPath = if ($ManifestFile) { Resolve-ProviderPath $ManifestFile } else { Join-Path $resolvedRunDir 'manifest.json' }
    $manifestDir = Split-Path -Parent $manifestPath

    Invoke-WithManifestLock -TargetManifestPath $manifestPath -Body {
        if ((Test-Path -LiteralPath $manifestPath) -and (-not $Force.IsPresent)) {
            throw "MANIFEST_ALREADY_EXISTS: $(Split-Path -Leaf $manifestPath). Pass -Force to overwrite."
        }

        $attPaths = @(Expand-PathInputs -Items $AttachFile -ListFile $AttachListFile)
        $imgPaths = @(Expand-PathInputs -Items $Image -ListFile $ImageListFile)

        $briefRec = New-FileRecord -BaseDir $manifestDir -FilePath $briefFull -Kind 'brief' -AddedAtRound 'init'
        $attRecs = New-Object System.Collections.Generic.List[object]
        foreach ($ap in $attPaths) { $attRecs.Add((New-FileRecord -BaseDir $manifestDir -FilePath $ap -Kind 'attachment' -AddedAtRound 'init')) }
        $imgRecs = New-Object System.Collections.Generic.List[object]
        foreach ($ip in $imgPaths) { $imgRecs.Add((New-FileRecord -BaseDir $manifestDir -FilePath $ip -Kind 'image' -AddedAtRound 'init')) }

        $finalDebateId = if ($DebateId) { $DebateId } else { 'deb-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6)) }

        $allowedIsoMechs = @('workspace_acl', 'tool_policy_deny', 'container_mount', 'sandbox_isolated_worktree')
        $isoVerified = $false
        if ($R1IsolationVerified.IsPresent) {
            $gMech = $GptIsolationMechanism.Trim().ToLowerInvariant()
            $mMech = $GeminiIsolationMechanism.Trim().ToLowerInvariant()
            if (($allowedIsoMechs -contains $gMech) -and ($allowedIsoMechs -contains $mMech)) {
                $isoVerified = $true
            }
        }

        $nowUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $manifestObj = [PSCustomObject][ordered]@{
            schema_version = '2.1-codex'
            host = 'codex'
            reviewer = 'gemini'
            require_three = $RequireThree.IsPresent
            debate_id = $finalDebateId
            created_utc = $nowUtc
            updated_utc = $nowUtc
            workflow = $Workflow
            domain = $Domain
            early_stop_r3 = $false
            early_stop_reason = ''
            r1_isolation = [PSCustomObject][ordered]@{
                verified = $isoVerified
                gpt_mechanism = $GptIsolationMechanism
                gemini_mechanism = $GeminiIsolationMechanism
                required_disclosure = if ($isoVerified) { '' } else { 'R1_ISOLATION_UNVERIFIED' }
            }
            materials = [PSCustomObject][ordered]@{
                brief = $briefRec
                attachments = @($attRecs.ToArray())
                images = @($imgRecs.ToArray())
            }
            sessions = [PSCustomObject][ordered]@{
                gpt = [PSCustomObject][ordered]@{ session_id = ''; resumable = $false; origin_round = ''; last_round = ''; last_run_id = ''; debate_id = $finalDebateId }
                gemini = [PSCustomObject][ordered]@{ session_id = ''; resumable = $false; origin_round = ''; last_round = ''; last_run_id = ''; debate_id = $finalDebateId }
            }
            selected = [PSCustomObject][ordered]@{}
            attempts = @()
        }

        Write-Manifest -Path $manifestPath -ManifestObj $manifestObj

        Write-Output "MANIFEST_STATUS=INITIALIZED"
        Write-Output "DEBATE_ID=$finalDebateId"
        Write-Output "WORKFLOW=$Workflow"
        Write-Output "DOMAIN=$Domain"
        Write-Output "MANIFEST_FILE=$manifestPath"
        Write-Output "BRIEF_SHA256_12=$($briefRec.sha256_12)"
        Write-Output "ATTACHMENTS_COUNT=$($attRecs.Count)"
        Write-Output "IMAGES_COUNT=$($imgRecs.Count)"
        Write-Output "R1_ISOLATION_VERIFIED=$isoVerified"
    }
    exit 0
}

$manifestPath = Resolve-ManifestTarget
$manifestDir = Split-Path -Parent $manifestPath

# ==============================================================================
# ACTION: add-evidence (explicitly register additional verified attachments/images)
# ==============================================================================
if ($Action -eq 'add-evidence') {
    Invoke-WithManifestLock -TargetManifestPath $manifestPath -Body {
        $manifest = Read-Manifest -Path $manifestPath
        $manifestDebateId = [string](Get-Prop -Obj $manifest -Name 'debate_id' -Default '')
        if ($DebateId -and ($DebateId -ne $manifestDebateId)) { throw "DEBATE_ID_MISMATCH" }
        $addRound = if ($Round) { $Round } else { 'r2' }
        # Both reviewers must receive the same evidence for a given phase.
        $rank=@{init=0;precommit=1;review=1;r1=1;r2=2;r3=3;synthesize=4}
        foreach ($prev in @($manifest.attempts)) {
            if ($null -ne $prev -and $rank[$prev.round] -ge $rank[$addRound]) {
                throw 'EVIDENCE_PHASE_ALREADY_STARTED: use a later phase or a new study.'
            }
        }
        if ($addRound -eq 'r3' -and $manifest.early_stop_r3) { throw 'R3_NOT_ENABLED' }
        $materials = Get-Prop -Obj $manifest -Name 'materials'
        $attList = New-Object System.Collections.Generic.List[object]
        foreach ($x in @(Get-Prop -Obj $materials -Name 'attachments' -Default @())) { if ($null -ne $x) { $attList.Add($x) } }
        $imgList = New-Object System.Collections.Generic.List[object]
        foreach ($x in @(Get-Prop -Obj $materials -Name 'images' -Default @())) { if ($null -ne $x) { $imgList.Add($x) } }

        $addedCount = 0
        foreach ($ap in @(Expand-PathInputs -Items $AttachFile -ListFile $AttachListFile)) {
            $attList.Add((New-FileRecord -BaseDir $manifestDir -FilePath $ap -Kind 'attachment' -AddedAtRound $addRound))
            $addedCount++
        }
        foreach ($ip in @(Expand-PathInputs -Items $Image -ListFile $ImageListFile)) {
            $imgList.Add((New-FileRecord -BaseDir $manifestDir -FilePath $ip -Kind 'image' -AddedAtRound $addRound))
            $addedCount++
        }
        if ($addedCount -eq 0) { throw "Action 'add-evidence' requires at least one -AttachFile, -AttachListFile, -Image, or -ImageListFile." }
        Set-ObjProp -Obj $materials -Name 'attachments' -Value @($attList.ToArray())
        Set-ObjProp -Obj $materials -Name 'images' -Value @($imgList.ToArray())
        Write-Manifest -Path $manifestPath -ManifestObj $manifest
        Write-Output "MANIFEST_STATUS=EVIDENCE_ADDED"
        Write-Output "DEBATE_ID=$manifestDebateId"
        Write-Output "ADDED_COUNT=$addedCount"
        Write-Output "TOTAL_IMAGES=$($imgList.Count)"
        Write-Output "TOTAL_ATTACHMENTS=$($attList.Count)"
    }
    exit 0
}

# ==============================================================================
# ACTION: start-attempt (atomic lock: gate check + freeze depends_on + RUNNING)
# ==============================================================================
if ($Action -eq 'start-attempt') {
    if (-not $Role -or -not $Round) {
        throw "Action 'start-attempt' requires -Role and -Round."
    }
    if ($Stage -and $Stage -ne $Round) { throw "STAGE_ROUND_MISMATCH" }
    $evalStage = $Round
    $exitCodeToReturn = 0

    Invoke-WithManifestLock -TargetManifestPath $manifestPath -Body {
        $manifest = Read-Manifest -Path $manifestPath
        $manifestDebateId = [string](Get-Prop -Obj $manifest -Name 'debate_id' -Default '')
        if ($DebateId -and ($DebateId -ne $manifestDebateId)) {
            Write-Output "GATE_STATUS=FAILED"
            Write-Output "ERROR_CATEGORY=DEBATE_ID_MISMATCH"
            $script:exitCodeToReturn = 1
            return
        }

        # Per-round context is rebuilt from selected originals, never from a mutable session.
        if ($ResumeSessionId) { throw "FRESH_CONTEXT_REQUIRED" }
        $wf = [string]$manifest.workflow
        if ($wf -eq 'review') {
            if ($Round -notin @('precommit','review','synthesize')) { throw "INVALID_REVIEW_ROUND" }
            if (($Round -eq 'precommit' -and $Role -ne 'gpt') -or ($Round -eq 'review' -and $Role -ne 'gemini')) { throw "INVALID_REVIEW_ROLE" }
        } elseif ($Round -in @('precommit','review') -or ($Round -eq 'r3' -and ($wf -ne 'deep-debate' -or $manifest.early_stop_r3))) {
            throw "INVALID_DEBATE_ROUND"
        }
        $gateRes = Invoke-GateEvaluation -ManifestObj $manifest -ManifestDir $manifestDir `
            -EvalStage $evalStage -EvalRole $Role -EvalResumeSessionId $ResumeSessionId `
            -EvalSubmittedBrief $SubmittedBriefFile -EvalSubmittedAttach $SubmittedAttachFile -EvalSubmittedAttachList $SubmittedAttachListFile `
            -EvalSubmittedImage $SubmittedImage -EvalSubmittedImageList $SubmittedImageListFile `
            -EvalCandidateFile $CandidateFile -EvalVerifySubmitted $VerifySubmitted.IsPresent -EvalVerifyCandidates $VerifyCandidates.IsPresent `
            -HasSubmittedAttParam ($PSBoundParameters.ContainsKey('SubmittedAttachFile') -or $PSBoundParameters.ContainsKey('SubmittedAttachListFile')) `
            -HasSubmittedImgParam ($PSBoundParameters.ContainsKey('SubmittedImage') -or $PSBoundParameters.ContainsKey('SubmittedImageListFile'))

        if (-not $gateRes.Passed) {
            Write-Output "GATE_STATUS=FAILED"
            Write-Output "DEBATE_ID=$manifestDebateId"
            Write-Output "STAGE=$evalStage"
            if ($gateRes.AvailableValid.Count -gt 0) { Write-Output ("AVAILABLE_VALID=" + ($gateRes.AvailableValid -join ';')) }
            Write-Output ("FAILURES=" + ($gateRes.Failures -join ' | '))
            $script:exitCodeToReturn = 1
            return
        }

        $effectiveRunId = if ($RunId) { $RunId } else { (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6)) }
        $slotKey = "${Role}:${Round}"

        # Freeze upstream dependency snapshot + submitted materials NOW (before model execution!)
        $rank=@{init=0;precommit=1;review=1;r1=1;r2=2;r3=3;synthesize=4}
        $registered=@($manifest.materials.attachments)+@($manifest.materials.images)
        $given=@($SubmittedAttachFile)+@($SubmittedImage)
        foreach ($ref in $registered) {
            if ($null -eq $ref -or $rank[$ref.added_at_round] -gt $rank[$Round]) { continue }
            $requiredPath=Resolve-ManifestPath -BaseDir $manifestDir -StoredPath $ref.rel_path
            if ($given -notcontains $requiredPath) { throw 'EVIDENCE_CHANGED_BEFORE_START: refresh the review packet.' }
        }
        $frozenDepends = Build-UpstreamSnapshot -ManifestObj $manifest -RoundName $Round
        $submittedRecs = New-Object System.Collections.Generic.List[object]
        if ($SubmittedBriefFile) { $submittedRecs.Add((New-FileRecord -BaseDir $manifestDir -FilePath $SubmittedBriefFile -Kind 'brief')) }
        foreach ($sa in @(Expand-PathInputs -Items $SubmittedAttachFile -ListFile $SubmittedAttachListFile)) { $submittedRecs.Add((New-FileRecord -BaseDir $manifestDir -FilePath $sa -Kind 'attachment')) }
        foreach ($si in @(Expand-PathInputs -Items $SubmittedImage -ListFile $SubmittedImageListFile)) { $submittedRecs.Add((New-FileRecord -BaseDir $manifestDir -FilePath $si -Kind 'image')) }

        if (-not [string]::IsNullOrWhiteSpace($ExpectedSubmittedSig)) {
            $actualSubSig = Get-SubmittedSignature -Records @($submittedRecs.ToArray())
            if ($actualSubSig -cne $ExpectedSubmittedSig) {
                Write-Output "GATE_STATUS=FAILED"
                Write-Output "DEBATE_ID=$manifestDebateId"
                Write-Output "STAGE=$evalStage"
                Write-Output "ERROR_CATEGORY=INPUT_MUTATED_BEFORE_START"
                Write-Output "FAILURES=INPUT_MUTATED_BEFORE_START:submitted_payload_hash_differs_from_disk_at_start"
                $script:exitCodeToReturn = 1
                return
            }
        }

        $targetOutRel = ''
        if ($OutputFile) {
            $targetOutRel = Get-RelativePathSafe -BaseDir $manifestDir -TargetPath (Resolve-ProviderPath $OutputFile)
        }

        $attemptsList = New-Object System.Collections.Generic.List[object]
        $supersededRunIds = New-Object System.Collections.Generic.List[string]
        foreach ($existingAtt in @(Get-Prop -Obj $manifest -Name 'attempts' -Default @())) {
            if ($null -eq $existingAtt) { continue }
            $exRunId = [string](Get-Prop -Obj $existingAtt -Name 'run_id' -Default '')
            if ($exRunId -eq $effectiveRunId) {
                throw "DUPLICATE_RUN_ID: run_id '$effectiveRunId' is already registered in manifest."
            }
            $exRole = [string](Get-Prop -Obj $existingAtt -Name 'role' -Default '')
            $exRound = [string](Get-Prop -Obj $existingAtt -Name 'round' -Default '')
            $exStatus = [string](Get-Prop -Obj $existingAtt -Name 'status' -Default '')
            if ($exRole -eq $Role -and $exRound -eq $Round -and $exStatus -eq 'RUNNING') {
                Set-ObjProp -Obj $existingAtt -Name 'status' -Value 'SUPERSEDED'
                Set-ObjProp -Obj $existingAtt -Name 'error_category' -Value 'SUPERSEDED_BY_NEWER_ATTEMPT'
                Set-ObjProp -Obj $existingAtt -Name 'superseded_by_run_id' -Value $effectiveRunId
                $supersededRunIds.Add($exRunId)
            }
            $attemptsList.Add($existingAtt)
        }

        $selectedObj = Get-Prop -Obj $manifest -Name 'selected'
        $prevEntry = Get-Prop -Obj $selectedObj -Name $slotKey
        $prevOkRunId = ''
        $prevOkRelPath = ''
        if ($null -ne $prevEntry) {
            if ([string](Get-Prop -Obj $prevEntry -Name 'status' -Default '') -eq 'OK') {
                $prevOkRunId = [string](Get-Prop -Obj $prevEntry -Name 'run_id' -Default '')
                $prevOkRelPath = [string](Get-Prop -Obj $prevEntry -Name 'rel_path' -Default '')
            } else {
                $prevOkRunId = [string](Get-Prop -Obj $prevEntry -Name 'previous_ok_run_id' -Default '')
                $prevOkRelPath = [string](Get-Prop -Obj $prevEntry -Name 'previous_ok_rel_path' -Default '')
            }
        }

        $attemptEntry = [PSCustomObject][ordered]@{
            attempt_index = $attemptsList.Count + 1
            timestamp_utc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            run_id = $effectiveRunId
            role = $Role
            round = $Round
            status = 'RUNNING'
            rel_path = ''
            target_output_rel_path = $targetOutRel
            name = ''
            bytes = [int64]0
            sha256 = ''
            sha256_12 = ''
            session_id = ''
            resumable = $false
            error_category = 'IN_PROGRESS'
            superseded_by_run_id = ''
            depends_on = $frozenDepends
            materials_submitted = @($submittedRecs.ToArray())
            materials_confirmed_read = @()
        }
        $attemptsList.Add($attemptEntry)
        Set-ObjProp -Obj $manifest -Name 'attempts' -Value @($attemptsList.ToArray())

        $newSelected = [PSCustomObject][ordered]@{
            role = $Role
            round = $Round
            status = 'RUNNING'
            run_id = $effectiveRunId
            rel_path = ''
            name = ''
            bytes = [int64]0
            sha256 = ''
            sha256_12 = ''
            session_id = ''
            resumable = $false
            error_category = 'IN_PROGRESS'
            previous_ok_run_id = $prevOkRunId
            previous_ok_rel_path = $prevOkRelPath
            stale_archived_rel_path = ''
            depends_on = $frozenDepends
        }
        Set-ObjProp -Obj $selectedObj -Name $slotKey -Value $newSelected

        if ($Round -eq 'r2') {
            Set-ObjProp -Obj $manifest -Name 'early_stop_r3' -Value $false
            Set-ObjProp -Obj $manifest -Name 'early_stop_reason' -Value ''
        }

        Write-Manifest -Path $manifestPath -ManifestObj $manifest

        Write-Output "GATE_STATUS=PASSED"
        Write-Output "MANIFEST_STATUS=STARTED"
        Write-Output "DEBATE_ID=$manifestDebateId"
        Write-Output "SLOT=$slotKey"
        Write-Output "RUN_ID=$effectiveRunId"
        if ($supersededRunIds.Count -gt 0) {
            Write-Output ("SUPERSEDED_RUN_IDS=" + ($supersededRunIds -join ';'))
        }
        Write-Output "R1_ISOLATION_VERIFIED=$($gateRes.IsolationVerified)"
    }
    exit $exitCodeToReturn
}

# ==============================================================================
# ACTION: record (mutex-protected; preserves frozen snapshots & enforces binding!)
# ==============================================================================
if ($Action -eq 'record') {
    if (-not $Role -or -not $Round -or -not $Status) {
        throw "Action 'record' requires -Role, -Round, and -Status (RUNNING|OK|FAILED)."
    }

    $recordExitCode = 0
    Invoke-WithManifestLock -TargetManifestPath $manifestPath -Body {
        $manifest = Read-Manifest -Path $manifestPath
        $manifestDebateId = [string](Get-Prop -Obj $manifest -Name 'debate_id' -Default '')
        if ($DebateId -and ($DebateId -ne $manifestDebateId)) {
            Write-Output "GATE_STATUS=FAILED"
            Write-Output "ERROR_CATEGORY=DEBATE_ID_MISMATCH"
            $script:recordExitCode = 1
            return
        }

        $effectiveRunId = if ($RunId) { $RunId } else { (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6)) }
        $slotKey = "${Role}:${Round}"

        $attemptsList = New-Object System.Collections.Generic.List[object]
        $matchingIdx = -1
        $matchingAttempt = $null
        $matchingState = ''
        $otherActiveRunningRunId = ''
        foreach ($existingAtt in @(Get-Prop -Obj $manifest -Name 'attempts' -Default @())) {
            if ($null -eq $existingAtt) { continue }
            $exRunId = [string](Get-Prop -Obj $existingAtt -Name 'run_id' -Default '')
            $exRole = [string](Get-Prop -Obj $existingAtt -Name 'role' -Default '')
            $exRound = [string](Get-Prop -Obj $existingAtt -Name 'round' -Default '')
            $exStatus = [string](Get-Prop -Obj $existingAtt -Name 'status' -Default '')
            if ($exRunId -eq $effectiveRunId) {
                if ($exRole -eq $Role -and $exRound -eq $Round -and $exStatus -eq 'RUNNING' -and $Status -in @('OK', 'FAILED', 'STALE')) {
                    $matchingIdx = $attemptsList.Count
                    $matchingAttempt = $existingAtt
                    $matchingState = 'RUNNING'
                } elseif ($exRole -eq $Role -and $exRound -eq $Round -and $exStatus -eq 'SUPERSEDED' -and $Status -in @('OK', 'FAILED', 'STALE', 'SUPERSEDED')) {
                    $matchingIdx = $attemptsList.Count
                    $matchingAttempt = $existingAtt
                    $matchingState = 'SUPERSEDED'
                } else {
                    throw "DUPLICATE_RUN_ID: run_id '$effectiveRunId' is already registered in manifest."
                }
            } elseif ($exRole -eq $Role -and $exRound -eq $Round -and $exStatus -eq 'RUNNING') {
                $otherActiveRunningRunId = $exRunId
            }
            $attemptsList.Add($existingAtt)
        }

        $selectedObj = Get-Prop -Obj $manifest -Name 'selected'
        $prevEntry = Get-Prop -Obj $selectedObj -Name $slotKey

        # Late completion of an earlier SUPERSEDED retry: archive without touching selected/sessions!
        if ($matchingState -eq 'SUPERSEDED') {
            $supersededBy = [string](Get-Prop -Obj $matchingAttempt -Name 'superseded_by_run_id' -Default '')
            $archRel = ''
            $archName = ''
            $archBytes = [int64]0
            $archSha = ''
            $archSha12 = ''
            if ($Status -eq 'OK' -and $OutputFile) {
                $outNorm = Resolve-ProviderPath $OutputFile
                if ((-not (Test-IsDisallowedReportPath -FilePath $outNorm)) -and (Test-Path -LiteralPath $outNorm)) {
                    $outFull = (Resolve-Path -LiteralPath $outNorm).Path
                    if (Test-IsPathInsideDir -BaseDir $manifestDir -CandidatePath $outFull) {
                        $candRel = Get-RelativePathSafe -BaseDir $manifestDir -TargetPath $outFull
                        $selectedRel = if ($null -ne $prevEntry) { [string](Get-Prop -Obj $prevEntry -Name 'rel_path' -Default '') } else { '' }
                        if ((-not $selectedRel) -or ($candRel -ine $selectedRel)) {
                            $outItem = Get-Item -LiteralPath $outFull
                            $archRel = $candRel
                            $archName = $outItem.Name
                            $archBytes = [int64]$outItem.Length
                            $archSha = Get-Sha256Hex -FilePath $outFull
                            $archSha12 = $archSha.Substring(0, 12)
                        }
                    }
                }
            }
            Set-ObjProp -Obj $matchingAttempt -Name 'status' -Value 'SUPERSEDED'
            Set-ObjProp -Obj $matchingAttempt -Name 'error_category' -Value 'SUPERSEDED_BY_NEWER_ATTEMPT'
            Set-ObjProp -Obj $matchingAttempt -Name 'late_reported_status' -Value $Status
            Set-ObjProp -Obj $matchingAttempt -Name 'completed_timestamp_utc' -Value ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
            if ($archRel) {
                Set-ObjProp -Obj $matchingAttempt -Name 'rel_path' -Value $archRel
                Set-ObjProp -Obj $matchingAttempt -Name 'name' -Value $archName
                Set-ObjProp -Obj $matchingAttempt -Name 'bytes' -Value $archBytes
                Set-ObjProp -Obj $matchingAttempt -Name 'sha256' -Value $archSha
                Set-ObjProp -Obj $matchingAttempt -Name 'sha256_12' -Value $archSha12
            }
            $attemptsList[$matchingIdx] = $matchingAttempt
            Set-ObjProp -Obj $manifest -Name 'attempts' -Value @($attemptsList.ToArray())
            Write-Manifest -Path $manifestPath -ManifestObj $manifest

            Write-Output "MANIFEST_STATUS=SUPERSEDED"
            Write-Output "DEBATE_ID=$manifestDebateId"
            Write-Output "SLOT=$slotKey"
            Write-Output "RECORD_STATUS=SUPERSEDED"
            Write-Output "RUN_ID=$effectiveRunId"
            Write-Output "SUPERSEDED_BY=$supersededBy"
            Write-Output "ERROR_CATEGORY=SUPERSEDED_BY_NEWER_ATTEMPT"
            if ($archRel) { Write-Output "ARCHIVED_REL_PATH=$archRel" }
            $script:recordExitCode = 3
            return
        }

        # Enforce mandatory start-attempt + same RunId binding across BOTH GPT and Gemini!
        $reqUpKeys = @(Get-RequiredUpstreamKeys -ManifestObj $manifest -RoundName $Round)
        if ($matchingState -ne 'RUNNING') {
            if ($otherActiveRunningRunId) {
                throw "START_ATTEMPT_RUN_ID_MISMATCH: slot '$slotKey' has active RUNNING attempt '$otherActiveRunningRunId'; finalize with matching -RunId instead of '$effectiveRunId'."
            }
            if ($Status -in @('OK', 'RUNNING', 'FAILED', 'STALE', 'SUPERSEDED')) {
                throw "START_ATTEMPT_REQUIRED: round '$Round' requires prior -Action start-attempt and matching -RunId before recording $Status."
            }
        } elseif ($null -ne $prevEntry) {
            $selRunIdNow = [string](Get-Prop -Obj $prevEntry -Name 'run_id' -Default '')
            if ($selRunIdNow -and ($selRunIdNow -ne $effectiveRunId)) {
                throw "SELECTED_RUN_ID_MISMATCH: active selected slot '$slotKey' belongs to '$selRunIdNow', not '$effectiveRunId'."
            }
        }

        $prevOkRunId = ''
        $prevOkRelPath = ''
        if ($null -ne $prevEntry) {
            if ([string](Get-Prop -Obj $prevEntry -Name 'status' -Default '') -eq 'OK') {
                $prevOkRunId = [string](Get-Prop -Obj $prevEntry -Name 'run_id' -Default '')
                $prevOkRelPath = [string](Get-Prop -Obj $prevEntry -Name 'rel_path' -Default '')
            } else {
                $prevOkRunId = [string](Get-Prop -Obj $prevEntry -Name 'previous_ok_run_id' -Default '')
                $prevOkRelPath = [string](Get-Prop -Obj $prevEntry -Name 'previous_ok_rel_path' -Default '')
            }
        }

        # ALWAYS preserve frozen materials_submitted from start-attempt (never re-read & overwrite with mutated files!)
        $frozenSubmitted = @()
        if ($null -ne $matchingAttempt) {
            $frozenSubmitted = @(Get-Prop -Obj $matchingAttempt -Name 'materials_submitted' -Default @() | Where-Object { $null -ne $_ })
        }
        $submittedRecs = New-Object System.Collections.Generic.List[object]
        if ($frozenSubmitted.Count -gt 0) {
            foreach ($fm in $frozenSubmitted) { $submittedRecs.Add($fm) }
        } else {
            if ($SubmittedBriefFile) { $submittedRecs.Add((New-FileRecord -BaseDir $manifestDir -FilePath $SubmittedBriefFile -Kind 'brief')) }
            foreach ($sa in @(Expand-PathInputs -Items $SubmittedAttachFile -ListFile $SubmittedAttachListFile)) { $submittedRecs.Add((New-FileRecord -BaseDir $manifestDir -FilePath $sa -Kind 'attachment')) }
            foreach ($si in @(Expand-PathInputs -Items $SubmittedImage -ListFile $SubmittedImageListFile)) { $submittedRecs.Add((New-FileRecord -BaseDir $manifestDir -FilePath $si -Kind 'image')) }
        }

        $subNameCount = @{}
        foreach ($srItem in $submittedRecs) {
            if ($null -eq $srItem) { continue }
            $snk = ([string](Get-Prop -Obj $srItem -Name 'name' -Default '')).ToLowerInvariant()
            if ($snk) { $subNameCount[$snk] = if ($subNameCount.ContainsKey($snk)) { $subNameCount[$snk] + 1 } else { 1 } }
        }

        $confirmedRecs = New-Object System.Collections.Generic.List[object]
        foreach ($cr in $ConfirmedRead) {
            if ([string]::IsNullOrWhiteSpace($cr)) { continue }
            foreach ($piece in ($cr -split ';')) {
                $trimmed = $piece.Trim().Trim('"')
                if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
                $hasSep = ($trimmed.Contains('\') -or $trimmed.Contains('/'))
                $bareAmbiguous = (-not $hasSep) -and $subNameCount.ContainsKey($trimmed.ToLowerInvariant()) -and ($subNameCount[$trimmed.ToLowerInvariant()] -gt 1)
                if ($bareAmbiguous) {
                    $confirmedRecs.Add([PSCustomObject][ordered]@{ rel_path = ''; name = $trimmed; raw_ref = $trimmed; sha256_12 = ''; sha256 = '' })
                    continue
                }
                $resolvedPath = ''
                $pNorm = Resolve-ProviderPath $trimmed
                if (Test-Path -LiteralPath $pNorm) {
                    $resolvedPath = (Resolve-Path -LiteralPath $pNorm).Path
                } else {
                    $mCand = Resolve-ManifestPath -BaseDir $manifestDir -StoredPath $trimmed
                    if ($mCand -and (Test-Path -LiteralPath $mCand)) {
                        $resolvedPath = (Resolve-Path -LiteralPath $mCand).Path
                    }
                }
                if ($resolvedPath) {
                    $relPath = Get-RelativePathSafe -BaseDir $manifestDir -TargetPath $resolvedPath
                    $sha = Get-Sha256Hex -FilePath $resolvedPath
                    $confirmedRecs.Add([PSCustomObject][ordered]@{
                        rel_path = $relPath
                        name = (Split-Path -Leaf $resolvedPath)
                        raw_ref = $trimmed
                        sha256_12 = $sha.Substring(0, 12)
                        sha256 = $sha
                    })
                } else {
                    $confirmedRecs.Add([PSCustomObject][ordered]@{ rel_path = ''; name = $trimmed; raw_ref = $trimmed; sha256_12 = ''; sha256 = '' })
                }
            }
        }

        # Resolve depends_on & re-verify BOTH upstream freshness AND submitted input immutability!
        $finalStatus = $Status
        $finalErrorCat = if ($Status -eq 'FAILED') { if ($ErrorCategory) { $ErrorCategory } else { 'EXECUTION_FAILED' } } elseif ($Status -eq 'RUNNING') { 'IN_PROGRESS' } else { '' }
        $dependsObj = $null

        if ($Status -eq 'RUNNING') {
            $dependsObj = Build-UpstreamSnapshot -ManifestObj $manifest -RoundName $Round
        } elseif ($matchingState -eq 'RUNNING' -and $null -ne $matchingAttempt) {
            $dependsObj = Get-Prop -Obj $matchingAttempt -Name 'depends_on'
            if ($Status -eq 'OK') {
                $staleReasons = New-Object System.Collections.Generic.List[string]
                if ($reqUpKeys.Count -gt 0) {
                    foreach ($sr in @(Test-DependsOnMatchesCurrent -ManifestObj $manifest -DependsObj $dependsObj -RequiredUpKeys $reqUpKeys)) {
                        $staleReasons.Add($sr)
                    }
                }
                if ($frozenSubmitted.Count -gt 0) {
                    foreach ($dr in @(Test-SubmittedMaterialsMatchDisk -ManifestDir $manifestDir -SubmittedRecords $frozenSubmitted)) {
                        $staleReasons.Add($dr)
                    }
                }
                if ($staleReasons.Count -gt 0) {
                    $finalStatus = 'STALE'
                    $finalErrorCat = ($staleReasons -join ',')
                }
            }
        }

        $outRel = ''
        $outName = ''
        $outBytes = [int64]0
        $outSha = ''
        $outSha12 = ''
        if ($Status -eq 'OK') {
            if (-not $OutputFile) { throw "Action 'record' with -Status OK requires -OutputFile." }
            $outNorm = Resolve-ProviderPath $OutputFile
            if (Test-IsDisallowedReportPath -FilePath $outNorm) {
                throw "DISALLOWED_REPORT_PATH: refusing to register $(Split-Path -Leaf $outNorm) as formal report."
            }
            if (-not (Test-Path -LiteralPath $outNorm)) {
                throw "OutputFile not found for OK record: $(Split-Path -Leaf $outNorm)"
            }
            $outFull = (Resolve-Path -LiteralPath $outNorm).Path
            if (-not (Test-IsPathInsideDir -BaseDir $manifestDir -CandidatePath $outFull)) {
                throw "OUTPUT_OUTSIDE_RUN_DIR: refusing to register report outside debate run directory."
            }
            if ([string]::IsNullOrWhiteSpace([System.IO.File]::ReadAllText($outFull, $utf8NoBom))) {
                throw "Refusing to register empty OutputFile as OK: $(Split-Path -Leaf $outFull)"
            }
            $outItem = Get-Item -LiteralPath $outFull
            $outRel = Get-RelativePathSafe -BaseDir $manifestDir -TargetPath $outFull
            $outName = $outItem.Name
            $outBytes = [int64]$outItem.Length
            $outSha = Get-Sha256Hex -FilePath $outFull
            $outSha12 = $outSha.Substring(0, 12)

            if ($finalStatus -eq 'OK') {
                foreach ($sp in $selectedObj.PSObject.Properties) {
                    if ($sp.Name -eq $slotKey) { continue }
                    if ([string](Get-Prop -Obj $sp.Value -Name 'status' -Default '') -eq 'OK') {
                        $otherRel = [string](Get-Prop -Obj $sp.Value -Name 'rel_path' -Default '')
                        if ($otherRel -and ($otherRel -ieq $outRel)) {
                            throw "DUPLICATE_SLOT_OUTPUT_PATH: file '$outRel' is already selected for slot '$($sp.Name)'."
                        }
                    }
                }
            }
        }

        $attemptIdx = if ($matchingIdx -ge 0) { $matchingIdx + 1 } else { $attemptsList.Count + 1 }
        $attemptEntry = [PSCustomObject][ordered]@{
            attempt_index = $attemptIdx
            timestamp_utc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            run_id = $effectiveRunId
            role = $Role
            round = $Round
            status = $finalStatus
            rel_path = $outRel
            name = $outName
            bytes = $outBytes
            sha256 = $outSha
            sha256_12 = $outSha12
            session_id = if ($finalStatus -eq 'OK' -and $SessionId) { $SessionId } else { '' }
            resumable = ($finalStatus -eq 'OK' -and $Resumable.IsPresent)
            error_category = $finalErrorCat
            superseded_by_run_id = ''
            depends_on = $dependsObj
            materials_submitted = @($submittedRecs.ToArray())
            materials_confirmed_read = @($confirmedRecs.ToArray())
        }
        if ($matchingIdx -ge 0) {
            $attemptsList[$matchingIdx] = $attemptEntry
        } else {
            $attemptsList.Add($attemptEntry)
        }
        Set-ObjProp -Obj $manifest -Name 'attempts' -Value @($attemptsList.ToArray())

        # On STALE/FAILED/RUNNING: archive output path separately, lock out slot from becoming valid OK!
        $newSelected = [PSCustomObject][ordered]@{
            role = $Role
            round = $Round
            status = $finalStatus
            run_id = $effectiveRunId
            rel_path = if ($finalStatus -eq 'OK') { $outRel } else { '' }
            name = if ($finalStatus -eq 'OK') { $outName } else { '' }
            bytes = if ($finalStatus -eq 'OK') { $outBytes } else { [int64]0 }
            sha256 = if ($finalStatus -eq 'OK') { $outSha } else { '' }
            sha256_12 = if ($finalStatus -eq 'OK') { $outSha12 } else { '' }
            session_id = if ($finalStatus -eq 'OK' -and $SessionId) { $SessionId } else { '' }
            resumable = ($finalStatus -eq 'OK' -and $Resumable.IsPresent)
            error_category = $finalErrorCat
            previous_ok_run_id = $prevOkRunId
            previous_ok_rel_path = $prevOkRelPath
            stale_archived_rel_path = if ($finalStatus -eq 'STALE') { $outRel } else { '' }
            depends_on = $dependsObj
        }
        Set-ObjProp -Obj $selectedObj -Name $slotKey -Value $newSelected

        if ($Round -eq 'r2') {
            Set-ObjProp -Obj $manifest -Name 'early_stop_r3' -Value $false
            Set-ObjProp -Obj $manifest -Name 'early_stop_reason' -Value ''
        }

        $sessionsObj = Get-Prop -Obj $manifest -Name 'sessions'
        $roleSession = Get-Prop -Obj $sessionsObj -Name $Role
        if ($finalStatus -eq 'OK' -and $Round -in @('r1', 'r2', 'r3', 'review')) {
            if ($SessionId -and $Resumable.IsPresent) {
                Set-ObjProp -Obj $roleSession -Name 'session_id' -Value $SessionId
                Set-ObjProp -Obj $roleSession -Name 'resumable' -Value $true
                if (-not [string](Get-Prop -Obj $roleSession -Name 'origin_round' -Default '')) {
                    Set-ObjProp -Obj $roleSession -Name 'origin_round' -Value $Round
                }
                Set-ObjProp -Obj $roleSession -Name 'last_round' -Value $Round
                Set-ObjProp -Obj $roleSession -Name 'last_run_id' -Value $effectiveRunId
                Set-ObjProp -Obj $roleSession -Name 'debate_id' -Value $manifestDebateId
            } else {
                Set-ObjProp -Obj $roleSession -Name 'session_id' -Value ''
                Set-ObjProp -Obj $roleSession -Name 'resumable' -Value $false
                Set-ObjProp -Obj $roleSession -Name 'last_round' -Value $Round
                Set-ObjProp -Obj $roleSession -Name 'last_run_id' -Value $effectiveRunId
            }
        }

        Write-Manifest -Path $manifestPath -ManifestObj $manifest

        Write-Output ("MANIFEST_STATUS=" + $(if ($finalStatus -eq 'STALE') { 'STALE' } else { 'RECORDED' }))
        Write-Output "DEBATE_ID=$manifestDebateId"
        Write-Output "SLOT=$slotKey"
        Write-Output "RECORD_STATUS=$finalStatus"
        Write-Output "RUN_ID=$effectiveRunId"
        Write-Output "SHA256_12=$outSha12"
        Write-Output "SUBMITTED_COUNT=$($submittedRecs.Count)"
        Write-Output "CONFIRMED_READ_COUNT=$($confirmedRecs.Count)"
        if ($finalStatus -eq 'STALE') {
            Write-Output "ERROR_CATEGORY=$finalErrorCat"
            Write-Output "STALE_ARCHIVED_REL_PATH=$outRel"
            $script:recordExitCode = 2
        }
    }
    exit $recordExitCode
}

# ==============================================================================
# ACTION: mark-early-stop (mutex-protected)
# ==============================================================================
if ($Action -eq 'mark-early-stop') {
    Invoke-WithManifestLock -TargetManifestPath $manifestPath -Body {
        $manifest = Read-Manifest -Path $manifestPath
        $manifestDebateId = [string](Get-Prop -Obj $manifest -Name 'debate_id' -Default '')
        if ($DebateId -and ($DebateId -ne $manifestDebateId)) { throw "DEBATE_ID_MISMATCH" }
        $wf = [string](Get-Prop -Obj $manifest -Name 'workflow' -Default '')
        if (Get-StrictBool -Obj $manifest -Name 'require_three' -Default $false) { throw "REQUIRED_THREE_ROUNDS" }
        if ($wf -ne 'deep-debate') { throw "mark-early-stop is only valid for deep-debate workflow (current: $wf)." }
        foreach ($registered in (@($manifest.materials.attachments)+@($manifest.materials.images))) {
            if ($null -ne $registered -and $registered.added_at_round -eq 'r3') { throw 'R3_EVIDENCE_PENDING' }
        }
        $selObj = Get-Prop -Obj $manifest -Name 'selected'
        if (($null -ne (Get-Prop -Obj $selObj -Name 'gpt:r3')) -or ($null -ne (Get-Prop -Obj $selObj -Name 'gemini:r3'))) {
            throw "Cannot mark early-stop after R3 has already started or recorded."
        }
        $g2 = Test-SelectedSlot -ManifestObj $manifest -ManifestDir $manifestDir -SlotKey 'gpt:r2'
        $m2 = Test-SelectedSlot -ManifestObj $manifest -ManifestDir $manifestDir -SlotKey 'gemini:r2'
        if (-not $g2.ok -or -not $m2.ok) {
            throw "Cannot mark R3 early-stop before both gpt:r2 and gemini:r2 are OK and hash-verified."
        }
        Set-ObjProp -Obj $manifest -Name 'early_stop_r3' -Value $true
        Set-ObjProp -Obj $manifest -Name 'early_stop_reason' -Value $(if ($Reason) { $Reason } else { 'converged_at_r2' })
        Write-Manifest -Path $manifestPath -ManifestObj $manifest
        Write-Output "MANIFEST_STATUS=EARLY_STOP_RECORDED"
        Write-Output "DEBATE_ID=$manifestDebateId"
    }
    exit 0
}

# Read-only actions below
$manifest = Read-Manifest -Path $manifestPath
$manifestDebateId = [string](Get-Prop -Obj $manifest -Name 'debate_id' -Default '')
if ($DebateId -and ($DebateId -ne $manifestDebateId)) {
    Write-Output "GATE_STATUS=FAILED"
    Write-Output "ERROR_CATEGORY=DEBATE_ID_MISMATCH"
    exit 1
}

# ==============================================================================
# ACTION: inspect (per-material read confirmation audit: all / partial / none)
# ==============================================================================
if ($Action -eq 'inspect') {
    $isoObj = Get-Prop -Obj $manifest -Name 'r1_isolation'
    $isoVer = Get-StrictBool -Obj $isoObj -Name 'verified' -Default $false
    $selectedObj = Get-Prop -Obj $manifest -Name 'selected'
    $slotSummaries = New-Object System.Collections.Generic.List[string]
    foreach ($p in $selectedObj.PSObject.Properties) {
        $st = [string](Get-Prop -Obj $p.Value -Name 'status' -Default '')
        $rid = [string](Get-Prop -Obj $p.Value -Name 'run_id' -Default '')
        $slotSummaries.Add("$($p.Name)=$st($rid)")
    }
    $attArr = @(Get-Prop -Obj $manifest -Name 'attempts' -Default @())
    $allConf = 0
    $partialConf = 0
    $noneConf = 0
    $unconfItems = New-Object System.Collections.Generic.List[string]
    $ambigItems = New-Object System.Collections.Generic.List[string]
    foreach ($a in $attArr) {
        $attSt = [string](Get-Prop -Obj $a -Name 'status' -Default '')
        if ($attSt -eq 'SUPERSEDED') { continue }
        $ra = Get-AttemptReadAudit -AttemptObj $a
        if ($ra.ambiguous.Count -gt 0) {
            $ambigItems.Add("$($a.role):$($a.round):" + ($ra.ambiguous -join ','))
        }
        if ($ra.state -eq 'all') { $allConf++ }
        elseif ($ra.state -eq 'partial') {
            $partialConf++
            $unconfItems.Add("$($a.role):$($a.round):" + ($ra.missing -join ','))
        } elseif ($ra.state -eq 'none') {
            $noneConf++
            $unconfItems.Add("$($a.role):$($a.round):" + ($ra.missing -join ','))
        }
    }
    $unconfTotal = $partialConf + $noneConf

    Write-Output "DEBATE_ID=$manifestDebateId"
    Write-Output "WORKFLOW=$(Get-Prop -Obj $manifest -Name 'workflow' -Default '')"
    Write-Output "DOMAIN=$(Get-Prop -Obj $manifest -Name 'domain' -Default '')"
    Write-Output "EARLY_STOP_R3=$(Get-StrictBool -Obj $manifest -Name 'early_stop_r3' -Default $false)"
    Write-Output "R1_ISOLATION_VERIFIED=$isoVer"
    Write-Output ("R1_ISOLATION_STATUS=" + $(if ($isoVer) { 'VERIFIED' } else { 'R1_ISOLATION_UNVERIFIED' }))
    Write-Output ("SELECTED_SLOTS=" + ($slotSummaries -join ';'))
    Write-Output ("ATTEMPTS_COUNT=" + $attArr.Count)
    Write-Output "READ_CONFIRM_ALL=$allConf"
    Write-Output "READ_CONFIRM_PARTIAL=$partialConf"
    Write-Output "READ_CONFIRM_NONE=$noneConf"
    Write-Output "UNCONFIRMED_READ_ATTEMPTS=$unconfTotal"
    if ($unconfItems.Count -gt 0) {
        Write-Output ("UNCONFIRMED_READ_ITEMS=" + ($unconfItems -join ';'))
        Write-Output "UNCONFIRMED_READ_NOTE=unconfirmed_does_not_imply_unread"
    }
    if ($ambigItems.Count -gt 0) {
        Write-Output ("AMBIGUOUS_READ_CONFIRMATIONS=" + ($ambigItems -join ';'))
    }
    exit 0
}

# ==============================================================================
# ACTION: check-gate
# ==============================================================================
if ($Action -eq 'check-gate') {
    if (-not $Stage) {
        throw "Action 'check-gate' requires -Stage (r1|r2|r3|review|synthesize|resume)."
    }

    $gateRes = Invoke-GateEvaluation -ManifestObj $manifest -ManifestDir $manifestDir `
        -EvalStage $Stage -EvalRole $Role -EvalResumeSessionId $ResumeSessionId `
        -EvalSubmittedBrief $SubmittedBriefFile -EvalSubmittedAttach $SubmittedAttachFile -EvalSubmittedAttachList $SubmittedAttachListFile `
        -EvalSubmittedImage $SubmittedImage -EvalSubmittedImageList $SubmittedImageListFile `
        -EvalCandidateFile $CandidateFile -EvalVerifySubmitted $VerifySubmitted.IsPresent -EvalVerifyCandidates $VerifyCandidates.IsPresent `
        -HasSubmittedAttParam ($PSBoundParameters.ContainsKey('SubmittedAttachFile') -or $PSBoundParameters.ContainsKey('SubmittedAttachListFile')) `
        -HasSubmittedImgParam ($PSBoundParameters.ContainsKey('SubmittedImage') -or $PSBoundParameters.ContainsKey('SubmittedImageListFile'))

    Write-Output ("GATE_STATUS=" + $(if ($gateRes.Passed) { 'PASSED' } else { 'FAILED' }))
    Write-Output "DEBATE_ID=$manifestDebateId"
    Write-Output "STAGE=$Stage"
    Write-Output "R1_ISOLATION_VERIFIED=$($gateRes.IsolationVerified)"
    Write-Output ("R1_ISOLATION_STATUS=" + $(if ($gateRes.IsolationVerified) { 'VERIFIED' } else { 'R1_ISOLATION_UNVERIFIED' }))
    if ($gateRes.Warnings.Count -gt 0) { Write-Output ("WARNINGS=" + ($gateRes.Warnings -join ';')) }
    if ($gateRes.AvailableValid.Count -gt 0) { Write-Output ("AVAILABLE_VALID=" + ($gateRes.AvailableValid -join ';')) }

    if ($gateRes.Passed) {
        Write-Output ("VERIFIED_FILES_COUNT=" + $gateRes.VerifiedOutputFiles.Count)
        if ($gateRes.VerifiedOutputFiles.Count -gt 0) { Write-Output ("VERIFIED_FILES=" + ($gateRes.VerifiedOutputFiles -join ';')) }
        if ($Stage -eq 'synthesize') {
            Write-Output ("DECLARED_ATTACHMENTS_COUNT=" + $gateRes.DeclaredAttachmentsCount)
            Write-Output ("DECLARED_IMAGES_COUNT=" + $gateRes.DeclaredImagesCount)
        }
        if ($WriteAttachList) {
            $outListPath = Resolve-ProviderPath $WriteAttachList
            # P1-3: Prevent -WriteAttachList from overwriting manifest, brief, attachments, images, or reports!
            $protectedPaths = New-Object System.Collections.Generic.List[string]
            $protectedPaths.Add($manifestPath)
            if ($gateRes.BriefFullPath) { $protectedPaths.Add($gateRes.BriefFullPath) }
            $materials = Get-Prop -Obj $manifest -Name 'materials'
            foreach ($a in @(Get-Prop -Obj $materials -Name 'attachments' -Default @())) {
                $p = Resolve-ManifestPath -BaseDir $manifestDir -StoredPath ([string](Get-Prop -Obj $a -Name 'rel_path' -Default ''))
                if ($p) { $protectedPaths.Add($p) }
            }
            foreach ($im in @(Get-Prop -Obj $materials -Name 'images' -Default @())) {
                $p = Resolve-ManifestPath -BaseDir $manifestDir -StoredPath ([string](Get-Prop -Obj $im -Name 'rel_path' -Default ''))
                if ($p) { $protectedPaths.Add($p) }
            }
            foreach ($vf in $gateRes.VerifiedOutputFiles) { $protectedPaths.Add($vf) }
            foreach ($pp in $protectedPaths) {
                if ($outListPath -ieq $pp) {
                    throw "WRITE_ATTACH_LIST_COLLISION: -WriteAttachList collides with manifest, input material, or report file."
                }
            }
            $parentDir = Split-Path -Parent $outListPath
            if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) {
                New-Item -ItemType Directory -Force -Path $parentDir | Out-Null
            }
            $lines = New-Object System.Collections.Generic.List[string]
            $lines.Add("# Verified manifest-selected reports for debate_id=$manifestDebateId stage=$Stage")
            foreach ($vf in $gateRes.VerifiedOutputFiles) { $lines.Add($vf) }
            [System.IO.File]::WriteAllLines($outListPath, $lines.ToArray(), $utf8NoBom)
            Write-Output "WROTE_ATTACH_LIST=$outListPath"
        }
        exit 0
    } else {
        Write-Output ("FAILURES=" + ($gateRes.Failures -join ' | '))
        exit 1
    }
}
