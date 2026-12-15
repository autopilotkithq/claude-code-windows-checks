<#
.SYNOPSIS
  Lists common reasons a Claude Code hook command does not run on Windows.

.DESCRIPTION
  Read-only. This script reads settings.json files and checks whether paths exist.
  It never changes a file, never runs a hook command, and never sends anything off this PC.

  Checks:
    JSON_ESCAPE, JSON_*      the file is not valid JSON (often an unescaped backslash)
    CONTROL_CHAR             "\t", "\r", "\n", "\b" or "\f" in a path became a control character
    MISSING_SCRIPT           a script path in the command does not exist
    RELATIVE_PATH            a script path is relative
    PWSH_MISSING             the command calls pwsh (PowerShell 7) but pwsh is not installed
    INVALID_SHELL            "shell" is not "bash" or "powershell"
    EXECUTION_POLICY         a .ps1 is started without -ExecutionPolicy and the policy may block it
    PS1_NOT_VIA_POWERSHELL   a .ps1 is started directly where PowerShell is not the shell
    BASH_BACKSLASH           unquoted backslashes in a command that runs in Git Bash
    EXEC_SHIM                exec form ("args") with a .cmd or .bat command
    UNKNOWN_EVENT            the hook event name is not a known event (names are case-sensitive)
    BAD_STRUCTURE            the hooks block does not have the event -> [ { matcher, hooks: [ ... ] } ] shape

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\hook-not-firing-check.ps1
  Checks ~/.claude/settings.json and .claude/settings.json + .claude/settings.local.json in the current folder.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\hook-not-firing-check.ps1 -ProjectDir C:\Users\you\my-project
#>
[CmdletBinding()]
param(
    # Check only these files (skips the default locations).
    [string[]]$SettingsPath,
    # The project folder you start Claude Code in. Used for .claude\settings*.json and ${CLAUDE_PROJECT_DIR}.
    [string]$ProjectDir = (Get-Location).Path,
    # Your home folder. Defaults to %USERPROFILE%.
    [string]$UserHome = $env:USERPROFILE,
    # For testing: behave as if pwsh is not installed.
    [switch]$AssumePwshMissing,
    # For testing: use this execution policy instead of reading the real one.
    [string]$AssumeExecutionPolicy,
    # Return finding objects instead of printing.
    [switch]$PassThru
)

Set-StrictMode -Version 2

# ---------------- strict JSON reader (no comments, no trailing commas; records duplicate keys) ----------------
$script:JT = ''
$script:JP = 0
$script:JDup = New-Object System.Collections.ArrayList
$script:NumRx = New-Object regex '\G-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?'

function Get-JsonLocation([int]$Pos) {
    if ($Pos -gt $script:JT.Length) { $Pos = $script:JT.Length }
    $before = $script:JT.Substring(0, $Pos)
    $line = ([regex]::Matches($before, "`n")).Count + 1
    $col = $Pos - $before.LastIndexOf("`n")
    return "line $line, column $col"
}
function Stop-JsonRead([string]$Code, [string]$Message) {
    $ex = New-Object System.FormatException ($Message + ' (' + (Get-JsonLocation $script:JP) + ')')
    $ex.Data['Code'] = $Code
    throw $ex
}
function Test-JsonEnd { return ($script:JP -ge $script:JT.Length) }
function Skip-JsonSpace {
    while ($script:JP -lt $script:JT.Length) {
        $c = $script:JT[$script:JP]
        if ($c -eq ' ' -or $c -eq "`t" -or $c -eq "`r" -or $c -eq "`n") { $script:JP++ } else { break }
    }
}
function Read-JsonString {
    $script:JP++
    $sb = New-Object System.Text.StringBuilder
    while ($true) {
        if (Test-JsonEnd) { Stop-JsonRead 'JSON_INVALID' 'Unterminated string (missing closing ")' }
        $ch = $script:JT[$script:JP]
        if ($ch -eq '"') { $script:JP++; return $sb.ToString() }
        if ([int]$ch -lt 32) { Stop-JsonRead 'JSON_INVALID' 'Line break or control character inside a string (missing closing " ?)' }
        if ($ch -eq '\') {
            if ($script:JP + 1 -ge $script:JT.Length) { Stop-JsonRead 'JSON_INVALID' 'Unterminated string (missing closing ")' }
            $e = [string]$script:JT[$script:JP + 1]
            switch -CaseSensitive ($e) {
                '"' { [void]$sb.Append('"') }
                '\' { [void]$sb.Append('\') }
                '/' { [void]$sb.Append('/') }
                'b' { [void]$sb.Append([char]8) }
                'f' { [void]$sb.Append([char]12) }
                'n' { [void]$sb.Append("`n") }
                'r' { [void]$sb.Append("`r") }
                't' { [void]$sb.Append("`t") }
                'u' {
                    $hex = ''
                    if ($script:JP + 6 -le $script:JT.Length) { $hex = $script:JT.Substring($script:JP + 2, 4) }
                    if ($hex -notmatch '^[0-9a-fA-F]{4}$') { Stop-JsonRead 'JSON_ESCAPE' 'Invalid \u escape inside a string. In JSON a single backslash must be written as \\ (or use / in Windows paths)' }
                    [void]$sb.Append([char][Convert]::ToInt32($hex, 16))
                    $script:JP += 4
                }
                default { Stop-JsonRead 'JSON_ESCAPE' ("Invalid escape '\" + $e + "' inside a string. In JSON a single backslash must be written as \\ (or use / in Windows paths)") }
            }
            $script:JP += 2
            continue
        }
        [void]$sb.Append($ch)
        $script:JP++
    }
}
function Read-JsonObject([string]$Path) {
    $d = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    $script:JP++
    Skip-JsonSpace
    if (-not (Test-JsonEnd) -and $script:JT[$script:JP] -eq '}') { $script:JP++; return , $d }
    while ($true) {
        Skip-JsonSpace
        if (Test-JsonEnd) { Stop-JsonRead 'JSON_INVALID' 'Unexpected end of file inside an object (missing } ?)' }
        $c = [string]$script:JT[$script:JP]
        if ($c -eq '/') { Stop-JsonRead 'JSON_COMMENT' 'Comments (// or /* */) are not allowed in JSON' }
        if ($c -ne '"') { Stop-JsonRead 'JSON_INVALID' 'Expected a key in double quotes' }
        $keyPos = $script:JP
        $k = Read-JsonString
        Skip-JsonSpace
        if ((Test-JsonEnd) -or $script:JT[$script:JP] -ne ':') { Stop-JsonRead 'JSON_INVALID' 'Expected : after a key' }
        $script:JP++
        if ($Path) { $child = "$Path.$k" } else { $child = $k }
        $v = Read-JsonValue $child
        if ($d.Contains($k)) { [void]$script:JDup.Add([pscustomobject]@{ Key = $child; Where = (Get-JsonLocation $keyPos) }) }
        $d[$k] = $v
        Skip-JsonSpace
        if (Test-JsonEnd) { Stop-JsonRead 'JSON_INVALID' 'Unexpected end of file inside an object (missing } ?)' }
        $c = [string]$script:JT[$script:JP]
        if ($c -eq ',') {
            $script:JP++
            Skip-JsonSpace
            if (-not (Test-JsonEnd) -and $script:JT[$script:JP] -eq '}') { Stop-JsonRead 'JSON_TRAILING_COMMA' 'Trailing comma before }' }
            continue
        }
        if ($c -eq '}') { $script:JP++; return , $d }
        if ($c -eq '"') { Stop-JsonRead 'JSON_INVALID' 'Missing comma between two entries' }
        if ($c -eq '/') { Stop-JsonRead 'JSON_COMMENT' 'Comments (// or /* */) are not allowed in JSON' }
        Stop-JsonRead 'JSON_INVALID' 'Expected , or }'
    }
}
function Read-JsonArray([string]$Path) {
    $list = New-Object System.Collections.ArrayList
    $script:JP++
    Skip-JsonSpace
    if (-not (Test-JsonEnd) -and $script:JT[$script:JP] -eq ']') { $script:JP++; return , $list }
    $i = 0
    while ($true) {
        $v = Read-JsonValue ('{0}[{1}]' -f $Path, $i)
        [void]$list.Add($v)
        Skip-JsonSpace
        if (Test-JsonEnd) { Stop-JsonRead 'JSON_INVALID' 'Unexpected end of file inside a list (missing ] ?)' }
        $c = [string]$script:JT[$script:JP]
        if ($c -eq ',') {
            $script:JP++
            Skip-JsonSpace
            if (-not (Test-JsonEnd) -and $script:JT[$script:JP] -eq ']') { Stop-JsonRead 'JSON_TRAILING_COMMA' 'Trailing comma before ]' }
            $i++
            continue
        }
        if ($c -eq ']') { $script:JP++; return , $list }
        if ($c -eq '/') { Stop-JsonRead 'JSON_COMMENT' 'Comments (// or /* */) are not allowed in JSON' }
        Stop-JsonRead 'JSON_INVALID' 'Expected , or ]'
    }
}
function Read-JsonValue([string]$Path) {
    Skip-JsonSpace
    if (Test-JsonEnd) { Stop-JsonRead 'JSON_INVALID' 'Unexpected end of file' }
    $c = [string]$script:JT[$script:JP]
    if ($c -eq '{') { $o = Read-JsonObject $Path; return , $o }
    if ($c -eq '[') { $a = Read-JsonArray $Path; return , $a }
    if ($c -eq '"') { return (Read-JsonString) }
    if ($c -eq '/') { Stop-JsonRead 'JSON_COMMENT' 'Comments (// or /* */) are not allowed in JSON' }
    if ($c -eq "'") { Stop-JsonRead 'JSON_INVALID' 'Strings must use double quotes, not single quotes' }
    foreach ($lit in 'true', 'false', 'null') {
        if ($script:JT.Length -ge $script:JP + $lit.Length -and $script:JT.Substring($script:JP, $lit.Length) -ceq $lit) {
            $script:JP += $lit.Length
            if ($lit -eq 'true') { return $true } elseif ($lit -eq 'false') { return $false } else { return $null }
        }
    }
    $m = $script:NumRx.Match($script:JT, $script:JP)
    if ($m.Success -and $m.Length -gt 0) {
        $script:JP += $m.Length
        return [double]::Parse($m.Value, [Globalization.CultureInfo]::InvariantCulture)
    }
    Stop-JsonRead 'JSON_INVALID' "Unexpected character '$c'"
}
function Read-StrictJson([string]$Text) {
    $script:JT = $Text.TrimStart([char]0xFEFF)
    $script:JP = 0
    $script:JDup = New-Object System.Collections.ArrayList
    Skip-JsonSpace
    if (Test-JsonEnd) { Stop-JsonRead 'JSON_INVALID' 'The file is empty. An empty settings file should contain {}' }
    $v = Read-JsonValue ''
    Skip-JsonSpace
    if (-not (Test-JsonEnd)) {
        if ($script:JT[$script:JP] -eq '/') { Stop-JsonRead 'JSON_COMMENT' 'Comments (// or /* */) are not allowed in JSON' }
        Stop-JsonRead 'JSON_INVALID' 'Extra text after the end of the JSON (an extra } or a missing { ?)'
    }
    return , $v
}
# ---------------- end of JSON reader ----------------

$script:Findings = New-Object System.Collections.ArrayList
function Add-Finding([string]$Severity, [string]$Id, [string]$File, [string]$Where, [string]$Message, [string]$Fix) {
    [void]$script:Findings.Add([pscustomobject]@{
            Severity = $Severity; Id = $Id; File = $File; Where = $Where; Message = $Message; Fix = $Fix
        })
}

# Event names from the Claude Code hooks reference (code.claude.com/docs/en/hooks), checked 2026-12-15.
$KnownEvents = @(
    'SessionStart', 'Setup', 'UserPromptSubmit', 'UserPromptExpansion', 'PreSkillShellCommand', 'PreToolUse',
    'PermissionRequest', 'PermissionDenied', 'PostToolUse', 'PostToolUseFailure', 'PostToolBatch', 'Notification',
    'MessageDisplay', 'SubagentStart', 'SubagentStop', 'TaskCreated', 'TaskCompleted', 'Stop', 'StopFailure',
    'Interrupt', 'TeammateIdle', 'InstructionsLoaded', 'ConfigChange', 'CwdChanged', 'DirectoryAdded', 'FileChanged',
    'WorktreeCreate', 'WorktreeRemove', 'PreCompact', 'PostCompact', 'PreModelSwitch', 'PostModelSwitch',
    'Elicitation', 'ElicitationResult', 'SessionEnd'
)

if ($AssumePwshMissing) { $PwshAvailable = $false }
else { $PwshAvailable = [bool](Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue) }

function Get-PersistentExecutionPolicy {
    # The effective policy for a NEW PowerShell process (ignores the Process scope of this run).
    if ($AssumeExecutionPolicy) { return $AssumeExecutionPolicy }
    $list = Get-ExecutionPolicy -List
    foreach ($scope in 'MachinePolicy', 'UserPolicy', 'CurrentUser', 'LocalMachine') {
        $row = $list | Where-Object { "$($_.Scope)" -eq $scope }
        if ($row -and "$($row.ExecutionPolicy)" -ne 'Undefined') { return "$($row.ExecutionPolicy)" }
    }
    return 'Restricted'
}

function Split-ShellWords([string]$Cmd) {
    $words = New-Object System.Collections.ArrayList
    $cur = New-Object System.Text.StringBuilder
    $inQ = $null; $quoted = $false; $bs = $false; $started = $false
    foreach ($ch in $Cmd.ToCharArray()) {
        if ($null -ne $inQ) {
            if ($ch -eq $inQ) { $inQ = $null } else { [void]$cur.Append($ch) }
            continue
        }
        if ($ch -eq '"' -or $ch -eq "'") { $inQ = $ch; $quoted = $true; $started = $true; continue }
        if ($ch -eq ' ' -or $ch -eq "`t") {
            if ($started) { [void]$words.Add([pscustomobject]@{ Text = $cur.ToString(); Quoted = $quoted; UnquotedBackslash = $bs }) }
            $cur = New-Object System.Text.StringBuilder; $quoted = $false; $bs = $false; $started = $false
            continue
        }
        if ($ch -eq '\') { $bs = $true }
        [void]$cur.Append($ch); $started = $true
    }
    if ($started) { [void]$words.Add([pscustomobject]@{ Text = $cur.ToString(); Quoted = $quoted; UnquotedBackslash = $bs }) }
    return , $words
}

function Resolve-HookPath([string]$Text) {
    $p = $Text
    $proj = $ProjectDir
    $homeDir = $UserHome
    $p = [regex]::Replace($p, '\$\{CLAUDE_PROJECT_DIR\}|\$env:CLAUDE_PROJECT_DIR\b|\$CLAUDE_PROJECT_DIR\b|%CLAUDE_PROJECT_DIR%', { param($m) $proj })
    $p = [regex]::Replace($p, '^~(?=[\\/])|\$\{HOME\}|\$HOME\b|\$env:USERPROFILE\b|%USERPROFILE%', { param($m) $homeDir })
    $p = [regex]::Replace($p, '^/([a-zA-Z])/', { param($m) $m.Groups[1].Value + ':/' })
    if ($p -match '\$\{?[A-Za-z_]|%[A-Za-z_]+%') { return $null }   # another variable we cannot resolve
    return $p
}
function Test-RootedPath([string]$p) { return ($p -match '^[A-Za-z]:[\\/]' -or $p -match '^\\\\' -or $p -match '^/') }

function Test-HookCommand($Handler, [string]$File, [string]$Where) {
    $cmd = [string]$Handler['command']
    $hasArgs = $Handler.Contains('args') -and $Handler['args'] -is [System.Collections.IList]
    $shell = $null
    if ($Handler.Contains('shell')) { $shell = $Handler['shell'] }

    if ($null -ne $shell -and -not ($shell -ceq 'bash' -or $shell -ceq 'powershell')) {
        Add-Finding 'ERROR' 'INVALID_SHELL' $File $Where ("""shell"": ""$shell"" is not an allowed value. The hooks reference lists only ""bash"" and ""powershell"".") 'Use "shell": "powershell" (or remove the key). If you need PowerShell 7 specifically, call pwsh inside the command instead.'
        $shell = $null
    }

    $allText = @($cmd)
    if ($hasArgs) { $allText += @($Handler['args'] | ForEach-Object { [string]$_ }) }
    foreach ($t in $allText) {
        if ($t -match '[\x00-\x1F]') {
            Add-Finding 'ERROR' 'CONTROL_CHAR' $File $Where 'The command contains a tab, line break or other control character. In JSON, "\t", "\r", "\n", "\b" and "\f" are escapes, so a path such as "C:\tools\run.ps1" turns into a tab and "ools".' 'Write each backslash as \\ ("C:\\tools\\run.ps1") or use forward slashes ("C:/tools/run.ps1").'
            return
        }
    }

    if ($hasArgs) {
        $words = New-Object System.Collections.ArrayList
        [void]$words.Add([pscustomobject]@{ Text = $cmd; Quoted = $true; UnquotedBackslash = $false })
        foreach ($a in $Handler['args']) { [void]$words.Add([pscustomobject]@{ Text = [string]$a; Quoted = $true; UnquotedBackslash = $false }) }
        $mode = 'exec'
    }
    else {
        $words = Split-ShellWords $cmd
        if ($shell) { $mode = $shell } else { $mode = 'default' }
    }
    if ($words.Count -eq 0) { return }

    $first = 0
    while ($first -lt $words.Count -and ($words[$first].Text -eq '&' -or $words[$first].Text -eq '.')) { $first++ }
    if ($first -ge $words.Count) { return }
    $exeText = $words[$first].Text
    $exeName = ($exeText -split '[\\/]')[-1]
    $isPowerShell = $exeName -imatch '^(powershell|pwsh)(\.exe)?$'

    if ($exeName -imatch '^pwsh(\.exe)?$' -and -not $PwshAvailable) {
        Add-Finding 'ERROR' 'PWSH_MISSING' $File $Where 'The command calls pwsh (PowerShell 7), but pwsh was not found on this PC. Windows only includes powershell (Windows PowerShell 5.1).' 'Change pwsh to powershell, or install PowerShell 7.'
    }

    if ($mode -eq 'exec' -and $exeName -imatch '\.(cmd|bat)$') {
        Add-Finding 'ERROR' 'EXEC_SHIM' $File $Where 'With "args" (exec form) the command is started without a shell, and .cmd/.bat files cannot be started that way on Windows.' 'Point "command" at a real .exe (for example node.exe plus the script in "args"), or remove "args" and write it as one command string.'
    }

    # Paths in the command
    for ($i = 0; $i -lt $words.Count; $i++) {
        $t = $words[$i].Text
        if ($t -match '^-' -or $t -match '://' -or $t -eq '') { continue }
        $afterFile = ($i -gt 0 -and $words[$i - 1].Text -imatch '^-(File|f)$')
        $hasSep = $t -match '[\\/]'
        $hasExt = $t -imatch '\.(ps1|sh|bash|py|js|mjs|cjs|ts|rb|cmd|bat|exe)$'
        if ($i -eq $first -and -not $hasSep) { continue }      # a program name looked up on PATH
        if (-not ($afterFile -or ($hasSep -and $hasExt))) { continue }
        $resolved = Resolve-HookPath $t
        if ($null -eq $resolved) { continue }
        if (-not (Test-RootedPath $resolved)) {
            Add-Finding 'WARN' 'RELATIVE_PATH' $File $Where ("Relative path: $t. It is looked up from the folder the hook process starts in, which is not always your project root.") 'Use an absolute path, or start it with ${CLAUDE_PROJECT_DIR} (wrap it in double quotes in shell form).'
            continue
        }
        if ($resolved -match '^/') { continue }               # Git Bash path such as /usr/bin; not checked
        $exists = $false
        try { $exists = Test-Path -LiteralPath $resolved } catch { $exists = $false }
        if (-not $exists) {
            Add-Finding 'ERROR' 'MISSING_SCRIPT' $File $Where ("This path does not exist: $resolved") 'Fix the path or create the script. ${CLAUDE_PROJECT_DIR} means the folder the session started in.'
        }
    }

    # .ps1 handling
    $ps1Words = @($words | Where-Object { $_.Text -imatch '\.ps1$' })
    if ($ps1Words.Count -gt 0) {
        $exeIsPs1 = $exeText -imatch '\.ps1$'
        if ($isPowerShell) {
            $hasPolicyArg = @($words | Where-Object { $_.Text -imatch '^-(ExecutionPolicy|ExecutionP\w*|ep|ex|exec)$' }).Count -gt 0
            if (-not $hasPolicyArg) { Add-PolicyFinding $File $Where $ps1Words }
        }
        elseif ($exeIsPs1) {
            if ($mode -eq 'powershell') { Add-PolicyFinding $File $Where $ps1Words }
            elseif ($mode -eq 'exec') {
                Add-Finding 'ERROR' 'PS1_NOT_VIA_POWERSHELL' $File $Where 'Exec form ("args") needs a real .exe as the command; a .ps1 file cannot be started directly.' 'Use "command": "powershell.exe" with "args": ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "<path to .ps1>"].'
            }
            else {
                Add-Finding 'ERROR' 'PS1_NOT_VIA_POWERSHELL' $File $Where 'The command starts a .ps1 file directly. Hook commands run in Git Bash by default on Windows (when Git Bash is installed), and Git Bash cannot run a .ps1 file.' 'Prefix it: powershell -NoProfile -ExecutionPolicy Bypass -File "<path to .ps1>", or add "shell": "powershell".'
            }
        }
    }

    if ($mode -eq 'default' -or $mode -eq 'bash') {
        $bad = @($words | Where-Object { $_.UnquotedBackslash })
        if ($bad.Count -gt 0) {
            Add-Finding 'WARN' 'BASH_BACKSLASH' $File $Where ("Unquoted backslashes: " + (($bad | ForEach-Object { $_.Text }) -join ' ') + ". Hook commands run in Git Bash by default on Windows (when it is installed), and bash removes unquoted backslashes, so C:\Users\you\x.ps1 becomes C:Usersyoux.ps1.") 'Use forward slashes (C:/Users/you/x.ps1), put the path in escaped double quotes, or add "shell": "powershell".'
        }
    }
}

function Add-PolicyFinding([string]$File, [string]$Where, $Ps1Words) {
    $policy = Get-PersistentExecutionPolicy
    $blocked = @('Restricted', 'AllSigned', 'Undefined') -contains $policy
    $downloaded = $false
    foreach ($w in $Ps1Words) {
        $rp = Resolve-HookPath $w.Text
        if ($rp -and (Test-RootedPath $rp) -and $rp -notmatch '^/') {
            try { if (Get-Item -LiteralPath $rp -Stream Zone.Identifier -ErrorAction SilentlyContinue) { $downloaded = $true } } catch { }
        }
    }
    if ($policy -eq 'RemoteSigned' -and $downloaded) { $blocked = $true }
    if ($blocked) { $sev = 'ERROR' } else { $sev = 'WARN' }
    $msg = "A .ps1 is started without -ExecutionPolicy. The execution policy for new PowerShell windows on this PC is '$policy'."
    if ($blocked) { $msg += ' With this policy the script is blocked.' } else { $msg += ' It may work here but fail on another PC.' }
    if ($downloaded) { $msg += ' The script is marked as downloaded from the internet.' }
    Add-Finding $sev 'EXECUTION_POLICY' $File $Where $msg 'Add -ExecutionPolicy Bypass for this one call: powershell -NoProfile -ExecutionPolicy Bypass -File "<path>". This does not change the policy for the rest of the PC.'
}

# ---------------- which files ----------------
$targets = New-Object System.Collections.ArrayList
if ($SettingsPath) {
    foreach ($p in $SettingsPath) { [void]$targets.Add([pscustomobject]@{ Scope = 'given'; Path = $p }) }
}
else {
    $userDir = $null
    if ($UserHome) { $userDir = Join-Path $UserHome '.claude' }
    if (-not $PSBoundParameters.ContainsKey('UserHome') -and $env:CLAUDE_CONFIG_DIR) { $userDir = $env:CLAUDE_CONFIG_DIR }
    if ($userDir) { [void]$targets.Add([pscustomobject]@{ Scope = 'user'; Path = (Join-Path $userDir 'settings.json') }) }
    [void]$targets.Add([pscustomobject]@{ Scope = 'project'; Path = (Join-Path $ProjectDir '.claude\settings.json') })
    [void]$targets.Add([pscustomobject]@{ Scope = 'local'; Path = (Join-Path $ProjectDir '.claude\settings.local.json') })
}

$checked = 0; $hookCount = 0
foreach ($t in $targets) {
    if (-not (Test-Path -LiteralPath $t.Path -PathType Leaf)) { continue }
    $checked++
    $file = $t.Path
    $text = [System.IO.File]::ReadAllText($file)
    try { $data = Read-StrictJson $text }
    catch {
        $code = $_.Exception.Data['Code']
        if (-not $code) { $code = 'JSON_INVALID' }
        $fix = 'Fix the JSON at that position. Claude Code does not load a settings file that is not valid JSON, so none of its hooks run.'
        if ($code -eq 'JSON_ESCAPE') { $fix = 'Write each backslash in a path as \\ (C:\\Users\\you\\hook.ps1) or use forward slashes (C:/Users/you/hook.ps1). Until then, Claude Code does not load this file, so none of its hooks run.' }
        Add-Finding 'ERROR' $code $file '' $_.Exception.Message $fix
        continue
    }
    if ($data -isnot [System.Collections.IDictionary]) {
        Add-Finding 'ERROR' 'JSON_INVALID' $file '' 'The top level of a settings file must be an object: { ... }' 'Wrap the content in { }.'
        continue
    }
    if (-not $data.Contains('hooks')) { continue }
    $hooks = $data['hooks']
    if ($hooks -isnot [System.Collections.IDictionary]) {
        Add-Finding 'ERROR' 'BAD_STRUCTURE' $file 'hooks' '"hooks" must be an object whose keys are event names.' 'Shape: "hooks": { "PreToolUse": [ { "matcher": "Bash", "hooks": [ { "type": "command", "command": "..." } ] } ] }'
        continue
    }
    foreach ($ev in @($hooks.Keys)) {
        $evWhere = "hooks.$ev"
        if ($KnownEvents -cnotcontains $ev) {
            $near = @($KnownEvents | Where-Object { $_ -ieq $ev })
            $msg = "Unknown hook event name '$ev'. Event names are case-sensitive; Claude Code skips hooks under an unknown event."
            if ($near.Count -gt 0) { $msg += " Did you mean '$($near[0])'?" }
            Add-Finding 'ERROR' 'UNKNOWN_EVENT' $file $evWhere $msg 'Rename the key to the exact event name from the hooks reference.'
            continue
        }
        $groups = $hooks[$ev]
        if ($groups -isnot [System.Collections.IList]) {
            Add-Finding 'ERROR' 'BAD_STRUCTURE' $file $evWhere "The value of $ev must be a list: [ { ""matcher"": ..., ""hooks"": [ ... ] } ]" 'Wrap it in [ ] and put the handlers inside a "hooks" list.'
            continue
        }
        for ($g = 0; $g -lt $groups.Count; $g++) {
            $grp = $groups[$g]
            $gWhere = '{0}[{1}]' -f $evWhere, $g
            if ($grp -isnot [System.Collections.IDictionary]) {
                Add-Finding 'ERROR' 'BAD_STRUCTURE' $file $gWhere 'Each entry must be an object with a "hooks" list.' 'Shape: { "matcher": "Bash", "hooks": [ { "type": "command", "command": "..." } ] }'
                continue
            }
            if (-not $grp.Contains('hooks') -or $grp['hooks'] -isnot [System.Collections.IList]) {
                $msg = 'This entry has no "hooks" list.'
                if ($grp.Contains('command') -or $grp.Contains('type')) { $msg = 'The handler ("type"/"command") is placed directly in the matcher entry. It must be inside a "hooks" list.' }
                Add-Finding 'ERROR' 'BAD_STRUCTURE' $file $gWhere $msg 'Shape: { "matcher": "Bash", "hooks": [ { "type": "command", "command": "..." } ] }'
                continue
            }
            $handlers = $grp['hooks']
            for ($h = 0; $h -lt $handlers.Count; $h++) {
                $hd = $handlers[$h]
                $hWhere = '{0}.hooks[{1}]' -f $gWhere, $h
                if ($hd -isnot [System.Collections.IDictionary]) { continue }
                if ($hd.Contains('type') -and $hd['type'] -eq 'command' -and $hd.Contains('command')) {
                    $hookCount++
                    Test-HookCommand $hd $file $hWhere
                }
            }
        }
    }
}

if ($PassThru) { return $script:Findings }

Write-Host ''
Write-Host 'hook-not-firing-check (read-only: nothing was changed, nothing was run, nothing was sent)'
foreach ($t in $targets) {
    if (Test-Path -LiteralPath $t.Path -PathType Leaf) { $st = 'found' } else { $st = 'not found' }
    Write-Host ("  {0,-8} {1}  [{2}]" -f $t.Scope, $t.Path, $st)
}
Write-Host ''
if ($script:Findings.Count -eq 0) {
    Write-Host "No problems found in $hookCount command hook(s) in $checked file(s)." -ForegroundColor Green
}
else {
    foreach ($f in $script:Findings) {
        $color = 'Yellow'; if ($f.Severity -eq 'ERROR') { $color = 'Red' }
        $loc = Split-Path -Leaf $f.File
        if ($f.Where) { $loc = "$loc > $($f.Where)" }
        Write-Host ("[{0}] {1}  {2}" -f $f.Severity, $f.Id, $loc) -ForegroundColor $color
        Write-Host ("    {0}" -f $f.Message)
        Write-Host ("    Fix: {0}" -f $f.Fix)
        Write-Host ("    File: {0}" -f $f.File)
        Write-Host ''
    }
    Write-Host ("{0} finding(s) in {1} file(s), {2} command hook(s) checked." -f $script:Findings.Count, $checked, $hookCount)
}
