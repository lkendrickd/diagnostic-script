# Hardware Diagnostic Script

## Overview

`hw-diagnostic.sh` is a comprehensive Linux hardware diagnostic script designed to detect hardware failures, driver issues, and system instabilities. It aggregates kernel logs, journal entries, sensor data, and hardware enumerations to generate a human- and machine-readable diagnostic report suitable for support engineers.

Primary goals:
- Rapidly surface kernel and hardware-related errors (PCI, NVMe, SATA, USB, memory, thermal).
- Provide concise recommendations and machine-parsable summaries for automation.
- Be usable interactively by engineers and non-interactively in automation/CI.

## Key features
- Scans kernel logs (journalctl/dmesg) and applies configurable ignore patterns (see **Ignore patterns**).
- Probes system hardware (PCI, USB, storage, sensors) when not in logs-only mode.
- Optional memory and disk health checks (selectable with flags).
- Post-failure focused analysis for events in the last 30 minutes.
- Produces an end-to-end text report with a one-line machine summary and an embedded JSON line for CI scraping.
- Prints how many ignore filters were applied at the top of each run.

## Prerequisites

**Required binaries (common on most distros):**
- `journalctl` (systemd journal; the script prefers journal data)
- `dmesg`
- `lspci`
- `lsusb`
- `dmidecode`

> Note: The script includes a `/sys` DMI fallback at runtime, but `dmidecode` is still treated as a required dependency in the current version.

**Optional, but recommended for deeper checks:**
- `smartctl` (smartmontools) — disk SMART checks
- `sensors` (lm-sensors) — detailed thermal data
- `lsblk`, `df`, `free`, `systemctl` — common system tools normally preinstalled

On Fedora/RHEL-like systems install missing prerequisites with:
```bash
sudo dnf install util-linux pciutils usbutils dmidecode smartmontools lm_sensors
```

On Debian/Ubuntu-like systems:
```bash
sudo apt update && sudo apt install util-linux pciutils usbutils dmidecode smartmontools lm-sensors
```

## Quick start

Make the script executable and run it (recommended under sudo for full detail):
```bash
chmod +x hw-diagnostic.sh
sudo ./hw-diagnostic.sh --output /tmp/hw-report.txt --detailed
```

Minimal (no sudo):
```bash
./hw-diagnostic.sh --output "$(pwd)/report.txt"
```

**Typical flags:**
- `-o, --output FILE`    Save diagnostic report to FILE (default: `/tmp/hw-diagnostic-<timestamp>.txt`)
- `-p, --post-failure`   Post-failure analysis (focus on last 30 minutes)
- `-m, --check-memory`   Perform detailed memory analysis
- `-d, --check-disk`     Perform disk health analysis
- `-v, --detailed`       Enable detailed hardware scanning
- `-l, --logs-only`      Analyze logs only; skip hardware probes
- `-q, --quiet`          Reduce verbose output
- `-h, --help`           Show help

## Examples

1) Full interactive diagnostic (recommended):
```bash
sudo ./hw-diagnostic.sh --output /var/tmp/hw-report.txt --detailed
```

2) CI-friendly run that only analyzes logs (fast, no elevated access required):
```bash
./hw-diagnostic.sh --logs-only --output "$(pwd)/report.txt"
```

3) Post-failure focused run (ideally within ~30 minutes of the failure):
```bash
sudo ./hw-diagnostic.sh --post-failure --output /tmp/post-failure-report.txt
```

4) Check memory and disk in-depth:
```bash
sudo ./hw-diagnostic.sh --check-memory --check-disk --output /tmp/hw-report.txt
```

## Environment knobs (runtime tuning)

You can tune thresholds and behavior via environment variables:

- `CRIT_THRESH` (default: `50`) — number of critical errors considered high.
- `HW_THRESH`   (default: `10`) — hardware-specific error threshold.
- `USB_THRESH`  (default: `20`) — USB-related error threshold.
- `TAIL_N`      (default: `20`) — number of lines to show in tail outputs.
- `STRICT`      (default: `0`)  — if `1`, sets all thresholds to zero (strict mode).
- `IGNORE_FILE` — path to a file with ignore regexes (one per line).
- `IGNORE_PATTERNS` — newline-separated regex patterns appended to built-ins.

Example override:
```bash
CRIT_THRESH=10 USB_THRESH=5 ./hw-diagnostic.sh --output report.txt
```

## Ignore patterns and filtering

The script compiles ignore patterns from several sources (priority order):

1. `IGNORE_PATTERNS` environment variable (newline-separated regexes)
2. `IGNORE_FILE` environment variable (path to a file)
3. `$HOME/.config/hw-diagnostic/ignore` (if present)
4. `/etc/hw-diagnostic.ignore` (if present)

Built-in default ignores cover known benign noise (e.g., certain `cros-usbpd-charger` lines and some ACPI thermal firmware warnings).  
The compiled ignore file is created at `/tmp/hwdiag-ignore-<pid>.txt` and removed on exit.

Add support-case-specific rules by creating `~/.config/hw-diagnostic/ignore` with one extended regex per line. `#` comments and blank lines are ignored.

## Report format and CI integration

At the end of each report, two machine-friendly lines are appended:

- A one-liner starting with:
  ```
  SUMMARY critical=... hw=... usb=... exit=...
  ```
- A JSON line, prefixed with `JSON `, for easy scraping:
  ```
  JSON {"critical":...,"hardware":...,"usb":...,"exit":...,"thresholds":{"crit":...,"hw":...,"usb":...},"strict":...}
  ```

CI examples:
```bash
# One-line summary
grep '^SUMMARY' /path/to/report.txt

# Extract JSON blob (strip prefix) and parse
sed -n 's/^JSON //p' /path/to/report.txt | jq .
```

**Exit codes:**
- `0` — no threshold exceeded
- `1` — one or more thresholds exceeded / notable hardware issues (the script sets `EXIT_CODE` accordingly)

## Interpreting results

- Start with **=== DIAGNOSTIC SUMMARY ===** for counts and recommendations.
- `LOW` items are advisories; `MEDIUM/HIGH` indicate actionable concerns.
- Pattern-based suggestions are included when recognized (e.g., misprobing `cros-usbpd-charger`, ACPI thermal table warnings).
- The header shows how many ignore filters were applied: `Ignore filters: N pattern(s) applied`.

## Troubleshooting

- **“Cannot write $OUTPUT_FILE”** — Verify permissions and that the directory exists. Use a writable `--output` path or run with `sudo`.
- **Missing binaries** — The script prints which commands are missing and exits. Install via your distro package manager (see **Prerequisites**).
- **Sparse sensor or DMI data** — Run under `sudo` and ensure `lm-sensors` and `dmidecode` are installed.
- **Noisy known-benign messages** — Use the ignore mechanism (`IGNORE_PATTERNS`/`IGNORE_FILE` or per-user/per-system ignore files).

## Maintenance notes for engineers

- Implemented as a single POSIX-style shell script with small helper functions (`jk`, `jkcrit`, `print_section`, `apply_ignore`).
- When adding checks, use:
  ```
  print_section "--- Heading ---" "command | pipeline"
  ```
  so output is consistently captured.
- Keep built-in ignore patterns up to date as you encounter platform-specific noise.
- Thresholds are environment-driven; avoid hard-coding severity logic outside **generate_summary**.

## Security and privacy

- The script reads kernel logs, DMI identifiers, sensor data, and optionally SMART data. Avoid sharing full reports publicly; scrub serials and other PII if posting externally.
- Run with least privilege unless deeper inspection is needed; `sudo` reveals more hardware details.

## Contributing

- Open PRs with a clear rationale. Add tests where feasible (e.g., shellcheck, small fixtures). Keep helpers small and documented.
- Document any new environment knobs and thresholds here.

## Contact

Internal support contact: Dennis Kendrick <denniskendrick@gmail.com>

## License

MIT License
