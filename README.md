UNTESTED WORK IN PROGRESS DO NOT USE IF YOU ARE UNWILLING TO EXCEPT RISK OF TOTAL LOSS OF EQUIPMENT!!!
FTAA — Universal Hardened Auto-Upgrader for FreshTomato & Tomato64

FTAA (FTAA.sh) is a zero-dependency, POSIX-compliant shell upgrader designed for routers running FreshTomato (ARM and MIPS) and Tomato64 (x86_64, ARM64, Raspberry Pi 4/5, Banana Pi BPI-R3, GL.iNet GL-MT6000, and Broadcom bcm53xx).
It automatically detects your firmware family, hardware target, SDK, and release channel, verifies cryptographic hashes before touching flash memory, creates pre-upgrade NVRAM and bootloader backups on external storage, and supports safe dry-run testing.

Key Features

• Automatic Platform & Target Detection: Identifies FreshTomato (freshtomato-arm / freshtomato-mips) vs. Tomato64 (Releases / Nightly), matching your exact board, sub-architecture (x86_64_v1, x86_64_v2), SDK (K26ARM, ARM_NG, K26RT-N, K26RT-AC), and build variant (AIO, VPN, Mini, Max, etc.).
• Pre-Upgrade Backups (ftaa_backups/): Automatically saves native NVRAM .cfg configuration backups, key-value NVRAM dumps, Tomato64 file-backed /nvram archives, and raw nvram / cfe bootloader MTD partitions (on Broadcom boards) before flashing.
• Cryptographic & DNS Integrity: Verifies SHA256SUM / sha256.txt (with MD5SUM fallback on older FreshTomato releases) and compares local DNS resolution against a 8.8.8.8 canary before downloading.
• BusyBox-Universal Portability: Built strictly with POSIX sh (ash) and standard awk constructs—works across all BusyBox versions and FAT32, exFAT, NTFS, or ext4 USB drives without requiring chmod +x.
• Persistent Multi-Target Logging: Captures existing FTAA syslog entries and writes timestamped audit logs directly to ftaa_upgrader.log on your external storage drive alongside syslog and SSH console output.

Prerequisites

1. External Read-Write Storage: A USB flash drive, SD card, or secondary partition mounted under /tmp/mnt/*, /mnt/*, /media/*, or /opt with at least 250 MB (256000 KB) of free space.
2. Router Firmware: FreshTomato (ARM or MIPS) or Tomato64 (x86_64, ARM64, or bcm53xx).

Installation


1. Save FTAA.sh to Your External Storage

Save the complete FTAA.sh script to the root directory of your mounted external drive (for example, /tmp/mnt/USB/FTAA.sh or /mnt/USB/FTAA.sh).
Windows Users: Ensure the file uses Unix (LF) line endings rather than Windows (CRLF). If needed, run the following command once over SSH:
sh
sed -i 's/\r$//' /tmp/mnt/*/FTAA.sh
Use code with caution.

2. Run a Dry-Run Test First (Recommended)

By default, SIMULATION_MODE=1 is enabled at the top of FTAA.sh. This runs the full discovery, download, checksum check, .zip extraction, and backup workflow without writing to firmware flash.
Connect to your router via SSH and run:
sh
sh -n /tmp/mnt/*/FTAA.sh
sh /tmp/mnt/*/FTAA.sh
Use code with caution.
(Replace /tmp/mnt/* with /mnt/* if your build mounts USB drives under /mnt.)
Inspect the log file on your USB drive to verify your board, version, and backups resolved properly:
sh
cat /tmp/mnt/*/ftaa_upgrader.log
ls -lh /tmp/mnt/*/ftaa_backups/
Use code with caution.

3. Enable Live Upgrades

Once your dry-run succeeds cleanly, open FTAA.sh and change line 12 from:
sh
SIMULATION_MODE=1
Use code with caution.
to:
sh
SIMULATION_MODE=0
Use code with caution.

Automating via the Web GUI Scheduler

To run FTAA.sh automatically on a schedule (for example, once a week at 3:30 AM):
1. Log in to your router's Web GUI and go to Administration > Scheduler.
2. Enable an unused custom schedule slot (e.g., Custom 1).
3. Choose your preferred time and day(s).
4. Paste the Scheduler Script (ScheduleScriptFTAA) into the command box:sh
#!/bin/sh
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/opt/sbin:/opt/bin"

IFS='
'
for RAW_MNT in $(awk '$4 ~ /(^|,)rw(,|$)/ && $2 ~ /^\/(tmp\/mnt\/|mnt\/|media\/|opt$)/ {print $2}' /proc/mounts); do
    MNT=$(awk -v r="$RAW_MNT" 'BEGIN { gsub(/\\040/, " ", r); print r }')
    [ -d "$MNT" ] || continue
    if [ -f "$MNT/FTAA.sh" ]; then
        /bin/sh "$MNT/FTAA.sh"
        exit $?
    fi
done

if command -v logger >/dev/null 2>&1; then
    logger -t "FTAA_SCHEDULER" "ERROR: FTAA.sh not found on any active external read-write mount." 2>/dev/null || true
fi
printf '[FTAA_SCHEDULER] ERROR: FTAA.sh not found on any active external read-write mount.\n'
exit 1
Use code with caution.
5. Click Save at the bottom of the page.

Configuration Options (FTAA.sh)


Variable	Default	Description
SIMULATION_MODE
	1	1 = Dry-run mode (downloads, verifies, and backs up without flashing). 0 = Live flash and reboot.
DNS_CANARY
	"8.8.8.8"	Public DNS resolver used to cross-check domain resolution against DNS hijacking.
MIN_FREE_KB
	256000	Minimum free space in KB required on the external storage drive (256000 = ~250 MB).
LOG_TAG
	"FTAA_UPGRADER"	Tag prefix used for syslog and ftaa_upgrader.log entries.


Files Created on Your USB Drive

• ftaa_upgrader.log — Persistent audit log of all upgrade checks, hash verifications, and errors.
• ftaa_backups/ — Timestamped pre-upgrade NVRAM (.cfg / .txt / .tar.gz) and CFE bootloader (.bin) backups.
• ftaa_tmp/ & ftaa_lock/ — Temporary workspace and atomic PID lock directory (automatically cleaned up on exit).

Safety Notes

• Power Stability: Always keep your router connected to a reliable power source or UPS during scheduled upgrade windows.
• Major Release Notes: Check FreshTomato or Tomato64 release announcements before major version jumps in case a specific release requires a manual NVRAM erase after upgrading.
