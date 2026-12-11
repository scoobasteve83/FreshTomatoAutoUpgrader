#!/bin/sh
# ==============================================================================
# Universal Hardened Auto-Upgrader for FreshTomato & Tomato64
# Supports:
#   - FreshTomato (freshtomato-arm & freshtomato-mips -> .zip extraction)
#   - Tomato64 (x86_64, ARM64, Broadcom bcm53xx -> .tzst / .trx / .bin)
#   - Pre-Upgrade Native NVRAM & CFE Bootloader Backups
# ==============================================================================
# UNTESTED DO NOT USE IT MAY BREAK YOUR ROUTER!!!!

export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/opt/sbin:/opt/bin"

SIMULATION_MODE=1
DNS_CANARY="8.8.8.8"
MIN_FREE_KB=256000  # Require at least 250 MB free on external USB/storage
LOG_TAG="FTAA_UPGRADER"
LOG_FILE=""         # Auto-assigned to $BEST_MNT/ftaa_upgrader.log below

log_msg() {
    LOG_MSG_TEXT="$1"
    LOG_MSG_STAMP=$(date +"%Y-%m-%d %H:%M:%S" 2>/dev/null) || LOG_MSG_STAMP=$(date 2>/dev/null)
    [ -z "$LOG_MSG_STAMP" ] && LOG_MSG_STAMP="no-date"
    if command -v logger >/dev/null 2>&1; then
        logger -t "$LOG_TAG" "$LOG_MSG_TEXT" 2>/dev/null || true
    fi
    if [ -n "$LOG_FILE" ]; then
        { printf '%s [%s] %s\n' "$LOG_MSG_STAMP" "$LOG_TAG" "$LOG_MSG_TEXT" >> "$LOG_FILE"; } 2>/dev/null || true
    fi
    printf '[%s] %s\n' "$LOG_TAG" "$LOG_MSG_TEXT"
}
# ------------------------------------------------------------------------------
# STEP 1: Dynamic External Storage Discovery via /proc/mounts (Excludes /jffs)
# ------------------------------------------------------------------------------
BEST_MNT=""
BEST_FREE=0

while read -r DEV RAW_MNT FSTYPE OPTS REST; do
    case ",$OPTS," in
        *,rw,*) ;;
        *) continue ;;
    esac
    MNT=$(printf '%s\n' "$RAW_MNT" | sed 's/\\040/ /g')
    case "$MNT" in
        /tmp/mnt/*|/mnt/*|/media/*|/opt)
            [ -d "$MNT" ] || continue
            AVAIL=$(df -Pk "$MNT" 2>/dev/null | awk '
                END {
                    for (i = 1; i <= NF; i++) {
                        if ($i ~ /^[0-9]+%$/ && i >= 2) {
                            print $(i - 1)
                            exit
                        }
                    }
                }
            ')
            case "$AVAIL" in
                ''|*[!0-9]*) continue ;;
            esac
            if AVAIL="$AVAIL" awk 'BEGIN { exit !(length(ENVIRON["AVAIL"]) > 9) }'; then
                AVAIL=1000000000
            fi
            if [ "$AVAIL" -gt "$BEST_FREE" ]; then
                BEST_FREE="$AVAIL"
                BEST_MNT="$MNT"
            fi
            ;;
    esac
done < /proc/mounts

if [ -z "$BEST_MNT" ] || [ "$BEST_FREE" -lt "$MIN_FREE_KB" ]; then
    log_msg "ERROR: No external rw storage found with >=${MIN_FREE_KB}KB free (Best: ${BEST_MNT:-none} at ${BEST_FREE}KB)."
    exit 1
fi

SYS_LOG_SRC=""
if command -v nvram >/dev/null 2>&1; then
    NVRAM_LOG_PATH=$(nvram get log_file_path 2>/dev/null)
    if [ -n "$NVRAM_LOG_PATH" ]; then
        if [ -f "$NVRAM_LOG_PATH" ] && [ -r "$NVRAM_LOG_PATH" ]; then
            SYS_LOG_SRC="$NVRAM_LOG_PATH"
        elif [ -d "$NVRAM_LOG_PATH" ]; then
            for SUB_LOG in messages syslog; do
                if [ -f "$NVRAM_LOG_PATH/$SUB_LOG" ] && [ -r "$NVRAM_LOG_PATH/$SUB_LOG" ]; then
                    SYS_LOG_SRC="$NVRAM_LOG_PATH/$SUB_LOG"
                    break
                fi
            done
        fi
    fi
fi

if [ -z "$SYS_LOG_SRC" ]; then
    for CAND_LOG in /var/log/messages /tmp/var/log/messages /var/log/syslog /tmp/syslog; do
        if [ -f "$CAND_LOG" ] && [ -r "$CAND_LOG" ]; then
            SYS_LOG_SRC="$CAND_LOG"
            break
        fi
    done
fi

USB_LOG="$BEST_MNT/ftaa_upgrader.log"
if [ ! -f "$USB_LOG" ]; then
    { : > "$USB_LOG"; } 2>/dev/null || true
    if [ -w "$USB_LOG" ]; then
        if [ -n "$SYS_LOG_SRC" ]; then
            awk '/FTAA_UPGRADER|FTAA_SCHEDULER/' "$SYS_LOG_SRC" >> "$USB_LOG" 2>/dev/null || true
        elif command -v logread >/dev/null 2>&1; then
            logread 2>/dev/null | awk '/FTAA_UPGRADER|FTAA_SCHEDULER/' >> "$USB_LOG" 2>/dev/null || true
        fi
    fi
fi
[ -w "$USB_LOG" ] && LOG_FILE="$USB_LOG"

LOCK_DIR="$BEST_MNT/ftaa_lock"
WORK_DIR="$BEST_MNT/ftaa_tmp"
BACKUP_DIR="$BEST_MNT/ftaa_backups"

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    OLD_PID=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        log_msg "ERROR: Another active instance of FTAA.sh (PID $OLD_PID) is running. Aborting."
        exit 1
    else
        log_msg "INFO: Clearing stale lock directory from previous interrupted run."
        rm -rf "$LOCK_DIR"
        mkdir "$LOCK_DIR" || { log_msg "ERROR: Unable to recreate lock directory."; exit 1; }
    fi
fi
printf '%s\n' "$$" > "$LOCK_DIR/pid"

cleanup() {
    rm -rf "$WORK_DIR" "$LOCK_DIR"
}
trap cleanup EXIT

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR" "$BACKUP_DIR" || { log_msg "ERROR: Failed to create directories on $BEST_MNT."; exit 1; }
log_msg "Workspace initialized: $WORK_DIR (${BEST_FREE}KB free) | Syslog source: ${SYS_LOG_SRC:-logread/ring-buffer} | USB log: ${LOG_FILE:-disabled}"

# ------------------------------------------------------------------------------
# STEP 2: Resilient DNS & HTTPS Helpers
# ------------------------------------------------------------------------------
verify_dns() {
    TARGET_HOST="$1"
    if command -v nslookup >/dev/null 2>&1; then
        LOCAL_IPS=$(nslookup "$TARGET_HOST" 2>/dev/null | awk '
            BEGIN { in_server = 0 }
            /^Server:/ { in_server = 1; next }
            /^Name:/ { in_server = 0; next }
            /^Address/ {
                if (in_server == 1) { in_server = 0; next }
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $i
                }
            }
        ')
        CANARY_IPS=$(nslookup "$TARGET_HOST" "$DNS_CANARY" 2>/dev/null | awk '
            BEGIN { in_server = 0 }
            /^Server:/ { in_server = 1; next }
            /^Name:/ { in_server = 0; next }
            /^Address/ {
                if (in_server == 1) { in_server = 0; next }
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $i
                }
            }
        ')
        if [ -n "$LOCAL_IPS" ] && [ -n "$CANARY_IPS" ]; then
            DNS_MATCH=0
            for LIP in $LOCAL_IPS; do
                if [ "$DNS_MATCH" -eq 0 ]; then
                    for CIP in $CANARY_IPS; do
                        if [ "$LIP" = "$CIP" ]; then
                            DNS_MATCH=1
                            break
                        fi
                    done
                fi
            done
            if [ "$DNS_MATCH" -eq 0 ]; then
                log_msg "ERROR: DNS mismatch for $TARGET_HOST (Local: $LOCAL_IPS vs Canary: $CANARY_IPS). Aborting."
                exit 1
            fi
        fi
    else
        log_msg "INFO: nslookup not present on this build; skipping DNS canary."
    fi
}

fetch_url() {
    URL="$1"
    OUT="$2"
    CA_ARG=""
    for CA_FILE in /etc/ssl/certs/ca-certificates.crt /opt/etc/ssl/certs/ca-certificates.crt; do
        if [ -r "$CA_FILE" ]; then
            CA_ARG="--cacert $CA_FILE"
            break
        fi
    done

    if command -v curl >/dev/null 2>&1; then
        if [ -n "$CA_ARG" ]; then
            curl -fsSL $CA_ARG --connect-timeout 15 --max-time 300 "$URL" -o "$OUT" 2>/dev/null && [ -s "$OUT" ] && return 0
        else
            curl -fsSL --connect-timeout 15 --max-time 300 "$URL" -o "$OUT" 2>/dev/null && [ -s "$OUT" ] && return 0
        fi
        curl -fsSLk --connect-timeout 15 --max-time 300 "$URL" -o "$OUT" 2>/dev/null && [ -s "$OUT" ] && return 0
    fi

    if command -v wget >/dev/null 2>&1; then
        wget -q -O "$OUT" "$URL" 2>/dev/null && [ -s "$OUT" ] && return 0
        wget -q --no-check-certificate -O "$OUT" "$URL" 2>/dev/null && [ -s "$OUT" ] && return 0
    fi

    if command -v uclient-fetch >/dev/null 2>&1; then
        uclient-fetch -q -O "$OUT" "$URL" 2>/dev/null && [ -s "$OUT" ] && return 0
        uclient-fetch -q --no-check-certificate -O "$OUT" "$URL" 2>/dev/null && [ -s "$OUT" ] && return 0
    fi

    rm -f "$OUT"
    log_msg "ERROR: Failed to fetch $URL via curl, wget, or uclient-fetch."
    return 1
}

# ------------------------------------------------------------------------------
# STEP 3: Detect OS Family & Hardware Target
# ------------------------------------------------------------------------------
OS_VER=""
MODEL_NAME=""
if command -v nvram >/dev/null 2>&1; then
    OS_VER=$(nvram get os_version 2>/dev/null)
    MODEL_NAME=$(nvram get t_model_name 2>/dev/null)
    [ -z "$MODEL_NAME" ] && MODEL_NAME=$(nvram get model 2>/dev/null)
    [ -z "$MODEL_NAME" ] && MODEL_NAME=$(nvram get productid 2>/dev/null)
fi
case "$MODEL_NAME" in
    ""|unknown|Unknown|UNKNOWN|"To Be Filled By O.E.M."|"Default string")
        MODEL_NAME=$(awk -F'=' '/^TOMATO64_BOARD=/ {gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null)
        ;;
esac
ARCH=$(uname -m)
OS_RELEASE=$(cat /etc/os-release 2>/dev/null)

UPGRADE_BIN=$(command -v upgrade 2>/dev/null)
MTD_BIN=$(command -v mtd-write 2>/dev/null)

OS_LOWER=$(printf '%s\n' "$OS_VER $OS_RELEASE" | tr 'A-Z' 'a-z')
case "$OS_LOWER" in
    *tomato64*) FW_FAMILY="TOMATO64" ;;
    *)
        if [ -n "$UPGRADE_BIN" ]; then
            FW_FAMILY="TOMATO64"
        elif [ -n "$MTD_BIN" ]; then
            FW_FAMILY="FRESHTOMATO"
        else
            log_msg "ERROR: Unsupported OS or missing flash binary ($ARCH). Aborting."
            exit 1
        fi
        ;;
esac

log_msg "System detected -> OS: $FW_FAMILY | Arch: $ARCH | Model: ${MODEL_NAME:-unknown} | Version: ${OS_VER:-unknown}"

# ------------------------------------------------------------------------------
# STEP 3.5: Pre-Upgrade Native NVRAM & Bootloader Backup (OS-Aware)
# ------------------------------------------------------------------------------
backup_system() {
    SAFE_MODEL=$(printf '%s\n' "${MODEL_NAME:-$ARCH}" | tr ' ' '_' | tr -cd 'A-Za-z0-9_-' | sed 's/__*/_/g; s/^_//; s/_$//')
    [ -z "$SAFE_MODEL" ] && SAFE_MODEL="router"
    STAMP=$(date +"%Y%m%d-%H%M%S" 2>/dev/null) || STAMP="nodate"
    [ -z "$STAMP" ] && STAMP="nodate"
    NVRAM_CFG="$BACKUP_DIR/backup_${SAFE_MODEL}_${STAMP}_nvram.cfg"
    NVRAM_TXT="$BACKUP_DIR/backup_${SAFE_MODEL}_${STAMP}_nvram.txt"
    NVRAM_FS_TAR="$BACKUP_DIR/backup_${SAFE_MODEL}_${STAMP}_nvram_fs.tar.gz"
    NVRAM_MTD_BIN="$BACKUP_DIR/backup_${SAFE_MODEL}_${STAMP}_nvram_mtd.bin"
    CFE_OUT="$BACKUP_DIR/backup_${SAFE_MODEL}_${STAMP}_cfe.bin"

    command -v nvram >/dev/null 2>&1 && { nvram commit >/dev/null 2>&1 || true; }

    NVRAM_OK=0
    if command -v nvram >/dev/null 2>&1; then
        if nvram save "$NVRAM_CFG" >/dev/null 2>&1 && [ -s "$NVRAM_CFG" ]; then
            log_msg "NVRAM native .cfg backup saved: $NVRAM_CFG"
            NVRAM_OK=1
        else
            rm -f "$NVRAM_CFG"
            if nvram backup "$NVRAM_CFG" >/dev/null 2>&1 && [ -s "$NVRAM_CFG" ]; then
                log_msg "NVRAM binary backup saved: $NVRAM_CFG"
                NVRAM_OK=1
            else
                rm -f "$NVRAM_CFG"
                { nvram show 2>/dev/null | awk '/=/' > "$NVRAM_TXT"; } 2>/dev/null || true
                if [ -s "$NVRAM_TXT" ]; then
                    log_msg "NVRAM key-value backup saved: $NVRAM_TXT"
                    NVRAM_OK=1
                else
                    rm -f "$NVRAM_TXT"
                fi
            fi
        fi
    fi

    if [ "$FW_FAMILY" = "TOMATO64" ]; then
        T64_NVRAM_PATHS=""
        for P in /nvram /nvram.db /etc/nvram /etc/nvram.db; do
            [ -e "$P" ] && T64_NVRAM_PATHS="$T64_NVRAM_PATHS $P"
        done
        if [ -n "$T64_NVRAM_PATHS" ] && command -v tar >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1; then
            { tar -cf - $T64_NVRAM_PATHS 2>/dev/null | gzip > "$NVRAM_FS_TAR"; } 2>/dev/null || true
            if [ -s "$NVRAM_FS_TAR" ]; then
                log_msg "Tomato64 file-backed NVRAM archive saved: $NVRAM_FS_TAR ($T64_NVRAM_PATHS)"
                NVRAM_OK=1
            else
                rm -f "$NVRAM_FS_TAR"
            fi
        fi
    fi

    if [ -r /proc/mtd ]; then
        NVRAM_MTD=$(awk -F':' '/"nvram"/ {print $1; exit}' /proc/mtd)
        if [ -n "$NVRAM_MTD" ] && [ -e "/dev/$NVRAM_MTD" ]; then
            dd if="/dev/$NVRAM_MTD" of="$NVRAM_MTD_BIN" bs=64k 2>/dev/null || true
            if [ -s "$NVRAM_MTD_BIN" ]; then
                log_msg "NVRAM raw MTD backup saved: $NVRAM_MTD_BIN (/dev/$NVRAM_MTD)"
                NVRAM_OK=1
            else
                rm -f "$NVRAM_MTD_BIN"
            fi
        fi

        CFE_MTD=$(awk -F':' '/"(boot|cfe)"/ {print $1; exit}' /proc/mtd)
        if [ -n "$CFE_MTD" ] && [ -e "/dev/$CFE_MTD" ]; then
            if command -v nanddump >/dev/null 2>&1 && grep "nand" /proc/mtd >/dev/null 2>&1; then
                nanddump -q -f "$CFE_OUT" "/dev/$CFE_MTD" 2>/dev/null || true
            else
                dd if="/dev/$CFE_MTD" of="$CFE_OUT" bs=64k 2>/dev/null || true
            fi

            if [ -s "$CFE_OUT" ]; then
                log_msg "CFE bootloader backup saved: $CFE_OUT (/dev/$CFE_MTD)"
            else
                log_msg "WARNING: CFE dump from /dev/$CFE_MTD produced an empty file."
                rm -f "$CFE_OUT"
            fi
        fi
    fi

    if [ "$NVRAM_OK" -eq 0 ]; then
        log_msg "ERROR: All NVRAM backup methods failed. Aborting upgrade for safety."
        exit 1
    fi
}
# ------------------------------------------------------------------------------
# STEP 4A: Tomato64 Pipeline (files -> Releases OR Nightly)
# ------------------------------------------------------------------------------
# --- [4A1] Board Discovery & Channel Lock ---
run_tomato64() {
    [ -z "$UPGRADE_BIN" ] && { log_msg "ERROR: Tomato64 upgrade binary not found."; exit 1; }
    T64_DOMAIN=$(printf '%s.%s' "tomato64" "org")
    verify_dns "$T64_DOMAIN"

    T64_ROOT="https://${T64_DOMAIN}/files"
    ROOT_HTML="$WORK_DIR/t64_root.html"

    fetch_url "$T64_ROOT/" "$ROOT_HTML" || {
        log_msg "ERROR: Failed to reach $T64_ROOT/."
        exit 1
    }

    BOARDS=$(awk '{
        line=$0
        while (match(line, /href="[^"<>?]+(\/)?"/)) {
            h=substr(line, RSTART+6, RLENGTH-7)
            sub(/\/$/, "", h)
            sub(/.*\//, "", h)
            if (h != "" && h != "." && h != ".." && h != "files" && index(h, ".") == 0) print h
            line=substr(line, RSTART+RLENGTH)
        }
    }' "$ROOT_HTML" | sort -u)

    BOARD_HINT=$(awk -F'=' '/^TOMATO64_BOARD=/ {gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null)
    [ -z "$BOARD_HINT" ] && BOARD_HINT="$MODEL_NAME"

    HINT_NORM=$(printf '%s\n' "$BOARD_HINT" | tr -cd 'A-Za-z0-9' | tr 'a-z' 'A-Z')
    BOARD_DIR=""
    if [ -n "$HINT_NORM" ]; then
        for B in $BOARDS; do
            B_NORM=$(printf '%s\n' "$B" | tr -cd 'A-Za-z0-9' | tr 'a-z' 'A-Z')
            if [ "$B_NORM" = "$HINT_NORM" ]; then
                BOARD_DIR="$B"
                break
            fi
            case "$HINT_NORM" in
                ????*)
                    case "$B_NORM" in
                        *"$HINT_NORM"*) BOARD_DIR="$B"; break ;;
                    esac
                    ;;
            esac
            case "$B_NORM" in
                ????*)
                    case "$HINT_NORM" in
                        *"$B_NORM"*) BOARD_DIR="$B"; break ;;
                    esac
                    ;;
            esac
        done
    fi

    if [ -z "$BOARD_DIR" ] && [ -n "$HINT_NORM" ]; then
        case "$HINT_NORM" in
            *RASPBERRYPI5*|*RPI5*)
                for B in $BOARDS; do
                    B_UP=$(printf '%s\n' "$B" | tr 'a-z' 'A-Z')
                    [ "$B_UP" = "RPI5" ] && { BOARD_DIR="$B"; break; }
                done
                ;;
            *RASPBERRYPI4*|*RPI4*)
                for B in $BOARDS; do
                    B_UP=$(printf '%s\n' "$B" | tr 'a-z' 'A-Z')
                    [ "$B_UP" = "RPI4" ] && { BOARD_DIR="$B"; break; }
                done
                ;;
        esac
    fi

    if [ -z "$BOARD_DIR" ]; then
        case "$ARCH" in
            x86_64)
                for B in $BOARDS; do
                    B_LO=$(printf '%s\n' "$B" | tr 'A-Z' 'a-z')
                    [ "$B_LO" = "x86_64" ] && { BOARD_DIR="$B"; break; }
                done
                ;;
            aarch64)
                for B in $BOARDS; do
                    B_LO=$(printf '%s\n' "$B" | tr 'A-Z' 'a-z')
                    case "$B_LO" in
                        arm64*|aarch64*) BOARD_DIR="$B"; break ;;
                    esac
                done
                ;;
            armv7l)
                MODEL_SHORT=$(printf '%s\n' "$MODEL_NAME" | awk '{print $NF}' | tr -cd 'A-Za-z0-9' | tr 'a-z' 'A-Z')
                if [ -n "$MODEL_SHORT" ]; then
                    for B in $BOARDS; do
                        B_UP=$(printf '%s\n' "$B" | tr 'a-z' 'A-Z')
                        case "$B_UP" in
                            *"$MODEL_SHORT"*) BOARD_DIR="$B"; break ;;
                        esac
                    done
                fi
                ;;
        esac
    fi

    if [ -z "$BOARD_DIR" ]; then
        log_msg "ERROR: Could not match board directory on $T64_DOMAIN for Model='$MODEL_NAME' Arch='$ARCH'."
        exit 1
    fi

    T64_OS_LO=$(printf '%s\n' "$OS_VER $OS_RELEASE" | tr 'A-Z' 'a-z')
    case "$T64_OS_LO" in
        *nightly*) T64_CHANNEL="Nightly" ;;
        *)
            if RAW_OS="$T64_OS_LO" awk 'BEGIN { exit !(ENVIRON["RAW_OS"] ~ /(-[0-9][0-9]-[0-9][0-9]-20[0-9][0-9]|20[0-9][0-9][0-9][0-9][0-9][0-9])/) }'; then
                T64_CHANNEL="Nightly"
            else
                T64_CHANNEL="Releases"
            fi
            ;;
    esac

    log_msg "Tomato64 Board: $BOARD_DIR | Locked Channel: $T64_CHANNEL"
    # --- [4A2] Version Resolution & Payload Selection ---
    if [ "$T64_CHANNEL" = "Nightly" ]; then
        CHAN_URL="$T64_ROOT/$BOARD_DIR/Nightly"
        CHAN_HTML="$WORK_DIR/t64_nightly.html"
        fetch_url "$CHAN_URL/" "$CHAN_HTML" || { log_msg "ERROR: Could not list $CHAN_URL/."; exit 1; }

        LATEST_NIGHTLY=$(awk '{
            line=$0
            while (match(line, /href="[^"<>?]*[0-9][0-9]-[0-9][0-9]-20[2-9][0-9](\/)?"/)) {
                seg=substr(line, RSTART, RLENGTH)
                if (match(seg, /[0-9][0-9]-[0-9][0-9]-20[2-9][0-9]/)) print substr(seg, RSTART, RLENGTH)
                line=substr(line, RSTART+RLENGTH)
            }
        }' "$CHAN_HTML" | sort -u | awk -F'-' '{print $3$1$2 " " $0}' | sort -n | tail -n1 | awk '{print $2}')

        if [ -z "$LATEST_NIGHTLY" ]; then
            log_msg "ERROR: No MM-DD-YYYY nightly folders found at $CHAN_URL/."
            exit 1
        fi

        case "$OS_VER $OS_RELEASE" in
            *"$LATEST_NIGHTLY"*)
                log_msg "Tomato64 Nightly is already up to date ($LATEST_NIGHTLY)."
                exit 0
                ;;
        esac

        BUILD_URL="$CHAN_URL/$LATEST_NIGHTLY"
        log_msg "New Tomato64 Nightly found: $LATEST_NIGHTLY"
    else
        CHAN_URL="$T64_ROOT/$BOARD_DIR/Releases"
        CHAN_HTML="$WORK_DIR/t64_years.html"
        fetch_url "$CHAN_URL/" "$CHAN_HTML" || { log_msg "ERROR: Could not list $CHAN_URL/."; exit 1; }

        LATEST_YEAR=$(awk '{
            line=$0
            while (match(line, /href="[^"<>?]*20[2-9][0-9](\/)?"/)) {
                seg=substr(line, RSTART, RLENGTH)
                if (match(seg, /20[2-9][0-9]/)) print substr(seg, RSTART, 4)
                line=substr(line, RSTART+RLENGTH)
            }
        }' "$CHAN_HTML" | sort -n | tail -n1)
        [ -z "$LATEST_YEAR" ] && { log_msg "ERROR: Could not parse release year at $CHAN_URL/."; exit 1; }

        YEAR_URL="$CHAN_URL/$LATEST_YEAR"
        YEAR_HTML="$WORK_DIR/t64_vers.html"
        fetch_url "$YEAR_URL/" "$YEAR_HTML" || { log_msg "ERROR: Could not list $YEAR_URL/."; exit 1; }

        LATEST_REL=$(YR_STR="$LATEST_YEAR" awk '
            BEGIN { yr = ENVIRON["YR_STR"] }
            {
                line=$0
                while (match(line, /href="[^"<>?]*20[2-9][0-9]\.[0-9]+(\.[0-9]+)?(\/)?"/)) {
                    seg=substr(line, RSTART, RLENGTH)
                    if (match(seg, /20[2-9][0-9]\.[0-9]+(\.[0-9]+)?/)) {
                        val=substr(seg, RSTART, RLENGTH)
                        if (index(val, yr ".") == 1) print val
                    }
                    line=substr(line, RSTART+RLENGTH)
                }
            }
        ' "$YEAR_HTML" | sort -u | awk -F'.' '{printf "%04d%04d%04d %s\n", $1, $2, $3, $0}' | sort -n | tail -n1 | awk '{print $2}')
        [ -z "$LATEST_REL" ] && { log_msg "ERROR: Could not parse release version at $YEAR_URL/."; exit 1; }

        CUR_VER=$(RAW_OS="$OS_VER" awk 'BEGIN { s = ENVIRON["RAW_OS"]; if (match(s, /20[0-9][0-9]\.[0-9]+(\.[0-9]+)?/)) print substr(s, RSTART, RLENGTH) }')
        if [ -n "$CUR_VER" ]; then
            IS_NEWER=$(C_VER="$CUR_VER" L_VER="$LATEST_REL" awk 'BEGIN {
                split(ENVIRON["C_VER"], a, "."); split(ENVIRON["L_VER"], b, ".");
                cv = a[1]*10000 + a[2]*100 + a[3];
                lv = b[1]*10000 + b[2]*100 + b[3];
                print (lv > cv) ? "1" : "0";
            }')
            if [ "$IS_NEWER" = "0" ]; then
                log_msg "Tomato64 Release is already up to date ($CUR_VER)."
                exit 0
            fi
        fi

        BUILD_URL="$YEAR_URL/$LATEST_REL"
        log_msg "New Tomato64 Release found: ${CUR_VER:-unknown} -> $LATEST_REL"
    fi

    BUILD_HTML="$WORK_DIR/t64_build.html"
    fetch_url "$BUILD_URL/" "$BUILD_HTML" || { log_msg "ERROR: Failed to list $BUILD_URL/."; exit 1; }

    T64_FILES=$(awk '{
        line=$0
        while (match(line, /tomato64-[^"<> ]+\.(tzst|trx|bin)/)) {
            print substr(line, RSTART, RLENGTH)
            line=substr(line, RSTART+RLENGTH)
        }
    }' "$BUILD_HTML" | sort -u)

    SUB_ARCH=""
    if [ "$BOARD_DIR" = "x86_64" ]; then
        if RAW_OS="$OS_VER $OS_RELEASE" awk 'BEGIN { exit !index(ENVIRON["RAW_OS"], "x86_64_v2") }'; then
            SUB_ARCH="x86_64_v2"
        else
            SUB_ARCH="x86_64_v1"
        fi
    fi

    BOOT_FILTER=""
    if [ "$BOARD_DIR" = "x86_64" ]; then
        if [ -d /sys/firmware/efi ]; then
            BOOT_FILTER="uefi"
        else
            BOOT_FILTER="bios"
        fi
    fi

    ARCH_CANDS="${SUB_ARCH:-any}"
    [ "$SUB_ARCH" = "x86_64_v2" ] && ARCH_CANDS="x86_64_v2 x86_64_v1"

    FW_NAME=""
    for A_CAND in $ARCH_CANDS; do
        for F in $T64_FILES; do
            F_LO=$(printf '%s\n' "$F" | tr 'A-Z' 'a-z')
            case "$F_LO" in
                *-update.tzst)
                    if [ "$A_CAND" = "x86_64_v2" ]; then
                        case "$F_LO" in *x86_64_v2*) ;; *) continue ;; esac
                    elif [ "$A_CAND" = "x86_64_v1" ]; then
                        case "$F_LO" in *x86_64_v2*) continue ;; esac
                    fi
                    if [ "$BOOT_FILTER" = "uefi" ]; then
                        case "$F_LO" in *uefi*) FW_NAME="$F"; break ;; esac
                    elif [ "$BOOT_FILTER" = "bios" ]; then
                        case "$F_LO" in *uefi*) continue ;; *) FW_NAME="$F"; break ;; esac
                    else
                        FW_NAME="$F"; break
                    fi
                    ;;
            esac
        done
        [ -n "$FW_NAME" ] && break
    done

    if [ -z "$FW_NAME" ] && [ -z "$BOOT_FILTER" ]; then
        FW_NAME=$(printf '%s\n' "$T64_FILES" | awk 'index($0, "-update.tzst") {print; exit}')
    fi
    [ -z "$FW_NAME" ] && FW_NAME=$(printf '%s\n' "$T64_FILES" | awk 'index($0, "sysupgrade") && /\.trx$/ {print; exit}')
    [ -z "$FW_NAME" ] && FW_NAME=$(printf '%s\n' "$T64_FILES" | awk '/\.trx$/ {print; exit}')
    [ -z "$FW_NAME" ] && FW_NAME=$(printf '%s\n' "$T64_FILES" | awk '/\.bin$/ {print; exit}')

    if [ -z "$FW_NAME" ]; then
        log_msg "ERROR: No valid sysupgrade .tzst / .trx / .bin payload found in $BUILD_URL/."
        exit 1
    fi

    # --- [4A3] Checksum, Payload Integrity, Backup & Native Upgrade ---
    FW_FILE="$WORK_DIR/$FW_NAME"
    fetch_url "$BUILD_URL/$FW_NAME" "$FW_FILE" || { log_msg "ERROR: Failed to download $BUILD_URL/$FW_NAME."; exit 1; }

    EXPECTED_SHA=""
    if fetch_url "$BUILD_URL/sha256.txt" "$WORK_DIR/sha256.txt"; then
        EXPECTED_SHA=$(F_STR="$FW_NAME" awk '
            BEGIN { f = ENVIRON["F_STR"] }
            length(f) > 0 {
                matched = 0; h = ""
                for (i = 1; i <= NF; i++) {
                    if ($i == f || $i == "*" f || index($i, "/" f) > 0) matched = 1
                    if (length($i) == 64 && $i ~ /^[0-9a-fA-F]+$/) h = $i
                }
                if (matched == 1 && h != "") { print h; exit }
            }
        ' "$WORK_DIR/sha256.txt" | tr 'A-Z' 'a-z')
    fi
    if [ -z "$EXPECTED_SHA" ] && fetch_url "$BUILD_URL/${FW_NAME}.sha256" "$WORK_DIR/fw.sha256"; then
        EXPECTED_SHA=$(awk '
            {
                for (i = 1; i <= NF; i++) {
                    if (length($i) == 64 && $i ~ /^[0-9a-fA-F]+$/) { print $i; exit }
                }
            }
        ' "$WORK_DIR/fw.sha256" | tr 'A-Z' 'a-z')
    fi

    ACTUAL_SHA=""
    if command -v sha256sum >/dev/null 2>&1; then
        ACTUAL_SHA=$(sha256sum "$FW_FILE" 2>/dev/null | awk '{print $1}' | tr 'A-Z' 'a-z')
    elif command -v busybox >/dev/null 2>&1; then
        ACTUAL_SHA=$(busybox sha256sum "$FW_FILE" 2>/dev/null | awk '{print $1}' | tr 'A-Z' 'a-z')
    fi
    if [ -z "$ACTUAL_SHA" ] && command -v openssl >/dev/null 2>&1; then
        ACTUAL_SHA=$(openssl dgst -sha256 "$FW_FILE" 2>/dev/null | awk '{print $NF}' | tr 'A-Z' 'a-z')
    fi

    if [ -z "$EXPECTED_SHA" ] || [ -z "$ACTUAL_SHA" ] || [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
        log_msg "ERROR: SHA256 verification failed! Expected '${EXPECTED_SHA:-missing}', got '${ACTUAL_SHA:-missing}'. Aborting."
        exit 1
    fi

    case "$FW_NAME" in
        *.tzst|*.TZST)
            if command -v zstd >/dev/null 2>&1; then
                zstd -q --test "$FW_FILE" >/dev/null 2>&1 || {
                    log_msg "ERROR: zstd integrity test failed on $FW_NAME. Aborting."
                    exit 1
                }
            fi
            if [ "$BOARD_DIR" = "x86_64" ] && command -v tar >/dev/null 2>&1; then
                HAS_GRUB=$(tar -tf "$FW_FILE" 2>/dev/null | grep -c "/boot/grub/grub.cfg" || true)
                if [ -d /sys/firmware/efi ] && [ "$HAS_GRUB" -eq 0 ]; then
                    log_msg "ERROR: System booted in UEFI mode, but $FW_NAME lacks /boot/grub/grub.cfg. Aborting."
                    exit 1
                elif [ ! -d /sys/firmware/efi ] && [ "$HAS_GRUB" -gt 0 ]; then
                    log_msg "ERROR: System booted in BIOS mode, but $FW_NAME is a UEFI image. Aborting."
                    exit 1
                fi
            fi
            ;;
        *.trx|*.TRX)
            TRX_MAGIC=$(dd if="$FW_FILE" bs=4 count=1 2>/dev/null | tr -cd 'A-Za-z0-9')
            if [ "$TRX_MAGIC" != "HDR0" ]; then
                log_msg "ERROR: Invalid Tomato64 .trx header magic ('${TRX_MAGIC:-empty}', expected 'HDR0'). Aborting."
                exit 1
            fi
            ;;
    esac

    log_msg "SHA256 & payload integrity verified ($ACTUAL_SHA) for $FW_NAME (arch=${SUB_ARCH:-$ARCH}, boot=${BOOT_FILTER:-n/a})."
    backup_system

    if [ "$SIMULATION_MODE" -eq 1 ]; then
        log_msg "DRY-RUN SUCCESSFUL: Backups saved & Tomato64 payload verified ($FW_FILE). Would run: $UPGRADE_BIN $FW_FILE"
    else
        log_msg "Preparing Tomato64 upgrade (stopping services via init)..."
        if command -v nvram >/dev/null 2>&1; then
            C_WAIT=10
            while [ -n "$(nvram get action_service 2>/dev/null)" ] && [ "$C_WAIT" -gt 0 ]; do
                C_WAIT=$((C_WAIT - 1))
                sleep 1
            done
            nvram set action_service="upgrade-start" 2>/dev/null || true
            sleep 1
            kill -s SIGUSR1 1 2>/dev/null || kill -USR1 1 2>/dev/null || true
            C_WAIT=15
            while [ -n "$(nvram get action_service 2>/dev/null)" ] && [ "$C_WAIT" -gt 0 ]; do
                C_WAIT=$((C_WAIT - 1))
                sleep 1
            done
        fi
        [ -x /usr/bin/mount_nvram ] && { /usr/bin/mount_nvram >/dev/null 2>&1 || true; }

        sync
        if [ -w /proc/sys/vm/drop_caches ]; then
            echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
        fi

        log_msg "Executing native upgrade via $UPGRADE_BIN..."
        sync
        T64_OUT="$WORK_DIR/t64_upgrade.out"
        : > "$T64_OUT"
        (
            trap '' INT TERM HUP PIPE QUIT 2>/dev/null || true
            "$UPGRADE_BIN" "$FW_FILE" > "$T64_OUT" 2>&1
        )
        UPG_RC=$?
        if [ "$UPG_RC" -eq 0 ] || grep -qi "image successfully flashed" "$T64_OUT" 2>/dev/null; then
            log_msg "Tomato64 flash completed successfully. Rebooting in 5 seconds..."
            sync
            sleep 5
            /sbin/reboot </dev/null >/dev/null 2>&1 &
            exit 0
        else
            log_msg "ERROR: $UPGRADE_BIN failed (rc=$UPG_RC). Output: $(cat "$T64_OUT" 2>/dev/null). Reboot aborted."
            exit 1
        fi
    fi
}

# ------------------------------------------------------------------------------
# STEP 4B: FreshTomato Pipeline (STRICTLY freshtomato-arm OR freshtomato-mips)
# ------------------------------------------------------------------------------
run_freshtomato() {
    FT_DOMAIN=$(printf '%s.%s' "freshtomato" "org")
    verify_dns "$FT_DOMAIN"

    CUR_VER=$(RAW_OS="$OS_VER" awk 'BEGIN { s = ENVIRON["RAW_OS"]; if (match(s, /20[0-9][0-9]\.[0-9]+/)) print substr(s, RSTART, RLENGTH) }')
    [ -z "$CUR_VER" ] && CUR_VER=$(printf '%s\n' "$OS_VER" | awk '{print $1}')
    SDK_RAW=$(RAW_OS="$OS_VER" awk 'BEGIN { s = ENVIRON["RAW_OS"]; if (match(s, /(K26|ARM)[A-Za-z0-9_-]*/)) print substr(s, RSTART, RLENGTH) }')
    [ -z "$SDK_RAW" ] && SDK_RAW=$(printf '%s\n' "$OS_VER" | awk '{print $2}')

    SDK_UP=$(printf '%s\n' "$SDK_RAW" | tr 'a-z' 'A-Z')
    case "$SDK_UP" in
        *ARM*)
            FT_BRANCH="freshtomato-arm"
            SDK_TYPE="$SDK_RAW"
            ;;
        *RT-AC*|*_RTAC*|*RTAC*)
            FT_BRANCH="freshtomato-mips"
            SDK_TYPE="K26RT-AC"
            ;;
        *RT-N*|*_RTN*|*RTN*)
            FT_BRANCH="freshtomato-mips"
            SDK_TYPE="K26RT-N"
            ;;
        *K26*)
            FT_BRANCH="freshtomato-mips"
            SDK_TYPE="K26"
            ;;
        *)
            log_msg "ERROR: Unrecognized SDK '$SDK_RAW'. Only freshtomato-arm and freshtomato-mips are supported."
            exit 1
            ;;
    esac

    VARIANT=$(RAW_OS="$OS_VER" awk 'BEGIN {
        n = split(ENVIRON["RAW_OS"], a, " ")
        for (i = n; i >= 2; i--) {
            if (a[i] ~ /^(AIO|VPN|Mini|Max|Mega|Big|Small|Lite|Custom|BT|Tor|NVRAM)/) {
                print a[i]; exit
            }
        }
        print a[n]
    }')
    VARIANT_BASE=$(RAW_VAR="$VARIANT" awk 'BEGIN { v = ENVIRON["RAW_VAR"]; sub(/-(64K|128K|256K)$/, "", v); print v }')

    BRANCH_URL="https://${FT_DOMAIN}/downloads/${FT_BRANCH}"
    YEAR_HTML="$WORK_DIR/ft_years.html"

    fetch_url "$BRANCH_URL/" "$YEAR_HTML" || {
        log_msg "ERROR: Could not reach $BRANCH_URL/."
        exit 1
    }

    LATEST_YEAR=$(awk '{
        line=$0
        while (match(line, /href="[^"<>?]*20[2-9][0-9](\/)?"/)) {
            seg=substr(line, RSTART, RLENGTH)
            if (match(seg, /20[2-9][0-9]/)) print substr(seg, RSTART, 4)
            line=substr(line, RSTART+RLENGTH)
        }
    }' "$YEAR_HTML" | sort -n | tail -n1)
    if [ -z "$LATEST_YEAR" ]; then
        log_msg "ERROR: Could not parse latest year folder from $BRANCH_URL/."
        exit 1
    fi

    YEAR_URL="$BRANCH_URL/$LATEST_YEAR"
    REL_HTML="$WORK_DIR/ft_releases.html"
    fetch_url "$YEAR_URL/" "$REL_HTML" || {
        log_msg "ERROR: Could not list releases at $YEAR_URL/."
        exit 1
    }

    LATEST_VER=$(YR_STR="$LATEST_YEAR" awk '
        BEGIN { yr = ENVIRON["YR_STR"] }
        {
            line=$0
            while (match(line, /href="[^"<>?]*20[2-9][0-9]\.[0-9]+(\/)?"/)) {
                seg=substr(line, RSTART, RLENGTH)
                if (match(seg, /20[2-9][0-9]\.[0-9]+/)) {
                    val=substr(seg, RSTART, RLENGTH)
                    if (index(val, yr ".") == 1) print val
                }
                line=substr(line, RSTART+RLENGTH)
            }
        }
    ' "$REL_HTML" | sort -u | awk -F'.' '{printf "%04d%04d %s\n", $1, $2, $0}' | sort -n | tail -n1 | awk '{print $2}')
    if [ -z "$LATEST_VER" ]; then
        log_msg "ERROR: Could not parse latest release version from $YEAR_URL/."
        exit 1
    fi

    IS_NEWER=$(C_VER="$CUR_VER" L_VER="$LATEST_VER" awk 'BEGIN {
        split(ENVIRON["C_VER"], a, "."); split(ENVIRON["L_VER"], b, ".");
        cv = a[1]*100 + a[2];
        lv = b[1]*100 + b[2];
        print (lv > cv) ? "1" : "0";
    }')
    if [ "$IS_NEWER" = "0" ]; then
        log_msg "FreshTomato is already up to date ($CUR_VER)."
        exit 0
    fi

    log_msg "Update available: $CUR_VER -> $LATEST_VER ($FT_BRANCH / $SDK_TYPE / $MODEL_NAME / $VARIANT)"

    if [ "$FT_BRANCH" = "freshtomato-mips" ]; then
        VER_URL="$YEAR_URL/$LATEST_VER/$SDK_TYPE"
    else
        VER_URL="$YEAR_URL/$LATEST_VER"
    fi

    VER_HTML="$WORK_DIR/ft_ver.html"
    fetch_url "$VER_URL/" "$VER_HTML" || { log_msg "ERROR: Failed to list $VER_URL/."; exit 1; }

    FT_ZIPS=$(awk '{
        line=$0
        while (match(line, /freshtomato-[^"<> ]+\.zip/)) {
            print substr(line, RSTART, RLENGTH)
            line=substr(line, RSTART+RLENGTH)
        }
    }' "$VER_HTML" | sort -u)

    if [ "$SDK_TYPE" = "K26RT-N" ]; then
        ASUS_SUB="Asus%20RT-Nxx%20%26%20CO"
        ASUS_HTML="$WORK_DIR/ft_ver_asus.html"
        if fetch_url "$VER_URL/$ASUS_SUB/" "$ASUS_HTML"; then
            ASUS_ZIPS=$(awk -v subp="$ASUS_SUB" '{
                line=$0
                while (match(line, /freshtomato-[^"<> ]+\.zip/)) {
                    print subp "/" substr(line, RSTART, RLENGTH)
                    line=substr(line, RSTART+RLENGTH)
                }
            }' "$ASUS_HTML" | sort -u)
            if [ -n "$ASUS_ZIPS" ]; then
                FT_ZIPS=$(printf '%s\n%s\n' "$FT_ZIPS" "$ASUS_ZIPS" | awk 'NF' | sort -u)
            fi
        fi
    fi

    # --------------------------------------------------------------------------
    # STEP 4C: Match Model Archive, Verify Hash & Extract .trx / .bin Payload
    # --------------------------------------------------------------------------
    SDK_CANDS="$SDK_TYPE"
    if [ "$FT_BRANCH" = "freshtomato-arm" ]; then
        SDK_CANDS="$SDK_TYPE ARM ARM_NG ARM7"
    fi

    VAR_CANDS="$VARIANT"
    [ "$VARIANT_BASE" != "$VARIANT" ] && VAR_CANDS="$VARIANT $VARIANT_BASE"

    MODEL_BASE=$(printf '%s\n' "$MODEL_NAME" | awk '{
        w1 = $1
        if (w1 == "Asus" || w1 == "ASUS" || w1 == "asus" || w1 == "Netgear" || w1 == "NETGEAR" || w1 == "netgear" || w1 == "Linksys" || w1 == "LINKSYS" || w1 == "linksys" || w1 == "D-Link" || w1 == "Belkin" || w1 == "Buffalo" || w1 == "Xiaomi" || w1 == "Huawei") {
            $1=""; sub(/^[ \t]+/, "");
        }
        if ($1 == "MiWiFi" || $1 == "miwifi") {
            $1=""; sub(/^[ \t]+/, "");
        }
        print $0;
    }')
    M_UNDERSCORE=$(printf '%s\n' "$MODEL_BASE" | sed 's/[ \t][ \t]*/_/g')
    M_HYPHEN=$(printf '%s\n' "$MODEL_BASE" | sed 's/[ \t][ \t]*/-/g')
    M_NOSPACE=$(printf '%s\n' "$MODEL_BASE" | tr -d ' \t')
    M_ALNUM=$(printf '%s\n' "$MODEL_BASE" | tr -cd 'A-Za-z0-9')

    ZIP_NAME=""
    for V_CAND in $VAR_CANDS; do
        for M_CAND in "$M_UNDERSCORE" "$M_HYPHEN" "$M_NOSPACE" "$M_ALNUM"; do
            case "$M_CAND" in
                ???*) ;;
                *) continue ;;
            esac
            M_LO=$(printf '%s\n' "$M_CAND" | tr 'A-Z' 'a-z')
            V_LO=$(printf '%s\n' "$V_CAND" | tr 'A-Z' 'a-z')
            for S_CAND in $SDK_CANDS; do
                S_LO=$(printf '%s\n' "$S_CAND" | tr 'A-Z' 'a-z')
                EXACT_LO="freshtomato-${M_LO}-${S_LO}-${LATEST_VER}-${V_LO}.zip"
                for Z in $FT_ZIPS; do
                    ZB_LO=$(printf '%s\n' "${Z##*/}" | tr 'A-Z' 'a-z')
                    if [ "$ZB_LO" = "$EXACT_LO" ]; then
                        ZIP_NAME="$Z"
                        break
                    fi
                done
                [ -n "$ZIP_NAME" ] && break

                for Z in $FT_ZIPS; do
                    ZB_LO=$(printf '%s\n' "${Z##*/}" | tr 'A-Z' 'a-z')
                    case "$ZB_LO" in
                        "freshtomato-${M_LO}-${S_LO}-"*"-${V_LO}-"*|"freshtomato-${M_LO}-${S_LO}-"*"-${V_LO}.zip")
                            ZIP_NAME="$Z"
                            break
                            ;;
                    esac
                done
                [ -n "$ZIP_NAME" ] && break
            done
            [ -n "$ZIP_NAME" ] && break
        done
        [ -n "$ZIP_NAME" ] && break
    done

    if [ -z "$ZIP_NAME" ] && [ "$FT_BRANCH" = "freshtomato-mips" ]; then
        MIPS_SDK="-${SDK_TYPE}-"
        [ "$SDK_TYPE" = "K26RT-N" ] && MIPS_SDK="-RT-N5x-"
        [ "$SDK_TYPE" = "K26RT-AC" ] && MIPS_SDK="-RT-AC-"
        S_LO=$(printf '%s\n' "$MIPS_SDK" | tr 'A-Z' 'a-z')
        NVRAM_TOK=$(RAW_OS="$OS_VER" awk 'BEGIN { s = ENVIRON["RAW_OS"]; if (match(s, /MIPSR[12]-[0-9]+K/)) { t=substr(s, RSTART+7, RLENGTH-7); print "-NVRAM" t "-" } }')
        N_LO=$(printf '%s\n' "$NVRAM_TOK" | tr 'A-Z' 'a-z')

        if [ -n "$N_LO" ]; then
            WANT_USB=0
            case "$(printf '%s\n' "$OS_VER" | tr 'A-Z' 'a-z')" in
                *usb*) WANT_USB=1 ;;
            esac

            for V_CAND in $VAR_CANDS; do
                V_LO=$(printf '%s\n' "$V_CAND" | tr 'A-Z' 'a-z')
                for Z in $FT_ZIPS; do
                    ZB_LO=$(printf '%s\n' "${Z##*/}" | tr 'A-Z' 'a-z')
                    case "$ZB_LO" in
                        *"${S_LO}"*"${N_LO}"*"-${V_LO}-"*|*"${S_LO}"*"${N_LO}"*"-${V_LO}.zip")
                            case "$ZB_LO" in
                                *-usb-*) [ "$WANT_USB" -eq 1 ] || continue ;;
                                *)       [ "$WANT_USB" -eq 0 ] || continue ;;
                            esac
                            ZIP_NAME="$Z"
                            break
                            ;;
                    esac
                done
                [ -n "$ZIP_NAME" ] && break
            done
        else
            log_msg "INFO: Skipping generic MIPS fallback; no MIPSR1/2 NVRAM size token in '$OS_VER'."
        fi
    fi

    if [ -z "$ZIP_NAME" ]; then
        log_msg "ERROR: No .zip archive matched Model='$MODEL_NAME' SDK='$SDK_TYPE' Variant='$VARIANT' in $VER_URL/."
        exit 1
    fi

    ZIP_BASE="${ZIP_NAME##*/}"
    ZIP_PATH="$WORK_DIR/$ZIP_NAME"
    mkdir -p "$(dirname "$ZIP_PATH")" || { log_msg "ERROR: Failed to create directory for $ZIP_PATH."; exit 1; }
    fetch_url "$VER_URL/$ZIP_NAME" "$ZIP_PATH" || { log_msg "ERROR: Failed to download $VER_URL/$ZIP_NAME."; exit 1; }

    SUM_DIR_URL="$VER_URL"
    case "$ZIP_NAME" in
        */*) SUM_DIR_URL="$VER_URL/${ZIP_NAME%/*}" ;;
    esac

    EXPECTED_HASH=""
    ACTUAL_HASH=""
    HASH_ALGO=""
    if command -v sha256sum >/dev/null 2>&1; then
        if fetch_url "$SUM_DIR_URL/SHA256SUM" "$WORK_DIR/SHA256SUM" || { [ "$SUM_DIR_URL" != "$VER_URL" ] && fetch_url "$VER_URL/SHA256SUM" "$WORK_DIR/SHA256SUM"; }; then
            EXPECTED_HASH=$(F_STR="$ZIP_BASE" awk 'BEGIN { f = ENVIRON["F_STR"] } length(f) > 0 && index($0, f) && length($1) == 64 && $1 ~ /^[0-9a-fA-F]+$/ {print $1; exit}' "$WORK_DIR/SHA256SUM" | tr 'A-Z' 'a-z')
            if [ -n "$EXPECTED_HASH" ]; then
                ACTUAL_HASH=$(sha256sum "$ZIP_PATH" | awk '{print $1}' | tr 'A-Z' 'a-z')
                HASH_ALGO="SHA256"
            fi
        fi
    fi
    if [ -z "$EXPECTED_HASH" ] && command -v md5sum >/dev/null 2>&1; then
        if fetch_url "$SUM_DIR_URL/MD5SUM" "$WORK_DIR/MD5SUM" || { [ "$SUM_DIR_URL" != "$VER_URL" ] && fetch_url "$VER_URL/MD5SUM" "$WORK_DIR/MD5SUM"; }; then
            EXPECTED_HASH=$(F_STR="$ZIP_BASE" awk 'BEGIN { f = ENVIRON["F_STR"] } length(f) > 0 && index($0, f) && length($1) == 32 && $1 ~ /^[0-9a-fA-F]+$/ {print $1; exit}' "$WORK_DIR/MD5SUM" | tr 'A-Z' 'a-z')
            if [ -n "$EXPECTED_HASH" ]; then
                ACTUAL_HASH=$(md5sum "$ZIP_PATH" | awk '{print $1}' | tr 'A-Z' 'a-z')
                HASH_ALGO="MD5"
            fi
        fi
    fi

    if [ -z "$EXPECTED_HASH" ] || [ "$EXPECTED_HASH" != "$ACTUAL_HASH" ]; then
        log_msg "ERROR: ${HASH_ALGO:-Checksum} mismatch! Expected '${EXPECTED_HASH:-missing}', got '${ACTUAL_HASH:-none}'. Aborting."
        exit 1
    fi

    log_msg "$HASH_ALGO verified ($ACTUAL_HASH) for $ZIP_BASE."
    [ -z "$MTD_BIN" ] && { log_msg "ERROR: mtd-write binary not found."; exit 1; }
    command -v unzip >/dev/null 2>&1 || { log_msg "ERROR: unzip binary not found; cannot extract $ZIP_BASE."; exit 1; }
    mkdir -p "$WORK_DIR/extracted"
    unzip -o "$ZIP_PATH" -d "$WORK_DIR/extracted" >/dev/null || { log_msg "ERROR: Failed to unzip $ZIP_BASE."; exit 1; }

    EXTRACTED_LIST=$(find "$WORK_DIR/extracted" -type f | awk 'index($0, "/__MACOSX/") == 0 && $0 !~ /\/\.[^\/]+$/' | sort)
    IMG_COUNT=0
    IMG_FILE=""
    for E_F in $EXTRACTED_LIST; do
        E_LO=$(printf '%s\n' "$E_F" | tr 'A-Z' 'a-z')
        case "$E_LO" in
            *.trx|*.bin)
                IMG_COUNT=$((IMG_COUNT + 1))
                IMG_FILE="$E_F"
                ;;
        esac
    done

    if [ "$IMG_COUNT" -ne 1 ] || [ -z "$IMG_FILE" ] || [ ! -s "$IMG_FILE" ]; then
        log_msg "ERROR: Expected exactly 1 .trx/.bin image inside $ZIP_BASE, found $IMG_COUNT. Aborting."
        exit 1
    fi

    # --------------------------------------------------------------------------
    # STEP 4D: Validate TRX Header, Backup NVRAM/CFE, Stop Services & Flash MTD
    # --------------------------------------------------------------------------
    case "$IMG_FILE" in
        *.trx|*.TRX)
            TRX_MAGIC=$(dd if="$IMG_FILE" bs=4 count=1 2>/dev/null | tr -cd 'A-Za-z0-9')
            if [ "$TRX_MAGIC" != "HDR0" ]; then
                log_msg "ERROR: Invalid .trx header magic ('${TRX_MAGIC:-empty}', expected 'HDR0'). Aborting flash."
                exit 1
            fi
            ;;
    esac

    FLASH_BIN=$(command -v mtd-write2 2>/dev/null)
    [ -z "$FLASH_BIN" ] && FLASH_BIN="$MTD_BIN"

    MTD_TARGET=""
    if [ -r /proc/mtd ]; then
        if grep '"linux"' /proc/mtd >/dev/null 2>&1; then
            MTD_TARGET="linux"
        elif grep '"firmware"' /proc/mtd >/dev/null 2>&1; then
            MTD_TARGET="firmware"
        fi
    fi

    if [ -z "$MTD_TARGET" ]; then
        log_msg "ERROR: Neither 'linux' nor 'firmware' MTD partition found in /proc/mtd. Aborting flash for safety."
        exit 1
    fi

    MTD_HELP=$("$FLASH_BIN" 2>&1 || true)
    case "$MTD_HELP" in
        *-i*)
            case "$MTD_HELP" in
                *-w*) MTD_STYLE="flagged_w" ;;
                *)    MTD_STYLE="flagged" ;;
            esac
            ;;
        *)
            MTD_STYLE="positional"
            ;;
    esac

    backup_system

    if [ "$SIMULATION_MODE" -eq 1 ]; then
        log_msg "DRY-RUN SUCCESSFUL: Backups saved & FreshTomato image verified ($IMG_FILE -> $MTD_TARGET via $FLASH_BIN, style=$MTD_STYLE). Flashing skipped."
    else
        log_msg "Preparing FreshTomato upgrade (unmounting JFFS & stopping services via init)..."
        if command -v nvram >/dev/null 2>&1; then
            JFFS_ON=$(nvram get jffs2_on 2>/dev/null)
            if [ "$JFFS_ON" = "1" ]; then
                service jffs stop >/dev/null 2>&1 || true
                sleep 2
                umount -fl /jffs >/dev/null 2>&1 || true
                if grep ' /jffs ' /proc/mounts >/dev/null 2>&1; then
                    log_msg "ERROR: /jffs is still mounted and busy. Aborting flash to prevent flash corruption."
                    exit 1
                fi
            fi

            C_WAIT=10
            while [ -n "$(nvram get action_service 2>/dev/null)" ] && [ "$C_WAIT" -gt 0 ]; do
                C_WAIT=$((C_WAIT - 1))
                sleep 1
            done
            nvram set os_version_last="$CUR_VER" 2>/dev/null || true
            nvram set action_service="upgrade-start" 2>/dev/null || true
            kill -s SIGUSR1 1 2>/dev/null || kill -USR1 1 2>/dev/null || true

            C_WAIT=10
            while [ "$(nvram get g_upgrade 2>/dev/null)" = "0" ] && [ "$C_WAIT" -gt 0 ]; do
                C_WAIT=$((C_WAIT - 1))
                sleep 1
            done

            C_WAIT=60
            while [ -n "$(nvram get action_service 2>/dev/null)" ] && [ "$C_WAIT" -gt 0 ]; do
                C_WAIT=$((C_WAIT - 1))
                sleep 1
            done
        fi

        sync
        if [ -w /proc/sys/vm/drop_caches ]; then
            echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
        fi

        log_msg "Flashing extracted image $IMG_FILE to MTD '$MTD_TARGET' via $FLASH_BIN ($MTD_STYLE)..."
        MTD_ERR="$WORK_DIR/mtd_write.err"
        : > "$MTD_ERR"
        FLASH_OK=0
        (
            trap '' INT TERM HUP PIPE QUIT 2>/dev/null || true
            if [ "$MTD_STYLE" = "flagged_w" ]; then
                "$FLASH_BIN" -w -i "$IMG_FILE" -d "$MTD_TARGET" 2>"$MTD_ERR"
            elif [ "$MTD_STYLE" = "flagged" ]; then
                "$FLASH_BIN" -i "$IMG_FILE" -d "$MTD_TARGET" 2>"$MTD_ERR"
            else
                "$FLASH_BIN" "$IMG_FILE" "$MTD_TARGET" 2>"$MTD_ERR"
            fi
        ) && FLASH_OK=1

        if [ -s "$MTD_ERR" ]; then
            log_msg "mtd-write stderr: $(cat "$MTD_ERR" 2>/dev/null)"
        fi

        if [ "$FLASH_OK" -eq 1 ]; then
            log_msg "Flash write completed successfully. Rebooting in 5 seconds..."
            sync
            sleep 5
            /sbin/reboot </dev/null >/dev/null 2>&1 &
            exit 0
        else
            log_msg "ERROR: $FLASH_BIN failed with a non-zero exit code. Reboot aborted."
            exit 1
        fi
    fi
}


# ------------------------------------------------------------------------------
# STEP 5: Execute Selected Pipeline
# ------------------------------------------------------------------------------
if [ "$FW_FAMILY" = "TOMATO64" ]; then
    run_tomato64
else
    run_freshtomato
fi
