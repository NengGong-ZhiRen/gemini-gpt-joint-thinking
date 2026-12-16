# Install only this skill. Does not download software, modify PATH or overwrite an existing install.
[CmdletBinding()]
param([string]$SkillsRoot)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
if(-not $SkillsRoot){$SkillsRoot=Join-Path $env:USERPROFILE '.codex\skills'}
$src=(Resolve-Path -LiteralPath (Join-Path $PSScriptRoot 'skills\gemini-cross-review')).Path
$dst=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath((Join-Path $SkillsRoot 'gemini-cross-review'))
$files=@(
  'SKILL.md', 'LICENSE', 'agents\openai.yaml',
  'references\commands.md','references\execution-spec-template.md','references\review-prompts.md',
  'scripts\agy-transport.ps1','scripts\debate-manifest.ps1','scripts\invoke-gemini-review.ps1','scripts\review-common.ps1'
)
$hashes=@{}
foreach($name in $files){
    $path=Join-Path $src $name
    $hashes[$name]=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    if($name -like '*.ps1'){
        $tokens=$null
        $parseErrors=$null
        $null=[System.Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$parseErrors)
        if($parseErrors.Count){ throw "Cannot install, invalid source $name" }
    }
}
if(Test-Path -LiteralPath $dst){throw "Already exists. Existing skill left unchanged at $dst"}
[void](New-Item -ItemType Directory -Path $dst)
foreach($name in $files){
    $target=Join-Path $dst $name
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
    [IO.File]::Copy((Join-Path $src $name),$target,$false)
    if((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -ne $hashes[$name]){
        throw "Installed file hash mismatch $name"
    }
}
"INSTALLED=$dst"
"VERIFIED_FILES=$($files.Count)"
