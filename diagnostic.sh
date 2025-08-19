#!/bin/sh
# Author: Dennis Kendrick - denniskendrick@gmail.com
# Description: Comprehensive hardware diagnostic script to detect hardware
#              failures, driver issues, and system instabilities on Linux systems.
#              Particularly useful for diagnosing motherboard and controller issues.
#
# Primary Use Case: Diagnose hardware failures causing system instability,
#                   random shutdowns, controller failures, and other hardware-related
#                   issues on Fedora and other Linux distributions.
#
# Execution:
#
#   ./hw-diagnostic.sh --output /tmp/hw-report.txt --detailed
#   ./hw-diagnostic.sh --check-memory --check-disk
#
# Prereqs: Most tools are standard, but may need: smartmontools, lm-sensors
#
#-------------------------------------------------------------------
# OPERATIONS - tasks that the script executes
#   - Scans system logs for hardware errors
#   - Tests hardware components and controllers
#   - Checks driver status and loading issues
#   - Generates comprehensive diagnostic report
#-------------------------------------------------------------------

export LC_ALL=C

#========================
# Globals / Tunables
#========================
scriptname="$(basename "$0")"

# Required binaries for the script to execute (hard deps)
REQUIRED_BINARIES="dmesg journalctl lspci lsusb dmidecode"

# Default verbose logging on
VERBOSE=1

# Output file for diagnostic report
OUTPUT_FILE=""

# Flags
CHECK_MEMORY=0
CHECK_DISK=0
CHECK_DETAILED=0
CHECK_LOGS_ONLY=0
POST_FAILURE=0

# Exit code for CI/automation
EXIT_CODE=0

# Thresholds (override via env). STRICT=1 forces zero thresholds.
CRIT_THRESH=${CRIT_THRESH:-50}
HW_THRESH=${HW_THRESH:-10}
USB_THRESH=${USB_THRESH:-20}
TAIL_N=${TAIL_N:-20}
STRICT=${STRICT:-0}

# If STRICT=1, set thresholds to zero.
if [ "$STRICT" -eq 1 ]; then CRIT_THRESH=0; HW_THRESH=0; USB_THRESH=0; fi

# Ignore filtering:
#  - You can set IGNORE_FILE to point at a regex list (one per line)
#  - Or drop a file in ~/.config/hw-diagnostic/ignore or /etc/hw-diagnostic.ignore
#  - Or set IGNORE_PATTERNS env to a newline-separated set of extended regexes
DEFAULT_IGNORE_PATTERNS='
cros-usbpd-charger.*error -71
cros-usbpd-charger.*Failing probe \(err:0x?ffffffb9\)
cros-usbpd-charger.*Unexpected number of charge port count
ACPI: thermal: \[Firmware Bug\]
thermal .* No valid trip points
'
IGNORE_FILE="${IGNORE_FILE:-}"
[ -z "$IGNORE_FILE" ] && [ -f "$HOME/.config/hw-diagnostic/ignore" ] && IGNORE_FILE="$HOME/.config/hw-diagnostic/ignore"
[ -z "$IGNORE_FILE" ] && [ -f "/etc/hw-diagnostic.ignore" ] && IGNORE_FILE="/etc/hw-diagnostic.ignore"
COMPILED_IGNORE="/tmp/hwdiag-ignore-$$.txt"

#========================
# Helpers
#========================

# verbose - prints a verbose message
verbose() {
    if [ "${VERBOSE}" -eq 1 ]; then
        echo "[INFO]: ${1}" | tee -a "$OUTPUT_FILE"
    fi
}

# usage - displays usage
usage() {
    echo "Usage: $scriptname [OPTIONS]"
    echo
    echo "Options:"
    echo "  -h, --help           Display this help message"
    echo "  -o, --output FILE    Save diagnostic report to FILE"
    echo "  -p, --post-failure   Run post-failure analysis (use within 30 min of issue)"
    echo "  -m, --check-memory   Perform detailed memory analysis"
    echo "  -d, --check-disk     Perform disk health analysis"
    echo "  -v, --detailed       Enable detailed hardware scanning"
    echo "  -l, --logs-only      Only analyze logs, skip hardware detection"
    echo "  -q, --quiet          Reduce verbose output"
    echo
    echo "Env knobs: CRIT_THRESH HW_THRESH USB_THRESH TAIL_N STRICT IGNORE_FILE IGNORE_PATTERNS"
}

# errexit - message and exit the script
errexit() { echo "${scriptname}: ${1:-"Unknown Error"}" >&2; exit 1; }

# signal_exit - handles signals sent to the script
signal_exit() {
    case "$1" in
        INT)  echo "${scriptname}: Program aborted by user" >&2;;
        TERM) echo "${scriptname}: Program terminated" >&2;;
        HUP)  echo "${scriptname}: Hangup signal received" >&2;;
        *)    errexit "${scriptname}: Terminating on unknown signal";;
    esac
    exit
}

# check_prerequisites - checks hard deps
check_prerequisites() {
    missing_counter=0; oldIFS=$IFS; IFS=' '
    verbose "Checking for prerequisites..."
    for bin in $REQUIRED_BINARIES; do
        if ! command -v "$bin" >/dev/null 2>&1; then
            echo "Missing required binary: $bin"
            missing_counter=$((missing_counter+1))
        fi
    done
    IFS=$oldIFS
    if [ "$missing_counter" -ne 0 ]; then
        echo "Error: $missing_counter required binaries are missing."
        echo "On Fedora: sudo dnf install util-linux pciutils usbutils dmidecode"
        exit 1
    fi
    verbose "All prerequisites are met."
}

# check_root - checks if the script is being run as root
check_root() {
    if [ "$(id -u)" != "0" ]; then
        echo "Warning: Some hardware information requires root privileges"
        echo "Consider running with sudo for complete diagnostics"
    fi
}

# init_ignore - build a single regex file for filters
init_ignore() {
    : > "$COMPILED_IGNORE"
    # Default built-ins
    printf "%s\n" "$DEFAULT_IGNORE_PATTERNS" | sed '/^\s*#/d;/^\s*$/d' >> "$COMPILED_IGNORE"
    # User env
    if [ -n "$IGNORE_PATTERNS" ]; then
        printf "%s\n" "$IGNORE_PATTERNS" | sed '/^\s*#/d;/^\s*$/d' >> "$COMPILED_IGNORE"
    fi
    # User file
    if [ -n "$IGNORE_FILE" ] && [ -f "$IGNORE_FILE" ]; then
        sed '/^\s*#/d;/^\s*$/d' "$IGNORE_FILE" >> "$COMPILED_IGNORE"
    fi
    # If file is empty, remove to simplify tests
    [ ! -s "$COMPILED_IGNORE" ] && rm -f "$COMPILED_IGNORE"
}

# apply_ignore - stdin -> filtered stdout (no-op if no compiled ignore)
apply_ignore() {
    if [ -f "$COMPILED_IGNORE" ]; then
        grep -Ev -f "$COMPILED_IGNORE" || true
    else
        cat
    fi
}

# jk / jkcrit - source of truth for kernel logs (current boot)
jk() {
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -k -b --no-pager 2>/dev/null
    else
        dmesg --color=never 2>/dev/null
    fi
}
jkcrit() {
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -k -b -p err..alert --no-pager 2>/dev/null
    else
        # Approximate: err..alert not available with dmesg; filter later
        dmesg --color=never 2>/dev/null
    fi
}

# print_section "Heading" "command | pipeline"
print_section() {
    heading=$1; shift
    echo "$heading" | tee -a "$OUTPUT_FILE"
    out=$(eval $@ 2>/dev/null)
    if [ -n "$out" ]; then
        printf "%s\n" "$out" | tee -a "$OUTPUT_FILE"
    else
        echo "(none)" | tee -a "$OUTPUT_FILE"
    fi
    echo "" | tee -a "$OUTPUT_FILE"
}

# try_dmi - read DMI data from /sys (non-root fallback)
try_dmi() {
    base=/sys/class/dmi/id
    [ -r "$base/sys_vendor" ]     && cat "$base/sys_vendor"
    [ -r "$base/product_name" ]   && cat "$base/product_name"
    [ -r "$base/board_vendor" ]   && cat "$base/board_vendor"
    [ -r "$base/board_name" ]     && cat "$base/board_name"
    [ -r "$base/bios_version" ]   && printf "BIOS: %s\n" "$(cat "$base/bios_version")"
    [ -r "$base/bios_date" ]      && printf "BIOS Date: %s\n" "$(cat "$base/bios_date")"
}

#========================
# Main Functions
#========================

execute() {
    echo "=== Hardware Diagnostic Script Started ===" | tee -a "$OUTPUT_FILE"
    echo "Date: $(date)" | tee -a "$OUTPUT_FILE"
    echo "Hostname: $(hostname)" | tee -a "$OUTPUT_FILE"
    echo "Kernel: $(uname -r)" | tee -a "$OUTPUT_FILE"
    echo "Uptime: $(uptime)" | tee -a "$OUTPUT_FILE"
    if [ -f "$COMPILED_IGNORE" ]; then
        echo "Ignore filters: $(wc -l < "$COMPILED_IGNORE") pattern(s) applied" | tee -a "$OUTPUT_FILE"
    else
        echo "Ignore filters: none" | tee -a "$OUTPUT_FILE"
    fi
    echo "" | tee -a "$OUTPUT_FILE"

    # Core log analysis always runs
    check_hardware_errors
    check_driver_issues
    check_thermal_issues
    check_power_issues

    # If logs-only mode, skip hardware probes
    if [ "$CHECK_LOGS_ONLY" -eq 1 ]; then
        generate_summary
        return
    fi

    # Hardware probes (require hardware access)
    check_controller_status

    # Post-failure focused analysis
    if [ "$POST_FAILURE" -eq 1 ]; then
        check_recent_failure_evidence
        check_current_hardware_state
    fi

    # Optional detailed checks
    if [ "$CHECK_DETAILED" -eq 1 ]; then
        check_hardware_details
        check_pci_issues
        check_usb_issues
        check_network_issues
        check_kernel_status
    fi

    [ "$CHECK_MEMORY" -eq 1 ] && check_memory_issues
    [ "$CHECK_DISK" -eq 1 ] && check_disk_health

    generate_summary
}

#=== HARDWARE ERROR ANALYSIS ===
check_hardware_errors() {
    echo "=== HARDWARE ERROR ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking kernel messages for hardware errors..."
    print_section "--- Critical Hardware Errors (kernel)" \
        "jkcrit | grep -iE '(hardware|mce|edac|ecc|acpi|thermal|pci|nvme|sata|scsi|oops|panic|bug|fail|error)' | apply_ignore | tail -\"$TAIL_N\""

    verbose "Checking for kernel panics and critical issues..."
    if command -v journalctl >/dev/null 2>&1; then
        print_section "--- Kernel Panics and Critical Issues ---" \
            "journalctl -k --since '7 days ago' -p err..alert --no-pager | grep -iE '(panic|oops|bug|crash)' | apply_ignore | tail -\"$TAIL_N\""
    else
        print_section "--- Kernel Panics and Critical Issues ---" \
            "dmesg --color=never 2>/dev/null | grep -iE '(panic|oops|bug|crash)' | apply_ignore | tail -\"$TAIL_N\""
    fi

    # Show exactly what tripped counters this boot
    print_section "--- Critical kernel messages (this boot) ---" \
        "jkcrit | apply_ignore | tail -\"$TAIL_N\""
}

#=== CONTROLLER STATUS ANALYSIS ===
check_controller_status() {
    echo "=== CONTROLLER STATUS ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking PCI controllers..."
    print_section "--- PCI Controllers ---" \
        "lspci | grep -iE '(controller|bridge)'"

    verbose "Checking USB controller status..."
    print_section "--- USB Controller Status ---" \
        "lsusb"

    # Recent USB errors
    print_section "--- USB Errors (recent, last $TAIL_N) ---" \
        "jk | grep -iE 'usb.*(error|fail|timeout|disconnect)' | apply_ignore | tail -\"$TAIL_N\""

    # Exact lines that feed the USB counter
    print_section "--- USB errors (this boot — exact lines counted, last $TAIL_N) ---" \
        "jk | grep -iE 'usb.*(error|fail|timeout|disconnect)' | apply_ignore | tail -\"$TAIL_N\""

    # AER
    print_section "--- PCIe AER Errors ---" \
        "jk | grep -iE 'AER:.*(Non-Fatal|Fatal|Corrected)' | apply_ignore | tail -\"$TAIL_N\""

    verbose "Checking SATA/storage controllers..."
    print_section "--- Storage Controller Issues ---" \
        "jk | grep -iE '(sata|ata|scsi|nvme)' | grep -iE '(error|fail|timeout)' | apply_ignore | tail -\"$TAIL_N\""
}

#=== DRIVER ANALYSIS ===
check_driver_issues() {
    echo "=== DRIVER ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking for driver loading issues..."
    print_section "--- Driver Loading Errors ---" \
        "jkcrit | grep -iE '(module|driver|firmware)' | apply_ignore | tail -\"$TAIL_N\""

    print_section "--- Firmware Loading Issues ---" \
        "jk | grep -i firmware | grep -iE '(error|fail|not found|timeout)' | apply_ignore | tail -\"$TAIL_N\""

    # RAS/MCE (optional)
    if command -v ras-mc-ctl >/dev/null 2>&1; then
    print_section "--- RAS/MCE events ---" \
            "journalctl -u rasdaemon --since '7 days ago' --no-pager | apply_ignore | tail -\"$TAIL_N\""
    fi
}

#=== THERMAL AND POWER ANALYSIS ===
check_thermal_issues() {
    echo "=== THERMAL AND POWER ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking thermal issues..."
    print_section "--- Thermal Warnings and Errors ---" \
        "jk | grep -iE '(thermal|temperature|overheat|throttle)' | apply_ignore | tail -\"$TAIL_N\""

    # lm-sensors if available (filter bogus -273.1/N/A)
    if command -v sensors >/dev/null 2>&1; then
    print_section "--- lm-sensors Temperature Readings ---" \
            "sensors 2>/dev/null | awk '!/\\-273\\.1 C/ && !/ N\\/A / {print}'"
    fi

    # Fallback /sys if sensors unavailable
    if [ -d "/sys/class/thermal" ] && ! command -v sensors >/dev/null 2>&1; then
        echo "--- Current Thermal Status ---" | tee -a "$OUTPUT_FILE"
        found=0
        for zone in /sys/class/thermal/thermal_zone*/temp; do
            [ -r "$zone" ] || continue
            temp=$(cat "$zone"); zone_name=$(basename "$(dirname "$zone")"); temp_c=$((temp/1000)); found=1
            if [ "$temp_c" -gt 80 ]; then
                echo "$zone_name: ${temp_c}°C **HIGH**" | tee -a "$OUTPUT_FILE"
            else
                echo "$zone_name: ${temp_c}°C" | tee -a "$OUTPUT_FILE"
            fi
        done
        [ $found -eq 0 ] && echo "(none)" | tee -a "$OUTPUT_FILE"
        echo "" | tee -a "$OUTPUT_FILE"
    fi
}

#=== POWER MANAGEMENT ANALYSIS ===
check_power_issues() {
    echo "=== POWER MANAGEMENT ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking power management issues..."
    print_section "--- Power and ACPI Errors ---" \
        "jk | grep -iE '(acpi|power|suspend|resume)' | grep -iE '(error|fail|warning)' | apply_ignore | tail -\"$TAIL_N\""

    # System-wide, not only kernel
    if command -v journalctl >/dev/null 2>&1; then
    print_section "--- Unexpected Shutdowns/Reboots ---" \
            "journalctl --since '7 days ago' --no-pager | grep -iE '(shutdown|reboot|restart)' | grep -vE '(user|systemd.*target)' | tail -\"$TAIL_N\""
    else
    print_section "--- Unexpected Shutdowns/Reboots ---" "echo"
    fi
}

#=== MEMORY ANALYSIS ===
check_memory_issues() {
    echo "=== MEMORY ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking memory errors..."
    print_section "--- Memory Errors (EDAC/ECC) ---" \
        "jk | grep -iE '(edac|ecc|memory.*error|correctable|uncorrectable)' | tail -\"$TAIL_N\""

    print_section "--- Memory Information ---" "free -h"

    print_section "--- Out of Memory Events ---" \
        "jk | grep -iE 'killed process|out of memory|oom' | tail -\"$TAIL_N\""
}

#=== DISK HEALTH ANALYSIS ===
check_disk_health() {
    echo "=== DISK HEALTH ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking disk health..."
    print_section "--- Disk Errors ---" \
        "jk | grep -iE '(disk|sda|sdb|nvme)' | grep -iE '(error|fail|timeout|bad)' | apply_ignore | tail -\"$TAIL_N\""

    print_section "--- Filesystem Errors ---" \
        "jk | grep -iE '(ext4|xfs|btrfs)' | grep -iE '(error|corruption|warn)' | apply_ignore | tail -\"$TAIL_N\""

    if command -v lsblk >/dev/null 2>&1; then
    print_section "--- Block Devices ---" \
            "lsblk -o NAME,MODEL,SIZE,ROTA,TYPE,MOUNTPOINT,FSTYPE"
    fi

    print_section "--- Disk Usage ---" "df -h"

    if command -v smartctl >/dev/null 2>&1; then
        echo "--- SMART Status Summary ---" | tee -a "$OUTPUT_FILE"
        smartctl --scan 2>/dev/null | while read -r dev rest; do
            echo "=== $dev ===" | tee -a "$OUTPUT_FILE"
            smartctl -H "$dev" 2>/dev/null | tee -a "$OUTPUT_FILE"
        done
        echo "" | tee -a "$OUTPUT_FILE"
    fi
}

#=== DETAILED HARDWARE INFORMATION ===
check_hardware_details() {
    echo "=== DETAILED HARDWARE INFORMATION ===" | tee -a "$OUTPUT_FILE"

    verbose "Gathering detailed hardware information..."
    if command -v dmidecode >/dev/null 2>&1; then
        print_section "--- System DMI Information ---" \
            "dmidecode -s system-manufacturer 2>/dev/null; dmidecode -s system-product-name 2>/dev/null; dmidecode -s baseboard-manufacturer 2>/dev/null; dmidecode -s baseboard-product-name 2>/dev/null"
    else
        # Fallback to /sys (non-root)
        dmi_out=$(try_dmi)
        if [ -n "$dmi_out" ]; then
            echo "--- System DMI Information ---" | tee -a "$OUTPUT_FILE"
            printf "%s\n\n" "$dmi_out" | tee -a "$OUTPUT_FILE"
        else
            print_section "--- System DMI Information ---" "echo"
        fi
    fi

    print_section "--- CPU Information ---" \
        "grep 'model name\\|cpu MHz\\|cache size' /proc/cpuinfo | head -10"
}

#=== PCI BUS ANALYSIS ===
check_pci_issues() {
    echo "=== PCI BUS ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking PCI bus for issues..."
    print_section "--- PCI Errors ---" \
        "jk | grep -iE 'pci.*(error|fail|timeout|abort)' | apply_ignore | tail -\"$TAIL_N\""
}

#=== POST-FAILURE ANALYSIS ===
check_recent_failure_evidence() {
    echo "=== POST-FAILURE ANALYSIS ===" | tee -a "$OUTPUT_FILE"
    echo "Analyzing events from the last 30 minutes..." | tee -a "$OUTPUT_FILE"

    print_section "--- Critical Events (Last 30 Minutes) ---" \
        "journalctl --since '30 minutes ago' -p crit --no-pager 2>/dev/null | apply_ignore"

    print_section "--- All Errors (Last 30 Minutes) ---" \
        "journalctl --since '30 minutes ago' -p err --no-pager 2>/dev/null | apply_ignore | tail -\"$TAIL_N\""

    print_section "--- Hardware Events (Last 30 Minutes) ---" \
        "journalctl --since '30 minutes ago' --no-pager 2>/dev/null | grep -iE '(hardware|thermal|power|controller|disk|memory)' | apply_ignore"

    print_section "--- Previous Boot Kernel Errors ---" \
        "journalctl -k -b -1 -p err..alert --no-pager 2>/dev/null | apply_ignore | tail -50"

    print_section "--- Recent dmesg Hardware Errors ---" \
        "dmesg --color=never 2>/dev/null | tail -50 | grep -iE '(error|fail|critical|warning)' | apply_ignore"
}

#=== CURRENT HARDWARE STATE ===
check_current_hardware_state() {
    echo "=== CURRENT HARDWARE STATE ===" | tee -a "$OUTPUT_FILE"

    # Temperatures via /sys if present
    echo "--- Current Temperature Readings ---" | tee -a "$OUTPUT_FILE"
    if [ -d "/sys/class/thermal" ]; then
        found=0
        for zone in /sys/class/thermal/thermal_zone*/temp; do
            [ -r "$zone" ] || continue
            temp=$(cat "$zone"); zone_name=$(basename "$(dirname "$zone")"); temp_c=$((temp/1000)); found=1
            if [ "$temp_c" -gt 80 ]; then
                echo "$zone_name: ${temp_c}°C **HIGH**" | tee -a "$OUTPUT_FILE"
            else
                echo "$zone_name: ${temp_c}°C" | tee -a "$OUTPUT_FILE"
            fi
        done
        [ $found -eq 0 ] && echo "(none)" | tee -a "$OUTPUT_FILE"
    else
        echo "(none)" | tee -a "$OUTPUT_FILE"
    fi
    echo "" | tee -a "$OUTPUT_FILE"

    print_section "--- Current Load and Memory State ---" \
        "printf 'Load: %s\n' \"\$(cat /proc/loadavg)\"; echo 'Memory:'; free -h"

    print_section "--- Currently Failed/Problematic Services ---" \
        "systemctl --failed --no-legend"
}

#=== USB SUBSYSTEM ANALYSIS ===
check_usb_issues() {
    echo "=== USB SUBSYSTEM ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking USB subsystem..."
    print_section "--- USB Device Disconnections ---" \
        "jk | grep -iE 'usb.*disconnect' | apply_ignore | tail -\"$TAIL_N\""
}

#=== NETWORK ANALYSIS ===
check_network_issues() {
    echo "=== NETWORK ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    verbose "Checking network link errors..."
    print_section "--- Network Link Errors (current boot) ---" \
        "jk | grep -iE 'link is (down|up)|Tx timeout|resetting adapter|fatal nic error' | apply_ignore | tail -\"$TAIL_N\""
}

#=== KERNEL STATUS ANALYSIS ===
check_kernel_status() {
    echo "=== KERNEL STATUS ANALYSIS ===" | tee -a "$OUTPUT_FILE"

    # Kernel taint
    if [ -r /proc/sys/kernel/tainted ]; then
        t=$(cat /proc/sys/kernel/tainted)
        echo "--- Kernel Taint: $t ---" | tee -a "$OUTPUT_FILE"
        [ "$t" -ne 0 ] && echo "WARNING: Kernel is tainted (non-zero value indicates issues)" | tee -a "$OUTPUT_FILE"
        echo "" | tee -a "$OUTPUT_FILE"
    fi

    # CPU vulnerabilities
    if [ -d /sys/devices/system/cpu/vulnerabilities ]; then
        echo "--- CPU Vulnerability Mitigations ---" | tee -a "$OUTPUT_FILE"
        for f in /sys/devices/system/cpu/vulnerabilities/*; do
            [ -r "$f" ] || continue
            printf "%s: " "$(basename "$f")" | tee -a "$OUTPUT_FILE"
            cat "$f" | tee -a "$OUTPUT_FILE"
        done
        echo "" | tee -a "$OUTPUT_FILE"
    fi
}

#=== SUMMARY ===
generate_summary() {
    echo "=== DIAGNOSTIC SUMMARY ===" | tee -a "$OUTPUT_FILE"

    # Counters (post-filter)
    critical_errors=$(jkcrit | apply_ignore | wc -l | tr -d ' ')
    usb_errors=$(jk | grep -iE "usb.*(error|fail|timeout|disconnect)" | apply_ignore | wc -l | tr -d ' ')
    hw_errors=$(jkcrit | grep -iE "pci|nvme|sata|scsi|mce|edac|ecc|acpi|thermal" | apply_ignore | wc -l | tr -d ' ')

    echo "Critical (err+): $critical_errors" | tee -a "$OUTPUT_FILE"
    echo "Hardware-specific: $hw_errors" | tee -a "$OUTPUT_FILE"
    echo "USB-related: $usb_errors" | tee -a "$OUTPUT_FILE"
    echo "" | tee -a "$OUTPUT_FILE"

    echo "=== RECOMMENDATIONS ===" | tee -a "$OUTPUT_FILE"
    RECS_PRINTED=0

    # Above-threshold
    if [ "$critical_errors" -gt "$CRIT_THRESH" ]; then
        echo "- HIGH: Significant number of critical errors detected" | tee -a "$OUTPUT_FILE"
        echo "- Consider hardware replacement, especially motherboard" | tee -a "$OUTPUT_FILE"
        EXIT_CODE=1; RECS_PRINTED=1
    fi
    if [ "$hw_errors" -gt "$HW_THRESH" ]; then
        echo "- MEDIUM: Multiple hardware errors detected" | tee -a "$OUTPUT_FILE"
        echo "- Check connections and consider component testing" | tee -a "$OUTPUT_FILE"
        [ "$EXIT_CODE" -eq 0 ] && EXIT_CODE=1; RECS_PRINTED=1
    fi
    if [ "$usb_errors" -gt "$USB_THRESH" ]; then
        echo "- USB controller issues detected - possible motherboard problem" | tee -a "$OUTPUT_FILE"
        [ "$EXIT_CODE" -eq 0 ] && EXIT_CODE=1; RECS_PRINTED=1
    fi

    # Below-threshold advisories
    if [ "$critical_errors" -gt 0 ] && [ "$critical_errors" -le "$CRIT_THRESH" ]; then
        echo "- LOW: Some critical kernel errors present ($critical_errors). Review 'Critical kernel messages (this boot)'. Adjust CRIT_THRESH/STRICT as needed." | tee -a "$OUTPUT_FILE"
        RECS_PRINTED=1
    fi
    if [ "$usb_errors" -gt 0 ] && [ "$usb_errors" -le "$USB_THRESH" ]; then
        echo "- LOW: USB errors observed ($usb_errors). Often hub/device chatter; if recurrent, check hubs/cables and USB4/TBT firmware." | tee -a "$OUTPUT_FILE"
        RECS_PRINTED=1
    fi

    # Heuristic suggestions (specific patterns: -71, hex form, or "unexpected count")
    if jk | grep -qiE 'cros-usbpd-charger .*error -71|cros-usbpd-charger .*err:0x?ffffffb9|cros-usbpd-charger .*Unexpected number of charge port count'; then
        echo "- Suggestion: ChromeOS PD driver (cros-usbpd-charger) is misprobing on this platform. If you don't need it, blacklist it:" | tee -a "$OUTPUT_FILE"
        echo "  echo 'blacklist cros-usbpd-charger' | sudo tee /etc/modprobe.d/blacklist-cros-usbpd.conf && sudo dracut --regenerate-all -f" | tee -a "$OUTPUT_FILE"
        RECS_PRINTED=1
    fi
    if jk | grep -qi 'ACPI: thermal: \[Firmware Bug\]'; then
        echo "- Firmware: ACPI thermal table warnings detected. Check BIOS/EC updates; if temps/fans are OK, this is usually benign." | tee -a "$OUTPUT_FILE"
        RECS_PRINTED=1
    fi
    if command -v sensors >/dev/null 2>&1 && sensors 2>/dev/null | grep -qi 'spd5118.*ALARM'; then
        echo "- Sensors: DDR5 SPD temp shows ALARM. Likely threshold quirk; add an /etc/sensors.d override to raise temp1_max or ignore that sensor." | tee -a "$OUTPUT_FILE"
        RECS_PRINTED=1
    fi

    # Fallback if nothing printed
    if [ "$RECS_PRINTED" -eq 0 ]; then
        echo "- LOW: No significant hardware errors detected in current boot" | tee -a "$OUTPUT_FILE"
    fi

    echo "" | tee -a "$OUTPUT_FILE"
    echo "=== Hardware Diagnostic Completed ===" | tee -a "$OUTPUT_FILE"
    echo "Full report saved to: $OUTPUT_FILE" | tee -a "$OUTPUT_FILE"

    # Machine-readable summaries for CI scraping
    echo "SUMMARY critical=$critical_errors hw=$hw_errors usb=$usb_errors exit=$EXIT_CODE" >> "$OUTPUT_FILE"
    printf 'JSON {"critical":%s,"hardware":%s,"usb":%s,"exit":%s,"thresholds":{"crit":%s,"hw":%s,"usb":%s},"strict":%s}\n' \
        "$critical_errors" "$hw_errors" "$usb_errors" "$EXIT_CODE" \
        "$CRIT_THRESH" "$HW_THRESH" "$USB_THRESH" "$STRICT" | tee -a "$OUTPUT_FILE" >/dev/null
}

#========================
# Script Entry
#========================
trap "signal_exit TERM" TERM
trap "signal_exit HUP"  HUP
trap "signal_exit INT"  INT

# Parse args
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0;;
        -o|--output) OUTPUT_FILE="$2"; shift 2;;
        -p|--post-failure) POST_FAILURE=1; shift;;
        -m|--check-memory) CHECK_MEMORY=1; shift;;
        -d|--check-disk) CHECK_DISK=1; shift;;
        -v|--detailed) CHECK_DETAILED=1; shift;;
        -l|--logs-only) CHECK_LOGS_ONLY=1; shift;;
        -q|--quiet) VERBOSE=0; shift;;
        *) echo "Unknown option: $1"; usage; exit 1;;
    esac
done

# Default output file
[ -z "$OUTPUT_FILE" ] && OUTPUT_FILE="/tmp/hw-diagnostic-$(date +%Y%m%d-%H%M%S).txt"

# Init output (fail fast)
: > "$OUTPUT_FILE" 2>/dev/null || { echo "Cannot write $OUTPUT_FILE"; exit 1; }

# Build ignore filters and clean up on exit
init_ignore
trap 'rm -f "$COMPILED_IGNORE"' EXIT

# Checks
check_prerequisites
check_root

# Run
execute

verbose "Hardware diagnostic completed successfully."
verbose "Report saved to: $OUTPUT_FILE"
exit $EXIT_CODE
