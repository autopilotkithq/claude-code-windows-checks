# settings-location-check

You edited a Claude Code `settings.json` and nothing changed. Usually the file is in a place Claude Code does not read, the JSON is broken, or another file sets the same key. This page lists the causes and how to fix each one by hand. A small read-only PowerShell script at the end lists which of them apply on your PC.

The Claude Code behaviour described below was checked against the Claude Code settings page on code.claude.com on 2026-12-15.

## Where Claude Code looks

| Scope | File | Applies to |
| :- | :- | :- |
| User | `%USERPROFILE%\.claude\settings.json` | you, in every project |
| Shared project | `<project>\.claude\settings.json` | everyone using the project folder |
| Project local | `<project>\.claude\settings.local.json` | you, in this project only |
| Managed | set by your organization | everyone it is deployed to |

If the environment variable `CLAUDE_CONFIG_DIR` is set, the user file is `%CLAUDE_CONFIG_DIR%\settings.json` instead.

When the same key is in several files, the higher one wins: managed > `--settings` on the command line > project local > shared project > user. Lists such as `permissions.allow` are combined across files instead of replaced.

## Fix it yourself (no tool needed)

### 1. Broken JSON

Settings files are strict JSON. These all break the whole file, and Claude Code then shows a Settings Error at start (or skips the file in `-p` runs):

- a comma after the last item: `"Bash(npm run test *)",` followed by `]`
- a comment: `// use the dark theme`
- a single backslash in a Windows path: `"C:\Users\you"` (write `C:\\Users\\you` or `C:/Users/you`)
- single quotes instead of double quotes

Fix: remove the comma or comment. An editor with JSON support (VS Code) underlines the spot. Adding `"$schema": "https://json.schemastore.org/claude-code-settings.json"` gives you validation while you type.

### 2. The file name has a hidden `.txt`

Notepad saves `settings.json` as `settings.json.txt` unless you pick "All files". Explorer hides the `.txt` when "File name extensions" is off, so the file looks right.

Fix: in Explorer, View > Show > File name extensions, then rename the file.

### 3. The folder is `claude`, not `.claude`

The folder needs the leading dot. Explorer lets you create `.claude` if you type the name as `.claude.` (the trailing dot is removed), or run `mkdir .claude` in a terminal.

### 4. The file is next to `.claude`, not inside it

`<project>\settings.json` and `%USERPROFILE%\settings.json` are not read. Move them into the `.claude` folder.

### 5. Settings put in `~\.claude.json`

`%USERPROFILE%\.claude.json` (a file, next to the `.claude` folder) is Claude Code's own state file: account, MCP servers, trust decisions. Hooks and permission rules written there are not used.

Fix: move `hooks` and `permissions` into `%USERPROFILE%\.claude\settings.json`.

### 6. You started Claude Code in a subfolder

Claude Code reads the shared `.claude\settings.json` from the folder the session starts in. If your settings are at the repository root and you start in `repo\src`, the file is not used.

Fix: start Claude Code at the repository root.

### 7. The same key twice in one file

```json
{ "permissions": { "allow": ["..."] }, "permissions": { "deny": ["..."] } }
```

Most JSON readers, including JavaScript's, keep only the last one, so the first block is silently lost. Merge them into one.

### 8. Another file sets the same key

Your `~\.claude\settings.json` says `"model": "A"`, but the project's `.claude\settings.local.json` says `"model": "B"`. The local file wins in that project.

Fix: remove the key from the higher file, or change it there. `/status` shows which files loaded.

### 9. A value the project file cannot set

`permissions.defaultMode` set to `"auto"` or `"bypassPermissions"` does not take effect from a project or local file. This is by design, for safety: a repository you clone cannot switch off your permission prompts. Be careful before changing it: `bypassPermissions` skips every permission check. If you decide you really need a different mode, it belongs in your own user settings, not in a shared project file.

### 10. Check what loaded

Run `/status` in Claude Code: the `Setting sources` line lists the files in use. `claude doctor` lists entries Claude Code rejected.

## The script

`settings-location-check.ps1` looks for the problems above and prints them. It works in Windows PowerShell 5.1.

What it does **not** do: it does not change any file, does not run any command, and does not send anything anywhere. It only reads files and lists folders. From `.claude.json` it only reports key names, never values.

```powershell
# from the folder where you start Claude Code
powershell -NoProfile -ExecutionPolicy Bypass -File C:\path\to\settings-location-check.ps1

# or name the project folder
powershell -NoProfile -ExecutionPolicy Bypass -File C:\path\to\settings-location-check.ps1 -ProjectDir C:\Users\you\my-project
```

Example output:

```
  user     C:\Users\you\.claude\settings.json  [found]
  project  C:\Users\you\my-project\.claude\settings.json  [not found]
  local    C:\Users\you\my-project\.claude\settings.local.json  [found]
  managed  not checked

[WARN] MISPLACED  C:\Users\you\my-project\.claude\settings.json.txt
    Claude Code does not read this file. Only the exact names settings.json and settings.local.json are read. ...
    Fix: If it holds settings you want, move or rename it to: C:\Users\you\my-project\.claude\settings.json
```

It reads the user, project and local settings files and `.claude.json`. Managed settings, the `--settings` flag and settings passed through environment variables are not read (`CLAUDE_CONFIG_DIR` is used to find the user file). Lines marked `INFO` (for example a backup copy) are notes.

## License

MIT. See [LICENSE](LICENSE).

More Claude Code tools: https://github.com/autopilotkithq
