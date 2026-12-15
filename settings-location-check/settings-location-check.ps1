<#
.SYNOPSIS
  Shows which Claude Code settings.json files are read, which are in the wrong place, which are broken,
  and which keys are set in more than one file.

.DESCRIPTION
  Read-only. This script reads files and lists folders. It never changes a file, never runs a command,
  and never sends anything off this PC.

  The three files Claude Code reads on your machine (code.claude.com/docs/en/settings):
    User           %USERPROFILE%\.claude\settings.json   (or %CLAUDE_CONFIG_DIR%\settings.json)
    Shared project <project>\.claude\settings.json
    Project local  <project>\.claude\settings.local.json
  Precedence, highest first: (managed) > (--settings) > project local > shared project > user.
  Managed settings are not checked by this script.

  Checks:
    JSON_INVALID, JSON_TRAILING_COMMA, JSON_COMMENT, JSON_ESCAPE   the file is not strict JSON
    DUPLICATE_KEY      the same key appears twice in one object
    MISPLACED          a settings file in a place or under a name Claude Code does not read
    WRONG_FILE         settings keys (hooks, permissions) put in .claude.json instead of settings.json
    SUBDIR_START       the project settings are at the repository root, but you start Claude Code in a subfolder
    OVERRIDDEN         the same key is set in several files with different values (shows which one wins)
    IGNORED_IN_SCOPE   permissions.defaultMode "auto"/"bypassPermissions" in a project or local file

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\settings-location-check.ps1 -ProjectDir C:\Users\you\my-project
#>
[CmdletBinding()]
param(
    # The folder you start Claude Code in.
    [string]$ProjectDir = (Get-Location).Path,
    # Your home folder. Defaults to %USERPROFILE%.
    [string]$UserHome = $env:USERPROFILE,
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
function Get-FullPath([string]$p) { return [System.IO.Path]::GetFullPath($p).TrimEnd('\') }

$ProjectDir = Get-FullPath $ProjectDir
$userDir = $null
if ($UserHome) { $UserHome = Get-FullPath $UserHome; $userDir = Join-Path $UserHome '.claude' }
$usingConfigDir = $false
if (-not $PSBoundParameters.ContainsKey('UserHome') -and $env:CLAUDE_CONFIG_DIR) { $userDir = Get-FullPath $env:CLAUDE_CONFIG_DIR; $usingConfigDir = $true }

$scopes = New-Object System.Collections.ArrayList
if ($userDir) { [void]$scopes.Add([pscustomobject]@{ Scope = 'user'; Rank = 1; Path = (Join-Path $userDir 'settings.json'); Status = ''; Data = $null }) }
[void]$scopes.Add([pscustomobject]@{ Scope = 'project'; Rank = 2; Path = (Join-Path $ProjectDir '.claude\settings.json'); Status = ''; Data = $null })
[void]$scopes.Add([pscustomobject]@{ Scope = 'local'; Rank = 3; Path = (Join-Path $ProjectDir '.claude\settings.local.json'); Status = ''; Data = $null })
$realPaths = @($scopes | ForEach-Object { $_.Path.ToLowerInvariant() })

# ---------------- 1. read the three files ----------------
foreach ($s in $scopes) {
    if (-not (Test-Path -LiteralPath $s.Path -PathType Leaf)) { $s.Status = 'not found'; continue }
    $text = [System.IO.File]::ReadAllText($s.Path)
    try { $data = Read-StrictJson $text }
    catch {
        $code = $_.Exception.Data['Code']; if (-not $code) { $code = 'JSON_INVALID' }
        $fix = 'Fix the JSON at that position. Settings files are strict JSON: no comments, no trailing commas, double quotes only.'
        if ($code -eq 'JSON_TRAILING_COMMA') { $fix = 'Remove the comma after the last entry.' }
        if ($code -eq 'JSON_COMMENT') { $fix = 'Remove the comment. JSON has no comments; if you need a note, keep it in a separate file.' }
        if ($code -eq 'JSON_ESCAPE') { $fix = 'Write each backslash as \\ or use forward slashes in Windows paths.' }
        Add-Finding 'ERROR' $code $s.Path '' ($_.Exception.Message + '. Claude Code does not load this file (it shows a Settings Error at start, or skips it in -p runs).') $fix
        $s.Status = 'BROKEN'
        continue
    }
    if ($data -isnot [System.Collections.IDictionary]) {
        Add-Finding 'ERROR' 'JSON_INVALID' $s.Path '' 'The top level of a settings file must be an object: { ... }' 'Wrap the content in { }.'
        $s.Status = 'BROKEN'; continue
    }
    foreach ($d in $script:JDup) {
        Add-Finding 'WARN' 'DUPLICATE_KEY' $s.Path $d.Key ("The key '$($d.Key)' appears more than once ($($d.Where)). JSON readers such as JavaScript's keep only the last one, so the earlier value is silently lost.") 'Keep one copy of the key and merge the values into it.'
    }
    $s.Data = $data
    $s.Status = 'found'
}

# ---------------- 2. files in the wrong place ----------------
function Get-Expected([string]$Name, [string]$Base) {
    if ($Name -imatch 'local') { return (Join-Path $Base '.claude\settings.local.json') }
    return (Join-Path $Base '.claude\settings.json')
}
$seen = @{}
function Add-Misplaced([string]$Path, [string]$Expected, [string]$Why, [string]$Severity = 'WARN') {
    $key = $Path.ToLowerInvariant()
    if ($seen.ContainsKey($key) -or $realPaths -contains $key) { return }
    $seen[$key] = $true
    Add-Finding $Severity 'MISPLACED' $Path '' ("Claude Code does not read this file. $Why") ("If it holds settings you want, move or rename it to: $Expected")
}
$bases = @()
if ($UserHome) { $bases += [pscustomobject]@{ Base = $UserHome; ClaudeDir = $userDir; Kind = 'home' } }
if (-not $UserHome -or $ProjectDir.ToLowerInvariant() -ne $UserHome.ToLowerInvariant()) {
    $bases += [pscustomobject]@{ Base = $ProjectDir; ClaudeDir = (Join-Path $ProjectDir '.claude'); Kind = 'project' }
}
foreach ($b in $bases) {
    foreach ($n in 'settings.json', 'settings.local.json') {
        $p = Join-Path $b.Base $n
        if (Test-Path -LiteralPath $p -PathType Leaf) { Add-Misplaced $p (Get-Expected $n $b.Base) 'Settings files go inside a folder named .claude, not next to it.' }
    }
    foreach ($n in 'settings.json', 'settings.local.json') {
        $p = Join-Path (Join-Path $b.Base 'claude') $n
        if (Test-Path -LiteralPath $p -PathType Leaf) { Add-Misplaced $p (Get-Expected $n $b.Base) 'The folder must be named .claude (with a leading dot), not claude.' }
    }
    if ($b.ClaudeDir -and (Test-Path -LiteralPath $b.ClaudeDir -PathType Container)) {
        foreach ($f in @(Get-ChildItem -LiteralPath $b.ClaudeDir -File -Force -ErrorAction SilentlyContinue)) {
            $n = $f.Name
            if ($n -ieq 'settings.json') { continue }
            if ($n -ieq 'settings.local.json') {
                if ($b.Kind -eq 'home' -and $ProjectDir.ToLowerInvariant() -ne $UserHome.ToLowerInvariant()) {
                    Add-Misplaced $f.FullName (Join-Path $ProjectDir '.claude\settings.local.json') 'settings.local.json in your home .claude folder is only read when you start Claude Code in your home folder itself.' 'INFO'
                }
                continue
            }
            if ($n -notmatch '(?i)^(settings?|local[._-]?settings)[._-]') { continue }
            if ($n -match '(?i)\.(bak|old|orig|backup)$|\.(bak|old|orig|backup)\.|\.json\.\d|corrupted') {
                Add-Misplaced $f.FullName (Get-Expected $n (Split-Path -Parent $b.ClaudeDir)) 'It looks like a backup copy, which is fine to keep.' 'INFO'
                continue
            }
            $why = 'Only the exact names settings.json and settings.local.json are read.'
            if ($n -imatch '\.txt$') { $why += ' Windows Notepad often adds .txt, and Explorer hides it when "File name extensions" is off.' }
            Add-Misplaced $f.FullName (Get-Expected $n (Split-Path -Parent $b.ClaudeDir)) $why
        }
    }
}

# ---------------- 3. settings put in .claude.json ----------------
$cjCandidates = @()
if ($UserHome) { $cjCandidates += (Join-Path $UserHome '.claude.json') }
if (-not $UserHome -or $ProjectDir.ToLowerInvariant() -ne $UserHome.ToLowerInvariant()) { $cjCandidates += (Join-Path $ProjectDir '.claude.json') }
foreach ($cj in $cjCandidates) {
    if (-not (Test-Path -LiteralPath $cj -PathType Leaf)) { continue }
    try { $cjData = Read-StrictJson ([System.IO.File]::ReadAllText($cj)) } catch { continue }
    if ($cjData -isnot [System.Collections.IDictionary]) { continue }
    $hit = @('hooks', 'permissions' | Where-Object { $cjData.Contains($_) })
    if ($hit.Count -gt 0) {
        Add-Finding 'WARN' 'WRONG_FILE' $cj '' ("This file has the top-level key(s) " + ($hit -join ', ') + ". .claude.json is Claude Code's own state file (account, MCP servers, trust); hooks and permission rules belong in a settings.json file.") ('Move those keys to ' + (Get-Expected 'settings.json' (Split-Path -Parent $cj)) + ' (or .claude\settings.json in your project).')
    }
}

# ---------------- 4. started in a subfolder of the repository ----------------
if (-not (Test-Path -LiteralPath (Join-Path $ProjectDir '.git'))) {
    $p = (Get-Item -LiteralPath $ProjectDir -ErrorAction SilentlyContinue)
    $root = $null
    if ($p) { $p = $p.Parent }
    while ($p) {
        $pf = $p.FullName.TrimEnd('\').ToLowerInvariant()
        if ($UserHome -and $pf -eq $UserHome.ToLowerInvariant()) { break }
        if ($env:USERPROFILE -and $pf -eq $env:USERPROFILE.TrimEnd('\').ToLowerInvariant()) { break }
        if (Test-Path -LiteralPath (Join-Path $p.FullName '.git')) { $root = $p.FullName; break }
        $p = $p.Parent
    }
    if ($root) {
        $rootShared = Join-Path $root '.claude\settings.json'
        if ((Test-Path -LiteralPath $rootShared -PathType Leaf) -and -not (Test-Path -LiteralPath (Join-Path $ProjectDir '.claude\settings.json') -PathType Leaf)) {
            Add-Finding 'WARN' 'SUBDIR_START' $rootShared '' ("The shared project settings are at the repository root ($root), but this check runs for a subfolder ($ProjectDir). Claude Code reads .claude\settings.json from the folder the session starts in, so this file is not used when you start there.") "Start Claude Code in $root."
        }
    }
}

# ---------------- 5. the same key in several files ----------------
function Add-Leaves($Obj, [string]$Prefix, $Acc) {
    foreach ($k in @($Obj.Keys)) {
        if ($Prefix) { $p = "$Prefix.$k" } else { $p = $k }
        if ($p -eq 'hooks' -or $p -eq '$schema') { continue }
        $v = $Obj[$k]
        if ($v -is [System.Collections.IDictionary]) { Add-Leaves $v $p $Acc }
        elseif ($v -is [System.Collections.IList]) { continue }   # lists are merged across files
        else { $Acc[$p] = $v }
    }
}
$leaves = @{}
foreach ($s in $scopes) {
    if ($null -eq $s.Data) { continue }
    $acc = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    Add-Leaves $s.Data '' $acc
    $leaves[$s.Scope] = $acc
}
$allKeys = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
foreach ($acc in $leaves.Values) { foreach ($k in $acc.Keys) { [void]$allKeys.Add($k) } }
foreach ($k in $allKeys) {
    $hits = @($scopes | Where-Object { $leaves.ContainsKey($_.Scope) -and $leaves[$_.Scope].ContainsKey($k) })
    if ($hits.Count -lt 2) { continue }
    $vals = @($hits | ForEach-Object { "$($leaves[$_.Scope][$k])" + '|' + $(if ($null -eq $leaves[$_.Scope][$k]) { 'null' } else { $leaves[$_.Scope][$k].GetType().Name }) } | Select-Object -Unique)
    if ($vals.Count -lt 2) { continue }
    $winner = $hits | Sort-Object Rank -Descending | Select-Object -First 1
    $detail = ($hits | ForEach-Object { "$($_.Scope)=" + (ConvertTo-Json -InputObject $leaves[$_.Scope][$k] -Compress) }) -join ', '
    Add-Finding 'WARN' 'OVERRIDDEN' $winner.Path $k ("'$k' is set in several files with different values ($detail). The $($winner.Scope) value wins (order: local > project > user; managed settings and --settings sit above all three).") "If the other value is the one you want, remove '$k' from the $($winner.Scope) file or change it there."
}

# ---------------- 6. values a project/local file cannot set ----------------
foreach ($s in $scopes) {
    if ($null -eq $s.Data -or $s.Scope -eq 'user') { continue }
    $perm = $null
    if ($s.Data.Contains('permissions')) { $perm = $s.Data['permissions'] }
    if ($perm -is [System.Collections.IDictionary] -and $perm.Contains('defaultMode')) {
        $m = "$($perm['defaultMode'])"
        if ($m -ceq 'auto' -or $m -ceq 'bypassPermissions') {
            Add-Finding 'WARN' 'IGNORED_IN_SCOPE' $s.Path 'permissions.defaultMode' ("permissions.defaultMode ""$m"" does not take effect from a $($s.Scope) file (recent Claude Code versions).") 'This is by design, for safety (a cloned repository cannot switch off your permission prompts). Note: bypassPermissions skips every permission check. If you really need another mode, it belongs in your own user settings only.'
        }
    }
}

if ($PassThru) { return $script:Findings }

Write-Host ''
Write-Host 'settings-location-check (read-only: nothing was changed, nothing was run, nothing was sent)'
foreach ($s in $scopes) { Write-Host ("  {0,-8} {1}  [{2}]" -f $s.Scope, $s.Path, $s.Status) }
if ($usingConfigDir) { Write-Host '  (user folder taken from CLAUDE_CONFIG_DIR)' }
Write-Host '  managed  not checked'
Write-Host ''
$main = @($script:Findings | Where-Object { $_.Severity -ne 'INFO' })
foreach ($f in $script:Findings) {
    $color = 'Gray'
    if ($f.Severity -eq 'ERROR') { $color = 'Red' } elseif ($f.Severity -eq 'WARN') { $color = 'Yellow' }
    $loc = $f.File
    if ($f.Where) { $loc = "$loc > $($f.Where)" }
    Write-Host ("[{0}] {1}  {2}" -f $f.Severity, $f.Id, $loc) -ForegroundColor $color
    Write-Host ("    {0}" -f $f.Message)
    Write-Host ("    Fix: {0}" -f $f.Fix)
    Write-Host ''
}
if ($main.Count -eq 0) { Write-Host 'No problems found.' -ForegroundColor Green }
else { Write-Host ("{0} problem(s) found." -f $main.Count) }
