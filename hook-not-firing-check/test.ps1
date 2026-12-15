<#
  Runs hook-not-firing-check.ps1 against the broken samples and checks that each problem is found.
  The samples are copied to -WorkDir first; only that copy is read. Your real ~/.claude is not touched.

  powershell -NoProfile -ExecutionPolicy Bypass -File .\test.ps1
#>
param([string]$WorkDir = (Join-Path $env:TEMP 'hook-not-firing-check-test'))
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Join-Path $here 'hook-not-firing-check.ps1'
$marker = '.hook-not-firing-check-test'

if (Test-Path -LiteralPath $WorkDir) {
    if (-not (Test-Path -LiteralPath (Join-Path $WorkDir $marker))) { throw "WorkDir exists and was not created by this test: $WorkDir" }
    Remove-Item -LiteralPath $WorkDir -Recurse -Force
}
New-Item -ItemType Directory -Path $WorkDir | Out-Null
New-Item -ItemType File -Path (Join-Path $WorkDir $marker) | Out-Null
Copy-Item -Path (Join-Path $here 'samples\*') -Destination $WorkDir -Recurse -Force

$expect = [ordered]@{
    '01-invalid-escape.json'        = 'JSON_ESCAPE'
    '02-escape-became-tab.json'     = 'CONTROL_CHAR'
    '03-missing-script.json'        = 'MISSING_SCRIPT'
    '04-pwsh-not-installed.json'    = 'PWSH_MISSING'
    '05-shell-value-pwsh.json'      = 'INVALID_SHELL'
    '06-execution-policy.json'      = 'EXECUTION_POLICY'
    '07-ps1-run-by-git-bash.json'   = 'PS1_NOT_VIA_POWERSHELL'
    '08-relative-path.json'         = 'RELATIVE_PATH'
    '09-event-name-case.json'       = 'UNKNOWN_EVENT'
    '10-bash-eats-backslashes.json' = 'BASH_BACKSLASH'
    'good.json'                     = ''
}

$pass = 0; $fail = 0
foreach ($name in $expect.Keys) {
    $want = $expect[$name]
    $found = @(& $tool -SettingsPath (Join-Path $WorkDir $name) -ProjectDir (Join-Path $WorkDir 'project') -UserHome (Join-Path $WorkDir 'no-home') -AssumePwshMissing -AssumeExecutionPolicy Restricted -PassThru)
    $ids = @($found | ForEach-Object { $_.Id })
    if ($want -eq '') { $ok = ($found.Count -eq 0) } else { $ok = ($ids -contains $want) }
    if ($ok) { $pass++; $status = 'PASS' } else { $fail++; $status = 'FAIL' }
    if ($want -eq '') { $w = '(no findings)' } else { $w = $want }
    Write-Host ("{0}  {1,-32} expected {2,-24} got {3}" -f $status, $name, $w, (($ids | Select-Object -Unique) -join ', '))
}
Write-Host ''
Write-Host "$pass passed, $fail failed"
if ($fail -gt 0) { exit 1 } else { exit 0 }
