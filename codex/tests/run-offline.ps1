# No real agy process, account, external data or network required.
[CmdletBinding()]
param(
    [string]$SkillDir,
    [string]$TestParent=([IO.Path]::GetTempPath())
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if(-not $SkillDir){$SkillDir=Join-Path $PSScriptRoot '..\skills\gemini-cross-review'}
$u8=New-Object System.Text.UTF8Encoding($false)
$app=(Resolve-Path -LiteralPath (Join-Path $SkillDir 'scripts\invoke-gemini-review.ps1')).Path
$root=(New-Item -ItemType Directory -Path (Join-Path $TestParent ('gcr-'+[guid]::NewGuid().ToString('N').Substring(0,8)))).FullName
$fake=Join-Path $root 'Mock Agy.exe'
$csc=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $csc /nologo /r:System.Web.Extensions.dll "/out:$fake" (Join-Path $PSScriptRoot 'MockAgy.cs')
if($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $fake)){throw 'Cannot compile the local test double'}
$oldMode=$env:TEST_AGY_MODE
$oldRecord=$env:TEST_AGY_RECORD
$env:TEST_AGY_MODE=''
$env:TEST_AGY_RECORD=Join-Path $root 'payload.txt'
$script:count=0
function Write-Fixture([string]$FilePath,[string]$Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($FilePath))
    [IO.File]::WriteAllText($FilePath,$Text,$u8)
}
function Read-Fixture([string]$FilePath){return [IO.File]::ReadAllText($FilePath,$u8)}
function Get-Ledger {return (ConvertFrom-Json -InputObject (Read-Fixture (Join-Path $run 'manifest.json')))}
function Invoke-Case([string]$Verb,[hashtable]$Options=@{},[int]$Expect=0) {
    $p=$Options.Clone()
    if($Verb -ne 'Doctor'){$p.RunDir=$run}
    if($Verb -in @('Gemini','Doctor')){$p.AgyPath=$fake}
    $result=@()
    $global:LASTEXITCODE=0
    try {
        $result=@(& $app -Action $Verb @p)
        $code=$LASTEXITCODE
    } catch {
        $result=@($_.Exception.Message)
        $code=1
        if($Expect -eq 0){throw}
    }
    $s=$result -join [Environment]::NewLine
    if($code -ne $Expect){throw "$Verb expected $Expect, got $code in $run. Output $s"}
    return $s
}
function Get-Field([string]$Lines,[string]$Key) {
    $m=[regex]::Match($Lines,("(?m)^"+$Key+"=([^\r\n]+)"))
    if(-not $m.Success){throw "Missing $Key in $Lines"}
    return $m.Groups[1].Value
}
function Assert-Case([bool]$Condition,[string]$Name) {
    if(-not $Condition){throw "Assertion failed in $run / $Name"}
    $script:count++
    Write-Host ("PASS {0:00} {1}" -f $script:count,$Name)
}
function Complete-Host([string]$Packet,[string]$Text,[int]$Expect=0,[string]$Read='') {
    $out=Get-Field $Packet 'WRITE_REPORT_TO'
    Write-Fixture $out $Text
    $opts=@{RunId=(Get-Field $Packet 'RUN_ID')}
    if($Read){$opts.ConfirmedRead=$Read}
    return (Invoke-Case Finish $opts $Expect)
}
function Invoke-Pair([string]$Phase) {
    $pkt=Invoke-Case Begin @{Round=$Phase}
    $null=Complete-Host $pkt "CODEX_PRIVATE_MARKER from $Phase"
    $r=Invoke-Case Gemini @{Round=$Phase}
    if($r -notmatch 'STATUS=OK'){throw 'Peer failed'}
}
try {
    Write-Host ("Windows PowerShell / pwsh {0}, synthetic fixtures at {1}" -f $PSVersionTable.PSVersion,$root)
    $cn=([string][char]0x672a)+[char]0x9a8c+[char]0x8bc1
    $brief=Join-Path $root ("brief "+$cn+'.md')
    $att1=Join-Path $root 'a\same.txt'
    $att2=Join-Path $root 'b\same.txt'
    $list=Join-Path $root 'list.txt'
    $png=Join-Path $root 'test 01.png'
    Write-Fixture $brief ("C1 synthetic SECRET_MOCK_FILE_CONTENT "+$cn)
    Write-Fixture $att1 'FIRST_TEXT'
    Write-Fixture $att2 'SECOND_TEXT'
    Write-Fixture $list ($att1+[Environment]::NewLine+$att2)
    [IO.File]::WriteAllBytes($png,[Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR6sAAAAASUVORK5CYII='))
    $run=Join-Path $root 'quick review'
    $diag=Invoke-Case Doctor
    Assert-Case ($diag -match 'DOCTOR=READY' -and (Get-Field $diag MODEL) -eq 'gemini-4-neon-xhigh') 'default to Neon Extra High even when listed last'
    $env:TEST_AGY_MODE='noxhigh'
    Assert-Case ((Invoke-Case Doctor @{} 1) -match 'AGY_GEMINI_MODEL_NOT_AVAILABLE: gemini-4-neon-xhigh') 'missing default never silently downgrades'
    $diag=Invoke-Case Doctor @{Model='gemini-test-low'}
    Assert-Case ((Get-Field $diag MODEL) -eq 'gemini-test-low') 'pin listed model'
    $env:TEST_AGY_MODE=''
    Assert-Case ((Invoke-Case Doctor @{Model='gemini-unavailable'} 1) -match 'AGY_GEMINI_MODEL_NOT_AVAILABLE') 'reject missing model'
    $env:TEST_AGY_MODE='signedout'
    Assert-Case ((Invoke-Case Doctor @{} 1) -match 'AGY_AUTH_UNAVAILABLE') 'login required'
    $env:TEST_AGY_MODE=''
    $null=Invoke-Case Init @{Workflow='review';Domain='circuit';BriefFile=$brief;AttachListFile=$list;Image=$png}
    Assert-Case ((Invoke-Case Init @{BriefFile=$brief} 1) -match 'MANIFEST_ALREADY_EXISTS') 'no run overwrite'
    Assert-Case ((Invoke-Case Preview @{Round='review'} 1) -match 'FAILED|MISSING') 'no quick review before host commits'
    $pkt=Invoke-Case Begin @{Round='precommit'}
    $first=Get-Field $pkt 'TASK_FILE'
    Assert-Case ((Read-Fixture $first).Contains($cn) -and (Test-Path -LiteralPath (Get-Field $pkt VIEW_IMAGE))) 'Chinese text and image available to Codex'
    $null=Complete-Host $pkt 'CODEX_PRIVATE_MARKER' 0 'same.txt'
    Assert-Case ((Invoke-Case Inspect) -match 'AMBIGUOUS_READ_CONFIRMATIONS') 'ambiguous basename does not confirm either attachment'
    Write-Fixture $att1 'CHANGED_ORIGINAL'
    $preview=Invoke-Case Gemini @{DryRun=$true;Round='review'}
    Assert-Case ($preview -match 'STATUS=PREVIEW' -and (Get-Ledger).attempts.Count -eq 1 -and -not (Test-Path -LiteralPath $env:TEST_AGY_RECORD)) 'dry run makes no call or attempt'
    $env:TEST_AGY_MODE='noxhigh'
    $reject=Invoke-Case Gemini @{Round='review'} 1
    Assert-Case ($reject -match 'AGY_GEMINI_MODEL_NOT_AVAILABLE' -and (Get-Ledger).attempts.Count -eq 1 -and -not (Test-Path -LiteralPath $env:TEST_AGY_RECORD)) 'missing Neon Extra High stops before dispatch'
    $env:TEST_AGY_MODE=''
    $reply=Invoke-Case Gemini @{Round='review';ExpectedPreviewHash=(Get-Field $preview PREVIEW_SHA256)}
    $sent=Read-Fixture $env:TEST_AGY_RECORD
    Assert-Case ($sent.Contains($cn) -and $sent.Contains('FIRST_TEXT') -and $sent.Contains('SECOND_TEXT') -and $sent -notmatch 'CODEX_PRIVATE_MARKER|CHANGED_ORIGINAL' -and -not $sent.Contains($root)) 'blind prompt from frozen input sent via stdin'
    $file=Get-Field $reply OUTPUT_FILE
    $side=ConvertFrom-Json -InputObject (Read-Fixture ([IO.Path]::ChangeExtension($file,'status.json')))
    Assert-Case ($side.model -eq 'gemini-4-neon-xhigh' -and (Get-Field $reply MODEL) -eq $side.model) 'default reviewer dispatch and audit use Neon Extra High'
    Assert-Case ((Read-Fixture $file).Contains($cn) -and $side.image_tool_traces[0] -eq 'fig-4.png' -and $side.image_self_reports[0] -eq 'fig-4.png' -and $side.submitted.Count -eq 4) 'UTF-8 reply, confirmed file access and manifests'
    Assert-Case ((Invoke-Case Check) -match 'GATE_STATUS=PASSED') 'quick review ready for synthesis'
    $pkt=Invoke-Case Begin @{Round='synthesize'}
    $body=Read-Fixture (Get-Field $pkt TASK_FILE)
    $null=Complete-Host $pkt 'Host verdict C1'
    Assert-Case ($body -match 'CODEX_PRIVATE_MARKER' -and $body -match 'Synthetic reviewer' -and (Get-Ledger).selected.'gpt:synthesize'.status -eq 'OK') 'Codex synthesis sees both verbatim reports'
    Write-Fixture $file 'changed report'
    Assert-Case ((Invoke-Case Check @{} 1) -match 'FAILED|HASH') 'edited review blocks synthesis'

    $run=Join-Path $root 'failures'
    $null=Invoke-Case Init @{Workflow='debate';BriefFile=$brief;Image=$png}
    $fails=[ordered]@{wrong='AGY_WRONG_MODEL';short='AGY_INCOMPLETE_STREAM';blank='AGY_EMPTY_RESPONSE';failed='AGY_NOT_SUCCESS';mismatch='AGY_CONVERSATION_MISMATCH';double='AGY_MULTIPLE_OR_TRAILING_RESULTS';badjson='AGY_INVALID_JSON_STREAM';tool='AGY_UNEXPECTED_ACTION';error='AGY_EXIT_12';timeout='AGY_TIMEOUT';noack='MISSING_IMAGE_ACK';notrace='MISSING_IMAGE_TRACE'}
    foreach($key in $fails.Keys) {
        $env:TEST_AGY_MODE=$key
        $seconds=if($key -eq 'timeout'){1}else{12}
        $res=Invoke-Case Gemini @{Round='r1';TimeoutSec=$seconds} 1
        $last=(Get-Ledger).attempts[-1]
        Assert-Case ($res -match $fails[$key] -and $last.status -eq 'FAILED' -and $res -notmatch 'SECRET_MOCK_FILE_CONTENT|OUTPUT_FILE=') ("fail closed and record "+$key+" / "+$last.error_category)
    }
    $env:TEST_AGY_MODE=''
    Assert-Case ((Invoke-Case Gemini @{Round='r1'}) -match 'STATUS=OK' -and (Get-Ledger).selected.'gemini:r1'.status -eq 'OK') 'successful external retry after failures'
    $run=Join-Path $root 'deep'
    $null=Invoke-Case Init @{Workflow='deep-debate';Domain='layout';BriefFile=$brief;RequireThree=$true;Image=$png}
    Invoke-Pair r1
    Assert-Case ((Read-Fixture $env:TEST_AGY_RECORD) -notmatch 'CODEX_PRIVATE_MARKER') 'independent R1'
    $hash=Get-Field (Invoke-Case Preview @{Round='r2'}) PREVIEW_SHA256
    $null=Invoke-Case AddEvidence @{Round='r2';AttachFile=$att2;Image=$png}
    Assert-Case ((Invoke-Case Gemini @{Round='r2';ExpectedPreviewHash=$hash} 1) -match 'REVIEW_PACKET_CHANGED' -and (Get-Ledger).attempts.Count -eq 2) 'changed packet blocked before dispatch'
    Invoke-Pair r2
    $sent=Read-Fixture $env:TEST_AGY_RECORD
    Assert-Case ($sent -match 'SECOND_TEXT' -and $sent -match 'CODEX_PRIVATE_MARKER from r1' -and $sent -notmatch 'CODEX_PRIVATE_MARKER from r2' -and $sent -match 'Synthetic reviewer') 'R2 includes new evidence and R1 only'
    Assert-Case ($sent -match 'fig-2.png' -and $sent -match 'fig-4.png') 'stable aliases after text additions'
    Assert-Case ((Invoke-Case AddEvidence @{Round='r2';AttachFile=$att1} 1) -match 'EVIDENCE_PHASE_ALREADY_STARTED') 'no retroactive evidence insertion'
    Assert-Case ((Invoke-Case EarlyStop @{Reason='converged'} 1) -match 'REQUIRED_THREE_ROUNDS') 'forced R3 cannot stop early'
    Assert-Case ((Invoke-Case Check @{} 1) -match 'FAILED|MISSING') 'no synthesis when R3 missing'
    Invoke-Pair r3
    Assert-Case ((Get-Ledger).attempts.Count -eq 6 -and (Invoke-Case Check) -match 'GATE_STATUS=PASSED') 'all six reports accepted'
    $null=Invoke-Case Gemini @{Round='synthesize'}
    $sent=Read-Fixture $env:TEST_AGY_RECORD
    Assert-Case ($sent.Contains('CODEX_PRIVATE_MARKER from r3') -and $sent.Contains('gemini:r3') -and (Get-Ledger).selected.'gemini:synthesize'.status -eq 'OK') 'optional Gemini synthesis'
    $run=Join-Path $root 'early'
    $null=Invoke-Case Init @{Workflow='deep-debate';Domain='research';BriefFile=$brief}
    Invoke-Pair r1
    Invoke-Pair r2
    $null=Invoke-Case EarlyStop @{Reason='missing-data'}
    Assert-Case ((Get-Ledger).early_stop_r3 -and (Invoke-Case Check) -match 'GATE_STATUS=PASSED') 'justified early stop'
    Assert-Case ((Invoke-Case Begin @{Round='r3'} 1) -match 'R3_NOT_ENABLED') 'R3 stays closed after early stop'
    $run=Join-Path $root 'race'
    $null=Invoke-Case Init @{Workflow='debate';BriefFile=$brief}
    Invoke-Pair r1
    $r2=Invoke-Case Begin @{Round='r2'}
    $old=Invoke-Case Begin @{Round='r1'}
    $new=Invoke-Case Begin @{Round='r1'}
    $null=Complete-Host $new 'newest'
    $late=Complete-Host $old 'late' 3
    Assert-Case ($late -match 'SUPERSEDED' -and (Get-Ledger).selected.'gpt:r1'.run_id -eq (Get-Field $new RUN_ID)) 'late retry cannot replace selected report'
    $stale=Complete-Host $r2 'obsolete' 2
    Assert-Case ($stale -match 'STALE' -and (Get-Ledger).selected.'gpt:r2'.status -eq 'STALE') 'upstream change during R2 invalidates completion'
    $pkt=Invoke-Case Begin @{Round='r2'}
    $null=Invoke-Case Fail @{RunId=(Get-Field $pkt RUN_ID)}
    Assert-Case ((Get-Ledger).selected.'gpt:r2'.status -eq 'FAILED') 'interrupted host run discarded'
    $pkt=Invoke-Case Begin @{Round='r1'}
    $snapshot=Join-Path $run (Get-Ledger).materials.brief.rel_path
    Write-Fixture $snapshot 'changed snapshot'
    $stale=Complete-Host $pkt 'based on old snapshot' 2
    Assert-Case ($stale -match 'STALE') 'in-flight change to snapshot invalidates report'
    Assert-Case ((Invoke-Case Preview @{Round='r1'} 1) -match 'INPUT_HASH_CHANGED') 'modified snapshot blocks retry'
    Write-Host "PASS TOTAL=$script:count"
} finally {
    $env:TEST_AGY_MODE=$oldMode
    $env:TEST_AGY_RECORD=$oldRecord
}
