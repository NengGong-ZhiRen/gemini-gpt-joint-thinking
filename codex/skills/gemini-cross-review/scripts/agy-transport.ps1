# Only the official Antigravity CLI is used. Never enumerate tokens or pass a
# prompt as a command-line argument. A separate cwd is allocated for each turn.
function Resolve-Agy {
    param([string]$Explicit)
    $paths = @()
    if ($Explicit) { $paths = @($Explicit) }
    else {
        $paths = @((Join-Path $env:USERPROFILE 'AppData\Local\agy\bin\agy.exe'))
        if ($env:LOCALAPPDATA) { $paths += Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe' }
        $cmd = Get-Command agy.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $paths += $cmd.Source }
    }
    foreach ($p in $paths) {
        if (([IO.Path]::GetExtension($p) -ieq '.exe') -and (Test-Path -LiteralPath $p -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $p).Path
        }
    }
    throw 'AGY_NOT_FOUND: install Google Antigravity CLI or specify -AgyPath pointing to agy.exe.'
}

function Get-AgyIdentity {
    param([string]$Exe,[string]$Folder,[string]$Requested)
    $base=@{FilePath=$Exe;WorkingDirectory=$Folder;StdinText='';TimeoutSeconds=35}
    $v=Invoke-ProcessCaptured @base -Arguments @('--version')
    $version=[regex]::Match((($v.StdoutLines+$v.StderrLines) -join ' '),'\b\d+\.\d+\.\d+(?:[-+][a-zA-Z0-9.]+)?').Value
    if ($v.ExitCode -ne 0 -or -not $version) { throw 'AGY_VERSION_FAILED' }
    $auth=Invoke-ProcessCaptured @base -Arguments @('login','--status')
    if ($auth.ExitCode -ne 0) { throw 'AGY_AUTH_UNAVAILABLE: repeat doctor in the authorized Windows user context; if signed out run agy login.' }
    $catalog=Invoke-ProcessCaptured @base -Arguments @('models')
    if ($catalog.ExitCode -ne 0) { throw 'AGY_MODELS_UNAVAILABLE: check network and signed-in account.' }
    $models=@(foreach ($line in $catalog.StdoutLines) {
        $clean=$line -replace '\x1B\[[0-9;]*m',''
        if ($clean -match '^\s*(?:\*\s*)?(gemini-[a-zA-Z0-9._-]+)(?:\s|$)') { $matches[1].ToLowerInvariant() }
    })
    if ($models.Count -eq 0) { throw 'AGY_NO_GEMINI_MODEL: no explicit gemini-* slug was listed.' }
    $selected=if ($Requested) { $Requested.ToLowerInvariant() } else { 'gemini-4-neon-xhigh' }
    if ($models -notcontains $selected) {
        throw ("AGY_GEMINI_MODEL_NOT_AVAILABLE: $selected. Available models: " + ($models -join ', '))
    }
    return [pscustomobject]@{version=$version; model=$selected; models=$models}
}

function Get-AgySettings {
    param([bool]$WithImages)
    $deny = @('write_file(*)','command(*)','unsandboxed(*)','read_url(*)','execute_url(*)','download_url(*)','mcp(*)')
    if (-not $WithImages) { $deny += 'read_file(*)' }
    return (ConvertTo-Json -Compress -Depth 5 -InputObject ([ordered]@{
        agentMode='';toolPermission='request-review';allowNonWorkspaceAccess=$false
        permissions=@{allow=@();deny=$deny}
    }))
}

function Read-AgyResult {
    param($ProcessResult,[string]$ExpectedModel,[string[]]$ImageFiles)
    if ($ProcessResult.TimedOut) { throw 'AGY_TIMEOUT' }
    if ($ProcessResult.StdinWriteFailed) { throw 'AGY_STDIN_FAILED' }
    $seenInit=$false
    $final=$null
    $initId=''
    $imageReads=New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($line in $ProcessResult.StdoutLines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $obj=ConvertFrom-Json -InputObject $line -ErrorAction Stop }
        catch { throw 'AGY_INVALID_JSON_STREAM' }
        if ($null -ne $final) { throw 'AGY_MULTIPLE_OR_TRAILING_RESULTS' }
        $eventName=Get-OptionalProperty $obj 'event'
        switch ($eventName) {
            'init' {
                if ($seenInit) {throw 'AGY_MULTIPLE_INIT'}
                $seenInit=$true
                $initId=[string](Get-OptionalProperty $obj 'conversation_id')
                $ini=Get-OptionalProperty $obj 'init'
                $reported=[string](Get-OptionalProperty $ini 'model')
                if (-not $reported -or $reported -ine $ExpectedModel) {throw 'AGY_WRONG_MODEL'}
                if ((Get-OptionalProperty $ini 'permission_mode') -eq 'always-proceed') {throw 'AGY_UNSAFE_SETTINGS'}
            }
            'step_update' {
                $step=Get-OptionalProperty $obj 'step_update'
                $typ=[string](Get-OptionalProperty $step 'step_type')
                $tool=[string](Get-OptionalProperty $step 'tool_name')
                if ($typ -match '^(run_command|write_to_file|replace_file_content|search_web|read_url_content|browser_subagent|invoke_subagent|send_message|mcp.*)$' -or
                    $tool -match '^(run_command|write_to_file|replace_file_content|search_web|read_url_content|browser_subagent|invoke_subagent|send_message|mcp.*)$') {
                    throw 'AGY_UNEXPECTED_ACTION'
                }
                if ($typ -match 'view_file|read_file|view_image' -or $tool -match 'view_file|read_file|view_image') {
                    foreach ($im in $ImageFiles) {if ($line.Contains($im)) {[void]$imageReads.Add($im)}}
                }
            }
            'result' {
                $final=Get-OptionalProperty $obj 'result'
                if ($null -eq $final) {throw 'AGY_INVALID_RESULT'}
            }
            'error' {throw 'AGY_ERROR_EVENT'}
            default {throw 'AGY_UNKNOWN_EVENT'}
        }
    }
    if ($ProcessResult.ExitCode -ne 0) {throw ('AGY_EXIT_' + $ProcessResult.ExitCode)}
    if (-not $seenInit -or $null -eq $final) {throw 'AGY_INCOMPLETE_STREAM'}
    if ((Get-OptionalProperty $final 'status') -cne 'SUCCESS' -or (Get-OptionalProperty $final 'error')) {throw 'AGY_NOT_SUCCESS'}
    $id=[string](Get-OptionalProperty $final 'conversation_id')
    if (-not $id -or ($initId -and $id -ne $initId)) {throw 'AGY_CONVERSATION_MISMATCH'}
    $answer=Get-OptionalProperty $final 'response'
    if ($answer -isnot [string] -or [string]::IsNullOrWhiteSpace($answer)) { throw 'AGY_EMPTY_RESPONSE' }
    $usage=Get-OptionalProperty $final 'usage'
    $safeUsage=[ordered]@{}
    foreach ($n in @('input_tokens','output_tokens','total_tokens','cache_read_tokens','thinking_tokens')) {
        $num=Get-OptionalProperty $usage $n
        if ($null -ne $num -and "$num" -match '^\d+$') { $safeUsage[$n]=[long]$num }
    }
    $ack=@()
    foreach ($im in $ImageFiles) {
        if ($answer.Contains("[SEEN $im]")) { $ack+=$im }
    }
    if ([string]::IsNullOrWhiteSpace(($answer -replace '\[SEEN fig-\d+\.(?:png|jpe?g|webp)\]', ''))) {throw 'AGY_EMPTY_RESPONSE'}
    return [pscustomobject]@{text=$answer;id=$id;usage=$safeUsage;ack=$ack;trace=@($imageReads)}
}

function Invoke-AgyTurn {
    param([string]$Exe,[string]$Folder,[string]$SelectedModel,[string]$Body,[string[]]$ImageFiles,[int]$Seconds)
    $settings=Get-AgySettings -WithImages ($ImageFiles.Count -gt 0)
    $cli=@('--input-format','stream-json','--output-format','stream-json','--model',$SelectedModel,
           '--disable-slash-commands','--sandbox','--settings',$settings,'--print-timeout',($Seconds.ToString()+'s'))
    $event=[ordered]@{event='user';message=@{content=$Body}}
    $payload=(ConvertTo-Json -Compress -Depth 5 -InputObject $event) + [Environment]::NewLine
    $res=Invoke-ProcessCaptured -FilePath $Exe -WorkingDirectory $Folder -Arguments $cli -StdinText $payload -TimeoutSeconds $Seconds
    return Read-AgyResult -ProcessResult $res -ExpectedModel $SelectedModel -ImageFiles $ImageFiles
}
