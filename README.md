# Claude Code on Windows: settings and hook checks

Two small, read-only PowerShell checks for when Claude Code on Windows seems to ignore your settings or hooks.

| Folder | Use it when |
|---|---|
| [`hook-not-firing-check`](hook-not-firing-check/) | A hook in `settings.json` never runs, or fails only on Windows |
| [`settings-location-check`](settings-location-check/) | A setting seems to be ignored (wrong file, wrong folder, broken JSON, values that override each other) |

Each folder's README lists the common causes and how to fix them by hand first. The script is optional.

Both scripts only read files and print what they find. They do not change files, do not run your hook commands, and do not send anything anywhere. They work in Windows PowerShell 5.1.

License: MIT. Made by Autopilot Kit.

## More free tools by Autopilot Kit
- [keep-going](https://github.com/autopilotkithq/keep-going): a Stop hook that sends routine "Shall I...?" questions back once; risky questions still reach you
- [weekly-open-data](https://github.com/autopilotkithq/weekly-open-data): free weekly CSV samples of public tenders and research citations from official open data
- [autopilotkithq.github.io](https://autopilotkithq.github.io/): printable puzzles, math worksheets and a tender search helper
