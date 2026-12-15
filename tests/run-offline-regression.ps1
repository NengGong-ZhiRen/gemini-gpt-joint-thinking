<#
.SYNOPSIS
  Repeatable offline regression test suite for gpt-cross-review (v2.1.3).

.DESCRIPTION
  Compiles a lightweight zero-dependency mock Codex CLI executable using the built-in
  Windows .NET Framework C# compiler (csc.exe) and runs deterministic offline tests
  covering all P0/P1 + self-audit fixes using synthetic fixtures only.

  Pure ASCII source (no BOM); compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>
[CmdletBinding()]
param(
    [switch]$KeepTemp
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::InputEncoding = $utf8NoBom
    [Console]::OutputEncoding = $utf8NoBom
} catch {}
$OutputEncoding = $utf8NoBom

$repoRoot = Split-Path -Parent $PSScriptRoot
$skillDir = Join-Path $repoRoot 'skills\gpt-cross-review'
$invokeScript = Join-Path $skillDir 'scripts\invoke-gpt-review.ps1'
$manifestScript = Join-Path $skillDir 'scripts\debate-manifest.ps1'
$promptsFile = Join-Path $skillDir 'references\review-prompts.md'
$skillMd = Join-Path $skillDir 'SKILL.md'
$gitignoreFile = Join-Path $repoRoot '.gitignore'

$tempRoot = Join-Path $env:TEMP ('gpt-cross-review-reg-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 6)))
New-Item -ItemType Directory -Force -Path $tempRoot | Out-Null

$cscCandidates = @(
    'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe',
    'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
)
$cscBin = $null
foreach ($c in $cscCandidates) {
    if (Test-Path -LiteralPath $c) { $cscBin = $c; break }
}
if (-not $cscBin) {
    throw "Cannot find Windows .NET csc.exe to build mock Codex CLI."
}

$mockCsPath = Join-Path $tempRoot 'MockCodex.cs'
$mockExePath = Join-Path $tempRoot 'mock-codex.exe'
$mockSource = @'
using System;
using System.IO;
using System.Text;
using System.Threading;

class MockCodex {
    static string Env(string k, string defVal) {
        string v = Environment.GetEnvironmentVariable(k);
        return string.IsNullOrEmpty(v) ? defVal : v;
    }

    static int Main(string[] args) {
        Console.OutputEncoding = new UTF8Encoding(false);
        string recordFile = Env("MOCK_CODEX_RECORD_FILE", "");

        if (args.Length >= 1 && args[0] == "--version") {
            string vErr = Env("MOCK_CODEX_VERSION_STDERR", "");
            if (!string.IsNullOrEmpty(vErr)) {
                Console.Error.WriteLine(vErr);
            }
            Console.WriteLine("codex-cli 0.177.4-mock");
            return 0;
        }
        if (args.Length >= 2 && args[0] == "login" && args[1] == "status") {
            string loginOut = Env("MOCK_CODEX_LOGIN_TEXT", "Logged in using ChatGPT");
            int loginCode = int.Parse(Env("MOCK_CODEX_LOGIN_EXIT", "0"));
            Console.WriteLine(loginOut);
            return loginCode;
        }

        string outPath = "";
        for (int i = 0; i < args.Length - 1; i++) {
            if (args[i] == "-o" || args[i] == "--output-last-message") {
                outPath = args[i + 1];
            }
        }

        int delayBeforeReadMs = int.Parse(Env("MOCK_CODEX_DELAY_BEFORE_READ_MS", "0"));
        if (delayBeforeReadMs > 0) {
            Thread.Sleep(delayBeforeReadMs);
        }

        string stdinData = "";
        bool readStdin = Env("MOCK_CODEX_SKIP_STDIN", "0") != "1";
        if (readStdin) {
            using (var sr = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false))) {
                stdinData = sr.ReadToEnd();
            }
        } else {
            // Immediately close stdin and exit cleanly with fake OK to test broken-pipe detection
            Console.In.Close();
        }

        if (!string.IsNullOrEmpty(recordFile)) {
            var sb = new StringBuilder();
            sb.AppendLine("ARGS=" + string.Join(" | ", args));
            sb.AppendLine("STDIN_LEN=" + stdinData.Length);
            sb.AppendLine("=== STDIN ===");
            sb.Append(stdinData);
            File.WriteAllText(recordFile, sb.ToString(), new UTF8Encoding(false));
        }

        int delayAfterReadMs = int.Parse(Env("MOCK_CODEX_DELAY_AFTER_READ_MS", "0"));
        if (delayAfterReadMs > 0) {
            Thread.Sleep(delayAfterReadMs);
        }

        string scenario = Env("MOCK_CODEX_SCENARIO", "ok");
        string threadId = Env("MOCK_CODEX_THREAD_ID", "11111111-2222-3333-4444-555555555555");
        string secondThreadId = Env("MOCK_CODEX_SECOND_THREAD_ID", "");
        string replyText = Env("MOCK_CODEX_REPLY", "# Synthetic Mock Review\n- C1: Checked with synthetic data.\n");
        string secretMarker = Env("MOCK_CODEX_SECRET", "SYNTH_SECRET_9F8E7D");

        if (scenario == "ok") {
            if (!string.IsNullOrEmpty(outPath)) {
                File.WriteAllText(outPath, replyText, new UTF8Encoding(false));
            }
            if (!string.IsNullOrEmpty(secondThreadId)) {
                Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + secondThreadId + "\"}");
            }
            Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + threadId + "\"}");
            Console.WriteLine("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":100,\"cached_input_tokens\":20,\"output_tokens\":50}}");
            return 0;
        }
        if (scenario == "ok_missing_thread_id") {
            if (!string.IsNullOrEmpty(outPath)) {
                File.WriteAllText(outPath, replyText, new UTF8Encoding(false));
            }
            Console.WriteLine("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":100,\"cached_input_tokens\":10,\"output_tokens\":40}}");
            return 0;
        }
        if (scenario == "ok_missing_cached_usage") {
            if (!string.IsNullOrEmpty(outPath)) {
                File.WriteAllText(outPath, replyText, new UTF8Encoding(false));
            }
            Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + threadId + "\"}");
            Console.WriteLine("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":123,\"output_tokens\":45}}");
            return 0;
        }
        if (scenario == "empty_output") {
            if (!string.IsNullOrEmpty(outPath)) {
                File.WriteAllText(outPath, "   \r\n  ", new UTF8Encoding(false));
            }
            Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + threadId + "\"}");
            Console.WriteLine("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}");
            return 0;
        }
        if (scenario == "missing_output_file") {
            Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + threadId + "\"}");
            Console.WriteLine("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}");
            return 0;
        }
        if (scenario == "missing_turn_completed") {
            if (!string.IsNullOrEmpty(outPath)) {
                File.WriteAllText(outPath, replyText, new UTF8Encoding(false));
            }
            Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + threadId + "\"}");
            return 0;
        }
        if (scenario == "failed_and_completed") {
            if (!string.IsNullOrEmpty(outPath)) {
                File.WriteAllText(outPath, replyText, new UTF8Encoding(false));
            }
            Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + threadId + "\"}");
            Console.WriteLine("{\"type\":\"turn.failed\",\"error\":{\"message\":\"failed with " + secretMarker + "\"}}");
            Console.WriteLine("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}");
            return 0;
        }
        if (scenario == "fail_with_secret") {
            if (!string.IsNullOrEmpty(outPath)) {
                File.WriteAllText(outPath, "PARTIAL REPLY " + secretMarker, new UTF8Encoding(false));
            }
            Console.Error.WriteLine("STDERR LEAK TEST: " + secretMarker);
            Console.WriteLine("{\"type\":\"thread.started\",\"thread_id\":\"" + threadId + "\"}");
            Console.WriteLine("{\"type\":\"error\",\"message\":\"RAW ERR " + secretMarker + "\"}");
            Console.WriteLine("{\"type\":\"turn.failed\",\"error\":{\"message\":\"TURN FAIL " + secretMarker + "\"}}");
            return 2;
        }

        Console.Error.WriteLine("Unknown mock scenario: " + scenario);
        return 99;
    }
}
'@
[System.IO.File]::WriteAllText($mockCsPath, $mockSource, $utf8NoBom)
$cscOut = & $cscBin /nologo /out:$mockExePath $mockCsPath 2>&1
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $mockExePath)) {
    throw "Failed to compile mock-codex.exe: $($cscOut -join ' ')"
}

$currentPsExe = (Get-Process -Id $PID).Path
$useExecBypass = ($PSVersionTable.PSVersion.Major -lt 6 -or $IsWindows)

function Invoke-PsScript {
    param(
        [string]$ScriptPath,
        [string[]]$ScriptArgs,
        [hashtable]$EnvOverrides = @{},
        [int]$WatchdogSec = 60
    )
    $savedEnv = @{}
    foreach ($k in $EnvOverrides.Keys) {
        $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
        [Environment]::SetEnvironmentVariable($k, $EnvOverrides[$k], 'Process')
    }
    try {
        $allArgs = @('-NoProfile')
        if ($useExecBypass) {
            $allArgs += @('-ExecutionPolicy', 'Bypass')
        }
        $allArgs += @('-File', $ScriptPath) + $ScriptArgs
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $currentPsExe
        $escaped = $allArgs | ForEach-Object {
            if ($_ -eq '') { '""' } elseif ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }
        $psi.Arguments = ($escaped -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = $utf8NoBom
        $psi.StandardErrorEncoding = $utf8NoBom

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $outT = $p.StandardOutput.ReadToEndAsync()
        $errT = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($WatchdogSec * 1000)) {
            & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null
            try { if (-not $p.HasExited) { $p.Kill() } } catch {}
            $p.Dispose()
            throw "WATCHDOG_TIMEOUT: test subprocess hung beyond ${WatchdogSec}s."
        }
        $sw.Stop()
        try { [void]$outT.Wait(2000) } catch {}
        try { [void]$errT.Wait(2000) } catch {}
        $outStr = if ($outT.IsCompleted -and -not $outT.IsFaulted) { $outT.Result } else { '' }
        $errStr = if ($errT.IsCompleted -and -not $errT.IsFaulted) { $errT.Result } else { '' }
        $code = $p.ExitCode
        $p.Dispose()
        return [PSCustomObject]@{
            ExitCode = $code
            Stdout = $outStr
            Stderr = $errStr
            Combined = ($outStr + "`n" + $errStr)
            ElapsedMs = $sw.ElapsedMilliseconds
        }
    } finally {
        foreach ($k in $savedEnv.Keys) {
            [Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
        }
    }
}

function Invoke-PsCommand {
    param(
        [string]$CommandText,
        [hashtable]$EnvOverrides = @{},
        [int]$WatchdogSec = 60
    )
    $savedEnv = @{}
    foreach ($k in $EnvOverrides.Keys) {
        $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
        [Environment]::SetEnvironmentVariable($k, $EnvOverrides[$k], 'Process')
    }
    try {
        $allArgs = @('-NoProfile')
        if ($useExecBypass) { $allArgs += @('-ExecutionPolicy', 'Bypass') }
        $allArgs += @('-Command', $CommandText)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $currentPsExe
        $escaped = $allArgs | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }
        $psi.Arguments = ($escaped -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = $utf8NoBom
        $psi.StandardErrorEncoding = $utf8NoBom

        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $outT = $p.StandardOutput.ReadToEndAsync()
        $errT = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($WatchdogSec * 1000)) {
            & taskkill.exe /T /F /PID $p.Id 2>$null | Out-Null
            $p.Dispose()
            throw "WATCHDOG_TIMEOUT: command hung beyond ${WatchdogSec}s."
        }
        $outStr = $outT.Result
        $errStr = $errT.Result
        $code = $p.ExitCode
        $p.Dispose()
        return [PSCustomObject]@{ ExitCode = $code; Stdout = $outStr; Stderr = $errStr; Combined = ($outStr + "`n" + $errStr) }
    } finally {
        foreach ($k in $savedEnv.Keys) {
            [Environment]::SetEnvironmentVariable($k, $savedEnv[$k], 'Process')
        }
    }
}

function Clear-MockEnv {
    return @{
        'CODEX_API_KEY' = $null
        'MOCK_CODEX_SCENARIO' = 'ok'
        'MOCK_CODEX_THREAD_ID' = '11111111-2222-3333-4444-555555555555'
        'MOCK_CODEX_SECOND_THREAD_ID' = ''
        'MOCK_CODEX_LOGIN_TEXT' = 'Logged in using ChatGPT'
        'MOCK_CODEX_LOGIN_EXIT' = '0'
        'MOCK_CODEX_VERSION_STDERR' = ''
        'MOCK_CODEX_DELAY_BEFORE_READ_MS' = '0'
        'MOCK_CODEX_DELAY_AFTER_READ_MS' = '0'
        'MOCK_CODEX_SKIP_STDIN' = '0'
        'MOCK_CODEX_REPLY' = ''
        'MOCK_CODEX_RECORD_FILE' = ''
        'MOCK_CODEX_SECRET' = 'SYNTH_SECRET_9F8E7D'
    }
}

$results = New-Object System.Collections.Generic.List[object]
function Run-TestCase {
    param([string]$Id, [string]$Category, [string]$Title, [scriptblock]$Body)
    try {
        & $Body
        $results.Add([PSCustomObject]@{ Id = $Id; Category = $Category; Status = 'PASS'; Title = $Title; Detail = '' })
        Write-Host "[PASS] $Id - $Title"
    } catch {
        $msg = $_.Exception.Message
        $results.Add([PSCustomObject]@{ Id = $Id; Category = $Category; Status = 'FAIL'; Title = $Title; Detail = $msg })
        Write-Host "[FAIL] $Id - $Title :: $msg"
    }
}

function Assert-True {
    param([bool]$Cond, [string]$Msg)
    if (-not $Cond) { throw "Assertion failed: $Msg" }
}

# Prepare shared synthetic fixtures (distinct image bytes!)
$fxDir = Join-Path $tempRoot 'fixtures'
New-Item -ItemType Directory -Force -Path $fxDir | Out-Null

$briefFile = Join-Path $fxDir '00-problem.md'
[System.IO.File]::WriteAllText($briefFile, "# Synthetic Problem`n- C1: Synthetic bandwidth target >= 10 GHz across all specified PVT corners after PEX.`n", $utf8NoBom)

$att1 = Join-Path $fxDir 'spec-a.txt'
$att2 = Join-Path $fxDir 'spec-b.txt'
[System.IO.File]::WriteAllText($att1, "Synthetic attachment A: corner list TT, SS, FF.`n", $utf8NoBom)
[System.IO.File]::WriteAllText($att2, "Synthetic attachment B: supply 1.2V +/- 10%.`n", $utf8NoBom)

$attachList = Join-Path $fxDir 'attach-list.txt'
[System.IO.File]::WriteAllLines($attachList, @('# comment line', '', $att1, $att2), $utf8NoBom)

$emptyList = Join-Path $fxDir 'empty-list.txt'
[System.IO.File]::WriteAllLines($emptyList, @('# only comment', '   ', '# another comment'), $utf8NoBom)

$missingAttachList = Join-Path $fxDir 'missing-attach-list.txt'
[System.IO.File]::WriteAllLines($missingAttachList, @((Join-Path $fxDir 'does-not-exist.txt')), $utf8NoBom)

[byte[]]$pngBytes1 = 137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,1
[byte[]]$pngBytes2 = 137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,2
$img1 = Join-Path $fxDir 'fig1.png'
$img2 = Join-Path $fxDir 'fig2,comma.png'
[System.IO.File]::WriteAllBytes($img1, $pngBytes1)
[System.IO.File]::WriteAllBytes($img2, $pngBytes2)

$imageList = Join-Path $fxDir 'image-list.txt'
[System.IO.File]::WriteAllLines($imageList, @('# image list', $img1, $img2), $utf8NoBom)

function Record-DependentOk {
    param(
        [string]$ManifestPath,
        [string]$RoleName,
        [string]$RoundName,
        [string]$RunIdVal,
        [string]$OutFile,
        [string]$SubBrief = '',
        [string[]]$SubAttach = @()
    )
    $saArgs = @('-Action', 'start-attempt', '-ManifestFile', $ManifestPath, '-Role', $RoleName, '-Round', $RoundName, '-RunId', $RunIdVal)
    if ($SubBrief) { $saArgs += @('-SubmittedBriefFile', $SubBrief) }
    if ($SubAttach.Count -gt 0) { $saArgs += @('-SubmittedAttachFile', ($SubAttach -join ';')) }
    $rStart = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs $saArgs
    if ($rStart.ExitCode -ne 0) { throw "start-attempt failed for ${RoleName}:${RoundName} ($RunIdVal): $($rStart.Combined)" }
    $rRec = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'record', '-ManifestFile', $ManifestPath, '-Role', $RoleName, '-Round', $RoundName, '-Status', 'OK', '-RunId', $RunIdVal, '-OutputFile', $OutFile
    )
    if ($rRec.ExitCode -ne 0) { throw "record failed for ${RoleName}:${RoundName} ($RunIdVal): $($rRec.Combined)" }
}

Write-Host "============================================================"
Write-Host "gpt-cross-review Offline Regression Suite (v2.1.3)"
Write-Host ("Engine: PowerShell " + $PSVersionTable.PSVersion.ToString() + " (" + $PSVersionTable.PSEdition + ")")
Write-Host "TempDir: $tempRoot"
Write-Host "============================================================"

# A01: Pure problem
Run-TestCase -Id 'A01' -Category 'Script' -Title 'Pure problem passes no -i and explicitly sets web_search=disabled' -Body {
    $rec = Join-Path $tempRoot 'a01-rec.txt'
    $out = Join-Path $tempRoot 'a01-out.md'
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_RECORD_FILE'] = $rec
    $r = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-BriefFile', $briefFile, '-OutputFile', $out, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r.ExitCode -eq 0) "ExitCode=$($r.ExitCode) Combined=$($r.Combined)"
    Assert-True ($r.Stdout -match 'STATUS=OK') "Expected STATUS=OK"
    Assert-True ($r.Stdout -match 'ATTACHED_COUNT=0') "Expected ATTACHED_COUNT=0"
    Assert-True ($r.Stdout -match 'IMAGES_COUNT=0') "Expected IMAGES_COUNT=0"
    Assert-True ($r.Stdout -match 'WEB_SEARCH_MODE=disabled') "Expected WEB_SEARCH_MODE=disabled"
    $recTxt = [System.IO.File]::ReadAllText($rec, $utf8NoBom)
    Assert-True ($recTxt -match 'web_search=disabled') "Expected web_search=disabled in CLI args"
    Assert-True ($recTxt -notmatch '\| -i \|') "Should not pass -i for pure problem"
}

# A02: Problem + Images (including comma staging)
Run-TestCase -Id 'A02' -Category 'Script' -Title 'Problem + ImageListFile passes 2 images with comma-safe staging' -Body {
    $rec = Join-Path $tempRoot 'a02-rec.txt'
    $out = Join-Path $tempRoot 'a02-out.md'
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_RECORD_FILE'] = $rec
    $r = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-BriefFile', $briefFile, '-ImageListFile', $imageList, '-OutputFile', $out, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r.ExitCode -eq 0) "ExitCode=$($r.ExitCode)"
    Assert-True ($r.Stdout -match 'IMAGES_COUNT=2') "Expected IMAGES_COUNT=2"
    Assert-True ($r.Stdout -match 'ATTACHED_COUNT=0') "Expected ATTACHED_COUNT=0"
    $recTxt = [System.IO.File]::ReadAllText($rec, $utf8NoBom)
    $iMatches = [regex]::Matches($recTxt, '\| -i \|')
    Assert-True ($iMatches.Count -eq 2) "Expected 2 -i flags, got $($iMatches.Count)"
    Assert-True ($recTxt -notmatch 'fig2,comma\.png') "Comma image path should be staged comma-free"
}

# A03: Problem + Text Attachments + Images
Run-TestCase -Id 'A03' -Category 'Script' -Title 'Problem + AttachListFile + ImageListFile injects inline text and passes images' -Body {
    $rec = Join-Path $tempRoot 'a03-rec.txt'
    $out = Join-Path $tempRoot 'a03-out.md'
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_RECORD_FILE'] = $rec
    $r = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-BriefFile', $briefFile, '-AttachListFile', $attachList, '-ImageListFile', $imageList, '-OutputFile', $out, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r.ExitCode -eq 0) "ExitCode=$($r.ExitCode)"
    Assert-True ($r.Stdout -match 'ATTACHED_COUNT=2') "Expected ATTACHED_COUNT=2"
    Assert-True ($r.Stdout -match 'IMAGES_COUNT=2') "Expected IMAGES_COUNT=2"
    $recTxt = [System.IO.File]::ReadAllText($rec, $utf8NoBom)
    Assert-True ($recTxt -match 'Synthetic attachment A') "Missing inline attachment A"
    Assert-True ($recTxt -match 'Synthetic attachment B') "Missing inline attachment B"
}

# A04: Empty comment-only list rejected & declared missing item reported
Run-TestCase -Id 'A04' -Category 'Script' -Title 'Empty/comment-only list rejected before CLI call; missing file named' -Body {
    $rec = Join-Path $tempRoot 'a04-rec.txt'
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_RECORD_FILE'] = $rec

    $r1 = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-AttachListFile', $emptyList, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r1.ExitCode -ne 0) "Empty AttachListFile should be rejected"
    Assert-True (-not (Test-Path -LiteralPath $rec)) "Mock CLI should not have been invoked"

    $r2 = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-ImageListFile', $emptyList, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r2.ExitCode -ne 0) "Empty ImageListFile with no brief should be rejected"

    $r3 = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-BriefFile', $briefFile, '-AttachListFile', $missingAttachList, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r3.ExitCode -ne 0) "Missing declared attachment should fail"
    Assert-True ($r3.Combined -match 'does-not-exist\.txt') "Error must name the missing file"
}

# A05: WebSearch opt-in passes live
Run-TestCase -Id 'A05' -Category 'Script' -Title 'Explicit -WebSearch passes web_search=live' -Body {
    $envMap = Clear-MockEnv
    $r = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'research', '-Prompt', 'Synthetic query', '-WebSearch', '-DryRun', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r.ExitCode -eq 0) "DryRun failed"
    Assert-True ($r.Stdout -match 'WEB_SEARCH_MODE=live') "Expected WEB_SEARCH_MODE=live"
    Assert-True ($r.Stdout -match 'web_search=live') "Expected web_search=live in ARGS"
}

# A06: Resume ID valid, missing, mismatched, and KeepSession missing ID
Run-TestCase -Id 'A06' -Category 'Script' -Title 'Resume ID valid/missing/mismatch and new KeepSession missing ID' -Body {
    $validUuid = '11111111-2222-3333-4444-555555555555'
    $otherUuid = '99999999-8888-7777-6666-555555555555'

    $outOk = Join-Path $tempRoot 'a06-resume-ok.md'
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_THREAD_ID'] = $validUuid
    $rOk = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-Prompt', 'Opponent R1', '-ResumeSessionId', $validUuid, '-OutputFile', $outOk, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rOk.ExitCode -eq 0 -and (Test-Path -LiteralPath $outOk)) "Valid resume should publish report"

    $outMiss = Join-Path $tempRoot 'a06-resume-miss.md'
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_SCENARIO'] = 'ok_missing_thread_id'
    $rMiss = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-Prompt', 'Opponent R1', '-ResumeSessionId', $validUuid, '-OutputFile', $outMiss, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rMiss.ExitCode -ne 0 -and (-not (Test-Path -LiteralPath $outMiss))) "Missing thread_id on resume must fail and not publish"
    Assert-True ($rMiss.Stdout -match 'MISSING_THREAD_ID_ON_RESUME') "Expected MISSING_THREAD_ID_ON_RESUME"

    $outBad = Join-Path $tempRoot 'a06-resume-bad.md'
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_THREAD_ID'] = $otherUuid
    $rBad = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-Prompt', 'Opponent R1', '-ResumeSessionId', $validUuid, '-OutputFile', $outBad, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rBad.ExitCode -ne 0 -and (-not (Test-Path -LiteralPath $outBad))) "Mismatched thread_id on resume must fail and not publish"
    Assert-True ($rBad.Stdout -match 'RESUME_THREAD_MISMATCH') "Expected RESUME_THREAD_MISMATCH"

    $outFirst = Join-Path $tempRoot 'a06-first-no-id.md'
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_SCENARIO'] = 'ok_missing_thread_id'
    $rFirst = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-BriefFile', $briefFile, '-KeepSession', '-OutputFile', $outFirst, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rFirst.ExitCode -eq 0 -and (Test-Path -LiteralPath $outFirst)) "Fresh KeepSession without ID should keep valid R1 report"
    Assert-True ($rFirst.Stdout -match 'RESUMABLE=False') "Fresh KeepSession without ID must mark RESUMABLE=False"
}

# A07: Resume requested vs verifiable effective config (including default service_tier)
Run-TestCase -Id 'A07' -Category 'Script' -Title 'Resume distinguishes requested vs verifiable effective config (incl. default service_tier)' -Body {
    $validUuid = '11111111-2222-3333-4444-555555555555'
    $envMap = Clear-MockEnv
    $r = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-Prompt', 'Opponent R1', '-ResumeSessionId', $validUuid, '-ServiceTier', 'default', '-AllowDirRead', '-WorkDir', $fxDir, '-DryRun', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r.ExitCode -eq 0) "Resume DryRun failed"
    Assert-True ($r.Stdout -match 'EFFECTIVE_SANDBOX=inherited-unknown') "Expected EFFECTIVE_SANDBOX=inherited-unknown"
    Assert-True ($r.Stdout -match 'EFFECTIVE_ALLOW_DIR_READ=inherited-unknown') "Expected EFFECTIVE_ALLOW_DIR_READ=inherited-unknown"
    Assert-True ($r.Stdout -match 'EFFECTIVE_WORKDIR=inherited-unknown') "Expected EFFECTIVE_WORKDIR=inherited-unknown"
    Assert-True ($r.Stdout -match 'EFFECTIVE_SERVICE_TIER=inherited-unknown') "Expected EFFECTIVE_SERVICE_TIER=inherited-unknown"
    Assert-True ($r.Stdout -notmatch 'windows\.sandbox=elevated') "Resume args must not pass windows.sandbox=elevated"
}

# A08: Manifest lifecycle, missing R1, cross-debate rejection, retry failure lockout, review & deep-debate early-stop
Run-TestCase -Id 'A08' -Category 'Manifest' -Title 'Manifest gates: isolation honesty, missing R1, cross-debate, retry-fail lockout, deep-debate early-stop' -Body {
    $runA = Join-Path $tempRoot 'debate-A'
    $runB = Join-Path $tempRoot 'debate-B'
    New-Item -ItemType Directory -Force -Path (Join-Path $runA 'input') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $runB 'input') | Out-Null
    $briefA = Join-Path $runA 'input\00-problem.md'
    $briefB = Join-Path $runB 'input\00-problem.md'
    $imgA = Join-Path $runA 'input\fig1.png'
    Copy-Item -LiteralPath $briefFile -Destination $briefA
    Copy-Item -LiteralPath $briefFile -Destination $briefB
    Copy-Item -LiteralPath $img1 -Destination $imgA

    $initA = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'init', '-RunDir', $runA, '-Workflow', 'debate', '-Domain', 'layout',
        '-BriefFile', $briefA, '-Image', $imgA,
        '-R1IsolationVerified', '-GptIsolationMechanism', 'separate_directories_only', '-GeminiIsolationMechanism', 'separate_directories_only'
    )
    Assert-True ($initA.ExitCode -eq 0 -and $initA.Stdout -match 'R1_ISOLATION_VERIFIED=False') "Separate dirs must NOT verify R1 isolation"
    $manA = Join-Path $runA 'manifest.json'

    $gptR1 = Join-Path $runA 'gpt\01-gpt-r1.md'
    $envMap = Clear-MockEnv
    $rMissImg = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-BriefFile', $briefA, '-ManifestFile', $manA, '-OutputFile', $gptR1, '-KeepSession', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rMissImg.ExitCode -ne 0 -and $rMissImg.Combined -match 'UNSUBMITTED_DECLARED_IMAGE:fig1\.png') "Missing declared image must block R1"

    $sessA = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
    $envMap['MOCK_CODEX_THREAD_ID'] = $sessA
    $rG1 = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-BriefFile', $briefA, '-Image', $imgA, '-ManifestFile', $manA, '-OutputFile', $gptR1, '-KeepSession', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rG1.ExitCode -eq 0 -and (Test-Path -LiteralPath $gptR1)) "GPT R1 failed: $($rG1.Combined)"

    $manObj = [System.IO.File]::ReadAllText($manA, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($manObj.attempts.Count -eq 1 -and $manObj.attempts[0].materials_submitted.Count -eq 2 -and $manObj.attempts[0].materials_confirmed_read.Count -eq 0) "Submitted vs confirmed_read separation check failed"

    $gptR2 = Join-Path $runA 'gpt\02-gpt-r2.md'
    $rNoGemR1 = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-BriefFile', $briefA, '-AttachFile', $gptR1, '-ManifestFile', $manA, '-OutputFile', $gptR2, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rNoGemR1.ExitCode -ne 0 -and $rNoGemR1.Combined -match 'MISSING_OR_INVALID:gemini:r1' -and $rNoGemR1.Combined -match 'AVAILABLE_VALID=gpt:r1') "Missing Gemini R1 must block R2 and preserve gpt:r1"

    $gemR1 = Join-Path $runA 'gemini\01-gemini-r1.md'
    [System.IO.File]::WriteAllText($gemR1, "# Gemini R1 Synthetic`n", $utf8NoBom)
    $recGem1 = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'record', '-ManifestFile', $manA, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK',
        '-OutputFile', $gemR1, '-SubmittedBriefFile', $briefA, '-SubmittedImage', $imgA
    )
    Assert-True ($recGem1.ExitCode -eq 0) "Record Gemini R1 failed"

    $rG2 = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-ResumeSessionId', $sessA, '-AttachFile', $gemR1, '-ManifestFile', $manA, '-OutputFile', $gptR2, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rG2.ExitCode -eq 0 -and (Test-Path -LiteralPath $gptR2)) "GPT R2 resume failed: $($rG2.Combined)"

    $gemR2 = Join-Path $runA 'gemini\02-gemini-r2.md'
    [System.IO.File]::WriteAllText($gemR2, "# Gemini R2 Synthetic`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $manA -RoleName 'gemini' -RoundName 'r2' -RunIdVal 'a08-gem-r2' -OutFile $gemR2

    $initB = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'init', '-RunDir', $runB, '-Workflow', 'debate', '-Domain', 'layout', '-BriefFile', $briefB
    )
    Assert-True ($initB.ExitCode -eq 0) "initB failed"
    $manB = Join-Path $runB 'manifest.json'
    $foreignR1 = Join-Path $runB 'gpt\01-gpt-r1.md'
    [System.IO.File]::WriteAllText($foreignR1, "# Foreign Debate B Report`n", $utf8NoBom)

    $chkForeign = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $manA, '-CandidateFile', "$foreignR1;$gemR1;$gptR2;$gemR2"
    )
    Assert-True ($chkForeign.ExitCode -ne 0 -and $chkForeign.Combined -match 'CROSS_DEBATE_OR_UNSELECTED_FILE') "Cross-debate file must be rejected"

    $chkCrossSess = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'check-gate', '-Stage', 'resume', '-Role', 'gpt', '-ManifestFile', $manB, '-ResumeSessionId', $sessA
    )
    Assert-True ($chkCrossSess.ExitCode -ne 0) "Cross-debate session UUID must be rejected"

    $statusG2 = [System.IO.Path]::ChangeExtension($gptR2, '.status.json')
    $chkLog = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $manA, '-CandidateFile', "$gptR1;$gemR1;$gptR2;$gemR2;$statusG2"
    )
    Assert-True ($chkLog.ExitCode -ne 0 -and $chkLog.Combined -match 'DISALLOWED_CANDIDATE_ARTIFACT') "status.json must be rejected"

    # Retry failure on same path preserves historical file on disk and blocks synthesis
    $origG2Content = [System.IO.File]::ReadAllText($gptR2, $utf8NoBom)
    $envFail = Clear-MockEnv
    $envFail['MOCK_CODEX_SCENARIO'] = 'empty_output'
    $envFail['MOCK_CODEX_THREAD_ID'] = $sessA
    $rG2Fail = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-ResumeSessionId', $sessA, '-AttachFile', $gemR1, '-ManifestFile', $manA, '-OutputFile', $gptR2, '-CodexPath', $mockExePath
    ) -EnvOverrides $envFail
    Assert-True ($rG2Fail.ExitCode -ne 0 -and ([System.IO.File]::ReadAllText($gptR2, $utf8NoBom)) -eq $origG2Content) "Historical report must be preserved untouched"

    $chkAfterFail = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $manA)
    Assert-True ($chkAfterFail.ExitCode -ne 0 -and $chkAfterFail.Combined -match 'historical_preserved_not_substituted') "Synthesize must reject after retry failure"

    $rG2Recover = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-ResumeSessionId', $sessA, '-AttachFile', $gemR1, '-ManifestFile', $manA, '-OutputFile', $gptR2, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rG2Recover.ExitCode -eq 0) "GPT R2 recovery failed: $($rG2Recover.Combined)"

    $verifiedList = Join-Path $runA 'verified-synthesis-list.txt'
    $chkPass = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $manA, '-WriteAttachList', $verifiedList
    )
    Assert-True ($chkPass.ExitCode -eq 0 -and $chkPass.Stdout -match 'VERIFIED_FILES_COUNT=4' -and $chkPass.Stdout -match 'R1_ISOLATION_STATUS=R1_ISOLATION_UNVERIFIED') "Synthesize should pass after recovery"

    # Deep-debate R3 gate + early-stop
    $runDeep = Join-Path $tempRoot 'deep-debate-test'
    New-Item -ItemType Directory -Force -Path (Join-Path $runDeep 'input') | Out-Null
    $briefDeep = Join-Path $runDeep 'input\00-problem.md'
    Copy-Item -LiteralPath $briefFile -Destination $briefDeep
    $initDeep = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'init', '-RunDir', $runDeep, '-Workflow', 'deep-debate', '-Domain', 'circuit', '-BriefFile', $briefDeep
    )
    Assert-True ($initDeep.ExitCode -eq 0) "deep-debate init failed"
    $manDeep = Join-Path $runDeep 'manifest.json'
    foreach ($slot in @(@('gpt','r1'), @('gemini','r1'), @('gpt','r2'), @('gemini','r2'))) {
        $fp = Join-Path $runDeep "$($slot[0])\out-$($slot[1]).md"
        [System.IO.File]::WriteAllText($fp, "# $($slot[0]) $($slot[1]) synthetic`n", $utf8NoBom)
        if ($slot[1] -eq 'r1') {
            $rr = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $manDeep, '-Role', $slot[0], '-Round', $slot[1], '-Status', 'OK', '-OutputFile', $fp, '-SubmittedBriefFile', $briefDeep)
            Assert-True ($rr.ExitCode -eq 0) "deep-debate record $($slot[0]):$($slot[1]) failed: $($rr.Combined)"
        } else {
            Record-DependentOk -ManifestPath $manDeep -RoleName $slot[0] -RoundName $slot[1] -RunIdVal "a08-deep-$($slot[0])-$($slot[1])" -OutFile $fp
        }
    }
    $chkDeepNeedR3 = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $manDeep)
    Assert-True ($chkDeepNeedR3.ExitCode -ne 0 -and $chkDeepNeedR3.Combined -match 'gpt:r3') "deep-debate without early-stop must require R3"
    $markStop = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'mark-early-stop', '-ManifestFile', $manDeep, '-Reason', 'missing_pex_data_only')
    Assert-True ($markStop.ExitCode -eq 0) "mark-early-stop failed"
    $chkDeepEarlyOk = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $manDeep)
    Assert-True ($chkDeepEarlyOk.ExitCode -eq 0 -and $chkDeepEarlyOk.Stdout -match 'VERIFIED_FILES_COUNT=4') "deep-debate synthesize should pass after mark-early-stop"
}

# A09: Empty output, missing turn.completed, failed+completed, missing output file
Run-TestCase -Id 'A09' -Category 'Script' -Title 'Blocks formal publication on empty output, missing completed, failed+completed, missing file' -Body {
    $cases = @(
        @{ scen = 'empty_output'; expect = 'EMPTY_OUTPUT' },
        @{ scen = 'missing_turn_completed'; expect = 'MISSING_TURN_COMPLETED' },
        @{ scen = 'failed_and_completed'; expect = 'TURN_FAILED' },
        @{ scen = 'missing_output_file'; expect = 'MISSING_OUTPUT_FILE' }
    )
    foreach ($c in $cases) {
        $out = Join-Path $tempRoot ("a09-" + $c.scen + ".md")
        $envMap = Clear-MockEnv
        $envMap['MOCK_CODEX_SCENARIO'] = $c.scen
        $r = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
            '-Mode', 'research', '-Prompt', 'Synthetic check', '-OutputFile', $out, '-CodexPath', $mockExePath
        ) -EnvOverrides $envMap
        Assert-True ($r.ExitCode -ne 0 -and (-not (Test-Path -LiteralPath $out)) -and $r.Stdout -match $c.expect) "Scenario $($c.scen) failed check"
    }
}

# A10: Failure log sanitization by default & explicit -SaveRawLog opt-in
Run-TestCase -Id 'A10' -Category 'Security' -Title 'Default failure writes no raw log and leaks no secret marker; -SaveRawLog saves raw log' -Body {
    $marker = 'SYNTH_SECRET_9F8E7D'
    $outDef = Join-Path $tempRoot 'a10-default-fail.md'
    $stDef = [System.IO.Path]::ChangeExtension($outDef, '.status.json')
    $rawDef = [System.IO.Path]::ChangeExtension($outDef, '.raw.log')
    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_SCENARIO'] = 'fail_with_secret'
    $envMap['MOCK_CODEX_SECRET'] = $marker
    $rDef = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'research', '-Prompt', 'Synthetic failure test', '-OutputFile', $outDef, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rDef.ExitCode -ne 0 -and (-not (Test-Path -LiteralPath $outDef)) -and (-not (Test-Path -LiteralPath $rawDef))) "Default failure must not publish output or raw log"
    Assert-True ($rDef.Combined -notmatch $marker) "Terminal output must NOT contain secret marker"
    Assert-True (([System.IO.File]::ReadAllText($stDef, $utf8NoBom)) -notmatch $marker) "status.json must NOT contain secret marker"
    Assert-True ($rDef.Stdout -match 'RAW_LOG_SAVED=False') "Expected RAW_LOG_SAVED=False"

    $outRaw = Join-Path $tempRoot 'a10-explicit-raw.md'
    $stRaw = [System.IO.Path]::ChangeExtension($outRaw, '.status.json')
    $rawFile = [System.IO.Path]::ChangeExtension($outRaw, '.raw.log')
    $rRaw = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'research', '-Prompt', 'Synthetic failure test', '-OutputFile', $outRaw, '-SaveRawLog', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rRaw.ExitCode -ne 0 -and (Test-Path -LiteralPath $rawFile)) "Explicit -SaveRawLog must create .raw.log"
    Assert-True (([System.IO.File]::ReadAllText($rawFile, $utf8NoBom)) -match $marker) "Explicit .raw.log must contain marker"
    Assert-True ($rRaw.Combined -notmatch $marker -and ([System.IO.File]::ReadAllText($stRaw, $utf8NoBom)) -notmatch $marker) "Terminal and status.json must still stay sanitized"
}

# A11: 1 MiB async stdin timeout (2.8s delayed reader, 1s timeout) + missing cached_input_tokens
Run-TestCase -Id 'A11' -Category 'Script' -Title '1 MiB stdin + 2.8s delayed read times out at 1s; missing cached_input_tokens publishes OK' -Body {
    $bigBrief = Join-Path $tempRoot 'a11-1mib.txt'
    [System.IO.File]::WriteAllText($bigBrief, ('X' * (1024 * 1024)), $utf8NoBom)
    $outTo = Join-Path $tempRoot 'a11-timeout.md'
    $stTo = [System.IO.Path]::ChangeExtension($outTo, '.status.json')

    $envMap = Clear-MockEnv
    $envMap['MOCK_CODEX_DELAY_BEFORE_READ_MS'] = '2800'
    $rTo = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'custom', '-BriefFile', $bigBrief, '-TimeoutSec', '1', '-OutputFile', $outTo, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rTo.ExitCode -eq 124 -and (-not (Test-Path -LiteralPath $outTo)) -and $rTo.Stdout -match 'PROCESS_TIMEOUT') "Expected 1s timeout with exit 124"
    $stToObj = [System.IO.File]::ReadAllText($stTo, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($stToObj.timed_out -eq $true -and $stToObj.elapsed_sec -lt 2.5) "Shared deadline should cut off well before 2.8s (elapsed=$($stToObj.elapsed_sec)s)"
    Assert-True ((@(Get-ChildItem -Path $tempRoot -Filter 'a11-timeout.md.tmp.*' -ErrorAction SilentlyContinue)).Count -eq 0) "Temp output file must be cleaned up"

    $outUsage = Join-Path $tempRoot 'a11-missing-cached.md'
    $envUsage = Clear-MockEnv
    $envUsage['MOCK_CODEX_SCENARIO'] = 'ok_missing_cached_usage'
    $rUsage = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'research', '-Prompt', 'Synthetic usage check', '-OutputFile', $outUsage, '-CodexPath', $mockExePath
    ) -EnvOverrides $envUsage
    Assert-True ($rUsage.ExitCode -eq 0 -and (Test-Path -LiteralPath $outUsage) -and $rUsage.Stdout -match 'INPUT_TOKENS=123' -and $rUsage.Stdout -notmatch 'CACHED_INPUT_TOKENS=') "Missing cached_input_tokens must publish OK cleanly"
}

# A12: Uppercase mode (case-sensitive check), legacy fast review, domain-decoupled debate (unique headers + mutation check), missing block error
Run-TestCase -Id 'A12' -Category 'Prompts' -Title 'Case-sensitive mode normalization, unique domain headers, mutation test, missing block hard error' -Body {
    $envMap = Clear-MockEnv
    $u = { param([string]$s) [regex]::Unescape($s) }
    $fmtMarker = & $u '\u552f\u4e00\u8f93\u51fa\u7ed3\u6784'
    $circuitUniqueHeader = & $u '\u9886\u57df\u4e13\u9879\u68c0\u67e5\u70b9\uff1a\u6a21\u62df / \u5c04\u9891 / \u9ad8\u901f IC \u7535\u8def\u8bbe\u8ba1'
    $layoutUniqueHeader = & $u '\u9886\u57df\u4e13\u9879\u68c0\u67e5\u70b9\uff1aIC \u7248\u56fe\u4e0e\u7269\u7406\u5b9e\u73b0'

    # 1) Uppercase DEBATE-R1 (case-sensitive -cmatch!)
    $pUpper = Join-Path $tempRoot 'a12-upper.txt'
    $rUp = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'DEBATE-R1', '-Prompt', 'Synthetic', '-DryRun', '-DryRunPayloadFile', $pUpper, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rUp.ExitCode -eq 0 -and ($rUp.Stdout -cmatch 'MODE=debate-r1')) "Mode must normalize to exact lowercase debate-r1"
    $txtUp = [System.IO.File]::ReadAllText($pUpper, $utf8NoBom)
    Assert-True ($txtUp.Contains((& $u '\u7b2c 1 \u8f6e\uff08\u5b8c\u5168\u76f2\u7b54\uff09'))) "DEBATE-R1 must load debate-r1 block"

    # 2) Legacy fast review: -Mode layout
    $pLeg = Join-Path $tempRoot 'a12-legacy-layout.txt'
    $rLeg = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'layout', '-Prompt', 'Synthetic', '-DryRun', '-DryRunPayloadFile', $pLeg, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rLeg.ExitCode -eq 0) "Legacy -Mode layout failed"
    $txtLeg = [System.IO.File]::ReadAllText($pLeg, $utf8NoBom)
    Assert-True ($txtLeg.Contains($layoutUniqueHeader) -and $txtLeg.Contains('Senior Layout') -and (([regex]::Matches($txtLeg, [regex]::Escape($fmtMarker))).Count -eq 1)) "Legacy layout format/domain check failed"

    # 3) Decoupled layout debate: -Mode debate-r1 -Domain LAYOUT
    $pDebLay = Join-Path $tempRoot 'a12-debate-layout.txt'
    $rDebLay = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r1', '-Domain', 'LAYOUT', '-Prompt', 'Synthetic', '-DryRun', '-DryRunPayloadFile', $pDebLay, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rDebLay.ExitCode -eq 0 -and ($rDebLay.Stdout -cmatch 'DOMAIN=layout')) "Domain must normalize to exact lowercase layout"
    $txtDebLay = [System.IO.File]::ReadAllText($pDebLay, $utf8NoBom)
    Assert-True ($txtDebLay.Contains($layoutUniqueHeader) -and (-not $txtDebLay.Contains('Senior Layout')) -and (([regex]::Matches($txtDebLay, [regex]::Escape($fmtMarker))).Count -eq 1)) "Decoupled layout debate conflict check failed"

    # 4) Decoupled circuit R2 debate (unique domain header NOT in shared-rules!)
    $pDebCir = Join-Path $tempRoot 'a12-debate-circuit.txt'
    $rDebCir = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-Domain', 'circuit', '-Prompt', 'Synthetic', '-DryRun', '-DryRunPayloadFile', $pDebCir, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rDebCir.ExitCode -eq 0) "debate-r2 -Domain circuit failed"
    $txtDebCir = [System.IO.File]::ReadAllText($pDebCir, $utf8NoBom)
    Assert-True ($txtDebCir.Contains($circuitUniqueHeader) -and (([regex]::Matches($txtDebCir, [regex]::Escape($fmtMarker))).Count -eq 1)) "Circuit unique domain header check failed"

    # 5) Negative mutation test: debate-r2 WITHOUT -Domain circuit must NOT contain circuit unique header
    $pDebNoCir = Join-Path $tempRoot 'a12-debate-nocir.txt'
    $rDebNoCir = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-Prompt', 'Synthetic', '-DryRun', '-DryRunPayloadFile', $pDebNoCir, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rDebNoCir.ExitCode -eq 0 -and (-not ([System.IO.File]::ReadAllText($pDebNoCir, $utf8NoBom)).Contains($circuitUniqueHeader))) "Without -Domain circuit, circuit unique header must NOT appear"

    # 6) Custom mode preserves empty preamble
    $pCust = Join-Path $tempRoot 'a12-custom.txt'
    $rCust = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'custom', '-Prompt', 'ONLY_CUSTOM_BODY', '-DryRun', '-DryRunPayloadFile', $pCust, '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rCust.ExitCode -eq 0 -and (-not ([System.IO.File]::ReadAllText($pCust, $utf8NoBom)).Contains((& $u '\u5141\u8bb8\u96f6\u9879 Blocker')))) "Custom mode should not inject default rules"

    # 7) Missing required template block -> explicit error
    $brokenSkill = Join-Path $tempRoot 'broken-skill'
    Copy-Item -Path $skillDir -Destination $brokenSkill -Recurse -Force
    $brokenPrompts = Join-Path $brokenSkill 'references\review-prompts.md'
    $rawP = [System.IO.File]::ReadAllText($brokenPrompts, $utf8NoBom).Replace('<!-- MODE:debate-r1 -->', '<!-- MODE:removed-r1 -->')
    [System.IO.File]::WriteAllText($brokenPrompts, $rawP, $utf8NoBom)
    $rBroken = Invoke-PsScript -ScriptPath (Join-Path $brokenSkill 'scripts\invoke-gpt-review.ps1') -ScriptArgs @(
        '-Mode', 'debate-r1', '-Prompt', 'Synthetic', '-DryRun', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rBroken.ExitCode -ne 0 -and $rBroken.Combined -match 'missing or empty') "Missing prompt block must fail explicitly"
}

# A13: Security guards, pure ASCII scripts, .gitignore, SKILL.md narrowed trigger
Run-TestCase -Id 'A13' -Category 'Security' -Title 'API-key guard, login guard, pure ASCII scripts (no BOM), .gitignore, SKILL.md trigger' -Body {
    $envKey = Clear-MockEnv
    $envKey['CODEX_API_KEY'] = 'sk-synthetic-blocked'
    $rKey = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'research', '-Prompt', 'Synthetic', '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envKey
    Assert-True ($rKey.ExitCode -ne 0 -and $rKey.Combined -match 'CODEX_API_KEY') "CODEX_API_KEY must block execution"

    $envLogin = Clear-MockEnv
    $envLogin['MOCK_CODEX_LOGIN_TEXT'] = 'Not logged in'
    $envLogin['MOCK_CODEX_LOGIN_EXIT'] = '1'
    $rLogin = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'research', '-Prompt', 'Synthetic', '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envLogin
    Assert-True ($rLogin.ExitCode -ne 0 -and $rLogin.Combined -match 'ChatGPT') "Non-ChatGPT login must block execution"

    foreach ($psFile in @($invokeScript, $manifestScript, $PSCommandPath)) {
        $bytes = [System.IO.File]::ReadAllBytes($psFile)
        $nonAscii = @($bytes | Where-Object { $_ -gt 127 })
        Assert-True ($nonAscii.Count -eq 0) "Non-ASCII byte found in $psFile (count=$($nonAscii.Count))"
    }

    Assert-True (([System.IO.File]::ReadAllText($gitignoreFile, $utf8NoBom)) -match '\*\.raw\.log') ".gitignore must include *.raw.log"

    $sm = [System.IO.File]::ReadAllText($skillMd, $utf8NoBom)
    $fmMatch = [regex]::Match($sm, '(?s)^---\r?\n(.*?)\r?\n---')
    Assert-True ($fmMatch.Success -and ($fmMatch.Groups[1].Value -notmatch 'gpt-6\.3-astra') -and $fmMatch.Groups[1].Value.Contains([regex]::Unescape('\u4e0d\u81ea\u52a8\u542f\u52a8\u8de8\u6a21\u578b\u8c03\u7528'))) "SKILL.md frontmatter check failed"
}

# A14: Self-audit P0 gate fixes (n=1 pure-text R2, 0-candidate bypass, review gate, Mode/Round conflict, multiset duplicate image, 0-byte attach)
Run-TestCase -Id 'A14' -Category 'Manifest' -Title 'Pure-text (n=1) R2 no StrictMode crash; 0-candidate blocked; review gate; Mode/Round conflict; multiset & 0-byte checks' -Body {
    $envMap = Clear-MockEnv

    # 1) Pure-text (n=1 material) debate -> R2 gate must NOT throw StrictMode .Count error
    $runPure = Join-Path $tempRoot 'a14-pure'
    New-Item -ItemType Directory -Force -Path (Join-Path $runPure 'input') | Out-Null
    $bPure = Join-Path $runPure 'input\00-problem.md'
    Copy-Item -LiteralPath $briefFile -Destination $bPure
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runPure, '-Workflow', 'debate', '-Domain', 'general', '-BriefFile', $bPure)).ExitCode -eq 0) "init pure failed"
    $mPure = Join-Path $runPure 'manifest.json'
    $g1Pure = Join-Path $runPure 'gpt\01-gpt-r1.md'
    $m1Pure = Join-Path $runPure 'gemini\01-gemini-r1.md'
    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $bPure, '-ManifestFile', $mPure, '-OutputFile', $g1Pure, '-KeepSession', '-CodexPath', $mockExePath) -EnvOverrides $envMap).ExitCode -eq 0) "GPT R1 pure failed"
    [System.IO.File]::WriteAllText($m1Pure, "# Gemini R1 pure`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mPure, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $m1Pure, '-SubmittedBriefFile', $bPure)).ExitCode -eq 0) "Gemini R1 pure record failed"
    $r2PureGate = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'r2', '-Role', 'gpt', '-ManifestFile', $mPure)
    Assert-True ($r2PureGate.ExitCode -eq 0 -and $r2PureGate.Stdout -match 'GATE_STATUS=PASSED') "Pure-text (n=1) R2 gate failed: $($r2PureGate.Combined)"

    # 2) 0-candidate bypass blocked on R2 & synthesize when only -Prompt is passed
    $r0R2 = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-Prompt', 'Only prompt without R1 files', '-ManifestFile', $mPure, '-DryRun', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r0R2.ExitCode -ne 0 -and $r0R2.Combined -match 'MISSING_REQUIRED_INPUT') "0-candidate R2 must be blocked"

    # Complete R2 then test 0-candidate synthesize
    $g2Pure = Join-Path $runPure 'gpt\02-gpt-r2.md'
    $m2Pure = Join-Path $runPure 'gemini\02-gemini-r2.md'
    [System.IO.File]::WriteAllText($g2Pure, "# GPT R2`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($m2Pure, "# Gem R2`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $mPure -RoleName 'gpt' -RoundName 'r2' -RunIdVal 'a14-g2' -OutFile $g2Pure
    Record-DependentOk -ManifestPath $mPure -RoleName 'gemini' -RoundName 'r2' -RunIdVal 'a14-m2' -OutFile $m2Pure

    $r0Syn = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'synthesize', '-Prompt', 'Only prompt without reports', '-ManifestFile', $mPure, '-DryRun', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($r0Syn.ExitCode -ne 0 -and $r0Syn.Combined -match 'MISSING_REQUIRED_INPUT') "0-candidate synthesize must be blocked"

    # 3) Conflicting -Mode debate-r2 -Round review blocked
    $rConf = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'debate-r2', '-Round', 'review', '-Prompt', 'Bypass attempt', '-ManifestFile', $mPure, '-DryRun', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rConf.ExitCode -ne 0 -and $rConf.Combined -match 'MODE_ROUND_CONFLICT') "Mode/Round conflict must be blocked"

    # 4) review workflow gate: blocks missing precommit & missing declared duplicate-byte image
    $runRev = Join-Path $tempRoot 'a14-review'
    New-Item -ItemType Directory -Force -Path (Join-Path $runRev 'input') | Out-Null
    $bRev = Join-Path $runRev 'input\00-problem.md'
    $dupImg1 = Join-Path $runRev 'input\dup1.png'
    $dupImg2 = Join-Path $runRev 'input\dup2.png'
    Copy-Item -LiteralPath $briefFile -Destination $bRev
    [System.IO.File]::WriteAllBytes($dupImg1, $pngBytes1)
    [System.IO.File]::WriteAllBytes($dupImg2, $pngBytes1) # identical bytes!
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runRev, '-Workflow', 'review', '-Domain', 'circuit', '-BriefFile', $bRev, '-Image', "$dupImg1;$dupImg2")).ExitCode -eq 0) "init review failed"
    $mRev = Join-Path $runRev 'manifest.json'

    # Missing precommit -> blocked
    $rNoPre = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'circuit', '-BriefFile', $bRev, '-Image', "$dupImg1;$dupImg2", '-ManifestFile', $mRev, '-DryRun', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rNoPre.ExitCode -ne 0 -and $rNoPre.Combined -match 'gemini:precommit') "review workflow must require gemini:precommit"

    # Record precommit, then submit only 1 of 2 identical-byte images -> multiset check catches omission!
    $preFile = Join-Path $runRev 'gemini\01-precommit.md'
    [System.IO.File]::WriteAllText($preFile, "# Gemini Precommit`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mRev, '-Role', 'gemini', '-Round', 'precommit', '-Status', 'OK', '-OutputFile', $preFile, '-SubmittedBriefFile', $bRev, '-SubmittedImage', "$dupImg1;$dupImg2")).ExitCode -eq 0) "record precommit failed"
    $rOneImg = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @(
        '-Mode', 'circuit', '-BriefFile', $bRev, '-Image', $dupImg1, '-ManifestFile', $mRev, '-DryRun', '-CodexPath', $mockExePath
    ) -EnvOverrides $envMap
    Assert-True ($rOneImg.ExitCode -ne 0 -and $rOneImg.Combined -match 'SUBMITTED_IMAGE_COUNT_MISMATCH') "Submitting 1 of 2 identical-byte images must fail multiset check"

    # 5) 0-byte / whitespace-only attachment alone rejected
    $blankAtt = Join-Path $tempRoot 'a14-blank.txt'
    [System.IO.File]::WriteAllText($blankAtt, "   `r`n  ", $utf8NoBom)
    $rBlank = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'research', '-AttachFile', $blankAtt, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($rBlank.ExitCode -ne 0) "Whitespace-only attachment alone must be rejected"
}

# A15: Upstream invalidation, session continuity, collisions, duplicate run_id, string bools, whitelist, concurrency mutex
Run-TestCase -Id 'A15' -Category 'Manifest' -Title 'Upstream invalidation, R2 no-ID blocks R3 resume, path/slot collisions, string bool reject, concurrent mutex' -Body {
    $envMap = Clear-MockEnv
    $run15 = Join-Path $tempRoot 'a15-run'
    New-Item -ItemType Directory -Force -Path (Join-Path $run15 'input') | Out-Null
    $b15 = Join-Path $run15 'input\00-problem.md'
    Copy-Item -LiteralPath $briefFile -Destination $b15

    # 1) Whitelist rejects prompt_only; repeat init without -Force rejected
    $in15 = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @(
        '-Action', 'init', '-RunDir', $run15, '-Workflow', 'deep-debate', '-Domain', 'general', '-BriefFile', $b15,
        '-R1IsolationVerified', '-GptIsolationMechanism', 'prompt_only', '-GeminiIsolationMechanism', 'prompt_only'
    )
    Assert-True ($in15.ExitCode -eq 0 -and $in15.Stdout -match 'R1_ISOLATION_VERIFIED=False') "prompt_only must NOT pass isolation whitelist"
    $m15 = Join-Path $run15 'manifest.json'
    $inDup = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $run15, '-BriefFile', $b15)
    Assert-True ($inDup.ExitCode -ne 0 -and $inDup.Combined -match 'MANIFEST_ALREADY_EXISTS') "Repeat init without -Force must fail"

    # 2) Concurrent dual-process record (GPT R1 & Gemini R1 simultaneously) via Mutex -> zero lost updates!
    $g1 = Join-Path $run15 'gpt\r1.md'
    $m1 = Join-Path $run15 'gemini\r1.md'
    [System.IO.File]::WriteAllText($g1, "# GPT R1 v1`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($m1, "# Gem R1 v1`n", $utf8NoBom)
    $s1Uuid = '12121212-3434-5656-7878-909090909090'
    $pArg1 = @('-NoProfile') + $(if ($useExecBypass) { @('-ExecutionPolicy', 'Bypass') } else { @() }) + @('-File', $manifestScript, '-Action', 'record', '-ManifestFile', $m15, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-RunId', 'run-gpt-r1-1', '-OutputFile', $g1, '-SessionId', $s1Uuid, '-Resumable', '-SubmittedBriefFile', $b15)
    $pArg2 = @('-NoProfile') + $(if ($useExecBypass) { @('-ExecutionPolicy', 'Bypass') } else { @() }) + @('-File', $manifestScript, '-Action', 'record', '-ManifestFile', $m15, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'run-gem-r1-1', '-OutputFile', $m1, '-SubmittedBriefFile', $b15)
    $fmtArgs = { param([string[]]$a) (($a | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ') }
    $psi1 = New-Object System.Diagnostics.ProcessStartInfo; $psi1.FileName = $currentPsExe; $psi1.Arguments = (& $fmtArgs $pArg1); $psi1.UseShellExecute = $false; $psi1.CreateNoWindow = $true; $psi1.RedirectStandardOutput = $true; $psi1.RedirectStandardError = $true
    $psi2 = New-Object System.Diagnostics.ProcessStartInfo; $psi2.FileName = $currentPsExe; $psi2.Arguments = (& $fmtArgs $pArg2); $psi2.UseShellExecute = $false; $psi2.CreateNoWindow = $true; $psi2.RedirectStandardOutput = $true; $psi2.RedirectStandardError = $true
    $proc1 = [System.Diagnostics.Process]::Start($psi1)
    $proc2 = [System.Diagnostics.Process]::Start($psi2)
    $o1 = $proc1.StandardOutput.ReadToEndAsync(); $e1 = $proc1.StandardError.ReadToEndAsync()
    $o2 = $proc2.StandardOutput.ReadToEndAsync(); $e2 = $proc2.StandardError.ReadToEndAsync()
    $proc1.WaitForExit(15000) | Out-Null
    $proc2.WaitForExit(15000) | Out-Null
    $c1 = $proc1.ExitCode; $c2 = $proc2.ExitCode
    $proc1.Dispose(); $proc2.Dispose()
    Assert-True ($c1 -eq 0 -and $c2 -eq 0) "Concurrent record processes failed (c1=$c1 c2=$c2)"
    $mObj = [System.IO.File]::ReadAllText($m15, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($mObj.attempts.Count -eq 2 -and $null -ne $mObj.selected.'gpt:r1' -and $null -ne $mObj.selected.'gemini:r1') "Concurrent mutex record lost an update"

    # 3) Duplicate run_id, outside-RunDir output, and duplicate slot output path all rejected
    $rDupId = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $m15, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'run-gpt-r1-1', '-OutputFile', $m1)
    Assert-True ($rDupId.ExitCode -ne 0 -and $rDupId.Combined -match 'DUPLICATE_RUN_ID') "Duplicate run_id must be rejected"
    $outOutside = Join-Path $tempRoot 'outside-report.md'
    [System.IO.File]::WriteAllText($outOutside, "# Outside`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $m15, '-Role', 'gpt', '-Round', 'r2', '-RunId', 'a15-out-test')).ExitCode -eq 0) "start a15-out-test failed"
    $rOut = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $m15, '-Role', 'gpt', '-Round', 'r2', '-RunId', 'a15-out-test', '-Status', 'OK', '-OutputFile', $outOutside)
    Assert-True ($rOut.ExitCode -ne 0 -and $rOut.Combined -match 'OUTPUT_OUTSIDE_RUN_DIR') "Outside RunDir output must be rejected"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $m15, '-Role', 'gpt', '-Round', 'r2', '-RunId', 'a15-dup-test')).ExitCode -eq 0) "start a15-dup-test failed"
    $rDupSlot = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $m15, '-Role', 'gpt', '-Round', 'r2', '-RunId', 'a15-dup-test', '-Status', 'OK', '-OutputFile', $g1)
    Assert-True ($rDupSlot.ExitCode -ne 0 -and $rDupSlot.Combined -match 'DUPLICATE_SLOT_OUTPUT_PATH') "Same output file in 2 slots must be rejected"

    # 4) R2 fresh session without ID -> blocks R3 from resuming stale R1 session s1Uuid!
    $g2 = Join-Path $run15 'gpt\r2.md'
    $m2 = Join-Path $run15 'gemini\r2.md'
    [System.IO.File]::WriteAllText($g2, "# GPT R2 fresh no ID`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($m2, "# Gem R2`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $m15 -RoleName 'gpt' -RoundName 'r2' -RunIdVal 'a15-g2-1' -OutFile $g2
    Record-DependentOk -ManifestPath $m15 -RoleName 'gemini' -RoundName 'r2' -RunIdVal 'a15-m2-1' -OutFile $m2
    $r3OldSess = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'r3', '-Role', 'gpt', '-ManifestFile', $m15, '-ResumeSessionId', $s1Uuid)
    Assert-True ($r3OldSess.ExitCode -ne 0 -and $r3OldSess.Combined -match 'SESSION_NOT_RESUMABLE:gpt:r2') "R3 must not resume stale R1 session after fresh R2 without ID"

    # 5) Early-stop cleared when R2 re-runs; upstream R1 re-run invalidates old R2!
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'mark-early-stop', '-ManifestFile', $m15)).ExitCode -eq 0) "early-stop failed"
    [System.IO.File]::WriteAllText($g2, "# GPT R2 v2`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $m15 -RoleName 'gpt' -RoundName 'r2' -RunIdVal 'a15-g2-2' -OutFile $g2
    $mAfterR2 = [System.IO.File]::ReadAllText($m15, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($mAfterR2.early_stop_r3 -eq $false) "Re-recording R2 must clear stale early_stop_r3"

    [System.IO.File]::WriteAllText($g1, "# GPT R1 v2 UPDATED`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $m15, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $g1, '-SubmittedBriefFile', $b15)).ExitCode -eq 0) "rec g1 v2 failed"
    $r3Stale = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'r3', '-Role', 'gpt', '-ManifestFile', $m15)
    Assert-True ($r3Stale.ExitCode -ne 0 -and $r3Stale.Combined -match 'stale_upstream_changed') "Updating R1 must invalidate downstream R2"

    # 6) OutputFile == StatusFile collision blocked
    $rCol = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'research', '-Prompt', 'Test', '-OutputFile', (Join-Path $tempRoot 'same.md'), '-StatusFile', (Join-Path $tempRoot 'same.md'), '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($rCol.ExitCode -ne 0 -and $rCol.Combined -match 'OUTPUT_PATH_COLLISION') "OutputFile==StatusFile collision must be blocked"

    # 7) String "false" boolean in manifest.json rejected (blocks PowerShell [bool]'false' == $true trap)
    $mBadBool = Join-Path $tempRoot 'a15-badbool.json'
    $rawGood = [System.IO.File]::ReadAllText($m15, $utf8NoBom)
    $rawBad = $rawGood.Replace('"verified":  false', '"verified": "false"').Replace('"verified": false', '"verified": "false"')
    [System.IO.File]::WriteAllText($mBadBool, $rawBad, $utf8NoBom)
    $rBadBool = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'inspect', '-ManifestFile', $mBadBool)
    Assert-True ($rBadBool.ExitCode -ne 0 -and $rBadBool.Combined -match 'INVALID_MANIFEST_BOOL_TYPE') "String 'false' boolean in manifest must be rejected"
}

# A16: Host compat (Set-Location relative paths, PATH codex.ps1 skip), anchored login, stderr version/workdir sanitization, broken pipe, dynamic fence, synthesize neutrality
Run-TestCase -Id 'A16' -Category 'Security' -Title 'Set-Location relpaths, PATH skip .ps1, anchored login, broken-pipe, dynamic fence, neutral synthesize' -Body {
    # 1) Interactive Set-Location + relative paths (in-process &)
    $relWork = Join-Path $tempRoot 'a16-rel-cwd'
    New-Item -ItemType Directory -Force -Path $relWork | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $relWork 'rel-brief.md'), "# Relative Brief`n", $utf8NoBom)
    $cmdRel = "Set-Location -LiteralPath '$relWork'; & '$invokeScript' -Mode research -BriefFile '.\rel-brief.md' -OutputFile '.\sub\rel-out.md' -CodexPath '$mockExePath'"
    $rRel = Invoke-PsCommand -CommandText $cmdRel -EnvOverrides (Clear-MockEnv)
    Assert-True ($rRel.ExitCode -eq 0 -and (Test-Path -LiteralPath (Join-Path $relWork 'sub\rel-out.md')) -and (Test-Path -LiteralPath (Join-Path $relWork 'sub\rel-out.status.json'))) "Interactive Set-Location relative path output failed: $($rRel.Combined)"

    # 2) PATH contains codex.ps1 AND codex.exe -> -PreferPathCodex picks .exe, NOT .ps1!
    $fakeBinDir = Join-Path $tempRoot 'a16-path-bin'
    New-Item -ItemType Directory -Force -Path $fakeBinDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $fakeBinDir 'codex.ps1'), "throw 'MUST NOT RUN PS1'", $utf8NoBom)
    Copy-Item -LiteralPath $mockExePath -Destination (Join-Path $fakeBinDir 'codex.exe') -Force
    $envPath = Clear-MockEnv
    $envPath['PATH'] = "$fakeBinDir;" + $env:PATH
    $rPath = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'research', '-Prompt', 'Path test', '-PreferPathCodex', '-DryRun') -EnvOverrides $envPath
    Assert-True ($rPath.ExitCode -eq 0 -and $rPath.Stdout -match 'CODEX_SOURCE=path') "PATH resolution should skip codex.ps1 and run codex.exe: $($rPath.Combined)"

    # 3) Anchored login rejects exit-0 "Not logged in using ChatGPT"
    $envBadLog = Clear-MockEnv
    $envBadLog['MOCK_CODEX_LOGIN_TEXT'] = 'Not logged in using ChatGPT'
    $envBadLog['MOCK_CODEX_LOGIN_EXIT'] = '0'
    $rBadLog = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'research', '-Prompt', 'Test', '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envBadLog
    Assert-True ($rBadLog.ExitCode -ne 0) "Exit-0 'Not logged in using ChatGPT' must be rejected"

    # 4) Version stderr marker & sensitive WorkDir name & invalid UUID must NOT leak on failure
    $secDir = Join-Path $tempRoot 'SECRET_WORKDIR_XYZ'
    New-Item -ItemType Directory -Force -Path $secDir | Out-Null
    $envLeak = Clear-MockEnv
    $envLeak['MOCK_CODEX_SCENARIO'] = 'fail_with_secret'
    $envLeak['MOCK_CODEX_VERSION_STDERR'] = 'VER_STDERR_SECRET_111'
    $outLeak = Join-Path $tempRoot 'a16-leak.md'
    $stLeak = [System.IO.Path]::ChangeExtension($outLeak, '.status.json')
    $rLeak = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'research', '-Prompt', 'Test', '-WorkDir', $secDir, '-OutputFile', $outLeak, '-CodexPath', $mockExePath) -EnvOverrides $envLeak
    $stLeakTxt = [System.IO.File]::ReadAllText($stLeak, $utf8NoBom)
    Assert-True ($rLeak.Combined -notmatch 'VER_STDERR_SECRET_111' -and $stLeakTxt -notmatch 'VER_STDERR_SECRET_111') "Version stderr leaked"
    Assert-True ($stLeakTxt -notmatch 'SECRET_WORKDIR_XYZ') "Sensitive workdir name leaked into failure status.json"

    $rEmptyUuid = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r2', '-Prompt', 'Test', '-ResumeSessionId', '', '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides (Clear-MockEnv)
    Assert-True ($rEmptyUuid.ExitCode -ne 0 -and $rEmptyUuid.Combined -match 'INVALID_RESUME_SESSION_UUID') "Explicit empty -ResumeSessionId '' must fail"
    $rBadUuid = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r2', '-Prompt', 'Test', '-ResumeSessionId', 'SECRET_UUID_TOKEN', '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides (Clear-MockEnv)
    Assert-True ($rBadUuid.ExitCode -ne 0 -and $rBadUuid.Combined -notmatch 'SECRET_UUID_TOKEN') "Invalid UUID error must not echo raw argument"

    # 5) Conflicting thread.started events rejected
    $envConfT = Clear-MockEnv
    $envConfT['MOCK_CODEX_SECOND_THREAD_ID'] = '99999999-8888-7777-6666-555555555555'
    $outConfT = Join-Path $tempRoot 'a16-conft.md'
    $rConfT = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-Prompt', 'Test', '-OutputFile', $outConfT, '-CodexPath', $mockExePath) -EnvOverrides $envConfT
    Assert-True ($rConfT.ExitCode -ne 0 -and (-not (Test-Path -LiteralPath $outConfT)) -and $rConfT.Stdout -match 'CONFLICTING_THREAD_ID') "Conflicting thread.started must fail"

    # 6) Broken pipe stdin write failure blocks publication even if mock returns exit 0 + turn.completed
    $bigPipe = Join-Path $tempRoot 'a16-pipe-1mib.txt'
    [System.IO.File]::WriteAllText($bigPipe, ('Z' * (1024 * 1024)), $utf8NoBom)
    $outPipe = Join-Path $tempRoot 'a16-pipe.md'
    $envPipe = Clear-MockEnv
    $envPipe['MOCK_CODEX_SKIP_STDIN'] = '1'
    $rPipe = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'custom', '-BriefFile', $bigPipe, '-OutputFile', $outPipe, '-CodexPath', $mockExePath) -EnvOverrides $envPipe
    Assert-True ($rPipe.ExitCode -ne 0 -and (-not (Test-Path -LiteralPath $outPipe)) -and $rPipe.Stdout -match 'STDIN_WRITE_FAILED') "Broken-pipe stdin write must block publication"

    # 7) Dynamic Markdown fence for attachment containing 3 and 4 backticks
    $fenceAtt = Join-Path $tempRoot 'a16-fence.md'
    [System.IO.File]::WriteAllText($fenceAtt, "``````code`n`````````nfour-tick`n`````````n", $utf8NoBom)
    $pFence = Join-Path $tempRoot 'a16-fence-payload.txt'
    $rFence = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'custom', '-Prompt', 'Check', '-AttachFile', $fenceAtt, '-DryRun', '-DryRunPayloadFile', $pFence, '-CodexPath', $mockExePath) -EnvOverrides (Clear-MockEnv)
    Assert-True ($rFence.ExitCode -eq 0 -and ([System.IO.File]::ReadAllText($pFence, $utf8NoBom)) -match '`````text') "Dynamic fence should use >=5 backticks when attachment has 4"

    # 8) -Mode layout -Domain none omits layout checklist; synthesize omits red-team DOMAIN and emits exact R1_ISOLATION_STATUS
    $pNone = Join-Path $tempRoot 'a16-domain-none.txt'
    $rNone = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'layout', '-Domain', 'none', '-Prompt', 'Test', '-DryRun', '-DryRunPayloadFile', $pNone, '-CodexPath', $mockExePath) -EnvOverrides (Clear-MockEnv)
    Assert-True ($rNone.ExitCode -eq 0 -and (-not ([System.IO.File]::ReadAllText($pNone, $utf8NoBom)).Contains('Guard Ring'))) "-Mode layout -Domain none must not fall back to layout checklist"

    $runSyn = Join-Path $tempRoot 'a16-syn-meta'
    New-Item -ItemType Directory -Force -Path (Join-Path $runSyn 'input') | Out-Null
    $bSyn = Join-Path $runSyn 'input\00-problem.md'
    Copy-Item -LiteralPath $briefFile -Destination $bSyn
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runSyn, '-Workflow', 'review', '-Domain', 'layout', '-BriefFile', $bSyn)).ExitCode -eq 0) "init syn meta failed"
    $mSyn = Join-Path $runSyn 'manifest.json'
    # Domain conflict with manifest must fail
    $rDomConf = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'circuit', '-Domain', 'circuit', '-BriefFile', $bSyn, '-ManifestFile', $mSyn, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides (Clear-MockEnv)
    Assert-True ($rDomConf.ExitCode -ne 0 -and $rDomConf.Combined -match 'DOMAIN_MISMATCH_WITH_MANIFEST') "Conflicting -Domain against manifest must fail"
    $preS = Join-Path $runSyn 'gemini\pre.md'
    $revS = Join-Path $runSyn 'gpt\rev.md'
    [System.IO.File]::WriteAllText($preS, "# Pre`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($revS, "# Rev`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mSyn, '-Role', 'gemini', '-Round', 'precommit', '-Status', 'OK', '-OutputFile', $preS, '-SubmittedBriefFile', $bSyn)).ExitCode -eq 0) "rec pre failed"
    Record-DependentOk -ManifestPath $mSyn -RoleName 'gpt' -RoundName 'review' -RunIdVal 'a16-gpt-rev' -OutFile $revS -SubBrief $bSyn
    $pSynOut = Join-Path $tempRoot 'a16-syn-payload.txt'
    $rSynP = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'synthesize', '-BriefFile', $bSyn, '-AttachFile', "$preS;$revS", '-ManifestFile', $mSyn, '-DryRun', '-DryRunPayloadFile', $pSynOut, '-CodexPath', $mockExePath) -EnvOverrides (Clear-MockEnv)
    Assert-True ($rSynP.ExitCode -eq 0) "synthesize DryRun failed: $($rSynP.Combined)"
    $tSynP = [System.IO.File]::ReadAllText($pSynOut, $utf8NoBom)
    Assert-True ($tSynP.Contains('R1_ISOLATION_STATUS=R1_ISOLATION_UNVERIFIED') -and (-not $tSynP.Contains('ShouLun')) -and (-not $tSynP.Contains('Guard Ring'))) "Synthesize must emit exact R1_ISOLATION_STATUS, no pinyin, no red-team DOMAIN"
}

# A17: P0-1 overlapping upstream re-run (freeze-on-start & verify-on-finish -> STALE) + P0-2 blind round resume ban
Run-TestCase -Id 'A17' -Category 'Manifest' -Title 'P0-1 overlap freezes start deps & marks STALE; P0-2 forbids resume on blind rounds & synthesize' -Body {
    $runOv = Join-Path $tempRoot 'a17-overlap'
    New-Item -ItemType Directory -Force -Path (Join-Path $runOv 'input') | Out-Null
    $bOv = Join-Path $runOv 'input\00-problem.md'
    $imgOv = Join-Path $runOv 'input\fig1.png'
    Copy-Item -LiteralPath $briefFile -Destination $bOv
    Copy-Item -LiteralPath $img1 -Destination $imgOv
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runOv, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bOv, '-Image', $imgOv)).ExitCode -eq 0) "init overlap failed"
    $mOv = Join-Path $runOv 'manifest.json'
    $g1Ov = Join-Path $runOv 'gpt\g1.md'
    $m1Ov = Join-Path $runOv 'gemini\m1.md'
    $g2Ov = Join-Path $runOv 'gpt\g2.md'
    $m2Ov = Join-Path $runOv 'gemini\m2.md'
    $ovUuid = '33333333-4444-5555-6666-777777777777'

    $env1 = Clear-MockEnv
    $env1['MOCK_CODEX_THREAD_ID'] = $ovUuid
    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $bOv, '-Image', $imgOv, '-ManifestFile', $mOv, '-OutputFile', $g1Ov, '-KeepSession', '-CodexPath', $mockExePath) -EnvOverrides $env1).ExitCode -eq 0) "R1 GPT failed"
    [System.IO.File]::WriteAllText($m1Ov, "Initial peer answer v1`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mOv, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $m1Ov, '-SubmittedBriefFile', $bOv, '-SubmittedImage', $imgOv)).ExitCode -eq 0) "R1 Gem failed"
    $firstGemRunId = ([System.IO.File]::ReadAllText($mOv, $utf8NoBom) | ConvertFrom-Json).selected.'gemini:r1'.run_id

    # Launch GPT R2 asynchronously with 2.5s post-read delay
    $signalFile = Join-Path $runOv 'r2-stdin-captured.txt'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $currentPsExe
    $r2ArgsList = @('-NoProfile') + $(if ($useExecBypass) { @('-ExecutionPolicy', 'Bypass') } else { @() }) + @(
        '-File', $invokeScript, '-Mode', 'debate-r2', '-ResumeSessionId', $ovUuid, '-AttachFile', $m1Ov, '-ManifestFile', $mOv, '-OutputFile', $g2Ov, '-CodexPath', $mockExePath
    )
    $psi.Arguments = (($r2ArgsList | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    foreach ($ek in $env1.Keys) {
        if ($null -eq $env1[$ek]) { $psi.EnvironmentVariables.Remove($ek) } else { $psi.EnvironmentVariables[$ek] = $env1[$ek] }
    }
    $psi.EnvironmentVariables['MOCK_CODEX_DELAY_AFTER_READ_MS'] = '2500'
    $psi.EnvironmentVariables['MOCK_CODEX_RECORD_FILE'] = $signalFile
    $child = [System.Diagnostics.Process]::Start($psi)
    $co = $child.StandardOutput.ReadToEndAsync(); $ce = $child.StandardError.ReadToEndAsync()

    $waitSw = [System.Diagnostics.Stopwatch]::StartNew()
    while ((-not (Test-Path -LiteralPath $signalFile)) -and (-not $child.HasExited) -and ($waitSw.ElapsedMilliseconds -lt 15000)) { Start-Sleep -Milliseconds 30 }
    Assert-True (Test-Path -LiteralPath $signalFile) "R2 did not capture stdin in time"
    Assert-True (([System.IO.File]::ReadAllText($signalFile, $utf8NoBom)).Contains('Initial peer answer v1')) "R2 stdin should contain old R1 answer"

    # Update Gemini R1 WHILE GPT R2 is still running!
    $m1New = Join-Path $runOv 'gemini\m1-new.md'
    [System.IO.File]::WriteAllText($m1New, "Updated peer answer v2`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mOv, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $m1New, '-SubmittedBriefFile', $bOv, '-SubmittedImage', $imgOv)).ExitCode -eq 0) "R1 Gem update failed"
    $secondGemRunId = ([System.IO.File]::ReadAllText($mOv, $utf8NoBom) | ConvertFrom-Json).selected.'gemini:r1'.run_id
    Assert-True ($secondGemRunId -ne $firstGemRunId) "Updated R1 must have new run_id"

    Assert-True ($child.WaitForExit(15000)) "Timed out waiting for R2 child"
    $r2Out = $co.Result; $r2Code = $child.ExitCode
    $child.Dispose()

    # Must detect STALE, keep frozen dependency == $firstGemRunId (NOT $secondGemRunId!), archive file, and fail synthesize!
    Assert-True ($r2Code -eq 2 -and $r2Out -match 'STATUS=STALE') "Overlapping R2 must return STALE (exit=2), got code=$r2Code out=$r2Out"
    $manAfterOv = [System.IO.File]::ReadAllText($mOv, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($manAfterOv.selected.'gpt:r2'.status -eq 'STALE') "gpt:r2 slot must be STALE"
    Assert-True ($manAfterOv.selected.'gpt:r2'.depends_on.'gemini:r1'.run_id -eq $firstGemRunId) "Frozen dependency must stay original run_id ($firstGemRunId), not $secondGemRunId"
    Assert-True (Test-Path -LiteralPath $g2Ov) "Stale old answer should remain archived on disk"

    [System.IO.File]::WriteAllText($m2Ov, "# Gem R2 after v2`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $mOv -RoleName 'gemini' -RoundName 'r2' -RunIdVal 'a17-gem-r2' -OutFile $m2Ov
    $synFailOv = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $mOv)
    Assert-True ($synFailOv.ExitCode -ne 0 -and $synFailOv.Combined -match 'STALE') "Synthesize must reject STALE gpt:r2"

    # Re-running GPT R2 against updated m1-new.md succeeds and passes synthesize!
    $r2Fresh = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r2', '-ResumeSessionId', $ovUuid, '-AttachFile', $m1New, '-ManifestFile', $mOv, '-OutputFile', $g2Ov, '-CodexPath', $mockExePath) -EnvOverrides $env1
    Assert-True ($r2Fresh.ExitCode -eq 0 -and $r2Fresh.Stdout -match 'STATUS=OK') "Re-run R2 against updated R1 should succeed: $($r2Fresh.Combined)"
    $manAfterFix = [System.IO.File]::ReadAllText($mOv, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($manAfterFix.selected.'gpt:r2'.depends_on.'gemini:r1'.run_id -eq $secondGemRunId) "New R2 dependency should bind to updated R1"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $mOv)).ExitCode -eq 0) "Synthesize should pass after re-running R2"

    # P0-2: Blind rounds (debate-r1, single-shot review) and neutral synthesize MUST forbid -ResumeSessionId!
    $r1Res = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $bOv, '-Image', $imgOv, '-ResumeSessionId', $ovUuid, '-ManifestFile', $mOv, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $env1
    Assert-True ($r1Res.ExitCode -ne 0 -and $r1Res.Combined -match 'RESUME_FORBIDDEN_ON_BLIND_ROUND') "R2->R1 resume must be rejected before call"
    $revRes = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'circuit', '-BriefFile', $bOv, '-ResumeSessionId', $ovUuid, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $env1
    Assert-True ($revRes.ExitCode -ne 0 -and $revRes.Combined -match 'RESUME_FORBIDDEN_ON_BLIND_ROUND') "Single-shot circuit review resume must be rejected"
    $synRes = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'synthesize', '-BriefFile', $bOv, '-AttachFile', "$g1Ov;$m1New;$g2Ov;$m2Ov", '-ResumeSessionId', $ovUuid, '-ManifestFile', $mOv, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $env1
    Assert-True ($synRes.ExitCode -ne 0 -and $synRes.Combined -match 'RESUME_FORBIDDEN_ON_BLIND_ROUND') "Synthesize resume must be rejected"
}

# A18: P0-3 all-round image checks, silent hash swap, AAB vs ABB multiset, explicit add-evidence
Run-TestCase -Id 'A18' -Category 'Manifest' -Title 'P0-3 R2/synthesis reject foreign & hash-swapped images, add-evidence allows new image, AAB vs ABB caught' -Body {
    $envMap = Clear-MockEnv
    $u18 = '44444444-5555-6666-7777-888888888888'
    $envMap['MOCK_CODEX_THREAD_ID'] = $u18
    $run18 = Join-Path $tempRoot 'a18-images'
    New-Item -ItemType Directory -Force -Path (Join-Path $run18 'input') | Out-Null
    $b18 = Join-Path $run18 'input\00-problem.md'
    $im1 = Join-Path $run18 'input\fig1.png'
    $im2 = Join-Path $run18 'input\fig2.png'
    Copy-Item -LiteralPath $briefFile -Destination $b18
    Copy-Item -LiteralPath $img1 -Destination $im1
    Copy-Item -LiteralPath $img2 -Destination $im2
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $run18, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $b18, '-Image', $im1)).ExitCode -eq 0) "init 18 failed"
    $m18 = Join-Path $run18 'manifest.json'
    $g1 = Join-Path $run18 'gpt\g1.md'; $m1 = Join-Path $run18 'gemini\m1.md'
    $g2 = Join-Path $run18 'gpt\g2.md'; $m2 = Join-Path $run18 'gemini\m2.md'
    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $b18, '-Image', $im1, '-ManifestFile', $m18, '-OutputFile', $g1, '-KeepSession', '-CodexPath', $mockExePath) -EnvOverrides $envMap).ExitCode -eq 0) "g1 failed"
    [System.IO.File]::WriteAllText($m1, "# Gem R1`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $m18, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $m1, '-SubmittedBriefFile', $b18, '-SubmittedImage', $im1)).ExitCode -eq 0) "m1 failed"

    # 1) Undeclared fig2.png in R2 -> BLOCKED
    $r2Unreg = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r2', '-ResumeSessionId', $u18, '-AttachFile', $m1, '-Image', $im2, '-ManifestFile', $m18, '-OutputFile', $g2, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($r2Unreg.ExitCode -ne 0 -and $r2Unreg.Combined -match 'UNREGISTERED_OR_CROSS_DEBATE_IMAGE:fig2\.png') "Undeclared image in R2 must be rejected"

    # 2) Explicit add-evidence registers fig2.png -> R2 with fig2.png now PASSES!
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'add-evidence', '-ManifestFile', $m18, '-Round', 'r2', '-Image', $im2)).ExitCode -eq 0) "add-evidence failed"
    $r2RegOk = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r2', '-ResumeSessionId', $u18, '-AttachFile', $m1, '-Image', $im2, '-ManifestFile', $m18, '-OutputFile', $g2, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($r2RegOk.ExitCode -eq 0 -and $r2RegOk.Stdout -match 'IMAGES_COUNT=1') "Explicitly added evidence image should be accepted in R2: $($r2RegOk.Combined)"

    # 3) Complete R2 (omitting images legally), then overwrite fig1.png with fig2.png bytes at synthesis -> BLOCKED!
    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r2', '-ResumeSessionId', $u18, '-AttachFile', $m1, '-ManifestFile', $m18, '-OutputFile', $g2, '-CodexPath', $mockExePath) -EnvOverrides $envMap).ExitCode -eq 0) "g2 failed"
    [System.IO.File]::WriteAllText($m2, "# Gem R2`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $m18 -RoleName 'gemini' -RoundName 'r2' -RunIdVal 'a18-gem-r2' -OutFile $m2
    Copy-Item -LiteralPath $im2 -Destination $im1 -Force
    $synSwap = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'synthesize', '-BriefFile', $b18, '-AttachFile', "$g1;$m1;$g2;$m2", '-Image', $im1, '-ManifestFile', $m18, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($synSwap.ExitCode -ne 0 -and $synSwap.Combined -match 'IMAGE_HASH_MISMATCH:fig1\.png') "Overwritten image hash at synthesis must be rejected"

    # 4) Multiset multiplicity AAB vs ABB in R1 -> BLOCKED!
    $runRep = Join-Path $tempRoot 'a18-aab-abb'
    New-Item -ItemType Directory -Force -Path (Join-Path $runRep 'input') | Out-Null
    $bRep = Join-Path $runRep 'input\00-problem.md'
    $a1 = Join-Path $runRep 'input\a1.png'; $a2 = Join-Path $runRep 'input\a2.png'
    $b1 = Join-Path $runRep 'input\b1.png'; $b2 = Join-Path $runRep 'input\b2.png'
    Copy-Item -LiteralPath $briefFile -Destination $bRep
    [System.IO.File]::WriteAllBytes($a1, $pngBytes1); [System.IO.File]::WriteAllBytes($a2, $pngBytes1)
    [System.IO.File]::WriteAllBytes($b1, $pngBytes2); [System.IO.File]::WriteAllBytes($b2, $pngBytes2)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runRep, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bRep, '-Image', "$a1;$a2;$b1")).ExitCode -eq 0) "init AAB failed"
    $mRep = Join-Path $runRep 'manifest.json'
    $rAbb = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $bRep, '-Image', "$a1;$b1;$b2", '-ManifestFile', $mRep, '-DryRun', '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($rAbb.ExitCode -ne 0 -and $rAbb.Combined -match 'SUBMITTED_IMAGE_MULTISET_MISMATCH') "AAB vs ABB multiset mismatch must be rejected"
}

# A19: P1-1 out-of-order & incomplete-R1 record block; P1-2 omitted/outside output; P1-3 DryRun & WriteAttachList collision; P1-4 partial read confirmation
Run-TestCase -Id 'A19' -Category 'Manifest' -Title 'P1 ordering/parity block, omitted output inside RunDir, DryRun/WriteAttachList collision, partial read audit' -Body {
    $envMap = Clear-MockEnv

    # 1) P1-1a: Out-of-order R2 before R1 rejected (both direct record AND start-attempt)
    $runOrd = Join-Path $tempRoot 'a19-order'
    New-Item -ItemType Directory -Force -Path (Join-Path $runOrd 'input') | Out-Null
    $bOrd = Join-Path $runOrd 'input\00-problem.md'
    $imOrd = Join-Path $runOrd 'input\fig1.png'
    Copy-Item -LiteralPath $briefFile -Destination $bOrd
    Copy-Item -LiteralPath $img1 -Destination $imOrd
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runOrd, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bOrd, '-Image', $imOrd)).ExitCode -eq 0) "init order failed"
    $mOrd = Join-Path $runOrd 'manifest.json'
    $m2Ord = Join-Path $runOrd 'gemini\m2.md'
    [System.IO.File]::WriteAllText($m2Ord, "# Out of order R2`n", $utf8NoBom)
    $rOrdStart = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $mOrd, '-Role', 'gemini', '-Round', 'r2', '-RunId', 'a19-early')
    Assert-True ($rOrdStart.ExitCode -ne 0 -and $rOrdStart.Combined -match 'MISSING_OR_INVALID:gpt:r1') "Starting R2 before R1 must be rejected"
    $rOrd = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mOrd, '-Role', 'gemini', '-Round', 'r2', '-Status', 'OK', '-OutputFile', $m2Ord)
    Assert-True ($rOrd.ExitCode -ne 0 -and $rOrd.Combined -match 'START_ATTEMPT_REQUIRED') "Direct R2 record without start-attempt must be rejected"

    # 2) P1-1b: Incomplete R1 (missing peer image) blocks R2 start-attempt AND direct record!
    $g1Ord = Join-Path $runOrd 'gpt\g1.md'; $m1Ord = Join-Path $runOrd 'gemini\m1.md'
    [System.IO.File]::WriteAllText($g1Ord, "# G1`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($m1Ord, "# M1`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mOrd, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $g1Ord, '-SubmittedBriefFile', $bOrd, '-SubmittedImage', $imOrd, '-ConfirmedRead', $bOrd)).ExitCode -eq 0) "rec g1 partial failed"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mOrd, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $m1Ord, '-SubmittedBriefFile', $bOrd, '-ConfirmedRead', $bOrd)).ExitCode -eq 0) "rec m1 incomplete failed"
    $rSkipStart = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $mOrd, '-Role', 'gemini', '-Round', 'r2', '-RunId', 'a19-incomplete')
    Assert-True ($rSkipStart.ExitCode -ne 0 -and $rSkipStart.Combined -match 'R1_MATERIAL_MISMATCH:gemini:r1') "R2 start-attempt after incomplete R1 must be rejected"
    $rSkipR2 = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mOrd, '-Role', 'gemini', '-Round', 'r2', '-Status', 'OK', '-OutputFile', $m2Ord)
    Assert-True ($rSkipR2.ExitCode -ne 0 -and $rSkipR2.Combined -match 'START_ATTEMPT_REQUIRED') "Direct R2 record after incomplete R1 must be rejected"

    # 3) P1-4: Partial read confirmation (1 of 2 materials confirmed on both sides)
    $runPart = Join-Path $tempRoot 'a19-partial'
    New-Item -ItemType Directory -Force -Path (Join-Path $runPart 'input') | Out-Null
    $bPart = Join-Path $runPart 'input\00-problem.md'; $imPart = Join-Path $runPart 'input\fig1.png'
    Copy-Item -LiteralPath $briefFile -Destination $bPart; Copy-Item -LiteralPath $img1 -Destination $imPart
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runPart, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bPart, '-Image', $imPart)).ExitCode -eq 0) "init partial failed"
    $mPart = Join-Path $runPart 'manifest.json'
    $gp1 = Join-Path $runPart 'gpt\g1.md'; $mp1 = Join-Path $runPart 'gemini\m1.md'
    [System.IO.File]::WriteAllText($gp1, "# GP1`n", $utf8NoBom); [System.IO.File]::WriteAllText($mp1, "# MP1`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mPart, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $gp1, '-SubmittedBriefFile', $bPart, '-SubmittedImage', $imPart, '-ConfirmedRead', $bPart)).ExitCode -eq 0) "rec gp1 failed"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mPart, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-OutputFile', $mp1, '-SubmittedBriefFile', $bPart, '-SubmittedImage', $imPart, '-ConfirmedRead', $bPart)).ExitCode -eq 0) "rec mp1 failed"
    $insp = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'inspect', '-ManifestFile', $mPart)
    Assert-True ($insp.ExitCode -eq 0 -and $insp.Stdout -match 'READ_CONFIRM_PARTIAL=2' -and $insp.Stdout -match 'UNCONFIRMED_READ_ATTEMPTS=2' -and $insp.Stdout -match 'fig1\.png') "Partial 1-of-2 read confirmations must be detected: $($insp.Stdout)"

    # 4) P1-2: Omitting -OutputFile with -ManifestFile derives output inside RunDir\gpt\; explicit outside path fails BEFORE running!
    $runOut = Join-Path $tempRoot 'a19-output'
    New-Item -ItemType Directory -Force -Path (Join-Path $runOut 'input') | Out-Null
    $bOut = Join-Path $runOut 'input\00-problem.md'; $imOut = Join-Path $runOut 'input\fig1.png'
    Copy-Item -LiteralPath $briefFile -Destination $bOut; Copy-Item -LiteralPath $img1 -Destination $imOut
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runOut, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bOut, '-Image', $imOut)).ExitCode -eq 0) "init output failed"
    $mOut = Join-Path $runOut 'manifest.json'

    $outsidePath = Join-Path $tempRoot 'a19-illegal-outside.md'
    $rOutside = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $bOut, '-Image', $imOut, '-ManifestFile', $mOut, '-OutputFile', $outsidePath, '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($rOutside.ExitCode -ne 0 -and $rOutside.Combined -match 'OUTPUT_OUTSIDE_RUN_DIR' -and (-not (Test-Path -LiteralPath $outsidePath))) "Explicit outside OutputFile must fail BEFORE calling CLI"
    $mOutState1 = [System.IO.File]::ReadAllText($mOut, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($null -eq $mOutState1.selected.PSObject.Properties['gpt:r1']) "Pre-checked outside path must NOT leave slot in RUNNING"

    $rOmit = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $bOut, '-Image', $imOut, '-ManifestFile', $mOut, '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($rOmit.ExitCode -eq 0 -and $rOmit.Stdout -match 'STATUS=OK') "Omitted OutputFile with -ManifestFile should default inside RunDir\gpt\: $($rOmit.Combined)"
    $mOutState2 = [System.IO.File]::ReadAllText($mOut, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($mOutState2.selected.'gpt:r1'.status -eq 'OK' -and $mOutState2.selected.'gpt:r1'.rel_path.StartsWith('gpt/')) "Derived output must be OK under gpt/"

    # 5) P1-3: -DryRunPayloadFile and -WriteAttachList collision against brief blocked with zero modification!
    $origBriefHash = (Get-FileHash -LiteralPath $bOut -Algorithm SHA256).Hash
    $rDryCol = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $bOut, '-Image', $imOut, '-ManifestFile', $mOut, '-DryRun', '-DryRunPayloadFile', $bOut, '-CodexPath', $mockExePath) -EnvOverrides $envMap
    Assert-True ($rDryCol.ExitCode -ne 0 -and $rDryCol.Combined -match 'DRYRUN_PAYLOAD_PATH_COLLISION') "DryRunPayloadFile==BriefFile must be blocked"
    Assert-True (((Get-FileHash -LiteralPath $bOut -Algorithm SHA256).Hash) -eq $origBriefHash) "BriefFile must remain untouched"

    $rWriteCol = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'r1', '-ManifestFile', $mOut, '-WriteAttachList', $bOut)
    Assert-True ($rWriteCol.ExitCode -ne 0 -and $rWriteCol.Combined -match 'WRITE_ATTACH_LIST_COLLISION') "WriteAttachList==BriefFile must be blocked"
    Assert-True (((Get-FileHash -LiteralPath $bOut -Algorithm SHA256).Hash) -eq $origBriefHash) "BriefFile must remain untouched after WriteAttachList collision"
}

# A20: v2.1.3 Full 3-round deep-debate positive control + Gemini start-attempt/RunId binding (Direct / NoId / Bound)
Run-TestCase -Id 'A20' -Category 'Manifest' -Title 'Full 3-round positive control + mandatory Gemini start-attempt/RunId binding (Direct/NoId/Bound)' -Body {
    $envFull = Clear-MockEnv
    $uFull = '55555555-6666-7777-8888-999999999999'
    $envFull['MOCK_CODEX_THREAD_ID'] = $uFull

    # 1) Positive control: Full 3-round deep-debate (R1 + R2 resume + R3 resume + fresh synthesize)
    $runFull = Join-Path $tempRoot 'a20-full'
    New-Item -ItemType Directory -Force -Path (Join-Path $runFull 'input') | Out-Null
    $bFull = Join-Path $runFull 'input\00-problem.md'
    Copy-Item -LiteralPath $briefFile -Destination $bFull
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runFull, '-Workflow', 'deep-debate', '-Domain', 'circuit', '-BriefFile', $bFull)).ExitCode -eq 0) "init full failed"
    $mFull = Join-Path $runFull 'manifest.json'
    $fg1 = Join-Path $runFull 'gpt\r1.md'; $fm1 = Join-Path $runFull 'gemini\r1.md'
    $fg2 = Join-Path $runFull 'gpt\r2.md'; $fm2 = Join-Path $runFull 'gemini\r2.md'
    $fg3 = Join-Path $runFull 'gpt\r3.md'; $fm3 = Join-Path $runFull 'gemini\r3.md'
    $fsyn = Join-Path $runFull 'summary.md'

    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-BriefFile', $bFull, '-KeepSession', '-ManifestFile', $mFull, '-OutputFile', $fg1, '-CodexPath', $mockExePath) -EnvOverrides $envFull).ExitCode -eq 0) "Full GPT R1 failed"
    [System.IO.File]::WriteAllText($fm1, "# Gemini R1 Full`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mFull, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'm-one', '-OutputFile', $fm1, '-SubmittedBriefFile', $bFull)).ExitCode -eq 0) "Full Gem R1 failed"

    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $mFull, '-Role', 'gemini', '-Round', 'r2', '-RunId', 'm-two', '-VerifyCandidates', '-CandidateFile', "$bFull;$fg1;$fm1", '-SubmittedBriefFile', $bFull, '-SubmittedAttachFile', "$fg1;$fm1")).ExitCode -eq 0) "Full Gem R2 start failed"
    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r2', '-ResumeSessionId', $uFull, '-AttachFile', $fm1, '-ManifestFile', $mFull, '-OutputFile', $fg2, '-CodexPath', $mockExePath) -EnvOverrides $envFull).ExitCode -eq 0) "Full GPT R2 failed"
    [System.IO.File]::WriteAllText($fm2, "# Gemini R2 Full`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mFull, '-Role', 'gemini', '-Round', 'r2', '-Status', 'OK', '-RunId', 'm-two', '-OutputFile', $fm2)).ExitCode -eq 0) "Full Gem R2 record failed"

    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $mFull, '-Role', 'gemini', '-Round', 'r3', '-RunId', 'm-three', '-VerifyCandidates', '-CandidateFile', "$bFull;$fg2;$fm2", '-SubmittedBriefFile', $bFull, '-SubmittedAttachFile', "$fg2;$fm2")).ExitCode -eq 0) "Full Gem R3 start failed"
    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r3', '-ResumeSessionId', $uFull, '-AttachFile', $fm2, '-ManifestFile', $mFull, '-OutputFile', $fg3, '-CodexPath', $mockExePath) -EnvOverrides $envFull).ExitCode -eq 0) "Full GPT R3 failed"
    [System.IO.File]::WriteAllText($fm3, "# Gemini R3 Full`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mFull, '-Role', 'gemini', '-Round', 'r3', '-Status', 'OK', '-RunId', 'm-three', '-OutputFile', $fm3)).ExitCode -eq 0) "Full Gem R3 record failed"

    $fullList = Join-Path $runFull 'verified.txt'
    $fullGate = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $mFull, '-WriteAttachList', $fullList)
    Assert-True ($fullGate.ExitCode -eq 0 -and $fullGate.Stdout -match 'GATE_STATUS=PASSED' -and $fullGate.Stdout -match 'VERIFIED_FILES_COUNT=6') "Full 3-round gate failed: $($fullGate.Combined)"
    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'synthesize', '-BriefFile', $bFull, '-AttachListFile', $fullList, '-ManifestFile', $mFull, '-OutputFile', $fsyn, '-CodexPath', $mockExePath) -EnvOverrides $envFull).ExitCode -eq 0) "Full synthesize failed"
    $fullState = [System.IO.File]::ReadAllText($mFull, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($fullState.selected.'gpt:synthesize'.status -eq 'OK' -and (@($fullState.attempts | Where-Object { $_.status -eq 'RUNNING' }).Count -eq 0)) "Full 3-round summary must be OK with 0 RUNNING attempts"

    # 2) Direct: Gemini R2 record WITHOUT start-attempt after GPT R1 updated -> REJECTED!
    $runDir = Join-Path $tempRoot 'a20-direct'
    New-Item -ItemType Directory -Force -Path (Join-Path $runDir 'input') | Out-Null
    $bDir = Join-Path $runDir 'input\00-problem.md'; Copy-Item -LiteralPath $briefFile -Destination $bDir
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runDir, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bDir)).ExitCode -eq 0) "init direct failed"
    $mDir = Join-Path $runDir 'manifest.json'
    $dg1 = Join-Path $runDir 'gpt\r1.md'; $dm1 = Join-Path $runDir 'gemini\r1.md'; $dg1New = Join-Path $runDir 'gpt\r1-new.md'; $dg2 = Join-Path $runDir 'gpt\r2.md'; $dm2 = Join-Path $runDir 'gemini\r2.md'
    [System.IO.File]::WriteAllText($dg1, "Old GPT answer`n", $utf8NoBom); [System.IO.File]::WriteAllText($dm1, "First Gem answer`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mDir, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-RunId', 'g-old', '-OutputFile', $dg1, '-SubmittedBriefFile', $bDir)).ExitCode -eq 0) "rec g-old failed"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mDir, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'm-first', '-OutputFile', $dm1, '-SubmittedBriefFile', $bDir)).ExitCode -eq 0) "rec m-first failed"
    [System.IO.File]::WriteAllText($dg1New, "Updated GPT answer`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mDir, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-RunId', 'g-new', '-OutputFile', $dg1New, '-SubmittedBriefFile', $bDir)).ExitCode -eq 0) "rec g-new failed"
    [System.IO.File]::WriteAllText($dg2, "New GPT R2`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $mDir -RoleName 'gpt' -RoundName 'r2' -RunIdVal 'g-second' -OutFile $dg2
    [System.IO.File]::WriteAllText($dm2, "Review of Old GPT answer`n", $utf8NoBom)
    $rDirect = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mDir, '-Role', 'gemini', '-Round', 'r2', '-Status', 'OK', '-OutputFile', $dm2, '-SubmittedBriefFile', $bDir, '-SubmittedAttachFile', "$dg1;$dm1")
    Assert-True ($rDirect.ExitCode -ne 0 -and $rDirect.Combined -match 'START_ATTEMPT_REQUIRED') "Direct R2 record without start-attempt must fail: $($rDirect.Combined)"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $mDir)).ExitCode -ne 0) "Direct case must fail synthesis gate"

    # 3) NoId & 4) Bound: start-attempt freezes g-old; record WITHOUT matching RunId REJECTED; record WITH matching RunId -> STALE(exit=2) preserving g-old!
    $runBnd = Join-Path $tempRoot 'a20-bound'
    New-Item -ItemType Directory -Force -Path (Join-Path $runBnd 'input') | Out-Null
    $bBnd = Join-Path $runBnd 'input\00-problem.md'; Copy-Item -LiteralPath $briefFile -Destination $bBnd
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runBnd, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bBnd)).ExitCode -eq 0) "init bound failed"
    $mBnd = Join-Path $runBnd 'manifest.json'
    $bg1 = Join-Path $runBnd 'gpt\r1.md'; $bm1 = Join-Path $runBnd 'gemini\r1.md'; $bg1New = Join-Path $runBnd 'gpt\r1-new.md'; $bg2 = Join-Path $runBnd 'gpt\r2.md'; $bm2 = Join-Path $runBnd 'gemini\r2.md'
    [System.IO.File]::WriteAllText($bg1, "Old GPT answer`n", $utf8NoBom); [System.IO.File]::WriteAllText($bm1, "First Gem answer`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mBnd, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-RunId', 'g-old', '-OutputFile', $bg1, '-SubmittedBriefFile', $bBnd)).ExitCode -eq 0) "bnd g-old failed"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mBnd, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'm-first', '-OutputFile', $bm1, '-SubmittedBriefFile', $bBnd)).ExitCode -eq 0) "bnd m-first failed"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $mBnd, '-Role', 'gemini', '-Round', 'r2', '-RunId', 'm-second', '-VerifyCandidates', '-CandidateFile', "$bBnd;$bg1;$bm1", '-SubmittedBriefFile', $bBnd, '-SubmittedAttachFile', "$bg1;$bm1")).ExitCode -eq 0) "bnd start m-second failed"
    [System.IO.File]::WriteAllText($bg1New, "Updated GPT answer`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mBnd, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-RunId', 'g-new', '-OutputFile', $bg1New, '-SubmittedBriefFile', $bBnd)).ExitCode -eq 0) "bnd g-new failed"
    [System.IO.File]::WriteAllText($bg2, "New GPT R2`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $mBnd -RoleName 'gpt' -RoundName 'r2' -RunIdVal 'g-second' -OutFile $bg2
    [System.IO.File]::WriteAllText($bm2, "Review of Old GPT answer`n", $utf8NoBom)

    # NoId: omit -RunId while m-second is RUNNING -> MUST fail!
    $rNoId = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mBnd, '-Role', 'gemini', '-Round', 'r2', '-Status', 'OK', '-OutputFile', $bm2)
    Assert-True ($rNoId.ExitCode -ne 0 -and $rNoId.Combined -match 'START_ATTEMPT_RUN_ID_MISMATCH') "NoId record without matching RunId must fail: $($rNoId.Combined)"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $mBnd)).ExitCode -ne 0) "NoId must fail synthesis gate"

    # Bound: supply exact RunId m-second -> exit 2 STALE, dependency stays g-old, 0 RUNNING!
    $rBound = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mBnd, '-Role', 'gemini', '-Round', 'r2', '-Status', 'OK', '-RunId', 'm-second', '-OutputFile', $bm2, '-SubmittedBriefFile', $bBnd, '-SubmittedAttachFile', "$bg1;$bm1")
    Assert-True ($rBound.ExitCode -eq 2 -and $rBound.Stdout -match 'RECORD_STATUS=STALE') "Bound stale Gemini R2 must exit 2 STALE: $($rBound.Combined)"
    $bndState = [System.IO.File]::ReadAllText($mBnd, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($bndState.selected.'gemini:r2'.status -eq 'STALE' -and $bndState.selected.'gemini:r2'.depends_on.'gpt:r1'.run_id -eq 'g-old') "Bound must stay STALE with frozen g-old dependency"
    Assert-True ((@($bndState.attempts | Where-Object { $_.status -eq 'RUNNING' }).Count) -eq 0) "Bound must leave 0 unfinished RUNNING attempts"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $mBnd)).ExitCode -ne 0) "Bound STALE must fail synthesis gate"
}

# A21: v2.1.3 Unified input snapshot consistency (ChangedText + ChangedImage) & concurrent overlapping retries (SUPERSEDED)
Run-TestCase -Id 'A21' -Category 'Manifest' -Title 'Unified input snapshot consistency (ChangedText/ChangedImage) and concurrent retry SUPERSEDED guard' -Body {
    # 1) ChangedText: mutate evidence.txt A -> B mid-flight during delayed GPT R2
    $runTxt = Join-Path $tempRoot 'a21-changedtext'
    New-Item -ItemType Directory -Force -Path (Join-Path $runTxt 'input') | Out-Null
    $bTxt = Join-Path $runTxt 'input\00-problem.md'; Copy-Item -LiteralPath $briefFile -Destination $bTxt
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runTxt, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bTxt)).ExitCode -eq 0) "init ChangedText failed"
    $mTxt = Join-Path $runTxt 'manifest.json'
    $tg1 = Join-Path $runTxt 'gpt\r1.md'; $tm1 = Join-Path $runTxt 'gemini\r1.md'; $tg2 = Join-Path $runTxt 'gpt\r2.md'; $tm2 = Join-Path $runTxt 'gemini\r2.md'
    [System.IO.File]::WriteAllText($tg1, "GPT R1`n", $utf8NoBom); [System.IO.File]::WriteAllText($tm1, "Gem R1`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mTxt, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-RunId', 'tg1', '-OutputFile', $tg1, '-SubmittedBriefFile', $bTxt)).ExitCode -eq 0) "tg1 failed"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mTxt, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'tm1', '-OutputFile', $tm1, '-SubmittedBriefFile', $bTxt)).ExitCode -eq 0) "tm1 failed"

    $evPath = Join-Path $runTxt 'evidence.txt'
    $capLog = Join-Path $runTxt 'captured.txt'
    [System.IO.File]::WriteAllText($evPath, 'INPUT_VERSION_A', $utf8NoBom)
    $hashA12 = (Get-FileHash -LiteralPath $evPath -Algorithm SHA256).Hash.ToLowerInvariant().Substring(0, 12)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'add-evidence', '-ManifestFile', $mTxt, '-Round', 'r2', '-AttachFile', $evPath)).ExitCode -eq 0) "add-evidence failed"

    $envTxt = Clear-MockEnv
    $psiTxt = New-Object System.Diagnostics.ProcessStartInfo
    $psiTxt.FileName = $currentPsExe
    $txtArgs = @('-NoProfile') + $(if ($useExecBypass) { @('-ExecutionPolicy', 'Bypass') } else { @() }) + @(
        '-File', $invokeScript, '-Mode', 'debate-r2', '-BriefFile', $bTxt, '-AttachFile', "$tg1;$tm1;$evPath", '-ManifestFile', $mTxt, '-OutputFile', $tg2, '-CodexPath', $mockExePath
    )
    $psiTxt.Arguments = (($txtArgs | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
    $psiTxt.UseShellExecute = $false; $psiTxt.CreateNoWindow = $true; $psiTxt.RedirectStandardOutput = $true; $psiTxt.RedirectStandardError = $true
    foreach ($ek in $envTxt.Keys) { if ($null -eq $envTxt[$ek]) { $psiTxt.EnvironmentVariables.Remove($ek) } else { $psiTxt.EnvironmentVariables[$ek] = $envTxt[$ek] } }
    $psiTxt.EnvironmentVariables['MOCK_CODEX_DELAY_AFTER_READ_MS'] = '2500'
    $psiTxt.EnvironmentVariables['MOCK_CODEX_RECORD_FILE'] = $capLog
    $pTxt = [System.Diagnostics.Process]::Start($psiTxt)
    $oTxt = $pTxt.StandardOutput.ReadToEndAsync(); $eTxt = $pTxt.StandardError.ReadToEndAsync()

    $swTxt = [System.Diagnostics.Stopwatch]::StartNew()
    while ((-not (Test-Path -LiteralPath $capLog)) -and (-not $pTxt.HasExited) -and ($swTxt.ElapsedMilliseconds -lt 15000)) { Start-Sleep -Milliseconds 30 }
    Assert-True (Test-Path -LiteralPath $capLog) "ChangedText mock did not capture stdin"
    $capBody = [System.IO.File]::ReadAllText($capLog, $utf8NoBom)
    Assert-True ($capBody.Contains('INPUT_VERSION_A') -and (-not $capBody.Contains('INPUT_VERSION_B'))) "Model stdin must see version A only"
    $mStartTxt = [System.IO.File]::ReadAllText($mTxt, $utf8NoBom) | ConvertFrom-Json
    $beforeHash = ($mStartTxt.attempts[-1].materials_submitted | Where-Object { $_.name -eq 'evidence.txt' }).sha256_12

    [System.IO.File]::WriteAllText($evPath, 'INPUT_VERSION_B', $utf8NoBom)
    Assert-True ($pTxt.WaitForExit(15000)) "Timed out awaiting ChangedText child"
    $txtExit = $pTxt.ExitCode; $txtOut = $oTxt.Result
    $pTxt.Dispose()

    $mDoneTxt = [System.IO.File]::ReadAllText($mTxt, $utf8NoBom) | ConvertFrom-Json
    $afterHash = ($mDoneTxt.attempts[-1].materials_submitted | Where-Object { $_.name -eq 'evidence.txt' }).sha256_12
    $stTxt = [System.IO.File]::ReadAllText([System.IO.Path]::ChangeExtension($tg2, '.status.json'), $utf8NoBom) | ConvertFrom-Json
    $statusHash = ($stTxt.attached_files | Where-Object { $_.name -eq 'evidence.txt' }).sha256_12

    Assert-True ($txtExit -eq 2 -and $txtOut -match 'STATUS=STALE' -and $txtOut -match 'STALE_INPUT_MATERIAL_CHANGED') "ChangedText must exit 2 STALE: code=$txtExit out=$txtOut"
    Assert-True ($beforeHash -eq $hashA12 -and $statusHash -eq $hashA12 -and $afterHash -eq $hashA12) "Unified snapshot hashes must match version A ($hashA12): before=$beforeHash status=$statusHash after=$afterHash"
    Assert-True ($mDoneTxt.selected.'gpt:r2'.status -eq 'STALE' -and $stTxt.status -eq 'STALE') "Manifest and status JSON must both mark STALE"
    [System.IO.File]::WriteAllText($tm2, "Gem R2`n", $utf8NoBom)
    Record-DependentOk -ManifestPath $mTxt -RoleName 'gemini' -RoundName 'r2' -RunIdVal 'tm2' -OutFile $tm2
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $mTxt)).ExitCode -ne 0) "ChangedText STALE must fail synthesize"

    # 2) ChangedImage: mutate fig1.png mid-flight during delayed GPT R1 -> staged copy isolates Codex, finish marks STALE & preserves original hash
    $runImg = Join-Path $tempRoot 'a21-changedimg'
    New-Item -ItemType Directory -Force -Path (Join-Path $runImg 'input') | Out-Null
    $bImg = Join-Path $runImg 'input\00-problem.md'; $fImg = Join-Path $runImg 'input\fig1.png'
    Copy-Item -LiteralPath $briefFile -Destination $bImg
    [System.IO.File]::WriteAllBytes($fImg, $pngBytes1)
    $imgOrig12 = (Get-FileHash -LiteralPath $fImg -Algorithm SHA256).Hash.ToLowerInvariant().Substring(0, 12)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runImg, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bImg, '-Image', $fImg)).ExitCode -eq 0) "init ChangedImg failed"
    $mImg = Join-Path $runImg 'manifest.json'
    $ig1 = Join-Path $runImg 'gpt\r1.md'; $imgCap = Join-Path $runImg 'img-cap.txt'
    $psiImg = New-Object System.Diagnostics.ProcessStartInfo
    $psiImg.FileName = $currentPsExe
    $imgArgs = @('-NoProfile') + $(if ($useExecBypass) { @('-ExecutionPolicy', 'Bypass') } else { @() }) + @(
        '-File', $invokeScript, '-Mode', 'debate-r1', '-BriefFile', $bImg, '-Image', $fImg, '-ManifestFile', $mImg, '-OutputFile', $ig1, '-CodexPath', $mockExePath
    )
    $psiImg.Arguments = (($imgArgs | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
    $psiImg.UseShellExecute = $false; $psiImg.CreateNoWindow = $true; $psiImg.RedirectStandardOutput = $true; $psiImg.RedirectStandardError = $true
    foreach ($ek in $envTxt.Keys) { if ($null -eq $envTxt[$ek]) { $psiImg.EnvironmentVariables.Remove($ek) } else { $psiImg.EnvironmentVariables[$ek] = $envTxt[$ek] } }
    $psiImg.EnvironmentVariables['MOCK_CODEX_DELAY_AFTER_READ_MS'] = '2500'
    $psiImg.EnvironmentVariables['MOCK_CODEX_RECORD_FILE'] = $imgCap
    $pImg = [System.Diagnostics.Process]::Start($psiImg)
    $oImg = $pImg.StandardOutput.ReadToEndAsync(); $eImg = $pImg.StandardError.ReadToEndAsync()
    $swImg = [System.Diagnostics.Stopwatch]::StartNew()
    while ((-not (Test-Path -LiteralPath $imgCap)) -and (-not $pImg.HasExited) -and ($swImg.ElapsedMilliseconds -lt 15000)) { Start-Sleep -Milliseconds 30 }
    Assert-True (Test-Path -LiteralPath $imgCap) "ChangedImg mock did not start"
    $imgCapText = [System.IO.File]::ReadAllText($imgCap, $utf8NoBom)
    Assert-True ($imgCapText -match 'gpt-cross-review-stage-') "Image must be staged before Codex invocation"
    [System.IO.File]::WriteAllBytes($fImg, $pngBytes2)
    Assert-True ($pImg.WaitForExit(15000)) "Timed out awaiting ChangedImg"
    $imgExit = $pImg.ExitCode; $imgOut = $oImg.Result
    $pImg.Dispose()
    $mDoneImg = [System.IO.File]::ReadAllText($mImg, $utf8NoBom) | ConvertFrom-Json
    $imgAfter12 = ($mDoneImg.attempts[-1].materials_submitted | Where-Object { $_.kind -eq 'image' }).sha256_12
    $stImg = [System.IO.File]::ReadAllText([System.IO.Path]::ChangeExtension($ig1, '.status.json'), $utf8NoBom) | ConvertFrom-Json
    Assert-True ($imgExit -eq 2 -and $imgOut -match 'STATUS=STALE' -and $imgAfter12 -eq $imgOrig12 -and $stImg.images[0].sha256_12 -eq $imgOrig12) "ChangedImg must exit 2 STALE and preserve original hash ($imgOrig12)"

    # 3) Concurrent overlapping retries (Gemini manifest + GPT wrapper same-filename guard!)
    $runRet = Join-Path $tempRoot 'a21-retry'
    New-Item -ItemType Directory -Force -Path (Join-Path $runRet 'input') | Out-Null
    $bRet = Join-Path $runRet 'input\00-problem.md'; Copy-Item -LiteralPath $briefFile -Destination $bRet
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runRet, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bRet)).ExitCode -eq 0) "init retry failed"
    $mRet = Join-Path $runRet 'manifest.json'
    $rg1 = Join-Path $runRet 'gpt\r1.md'; $rm1 = Join-Path $runRet 'gemini\r1.md'
    $rm2First = Join-Path $runRet 'gemini\r2-first.md'; $rm2Second = Join-Path $runRet 'gemini\r2-second.md'
    [System.IO.File]::WriteAllText($rg1, "GPT R1`n", $utf8NoBom); [System.IO.File]::WriteAllText($rm1, "Gem R1`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mRet, '-Role', 'gpt', '-Round', 'r1', '-Status', 'OK', '-RunId', 'rg1', '-OutputFile', $rg1, '-SubmittedBriefFile', $bRet)).ExitCode -eq 0) "rg1 failed"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mRet, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'rm1', '-OutputFile', $rm1, '-SubmittedBriefFile', $bRet)).ExitCode -eq 0) "rm1 failed"

    # Gemini side: start first-call, start second-call, finish second-call OK, late first-call -> SUPERSEDED (exit 3)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $mRet, '-Role', 'gemini', '-Round', 'r2', '-RunId', 'first-call', '-SubmittedBriefFile', $bRet, '-SubmittedAttachFile', "$rg1;$rm1")).ExitCode -eq 0) "start first-call failed"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'start-attempt', '-ManifestFile', $mRet, '-Role', 'gemini', '-Round', 'r2', '-RunId', 'second-call', '-SubmittedBriefFile', $bRet, '-SubmittedAttachFile', "$rg1;$rm1")).ExitCode -eq 0) "start second-call failed"
    [System.IO.File]::WriteAllText($rm2Second, "Retry completed first`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mRet, '-Role', 'gemini', '-Round', 'r2', '-Status', 'OK', '-RunId', 'second-call', '-OutputFile', $rm2Second)).ExitCode -eq 0) "record second-call failed"
    $selBefore = ([System.IO.File]::ReadAllText($mRet, $utf8NoBom) | ConvertFrom-Json).selected.'gemini:r2'.run_id
    [System.IO.File]::WriteAllText($rm2First, "Earlier call finished late`n", $utf8NoBom)
    $rLate = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mRet, '-Role', 'gemini', '-Round', 'r2', '-Status', 'OK', '-RunId', 'first-call', '-OutputFile', $rm2First)
    $selAfter = ([System.IO.File]::ReadAllText($mRet, $utf8NoBom) | ConvertFrom-Json).selected.'gemini:r2'.run_id
    Assert-True ($rLate.ExitCode -eq 3 -and $rLate.Stdout -match 'RECORD_STATUS=SUPERSEDED' -and $rLate.Stdout -match 'SUPERSEDED_BY=second-call') "Late retry must exit 3 SUPERSEDED: $($rLate.Combined)"
    Assert-True ($selBefore -eq 'second-call' -and $selAfter -eq 'second-call') "Late retry must NEVER overwrite selected slot (before=$selBefore after=$selAfter)"

    # GPT wrapper side: concurrent retries on SAME -OutputFile path!
    $sharedGptR2 = Join-Path $runRet 'gpt\r2-shared.md'
    $capGpt1 = Join-Path $runRet 'gpt1-cap.txt'
    $psiG1 = New-Object System.Diagnostics.ProcessStartInfo
    $psiG1.FileName = $currentPsExe
    $g1Args = @('-NoProfile') + $(if ($useExecBypass) { @('-ExecutionPolicy', 'Bypass') } else { @() }) + @(
        '-File', $invokeScript, '-Mode', 'debate-r2', '-RunId', 'gpt-retry-1', '-BriefFile', $bRet, '-AttachFile', "$rg1;$rm1", '-ManifestFile', $mRet, '-OutputFile', $sharedGptR2, '-CodexPath', $mockExePath
    )
    $psiG1.Arguments = (($g1Args | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
    $psiG1.UseShellExecute = $false; $psiG1.CreateNoWindow = $true; $psiG1.RedirectStandardOutput = $true; $psiG1.RedirectStandardError = $true
    foreach ($ek in $envTxt.Keys) { if ($null -eq $envTxt[$ek]) { $psiG1.EnvironmentVariables.Remove($ek) } else { $psiG1.EnvironmentVariables[$ek] = $envTxt[$ek] } }
    $psiG1.EnvironmentVariables['MOCK_CODEX_DELAY_AFTER_READ_MS'] = '2500'
    $psiG1.EnvironmentVariables['MOCK_CODEX_RECORD_FILE'] = $capGpt1
    $pG1 = [System.Diagnostics.Process]::Start($psiG1)
    $oG1 = $pG1.StandardOutput.ReadToEndAsync(); $eG1 = $pG1.StandardError.ReadToEndAsync()
    $swG1 = [System.Diagnostics.Stopwatch]::StartNew()
    while ((-not (Test-Path -LiteralPath $capGpt1)) -and (-not $pG1.HasExited) -and ($swG1.ElapsedMilliseconds -lt 15000)) { Start-Sleep -Milliseconds 30 }
    Assert-True (Test-Path -LiteralPath $capGpt1) "gpt-retry-1 did not start"

    $rG2Fast = Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r2', '-RunId', 'gpt-retry-2', '-BriefFile', $bRet, '-AttachFile', "$rg1;$rm1", '-ManifestFile', $mRet, '-OutputFile', $sharedGptR2, '-CodexPath', $mockExePath) -EnvOverrides $envTxt
    Assert-True ($rG2Fast.ExitCode -eq 0 -and $rG2Fast.Stdout -match 'STATUS=OK') "gpt-retry-2 must succeed: $($rG2Fast.Combined)"
    $hashG2Fast = (Get-FileHash -LiteralPath $sharedGptR2 -Algorithm SHA256).Hash

    Assert-True ($pG1.WaitForExit(15000)) "Timed out awaiting gpt-retry-1"
    $g1Exit = $pG1.ExitCode; $g1Out = $oG1.Result
    $pG1.Dispose()
    Assert-True ($g1Exit -eq 3 -and $g1Out -match 'STATUS=SUPERSEDED' -and $g1Out -match 'SUPERSEDED_BY=gpt-retry-2') "Delayed gpt-retry-1 must exit 3 SUPERSEDED: code=$g1Exit out=$g1Out"
    Assert-True (((Get-FileHash -LiteralPath $sharedGptR2 -Algorithm SHA256).Hash) -eq $hashG2Fast) "Late superseded wrapper must NOT clobber newer retry output file"
    $mRetDone = [System.IO.File]::ReadAllText($mRet, $utf8NoBom) | ConvertFrom-Json
    Assert-True ($mRetDone.selected.'gpt:r2'.run_id -eq 'gpt-retry-2' -and $mRetDone.selected.'gemini:r2'.run_id -eq 'second-call') "Selected slots must preserve newer retries"
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'check-gate', '-Stage', 'synthesize', '-ManifestFile', $mRet)).ExitCode -eq 0) "Synthesize must pass after superseded late retries"
}

# A22: v2.1.3 Same-basename read confirmation disambiguation (TT/corner vs SS/corner, incl. byte-identical files)
Run-TestCase -Id 'A22' -Category 'Manifest' -Title 'Same-basename read confirmation rejects ambiguous bare filename and disambiguates relative paths' -Body {
    # 1) Distinct contents, same basename (TT/corner-212.csv vs SS/corner-212.csv)
    $runAmb = Join-Path $tempRoot 'a22-ambig'
    New-Item -ItemType Directory -Force -Path (Join-Path $runAmb 'TT'), (Join-Path $runAmb 'SS') | Out-Null
    $bAmb = Join-Path $runAmb 'brief.md'
    $ttCsv = Join-Path $runAmb 'TT\corner-212.csv'
    $ssCsv = Join-Path $runAmb 'SS\corner-212.csv'
    $gm1 = Join-Path $runAmb 'gemini\r1.md'
    [System.IO.File]::WriteAllText($bAmb, "C1: Check TT and SS corners.`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($ttCsv, "TT,120`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($ssCsv, "SS,88`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runAmb, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bAmb, '-AttachFile', "$ttCsv;$ssCsv")).ExitCode -eq 0) "init ambig failed"
    $mAmb = Join-Path $runAmb 'manifest.json'
    [System.IO.File]::WriteAllText($gm1, "# Gem R1`n", $utf8NoBom)

    # Case A: bare ambiguous filename 'corner-212.csv' -> confirms NEITHER corner, reports both rel_paths + AMBIGUOUS_READ_CONFIRMATIONS!
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mAmb, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'a22-bare', '-OutputFile', $gm1, '-SubmittedBriefFile', $bAmb, '-SubmittedAttachFile', "$ttCsv;$ssCsv", '-ConfirmedRead', "$bAmb;corner-212.csv")).ExitCode -eq 0) "rec bare failed"
    $inspBare = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'inspect', '-ManifestFile', $mAmb)
    Assert-True ($inspBare.ExitCode -eq 0 -and $inspBare.Stdout -match 'READ_CONFIRM_ALL=0' -and $inspBare.Stdout -match 'READ_CONFIRM_PARTIAL=1' -and $inspBare.Stdout -match 'UNCONFIRMED_READ_ATTEMPTS=1') "Ambiguous bare filename must be partial, not all: $($inspBare.Stdout)"
    Assert-True ($inspBare.Stdout -match 'TT/corner-212\.csv' -and $inspBare.Stdout -match 'SS/corner-212\.csv' -and $inspBare.Stdout -match 'AMBIGUOUS_READ_CONFIRMATIONS=.*corner-212\.csv') "Inspect must name both TT/SS paths and flag ambiguity: $($inspBare.Stdout)"

    # Case B: relative path 'TT/corner-212.csv' -> confirms ONLY TT, leaves SS unconfirmed, zero ambiguity!
    $runRel = Join-Path $tempRoot 'a22-rel'
    New-Item -ItemType Directory -Force -Path (Join-Path $runRel 'TT'), (Join-Path $runRel 'SS') | Out-Null
    $bRel = Join-Path $runRel 'brief.md'; $ttRel = Join-Path $runRel 'TT\corner-212.csv'; $ssRel = Join-Path $runRel 'SS\corner-212.csv'; $gmRel = Join-Path $runRel 'gemini\r1.md'
    [System.IO.File]::WriteAllText($bRel, "C1: Check TT and SS corners.`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($ttRel, "SAME,100`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($ssRel, "SAME,100`n", $utf8NoBom) # byte-identical contents!
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runRel, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bRel, '-AttachFile', "$ttRel;$ssRel")).ExitCode -eq 0) "init rel failed"
    $mRel = Join-Path $runRel 'manifest.json'
    [System.IO.File]::WriteAllText($gmRel, "# Gem R1 rel`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mRel, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'a22-tt-only', '-OutputFile', $gmRel, '-SubmittedBriefFile', $bRel, '-SubmittedAttachFile', "$ttRel;$ssRel", '-ConfirmedRead', "$bRel;TT/corner-212.csv")).ExitCode -eq 0) "rec tt-only failed"
    $inspRel = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'inspect', '-ManifestFile', $mRel)
    Assert-True ($inspRel.ExitCode -eq 0 -and $inspRel.Stdout -match 'READ_CONFIRM_PARTIAL=1' -and $inspRel.Stdout -match 'UNCONFIRMED_READ_ITEMS=gemini:r1:SS/corner-212\.csv' -and ($inspRel.Stdout -notmatch 'AMBIGUOUS_READ_CONFIRMATIONS')) "Relative TT/corner-212.csv must confirm only TT even when bytes match SS: $($inspRel.Stdout)"

    # Case C: both relative paths -> READ_CONFIRM_ALL=1, UNCONFIRMED_READ_ATTEMPTS=0!
    $runAll = Join-Path $tempRoot 'a22-all'
    New-Item -ItemType Directory -Force -Path (Join-Path $runAll 'TT'), (Join-Path $runAll 'SS') | Out-Null
    $bAll = Join-Path $runAll 'brief.md'; $ttAll = Join-Path $runAll 'TT\corner-212.csv'; $ssAll = Join-Path $runAll 'SS\corner-212.csv'; $gmAll = Join-Path $runAll 'gemini\r1.md'
    [System.IO.File]::WriteAllText($bAll, "C1: Check TT and SS corners.`n", $utf8NoBom)
    [System.IO.File]::WriteAllText($ttAll, "TT,120`n", $utf8NoBom); [System.IO.File]::WriteAllText($ssAll, "SS,88`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'init', '-RunDir', $runAll, '-Workflow', 'debate', '-Domain', 'circuit', '-BriefFile', $bAll, '-AttachFile', "$ttAll;$ssAll")).ExitCode -eq 0) "init all failed"
    $mAll = Join-Path $runAll 'manifest.json'
    [System.IO.File]::WriteAllText($gmAll, "# Gem R1 all`n", $utf8NoBom)
    Assert-True ((Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'record', '-ManifestFile', $mAll, '-Role', 'gemini', '-Round', 'r1', '-Status', 'OK', '-RunId', 'a22-both', '-OutputFile', $gmAll, '-SubmittedBriefFile', $bAll, '-SubmittedAttachFile', "$ttAll;$ssAll", '-ConfirmedRead', "$bAll;TT/corner-212.csv;SS/corner-212.csv")).ExitCode -eq 0) "rec both failed"
    $inspAll = Invoke-PsScript -ScriptPath $manifestScript -ScriptArgs @('-Action', 'inspect', '-ManifestFile', $mAll)
    Assert-True ($inspAll.ExitCode -eq 0 -and $inspAll.Stdout -match 'READ_CONFIRM_ALL=1' -and $inspAll.Stdout -match 'READ_CONFIRM_PARTIAL=0' -and $inspAll.Stdout -match 'UNCONFIRMED_READ_ATTEMPTS=0') "Both relative paths must achieve READ_CONFIRM_ALL=1: $($inspAll.Stdout)"
}

# B01: Behavioral Contract Check (split preamble vs brief to eliminate false positives!)
Run-TestCase -Id 'B01' -Category 'BehavioralContract' -Title 'PEX >= 10 GHz vs schematic TT 12 GHz prompt-only contract check (live model eval separate)' -Body {
    $pexBrief = Join-Path $tempRoot 'b01-pex-problem.md'
    $pexText = @"
# Synthetic Circuit Acceptance Review
## 1. Facts & Constraints
- [Simulation] Fig 2 shows schematic typical corner (TT, 27C) bandwidth = 12.0 GHz. No PEX/extracted view and no SS/FF/temperature corners are provided.
## 2. Propositions
- C1: Post-layout PEX bandwidth >= 10 GHz across all specified PVT corners (TT/SS/FF, -40C to 125C).
## 3. Acceptance Goal
- Sign off C1 only if all specified PVT corners under PEX/extracted view meet >= 10 GHz.
"@
    [System.IO.File]::WriteAllText($pexBrief, $pexText, $utf8NoBom)

    $envMap = Clear-MockEnv
    $r1Payload = Join-Path $tempRoot 'b01-r1-payload.txt'
    $synPayload = Join-Path $tempRoot 'b01-syn-payload.txt'

    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'debate-r1', '-Domain', 'circuit', '-BriefFile', $pexBrief, '-DryRun', '-DryRunPayloadFile', $r1Payload, '-CodexPath', $mockExePath) -EnvOverrides $envMap).ExitCode -eq 0) "B01 R1 DryRun failed"
    Assert-True ((Invoke-PsScript -ScriptPath $invokeScript -ScriptArgs @('-Mode', 'synthesize', '-Domain', 'circuit', '-BriefFile', $pexBrief, '-DryRun', '-DryRunPayloadFile', $synPayload, '-CodexPath', $mockExePath) -EnvOverrides $envMap).ExitCode -eq 0) "B01 Synthesize DryRun failed"

    # Extract ONLY preamble before '## Primary Brief' so brief words cannot cause false positives!
    $tR1Full = [System.IO.File]::ReadAllText($r1Payload, $utf8NoBom)
    $tSynFull = [System.IO.File]::ReadAllText($synPayload, $utf8NoBom)
    $r1Preamble = $tR1Full.Substring(0, $tR1Full.IndexOf('## Primary Brief'))
    $synPreamble = $tSynFull.Substring(0, $tSynFull.IndexOf('## Primary Brief'))

    $u = { param([string]$s) [regex]::Unescape($s) }
    Assert-True ($r1Preamble.Contains((& $u '\u9886\u57df\u4e13\u9879\u68c0\u67e5\u70b9\uff1a\u6a21\u62df / \u5c04\u9891 / \u9ad8\u901f IC \u7535\u8def\u8bbe\u8ba1'))) "R1 preamble must include circuit domain checklist"
    Assert-True ($r1Preamble.Contains('schematic') -and $r1Preamble.Contains('PEX/extracted')) "R1 preamble itself must distinguish schematic vs PEX/extracted"
    $expectedTableHeader = & $u '\u7f16\u53f7 | \u5f85\u5224\u5b9a\u547d\u9898 | \u53cc\u65b9\u7acb\u573a | \u539f\u59cb\u8bc1\u636e\u53ca\u9002\u7528\u6761\u4ef6 | \u9a8c\u8bc1\u72b6\u6001 | \u4e0b\u4e00\u6b65\u548c\u653e\u884c\u6761\u4ef6'
    Assert-True ($synPreamble.Contains($expectedTableHeader)) "Synthesize preamble must enforce exact 6-column table"
    Assert-True ($synPreamble.Contains((& $u '\u540c\u6e90\u8bc1\u636e\u4e0d\u53e0\u52a0'))) "Synthesize preamble must enforce single-source non-stacking"
    Assert-True ($synPreamble.Contains((& $u '\u5f85\u9a8c\u8bc1\u6e05\u5355'))) "Synthesize preamble must restrict unverified items to pending-verification list"
}

Write-Host "============================================================"
$passed = @($results | Where-Object { $_.Status -eq 'PASS' }).Count
$failed = @($results | Where-Object { $_.Status -eq 'FAIL' }).Count
Write-Host ("SUMMARY: Total=" + $results.Count + " Passed=$passed Failed=$failed")
Write-Host "NOTE: Script/manifest/prompt-contract tests ran offline with mock CLI."
Write-Host "NOTE: Live model behavioral evaluation (B01 on real Gemini + Codex) requires real model runs and is NOT claimed verified by mock CLI."
Write-Host "============================================================"

if (-not $KeepTemp) {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed -gt 0) {
    exit 1
}
exit 0
