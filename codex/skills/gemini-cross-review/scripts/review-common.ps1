# Windows process, UTF-8 and prompt helpers adapted from gpt-cross-review 2.1.3.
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

function Get-Sha256HexBytes {
    param([AllowEmptyCollection()][byte[]]$Bytes)
    $buf = [byte[]]$Bytes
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
        return $strictUtf8.GetString($Bytes, 3, $Bytes.Length - 3)
    }
    return $strictUtf8.GetString($Bytes)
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
        [string]$WorkingDirectory,
        [string[]]$Arguments,
        [string]$StdinText,
        [int]$TimeoutSeconds
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.Arguments = (($Arguments | ForEach-Object { Escape-WindowsArg $_ }) -join ' ')
    foreach ($key in @('GOOGLE_API_KEY','GEMINI_API_KEY','GOOGLE_APPLICATION_CREDENTIALS','GOOGLE_GENAI_USE_VERTEXAI','OPENAI_API_KEY','CODEX_API_KEY')) {
        $psi.EnvironmentVariables.Remove($key)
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
        throw "Failed to start Antigravity CLI."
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
