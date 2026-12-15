# hook-not-firing-check

Your Claude Code hook works on macOS or Linux, but on Windows nothing happens. This page lists the usual causes and how to fix each one by hand. A small read-only PowerShell script at the end can list which of them apply to your settings files.

Facts below were checked against the Claude Code docs (hooks reference and settings page on code.claude.com) on 2026-12-15. Claude Code changes often, so check the docs if something here does not match what you see.

## Fix it yourself (no tool needed)

### 1. A backslash in a JSON path is not escaped

Settings files are strict JSON. In JSON, `\` starts an escape, so a Windows path with single backslashes breaks the file:

```json
"command": "powershell -File C:\Users\you\.claude\hooks\guard.ps1"
```

`\U` is not a valid escape, so the file is not valid JSON and Claude Code does not load it; none of the hooks in that file run.

Fix: write each backslash twice, or use forward slashes (Windows accepts them):

```json
"command": "powershell -File C:/Users/you/.claude/hooks/guard.ps1"
```

### 2. The path silently turned into a tab or line break

Worse than case 1: `\t`, `\r`, `\n`, `\b` and `\f` *are* valid JSON escapes. `"C:\tools\run.ps1"` loads without any error, but the path becomes `C:<tab>ools<carriage return>un.ps1`.

Fix: same as above, `C:\\tools\\run.ps1` or `C:/tools/run.ps1`.

### 3. Git Bash ate your backslashes

On Windows, hook commands run in Git Bash when it is installed, and in PowerShell otherwise (the `shell` field can pin one). In bash an unquoted backslash is removed, so even a correctly escaped `C:\\Users\\you\\x.ps1` reaches the shell as `C:\Users\you\x.ps1` and bash turns it into `C:Usersyoux.ps1`.

Fix: use forward slashes, or add `"shell": "powershell"` to the hook.

### 4. The script path does not exist

A typo, a moved file, or `${CLAUDE_PROJECT_DIR}` pointing somewhere else than you think. `${CLAUDE_PROJECT_DIR}` is the folder the session started in.

Fix: open the path in Explorer. In shell form, wrap the placeholder in double quotes: `"\"${CLAUDE_PROJECT_DIR}/.claude/hooks/check.ps1\""`.

### 5. The path is relative

`-File .claude/hooks/check.ps1` is looked up from the folder the hook process starts in, which is not always your project root.

Fix: start the path with `${CLAUDE_PROJECT_DIR}` or use an absolute path.

### 6. `pwsh` vs `powershell`

`pwsh` is PowerShell 7, a separate install. Windows itself only ships `powershell` (Windows PowerShell 5.1). A hook copied from someone else that calls `pwsh` fails on a PC without PowerShell 7.

Also, the `shell` field accepts only `"bash"` or `"powershell"`. `"shell": "pwsh"` is not a valid value.

Fix: use `powershell`, or install PowerShell 7. Check with `Get-Command pwsh`.

### 7. The execution policy blocks the `.ps1`

On many Windows PCs the execution policy is `Restricted` (the default on Windows client editions), so `powershell -File hook.ps1` refuses to run the script. With `RemoteSigned`, a script downloaded from the internet is blocked too.

Fix: add `-ExecutionPolicy Bypass` to that one call. It does not change the policy for the rest of the PC:

```json
"command": "powershell -NoProfile -ExecutionPolicy Bypass -File \"${CLAUDE_PROJECT_DIR}/.claude/hooks/check.ps1\""
```

Check your policy with `Get-ExecutionPolicy -List`.

### 8. A `.ps1` started directly

`"command": "C:/hooks/check.ps1"` works in a PowerShell prompt, but the default hook shell on Windows is Git Bash (when installed), which cannot run a `.ps1`.

Fix: prefix `powershell -NoProfile -ExecutionPolicy Bypass -File`, or use the exec form from the docs:

```json
{
  "type": "command",
  "command": "powershell.exe",
  "args": ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "${CLAUDE_PROJECT_DIR}/.claude/hooks/check.ps1"]
}
```

With `args` (exec form), the command must be a real `.exe`; `.cmd` and `.bat` cannot be started that way.

### 9. The event name has the wrong case

`preToolUse` is not `PreToolUse`. Claude Code skips hooks under an unknown event name (it shows a Settings Warning).

### 10. The nesting is wrong

The shape is event -> list of matcher entries -> each with its own `hooks` list:

```json
{
  "hooks": {
    "PreToolUse": [
      { "matcher": "Bash", "hooks": [ { "type": "command", "command": "..." } ] }
    ]
  }
}
```

Putting `type`/`command` directly in the matcher entry is a common mistake.

### Still nothing?

First, type `/hooks` in Claude Code: it lists the hooks that actually loaded and which file each came from (read-only). Then run `/status` to see which settings files loaded, and `claude doctor` to see entries it rejected. Also make sure the file is in a place Claude Code reads (see the sibling tool `settings-location-check`).

## The script

`hook-not-firing-check.ps1` looks for the problems above and prints them. It works in Windows PowerShell 5.1.

What it does **not** do: it does not change any file, does not run your hook commands, and does not send anything anywhere. It only reads settings files, checks whether paths exist, reads your PowerShell execution policy (`Get-ExecutionPolicy -List`), and reads the "downloaded from the internet" mark (Zone.Identifier) on `.ps1` files.

Known limit: when a hook uses `"shell": "powershell"` and names a `.ps1` file directly, the official docs do not say how the execution policy is applied. The `EXECUTION_POLICY` finding for that case is a best guess, so treat it as a hint.

```powershell
# from the folder where you start Claude Code
powershell -NoProfile -ExecutionPolicy Bypass -File C:\path\to\hook-not-firing-check.ps1

# or name the project folder
powershell -NoProfile -ExecutionPolicy Bypass -File C:\path\to\hook-not-firing-check.ps1 -ProjectDir C:\Users\you\my-project

# or check one file
powershell -NoProfile -ExecutionPolicy Bypass -File C:\path\to\hook-not-firing-check.ps1 -SettingsPath C:\Users\you\my-project\.claude\settings.json
```

By default it reads `%USERPROFILE%\.claude\settings.json` (or `%CLAUDE_CONFIG_DIR%\settings.json`), `.claude\settings.json` and `.claude\settings.local.json`. Managed settings and plugin hooks are not checked.

Example output:

```
[ERROR] MISSING_SCRIPT  settings.json > hooks.PreToolUse[0].hooks[0]
    This path does not exist: C:\Users\you\.claude\hooks\guard.ps1
    Fix: Fix the path or create the script. ${CLAUDE_PROJECT_DIR} means the folder the session started in.
```

Limits: it reads the command text; it cannot know everything a shell would do with it, so treat the output as hints. Paths that use variables other than `${CLAUDE_PROJECT_DIR}` and the home folder are skipped.

## Tests

`samples\` holds ten broken settings files (one per problem) and one good file. `test.ps1` copies them to a temp folder and checks that each problem is found and the good file gives no findings:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\test.ps1
```

## License

MIT. See [LICENSE](LICENSE).

More Claude Code tools: https://github.com/autopilotkithq
