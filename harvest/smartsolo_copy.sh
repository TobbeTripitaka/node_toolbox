#!/usr/bin/env bash
# =============================================================================
# smartsolo_copy.sh  v2.2
#
# Copies SmartSolo nodes (USB drives named with their 9-digit serial, e.g. /Volumes/453021191)
# to <out_path>/<serial>/<harvest_time>/ and prints a QC summary. Optionally also does the
# bench tasks of smartsolo_bench.py: --check, --archive, --wipe, --program.
#
# Layout (default, "dated"):
#   <out_path>/<serial>/20261116_173026/   first harvest: every file
#   <out_path>/<serial>/20261120_101500/   later harvest: only files that are new or changed
#   Every harvest folder has _harvest_manifest.tsv listing EVERY file that was on the node
#   (size, modification time, and the harvest folder that holds that version).
#   Nothing is overwritten. A log that grew is stored again in the new folder; the old
#   version stays where it was. Old-layout folders (<serial>/ with files, <serial>_<stamp>/)
#   count as earlier harvests.
#
# Order in one run: find nodes -> check -> copy + QC -> archive -> wipe -> program -> eject
#
# Safety
#   - Nodes are only read, unless --wipe or --program is given. Nodes the script mounts
#     itself are mounted read-only; for --wipe/--program they are remounted read-write.
#   - --wipe and --program show a plan and change nothing until you type "yes" (or --yes).
#     A node is wiped only if every file on it is in its latest finished harvest.
#     Nodes with FAIL or SKIP in this run are never wiped, programmed or ejected.
#   - A harvest is copied into <stamp>.incomplete/ and renamed to <stamp>/ only after every
#     new file is verified. A failed harvest stays .incomplete and is never used as reference.
#   - The script does not start if fewer nodes are found than --expect N, if a
#     node given with --drive is missing, or if a node is attached but could not be
#     mounted. It prints a warning instead (override: --allow-missing).
#   - Only one run at a time per out_path (lock), a log of every run in out_path/_harvest_logs/.
#
# Works with the default macOS bash (3.2) and on Linux.
# See README.md (harvest) for documentation and examples.
# =============================================================================

set -o pipefail

VERSION="2.2"
SCRIPT_PATH="$(cd "$(dirname "$0")" && pwd -P)/$(basename "$0")"
BASH_BIN="${BASH:-bash}"
CONFIG_DEFAULT="./smartsolo_copy.conf"
MANIFEST="_harvest_manifest.tsv"
INCOMPLETE=".incomplete"
OS="$(uname -s)"
TAB="$(printf '\t')"
US=$'\x1f'

# exit codes
EXIT_OK=0; EXIT_WARN=1; EXIT_FAIL=2; EXIT_NOT_STARTED=3; EXIT_LOCKED=4

# ----------------------------------------------------------------------------- helpers
die()  { echo "ERROR: $*" >&2; exit "$EXIT_FAIL"; }
warn() { echo "WARNING: $*" >&2; }

human() {  # bytes -> human readable
    awk -v b="${1:-0}" 'BEGIN{
        split("B KB MB GB TB PB",u," "); i=1;
        while (b>=1024 && i<6) { b/=1024; i++ }
        if (i==1) printf "%d %s", b, u[i]; else printf "%.2f %s", b, u[i] }'
}

expand_tilde() { case "$1" in "~"|"~/"*) echo "${HOME}${1#\~}" ;; *) echo "$1" ;; esac; }

is_drive_id() { case "$1" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) return 0 ;; esac; return 1; }
# harvest folder name: YYYYmmdd_HHMMSS, optionally _2, _3 ... (never *.incomplete)
is_stamp() {
    case "$1" in
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]) return 0 ;;
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]_[0-9]) return 0 ;;
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9]) return 0 ;;
    esac
    return 1
}

if [ "$OS" = "Darwin" ]; then
    size_mtime() { stat -f '%z %m' "$1" 2>/dev/null; }
else
    size_mtime() { stat -c '%s %Y' "$1" 2>/dev/null; }
fi

# all regular files below $1 (OS junk pruned), one path per line
list_files() {
    find "$1" \( -name .Spotlight-V100 -o -name .fseventsd -o -name .Trashes \
                 -o -name .TemporaryItems -o -name .DocumentRevisions-V100 \
                 -o -name 'System Volume Information' \) -prune \
         -o -type f ! -name .DS_Store ! -name '._*' ! -name "$MANIFEST" -print 2>/dev/null
}

# prints e.g. "DLD:120;LOG:2;(none):1" for a list of paths on stdin
count_by_type() {
    awk -F/ '{ b=$NF; if (b ~ /^[^.].*\./) { e=b; sub(/.*\./,"",e) } else e="(none)"; c[e]++ }
             END{ for (e in c) printf "%s:%d\n", e, c[e] }' | sort | paste -sd ';' -
}

eject_drive() {  # $1 = mount point
    local mp="$1" dev
    if [ "$OS" = "Darwin" ]; then
        diskutil eject "$mp" >/dev/null 2>&1
        return $?
    fi
    dev=$(df -P "$mp" 2>/dev/null | awk 'NR==2{print $1}')
    if command -v udisksctl >/dev/null 2>&1 && [ -b "$dev" ]; then
        udisksctl unmount -b "$dev" >/dev/null 2>&1 || return 1
        udisksctl power-off -b "$dev" >/dev/null 2>&1 || true
        return 0
    fi
    umount "$mp" >/dev/null 2>&1
}

usage() {
cat <<EOF
smartsolo_copy.sh v$VERSION - copy SmartSolo nodes to out_path/<serial>/<harvest_time>/ and do bench tasks

Usage: $(basename "$SCRIPT_PATH") [options]

  -o, --out PATH          Output directory (overrides config file)
  -c, --config FILE       Config file (default: $CONFIG_DEFAULT)
      --csv PATH          Append one QC row per node to this CSV (overrides config)
  -j, --jobs N            Nodes copied in parallel (default 4; 1 = one at a time)
  -d, --drive ID          Copy only this node (can be repeated). A missing one stops the run.
  -n, --dry-run           Show what was found, what is new and where it would go; copy nothing
      --eject MODE        After the QC, eject the nodes whose copy is OK:
                            auto = eject them straight away
                            ask  = list them and ask before ejecting (all, none, one by one)
                            no   = never eject (default)
                          Nodes that are not OK are never ejected.
  -e                      Same as --eject auto
      --volumes-root DIR  Where drives are mounted (default: /Volumes on macOS,
                          /media/\$USER, /run/media/\$USER, /media, /mnt on Linux)

  Finding nodes (done before anything is copied):
      --expect N          Number of nodes you connected. Fewer found = not started.
      --allow-missing     Start anyway when nodes are missing (still warns)
      --wait SEC          Keep mounting and rescanning for at most SEC seconds (default 60)
      --no-scan           Do not mount or wait; use only what is already mounted
  -i, --interactive       Show what was found and wait: Enter = rescan (reconnect
                          missing nodes first), s = start, q = quit

  Copy:
      --checksum          Decide "unchanged" by comparing file contents (slower)
                          instead of size + modification time
      --legacy-layout     v1 behaviour: full copy to <serial>/ or <serial>_YYYYmmdd_HHMMSS/
      --no-progress       No progress line while copying (it is only shown on a terminal)
      --no-copy           Do not copy; only do the tasks below

  Bench tasks (same rules as smartsolo_bench.py), in this order after the copy:
      --check             Settings of each node and flags (read-only; runs before the copy)
      --against FILE      Also compare the nodes to this settings file (implies --check)
      --check-csv PATH    Append one row per node to this CSV
      --archive           Pack the latest finished harvest of each node into
                          <serial>_<stamp>.tar.gz with SHA256SUMS, and check it.
                          With --no-copy and no other task: every node in out_path
                          (or the -d ones); no nodes need to be connected.
      --archive-dest DIR  Where archives go (default: out_path/_archives)
      --wipe              Delete the data on nodes whose files are all in their latest
                          finished harvest (keeps device.ini, sct_par.xml, sct_par_b.xml)
      --program FILE      Check FILE and write it to the nodes as sct_par.xml
                          (old one saved to out_path/_sct_par_backups/)
      --yes               Do not ask before --wipe/--program change the nodes
  -h, --help              Show this help

--wipe and --program show a plan and ask you to type yes. With -n only the plan is shown.
Read-only nodes are remounted read-write for them (diskutil on macOS, udisksctl on Linux).
Check only:  $(basename "$SCRIPT_PATH") --check --no-copy

Exit codes: 0 OK, 1 WARN/SKIP/flagged/refused/eject failed, 2 FAIL, 3 not started (nodes missing), 4 locked
EOF
}

# ============================================================================= worker
# Copies the new/changed files of one node into <dest>.incomplete, verifies, renames to <dest>.
# Inputs: $RESULT_DIR/<id>.src, .dest, .new (relative paths), .plan (manifest rows)
# Writes one result line to $RESULT_DIR/<id>.result
worker() {
    local id="$1" src dest tmp log start rc method
    src=$(cat "$RESULT_DIR/$id.src"); dest=$(cat "$RESULT_DIR/$id.dest"); tmp="$dest$INCOMPLETE"
    log="$RESULT_DIR/$id.log"; start=$SECONDS; rc=0
    : > "$log"

    echo "[$(date +%H:%M:%S)] START  $id  ->  $dest"
    if [ -e "$dest" ] || [ -e "$tmp" ] || ! mkdir -p "$tmp"; then
        printf "%s${US}%s${US}%s${US}FAIL${US}cannot create a new folder %s${US}0${US}0${US}0${US}0${US}0${US}0${US}-${US}-\n" \
            "$id" "$src" "$dest" "$tmp" > "$RESULT_DIR/$id.result"
        echo "[$(date +%H:%M:%S)] FAIL   $id  (cannot create $tmp)"
        return 1
    fi

    if [ -s "$RESULT_DIR/$id.new" ]; then
        if [ "$COPY_TOOL" = "rsync" ]; then
            method="rsync"
            rsync -a --files-from="$RESULT_DIR/$id.new" "$src/" "$tmp/" >> "$log" 2>&1
            rc=$?
        else
            method="cp"
            while IFS= read -r rel; do
                mkdir -p "$tmp/$(dirname "$rel")" >> "$log" 2>&1 && cp -p "$src/$rel" "$tmp/$rel" >> "$log" 2>&1 || rc=$?
            done < "$RESULT_DIR/$id.new"
        fi
    else
        method="none"
    fi

    # verify: every new file must be in the copy with the size and time of the source
    local n_src n_new n_same b_src b_new bad=0 types status note dur rel s m state loc
    while IFS="$TAB" read -r rel s m state loc; do
        [ "$state" = "new" ] || continue
        if [ "$(size_mtime "$tmp/$rel")" != "$s $m" ]; then
            if [ "$CHECKSUM" -eq 1 ] && [ -f "$tmp/$rel" ] && cmp -s "$src/$rel" "$tmp/$rel"; then :; else
                bad=$((bad + 1)); echo "not verified: $rel" >> "$log"; fi
        elif [ "$CHECKSUM" -eq 1 ] && ! cmp -s "$src/$rel" "$tmp/$rel"; then
            bad=$((bad + 1)); echo "content differs: $rel" >> "$log"
        fi
    done < "$RESULT_DIR/$id.plan"
    n_src=$(wc -l < "$RESULT_DIR/$id.plan" | tr -d ' ')
    n_new=$(awk -F'\t' '$4=="new"' "$RESULT_DIR/$id.plan" | wc -l | tr -d ' ')
    n_same=$((n_src - n_new))
    b_src=$(awk -F'\t' '{s+=$2} END{printf "%.0f", s}' "$RESULT_DIR/$id.plan")
    b_new=$(awk -F'\t' '$4=="new"{s+=$2} END{printf "%.0f", s}' "$RESULT_DIR/$id.plan")
    types=$(cut -f1 "$RESULT_DIR/$id.plan" | count_by_type)

    # manifest: every file on the node and where that version is stored
    {
        echo "# smartsolo_copy.sh v$VERSION  harvest $(basename "$dest")  serial $id"
        echo "# source $src  host $(hostname 2>/dev/null)  compare $( [ "$CHECKSUM" -eq 1 ] && echo content || echo size+mtime )"
        printf 'path\tsize_bytes\tmtime_unix\tstate\tstored_in\n'
        cat "$RESULT_DIR/$id.plan"
    } > "$tmp/$MANIFEST" 2>> "$log" || rc=${rc:-1}

    if [ "$rc" -ne 0 ]; then
        status="FAIL"; note="$method exit code $rc (see log); kept as $(basename "$tmp"), not used as reference"
    elif [ "$bad" -gt 0 ]; then
        status="FAIL"; note="$bad new file(s) not verified; kept as $(basename "$tmp"), not used as reference"
    elif mv "$tmp" "$dest" 2>> "$log"; then
        status="OK"; [ "$n_new" -eq 0 ] && note="nothing new since the last harvest (manifest only)" || note=""
    else
        status="FAIL"; note="copied and verified, but renaming $(basename "$tmp") failed"
    fi
    dur=$((SECONDS - start))

    printf "%s${US}%s${US}%s${US}%s${US}%s${US}%s${US}%s${US}%s${US}%s${US}%s${US}%s${US}%s${US}%s\n" \
        "$id" "$src" "$dest" "$status" "$note" "$n_src" "$n_new" "$n_same" "$b_src" "$b_new" "$dur" "$method" "$types" \
        > "$RESULT_DIR/$id.result"
    echo "[$(date +%H:%M:%S)] $status $( [ "$status" = OK ] && echo '   ' )$id  ($n_new new of $n_src files, $(human "$b_new"), ${dur}s)"
    [ "$status" = "OK" ]
}

if [ "${1:-}" = "--_worker" ]; then
    worker "$2"
    exit $?
fi

# ============================================================================= finding nodes
# One line per attached partition that may be a node: "<device>|<label>|<mount point>"
# A node is a FAT/exFAT partition on an external/hot-plug disk whose label is 9 digits,
# or whose label could not be read yet (empty).
list_candidates() {
    if [ "$OS" = "Darwin" ]; then
        diskutil list external 2>/dev/null | awk '/^ +[0-9]+:/{print $NF}' | while read -r ident; do
            info=$(diskutil info "$ident" 2>/dev/null) || continue
            label=$(echo "$info" | awk -F': *' '/^ *Volume Name:/{print $2; exit}' | sed 's/[[:space:]]*$//')
            mp=$(echo "$info"    | awk -F': *' '/^ *Mount Point:/{print $2; exit}' | sed 's/[[:space:]]*$//')
            fs=$(echo "$info"    | awk -F': *' '/^ *Type \(Bundle\):/{print $2; exit}' | sed 's/[[:space:]]*$//')
            case "$label" in "Not applicable"*|"(no name)"*|"NO NAME") label="" ;; esac
            if is_drive_id "$label"; then echo "/dev/$ident|$label|$mp"
            elif [ -z "$label" ] && [ -z "$mp" ]; then
                case "$fs" in msdos|exfat) echo "/dev/$ident||" ;; esac
            fi
        done
    elif command -v lsblk >/dev/null 2>&1; then
        lsblk -Ppno NAME,LABEL,MOUNTPOINT,FSTYPE,HOTPLUG 2>/dev/null | while IFS= read -r line; do
            name=$(echo "$line"  | sed -n 's/.*NAME="\([^"]*\)".*/\1/p')
            label=$(echo "$line" | sed -n 's/.*LABEL="\([^"]*\)".*/\1/p')
            mp=$(echo "$line"    | sed -n 's/.*MOUNTPOINT="\([^"]*\)".*/\1/p')
            fs=$(echo "$line"    | sed -n 's/.*FSTYPE="\([^"]*\)".*/\1/p')
            hp=$(echo "$line"    | sed -n 's/.*HOTPLUG="\([^"]*\)".*/\1/p')
            if is_drive_id "$label"; then echo "$name|$label|$mp"
            elif [ -z "$label" ] && [ -z "$mp" ] && [ "$hp" = "1" ]; then
                case "$fs" in vfat|exfat) echo "$name||" ;; esac
            fi
        done
    fi
}

# a file-system check (fsck) on the device is running - the system mounts it only afterwards
fsck_running() {  # $1 = /dev/diskNsM or /dev/sdX1
    local d="${1#/dev/}"
    ps -axo command= 2>/dev/null | grep -E "fsck[_.a-z]* .*r?${d}( |$)" | grep -v grep >/dev/null
}

# read-only mount; prints the reason on failure
mount_ro() {  # $1 = device
    local out
    if [ "$OS" = "Darwin" ]; then
        out=$(diskutil mount readOnly "$1" 2>&1) && return 0
    elif command -v udisksctl >/dev/null 2>&1; then
        out=$(udisksctl mount -b "$1" -o ro --no-user-interaction 2>&1) && return 0
    else
        echo "udisksctl not installed - cannot mount without sudo"; return 1
    fi
    echo "$out" | tail -n 1 | sed 's/^[[:space:]]*//'
    return 1
}

dev_mountpoint() {  # $1 = device -> current mount point (empty if not mounted)
    if [ "$OS" = "Darwin" ]; then
        diskutil info "$1" 2>/dev/null | awk -F': *' '/^ *Mount Point:/{print $2; exit}' | sed 's/[[:space:]]*$//'
    elif command -v findmnt >/dev/null 2>&1; then
        findmnt -no TARGET --source "$1" 2>/dev/null | head -n 1
    else
        lsblk -no MOUNTPOINT "$1" 2>/dev/null | head -n 1
    fi
}

unmount_dev() {  # $1 = device
    if [ "$OS" = "Darwin" ]; then diskutil unmount "$1" >/dev/null 2>&1
    else udisksctl unmount -b "$1" --no-user-interaction >/dev/null 2>&1; fi
}

# fills DRIVE_IDS / DRIVE_SRCS with the mounted 9-digit drives
find_drives() {
    DRIVE_IDS=(); DRIVE_SRCS=()
    local root d id x dup
    for root in $ROOTS; do
        [ -d "$root" ] || continue
        for d in "$root"/*; do
            [ -d "$d" ] || continue
            id=$(basename "$d")
            is_drive_id "$id" || continue
            if [ -n "$ONLY_DRIVES" ]; then
                case " $ONLY_DRIVES " in *" $id "*) ;; *) continue ;; esac
            fi
            [ -r "$d" ] || continue
            dup=0
            for x in ${DRIVE_IDS[@]+"${DRIVE_IDS[@]}"}; do [ "$x" = "$id" ] && dup=1; done
            [ $dup -eq 1 ] && continue
            DRIVE_IDS+=("$id"); DRIVE_SRCS+=("$d")
        done
    done
}

# One pass over attached candidates: mount the unmounted ones (read-only).
# Writes $SCAN_DIR/pending: "<device>|<label>|<reason>" for nodes still not mounted.
mount_pass() {
    local dev label mp reason newmp n_try
    : > "$SCAN_DIR/pending"
    list_candidates > "$SCAN_DIR/cand"
    while IFS='|' read -r dev label mp; do
        [ -n "$mp" ] && continue
        grep -qx "$dev" "$SCAN_DIR/not_nodes" 2>/dev/null && continue
        [ -n "$(dev_mountpoint "$dev")" ] && continue
        if [ -n "$ONLY_DRIVES" ] && [ -n "$label" ]; then
            case " $ONLY_DRIVES " in *" $label "*) ;; *) continue ;; esac
        fi
        if fsck_running "$dev"; then
            echo "$dev|$label|file-system check (fsck) running" >> "$SCAN_DIR/pending"; continue
        fi
        n_try=$(grep -cx "$dev" "$SCAN_DIR/tries" 2>/dev/null); echo "$dev" >> "$SCAN_DIR/tries"
        if reason=$(mount_ro "$dev"); then
            sleep 1
            newmp=$(dev_mountpoint "$dev")
            if [ -z "$label" ]; then
                # label was not readable: keep it only if it turns out to be a node
                if [ -n "$newmp" ] && is_drive_id "$(basename "$newmp")"; then
                    echo "  mounted (read-only)  $(basename "$newmp")  ($dev, attempt $((n_try + 1)))"
                else
                    unmount_dev "$dev"; echo "$dev" >> "$SCAN_DIR/not_nodes"
                    echo "  ignored $dev: not a node (name '$(basename "${newmp:-?}")'), unmounted again"
                fi
            else
                echo "  mounted (read-only)  $label  ($dev, attempt $((n_try + 1)))"
            fi
        else
            echo "$dev|$label|${reason:-mount failed}" >> "$SCAN_DIR/pending"
        fi
        sleep 1   # do not flood the disk arbitration with mount requests
    done < "$SCAN_DIR/cand"
}

pending_text() {  # human readable list of pending nodes
    awk -F'|' '{ n=($2==""?"(label not readable)":$2); printf "%s%s %s: %s", (NR>1?"\n":""), "   ", n" ("$1")", $3 }' "$SCAN_DIR/pending"
}

# Mount what is attached but not mounted, retrying, until all nodes are mounted and the
# count is stable, --expect N is reached, or --wait seconds have passed.
scan_media() {
    local t0=$SECONDS prev=-1 stable=0 n np
    echo "Finding nodes (mount attached ones read-only, retry for up to ${WAIT}s) ..."
    while :; do
        mount_pass
        find_drives; n=${#DRIVE_IDS[@]}
        np=$(wc -l < "$SCAN_DIR/pending" | tr -d ' ')
        printf '  [%3ss] mounted: %s%s%s\n' "$((SECONDS - t0))" "$n" "$( [ -n "$EXPECT" ] && echo " of $EXPECT expected" )" \
            "$( [ "$np" -gt 0 ] && echo ", not mounted yet: $np" )"
        if [ "$n" -eq "$prev" ]; then stable=$((stable + 1)); else stable=0; fi
        prev=$n
        if [ "$np" -eq 0 ]; then
            if [ -n "$EXPECT" ]; then [ "$n" -ge "$EXPECT" ] && [ "$stable" -ge 1 ] && break
            elif [ -n "$ONLY_DRIVES" ]; then all_requested_found && break
            else [ "$n" -gt 0 ] && [ "$stable" -ge 2 ] && break
            fi
        fi
        [ $((SECONDS - t0)) -ge "$WAIT" ] && break
        sleep 3
    done
}

all_requested_found() {
    local w x f
    for w in $ONLY_DRIVES; do
        f=0; for x in ${DRIVE_IDS[@]+"${DRIVE_IDS[@]}"}; do [ "$x" = "$w" ] && f=1; done
        [ $f -eq 1 ] || return 1
    done
    return 0
}

# Checks that everything expected is mounted. Prints the problems; returns 1 if any.
check_found() {
    local ok=0 w x f miss=""
    find_drives
    echo
    echo "Nodes mounted (${#DRIVE_IDS[@]}): $(printf '%s ' ${DRIVE_IDS[@]+"${DRIVE_IDS[@]}"})"
    if [ -n "$EXPECT" ] && [ "${#DRIVE_IDS[@]}" -lt "$EXPECT" ]; then
        warn "expected $EXPECT nodes, found ${#DRIVE_IDS[@]}"; ok=1
    fi
    if [ -n "$EXPECT" ] && [ "${#DRIVE_IDS[@]}" -gt "$EXPECT" ]; then
        warn "expected $EXPECT nodes, found ${#DRIVE_IDS[@]} (more than expected - check --expect)"; ok=1
    fi
    for w in $ONLY_DRIVES; do
        f=0; for x in ${DRIVE_IDS[@]+"${DRIVE_IDS[@]}"}; do [ "$x" = "$w" ] && f=1; done
        [ $f -eq 1 ] || miss="$miss $w"
    done
    [ -n "$miss" ] && { warn "asked for but not mounted:$miss"; ok=1; }
    if [ "$SCAN" -eq 1 ] && [ -s "$SCAN_DIR/pending" ]; then
        warn "attached but not mounted:"; pending_text >&2; echo >&2; ok=1
        grep -q fsck "$SCAN_DIR/pending" && \
            echo "   fsck: the system is checking the card; this can take minutes. Wait and rescan." >&2
    fi
    return $ok
}

hints_missing() {
cat >&2 <<EOF
   Nodes that do not show up at all are not seen by the computer (USB level):
     - reseat the node in the cable/cradle and wait 10-20 s before the next one
     - use a powered USB hub and fewer nodes per hub
     - macOS 13+ on Apple silicon: answer "Allow accessory to connect?", or set
       System Settings > Privacy & Security > Allow accessories to connect: Automatically when unlocked
     - check: diskutil list external (macOS) or lsblk (Linux)
EOF
}

interactive_loop() {
    local ans gate
    while :; do
        check_found; gate=$?
        [ $gate -ne 0 ] && hints_missing
        if [ $gate -eq 0 ]; then
            printf "All found. s = start, Enter = rescan, q = quit: "
        else
            printf "Not complete. Enter = rescan (reconnect missing nodes first), s = start anyway, q = quit: "
        fi
        read -r ans || ans=q
        case "$ans" in
            s|S) if [ $gate -ne 0 ]; then
                     printf "Start with %s node(s) although some are missing? (y/N): " "${#DRIVE_IDS[@]}"
                     read -r ans || ans=n
                     case "$ans" in y|Y|yes) GATE_OVERRIDDEN=1; return 0 ;; *) continue ;; esac
                 fi
                 return 0 ;;
            q|Q) echo "Stopped by user - nothing copied."; exit "$EXIT_NOT_STARTED" ;;
            *)   if [ "$SCAN" -eq 1 ]; then : > "$SCAN_DIR/tries"; scan_media; fi ;;
        esac
    done
}

# ============================================================================= planning
# Earlier harvests of a serial, newest first (one per line):
#   <out>/<serial>/<stamp>/,  <out>/<serial>_<stamp>/ (old layout),  <out>/<serial>/ itself if it
#   holds old-layout files. *.incomplete folders are never used.
previous_harvests() {
    local id="$1" d base own=0
    if [ -d "$OUT_ABS/$id" ]; then
        for d in "$OUT_ABS/$id"/*; do
            [ -d "$d" ] && is_stamp "$(basename "$d")" && echo "$d"
        done | sort -r
    fi
    for d in "$OUT_ABS/${id}"_*; do
        [ -d "$d" ] && is_stamp "${d##*/${id}_}" && echo "$d"
    done | sort -r
    if [ -d "$OUT_ABS/$id" ]; then
        for d in "$OUT_ABS/$id"/* "$OUT_ABS/$id"/.[!.]*; do
            [ -e "$d" ] || continue
            base=$(basename "$d")
            [ -d "$d" ] && is_stamp "$base" && continue
            case "$base" in *"$INCOMPLETE") continue ;; esac
            own=1; break
        done
        [ $own -eq 1 ] && echo "$OUT_ABS/$id"
    fi
}

# writes $RESULT_DIR/<id>.plan (path, size, mtime, new|unchanged, stored_in) and <id>.new;
# prints the number of earlier harvests
plan_drive() {
    local id="$1" src="$2" dest="$3" f rel sm p found
    local prevs=()
    if [ "$LAYOUT" = "dated" ]; then
        while IFS= read -r p; do [ -n "$p" ] && prevs+=("$p"); done <<EOF
$(previous_harvests "$id")
EOF
    fi
    : > "$RESULT_DIR/$id.plan"; : > "$RESULT_DIR/$id.new"
    list_files "$src" | LC_ALL=C sort | while IFS= read -r f; do
        rel="${f#"$src"/}"; sm=$(size_mtime "$f")
        [ -n "$sm" ] || { echo "cannot read: $rel" >> "$RESULT_DIR/$id.unreadable"; continue; }
        found=""
        for p in ${prevs[@]+"${prevs[@]}"}; do
            [ -f "$p/$rel" ] || continue
            if [ "$CHECKSUM" -eq 1 ]; then
                [ "$(size_mtime "$p/$rel" | cut -d' ' -f1)" = "${sm% *}" ] && cmp -s "$f" "$p/$rel" && { found="$p"; break; }
            else
                [ "$(size_mtime "$p/$rel")" = "$sm" ] && { found="$p"; break; }
                [ "$(size_mtime "$p/$rel" | cut -d' ' -f1)" = "${sm% *}" ] && cmp -s "$f" "$p/$rel" && { found="$p"; break; }
            fi
        done
        if [ -n "$found" ]; then
            printf '%s\t%s\t%s\tunchanged\t%s\n' "$rel" "${sm% *}" "${sm#* }" "${found#"$OUT_ABS"/}" >> "$RESULT_DIR/$id.plan"
        else
            printf '%s\t%s\t%s\tnew\t%s\n' "$rel" "${sm% *}" "${sm#* }" "${dest#"$OUT_ABS"/}" >> "$RESULT_DIR/$id.plan"
            printf '%s\n' "$rel" >> "$RESULT_DIR/$id.new"
        fi
    done
    echo "${#prevs[@]}"
}

# ============================================================================= bench tasks
# --check, --archive, --wipe and --program. Same rules as smartsolo_bench.py.

WIPE_KEEP="device.ini sct_par.xml sct_par_b.xml"    # kept on the node when wiping (top folder, any case)
SCT_MAX_BYTES=65536
COMPARE_TAGS="script_file_name device_type ChNumber Sample_Rate begin_Day begin_time end_time MiniSeed_Output_Mode Low_Cut_Filter Anti_Alias_Filter GPS_Mode"

if command -v sha256sum >/dev/null 2>&1; then SHA_CMD="sha256sum"; else SHA_CMD="shasum -a 256"; fi
sha256_of() { $SHA_CMD "$1" | awk '{ h = $1; sub(/^\\/, "", h); print h }'; }

lc() { echo "$1" | tr 'A-Z' 'a-z'; }

# file $2 in folder $1, ignoring case (FAT cards differ between firmware)
ci_file() {
    local n
    n=$(ls -A "$1" 2>/dev/null | awk -v w="$(lc "$2")" 'tolower($0) == w { print; exit }')
    [ -n "$n" ] && [ -f "$1/$n" ] && { echo "$1/$n"; return 0; }
    return 1
}

# Reads a settings file (sct_par.xml). One line per child of the root element:
#   T<TAB>tag<TAB>text   a setting
#   N<TAB>tag            the child has nested elements
#   D<TAB>tag            the tag appears more than once
#   E<TAB>message        not a settings file (no T lines then)
sct_parse() {
    LC_ALL=C awk '
    function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
    function unesc(s) { gsub(/&lt;/, "<", s); gsub(/&gt;/, ">", s); gsub(/&quot;/, "\"", s)
                        gsub(/&apos;/, "\047", s); gsub(/&amp;/, "\\&", s); return s }
    function bad(m) { err = m }
    { buf = buf $0 "\n" }
    END {
        if (substr(buf, 1, 3) == "\357\273\277") buf = substr(buf, 4)
        depth = 0; root = ""; done = 0; n = 0; err = ""
        while (err == "" && (i = index(buf, "<")) > 0) {
            txt = substr(buf, 1, i - 1); buf = substr(buf, i)
            if (depth == 0 && trim(txt) != "") { bad("text outside the root element"); break }
            if (depth == 2) val = val txt
            if (substr(buf, 1, 4) == "<!--") {
                j = index(buf, "-->"); if (!j) { bad("comment not closed"); break }
                buf = substr(buf, j + 3); continue
            }
            if (substr(buf, 1, 9) == "<![CDATA[") {
                j = index(buf, "]]>"); if (!j) { bad("CDATA not closed"); break }
                if (depth == 2) val = val substr(buf, 10, j - 10)
                buf = substr(buf, j + 3); continue
            }
            if (substr(buf, 1, 2) == "<?" || substr(buf, 1, 2) == "<!") {
                j = index(buf, ">"); if (!j) { bad("declaration not closed"); break }
                buf = substr(buf, j + 1); continue
            }
            j = index(buf, ">"); if (!j) { bad("tag not closed"); break }
            tag = substr(buf, 2, j - 2); buf = substr(buf, j + 1)
            if (substr(tag, 1, 1) == "/") {
                name = trim(substr(tag, 2))
                if (depth == 0 || name != stack[depth]) { bad("mismatched tag </" name ">"); break }
                if (depth == 2) { tags[++n] = name; vals[n] = val }
                depth--; if (depth == 0) done = 1
                continue
            }
            self = (tag ~ /\/[ \t\r\n]*$/); if (self) sub(/\/[ \t\r\n]*$/, "", tag)
            name = tag; sub(/[ \t\r\n].*/, "", name)
            if (name !~ /^[A-Za-z_:][-A-Za-z0-9_:.]*$/) { bad("bad tag <" tag ">"); break }
            if (depth == 0) { if (done) { bad("more than one root element"); break }; root = name }
            if (depth >= 2) nested[stack[2]] = 1
            if (self) { if (depth == 0) done = 1; else if (depth == 1) { tags[++n] = name; vals[n] = "" }; continue }
            depth++; stack[depth] = name; if (depth == 2) val = ""
        }
        if (err == "" && trim(buf) != "") bad("text outside the root element")
        if (err == "" && depth > 0) bad("<" stack[depth] "> not closed")
        if (err == "" && root == "") bad("no XML element")
        if (err != "") { print "E\tnot well-formed XML: " err; exit }
        if (root != "script_Information") { print "E\troot element is <" root ">, expected <script_Information>"; exit }
        for (k = 1; k <= n; k++) {
            v = unesc(trim(vals[k])); gsub(/[\t\r\n]+/, " ", v)
            if (tags[k] in seen) print "D\t" tags[k]
            seen[tags[k]] = 1
            if (tags[k] in nested) print "N\t" tags[k]
            print "T\t" tags[k] "\t" v
        }
    }' "$1"
}

# Checks a settings file before it is used. Writes <prefix>.kv (sct_parse output), <prefix>.err
# and <prefix>.warn (one message per line). Returns 1 if there are errors.
sct_validate() {  # $1 = file, $2 = prefix
    local f="$1" p="$2" size
    : > "$p.kv"; : > "$p.err"; : > "$p.warn"
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then echo "cannot read $f" > "$p.err"; return 1; fi
    size=$(size_mtime "$f"); size="${size% *}"
    if [ "$(tr -d ' \t\r\n' < "$f" | head -c 1 | wc -c | tr -d ' ')" = "0" ]; then echo "file is empty" > "$p.err"; return 1; fi
    if [ "$size" -gt "$SCT_MAX_BYTES" ]; then echo "file is $size bytes - too large for a settings file" > "$p.err"; return 1; fi
    if [ "$(tr -d '\000' < "$f" | wc -c | tr -d ' ')" != "$size" ]; then echo "not a text file" > "$p.err"; return 1; fi
    # non-ASCII after an optional UTF-8 byte order mark
    if [ "$(LC_ALL=C sed "1s/^$(printf '\357\273\277')//" "$f" 2>/dev/null | LC_ALL=C grep -c "$(printf '[\200-\377]')")" != "0" ]; then
        echo "contains non-ASCII characters" >> "$p.warn"
    fi
    sct_parse "$f" > "$p.kv"
    LC_ALL=C awk -F'\t' -v errf="$p.err" -v warnf="$p.warn" '
    function e(m) { print m >> errf; ne++ }
    function w(m) { print m >> warnf }
    function isint(x) { return x ~ /^[+-]?[0-9]+$/ }
    function leap(y) { return (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 }
    $1 == "E" { e($2); exit }
    $1 == "N" { e("<" $2 "> has nested elements"); next }
    $1 == "D" { e("<" $2 "> appears more than once"); next }
    $1 == "T" { p[$2] = $3; has[$2] = 1 }
    END {
        if (ne) exit 1
        nr = split("script_file_name device_type ChNumber Sample_Rate begin_Day begin_time end_time", req, " ")
        for (i = 1; i <= nr; i++) if (p[req[i]] == "") e("<" req[i] "> missing or empty")
        if (ne) exit 1
        nch = isint(p["ChNumber"]) ? p["ChNumber"] + 0 : 0
        if (nch < 1 || nch > 4) e("<ChNumber> = \047" p["ChNumber"] "\047, expected 1 to 4")
        dt = tolower(p["device_type"])
        if (match(dt, /[0-9]c([^a-z0-9_]|$)/)) {
            d = substr(dt, RSTART, 1) + 0
            if (nch && d != nch) e("<ChNumber> = " nch ", but device type \047" p["device_type"] "\047 has " d " channel(s)")
        }
        ng = 0
        for (c = 1; c <= nch && c <= 4; c++) {
            if (p["Channel_" c "_type"] == "") e("<Channel_" c "_type> missing (ChNumber = " nch ")")
            if (p["Channel_" c "_Gain"] == "") e("<Channel_" c "_Gain> missing (ChNumber = " nch ")")
        }
        for (c = 1; c <= nch && c <= 4; c++) {
            x = p["Channel_" c "_Gain"]
            if (x == "") continue
            if (!isint(x)) { e("<Channel_" c "_Gain> = \047" x "\047 is not a whole number of dB"); continue }
            x = x + 0
            if (!(x in gs)) { gs[x] = 1; ng++ }
            if (x < 0 || x > 36) e("<Channel_" c "_Gain> = " x " dB, expected 0 to 36")
            else if (x % 6) w("<Channel_" c "_Gain> = " x " dB is not one of 0, 6, ..., 36")
        }
        if (ng > 1) w("channel gains differ")
        sr = p["Sample_Rate"]
        if (!isint(sr) || sr + 0 <= 0) e("<Sample_Rate> = \047" sr "\047 is not a positive whole number")
        else {
            hz = 1e5 / (sr + 0); r = sprintf("%.6f", hz) + 0; usual = 0
            nu = split("50 100 125 200 250 500 1000 2000 4000", ur, " ")
            for (i = 1; i <= nu; i++) if (r == ur[i] + 0) usual = 1
            if (!usual) w("<Sample_Rate> = " sr " gives " sprintf("%g", hz) " Hz, which is unusual")
        }
        mo = p["MiniSeed_Output_Mode"]
        if (mo != "" && mo != "0" && mo != "1") w("<MiniSeed_Output_Mode> = \047" mo "\047, expected 0 (DLD) or 1 (MiniSEED)")
        bd = p["begin_Day"]; okd = 0
        if (bd ~ /^[0-9][0-9][0-9][0-9]\/[0-9][0-9]?\/[0-9][0-9]?$/) {
            split(bd, a, "/"); y = a[1] + 0; m = a[2] + 0; dd = a[3] + 0
            split("31 28 31 30 31 30 31 31 30 31 30 31", ml, " "); if (leap(y)) ml[2] = 29
            if (y >= 1 && m >= 1 && m <= 12 && dd >= 1 && dd <= ml[m]) okd = 1
        }
        if (!okd) e("<begin_Day> = \047" bd "\047 is not YYYY/MM/DD")
        split("begin_time end_time", tt, " ")
        for (i = 1; i <= 2; i++) {
            x = p[tt[i]]; okt = 0
            if (x ~ /^[0-9][0-9]?,[0-9][0-9]?,[0-9][0-9]?$/) {
                split(x, a, ","); if (a[1] + 0 <= 23 && a[2] + 0 <= 59 && a[3] + 0 <= 61) okt = 1
            }
            if (!okt) e("<" tt[i] "> = \047" x "\047 is not HH,MM,SS")
        }
        exit (ne ? 1 : 0)
    }' "$p.kv"
}

# value of a tag in a .kv file (last one wins); returns 1 if the tag is not there
kv_get() { awk -F'\t' -v k="$2" '$1 == "T" && $2 == k { v = $3; f = 1 } END { if (f) print v; exit (f ? 0 : 1) }' "$1"; }

settings_summary() {  # $1 = .kv file
    awk -F'\t' '$1 == "T" { p[$2] = $3 }
    END {
        n = p["ChNumber"] + 0; g = ""
        for (c = 1; c <= n; c++) if (p["Channel_" c "_Gain"] ~ /^[+-]?[0-9]+$/) g = g (g == "" ? "" : ", ") (p["Channel_" c "_Gain"] + 0)
        mo = p["MiniSeed_Output_Mode"]
        of = (mo == "1") ? "MiniSEED" : (mo == "0") ? "DLD" : (mo == "") ? "DLD (default)" : "? (" mo ")"
        sr = p["Sample_Rate"]; t = p["begin_time"]; gsub(/,/, ":", t)
        printf "  Script:        %s\n", p["script_file_name"]
        printf "  Device type:   %s\n", p["device_type"]
        printf "  Output format: %s\n", of
        printf "  Channels:      %s, gain %s dB\n", p["ChNumber"], (g == "" ? "?" : g)
        if (sr ~ /^[0-9]+$/ && sr + 0 > 0) printf "  Sample rate:   %g Hz\n", 1e5 / sr; else print "  Sample rate:   ?"
        printf "  Start:         %s %s\n", p["begin_Day"], t
    }' "$1"
}

# Facts about one node: $BENCH/<id>.info (key<TAB>value) and $BENCH/<id>.kv (its settings file)
read_node() {  # $1 = serial, $2 = mount point
    local id="$1" src="$2" f info="$BENCH/$1.info"
    : > "$info"; : > "$BENCH/$id.kv"
    printf 'path\t%s\n' "$src" >> "$info"
    if f=$(ci_file "$src" device.ini); then
        awk '{ sub(/\r$/, "") } index($0, "=") > 1 {
                 k = substr($0, 1, index($0, "=") - 1); v = substr($0, index($0, "=") + 1)
                 gsub(/^[ \t]+|[ \t]+$/, "", k); gsub(/^[ \t]+|[ \t]+$/, "", v); print "ini." k "\t" v }' "$f" >> "$info"
    fi
    f=$(ci_file "$src" sct_par.xml) || f=$(ci_file "$src" SCT_INT.XML) || f=""
    if [ -n "$f" ]; then
        sct_parse "$f" > "$BENCH/$id.parsed"
        if grep -q '^E' "$BENCH/$id.parsed"; then
            printf 'sct_error\t%s: %s\n' "$(basename "$f")" "$(awk -F'\t' '$1 == "E" { print $2; exit }' "$BENCH/$id.parsed")" >> "$info"
        else
            grep '^T' "$BENCH/$id.parsed" > "$BENCH/$id.kv"
            [ -s "$BENCH/$id.kv" ] && printf 'has_sct\t1\n' >> "$info"
        fi
    fi
    # device type and channel gains of the LAST power-up recorded in DigiSolo.LOG
    if f=$(ci_file "$src" DigiSolo.LOG); then
        awk '{ sub(/\r$/, ""); s = $0; sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); l = tolower(s) }
             l ~ /^device type[ \t]*=[ \t]*[^ \t]/ { d = s; sub(/^[^=]*=[ \t]*/, "", d); dev = d; split("", g); next }
             l ~ /^channel[ \t]*[0-9]+[ \t]*gain[ \t]*=[ \t]*-?[0-9]/ {
                 c = l; sub(/^channel[ \t]*/, "", c); x = l; sub(/^[^=]*=[ \t]*/, "", x); g[c + 0] = x + 0 }
             END { if (dev != "") print "log.device_type\t" dev
                   for (c = 1; c <= 16; c++) if (c in g) print "log.gain." c "\t" g[c] }' "$f" >> "$info"
    fi
    awk -F'\t' '{ print "sct." $2 "\t" $3 }' "$BENCH/$id.kv" >> "$info"
}

node_device_type() {  # $1 = serial -> device type from its settings file, else from its log
    awk -F'\t' '$1 == "sct.device_type" && $2 != "" { s = $2 } $1 == "log.device_type" { l = $2 }
                END { print (s != "" ? s : l) }' "$BENCH/$1.info"
}

# --check: table of the settings of every node, with flags. Returns 1 if anything is flagged.
check_report() {  # args: serials
    local id new=0
    : > "$BENCH/check.in"
    for id in "$@"; do awk -F'\t' -v id="$id" '{ print id "\t" $0 }' "$BENCH/$id.info" >> "$BENCH/check.in"; done
    [ -n "$AGAINST" ] && awk -F'\t' '$1 == "T" { print "@want\t" $2 "\t" $3 }' "$BENCH/against.kv" >> "$BENCH/check.in"
    [ -n "$CHECK_CSV" ] && [ ! -s "$CHECK_CSV" ] && new=1
    awk -F'\t' -v against="$(basename "${AGAINST:-}")" -v csv="$CHECK_CSV" -v csvnew="$new" \
        -v now="$(date +%Y-%m-%dT%H:%M:%S)" -v cmp_tags="$COMPARE_TAGS" '
    function isint(x) { return x ~ /^[+-]?[0-9]+$/ }
    function g(id, k) { return V[id SUBSEP k] }
    function h(id, k) { return ((id SUBSEP k) in V) }
    function add(a, b) { return a == "" ? b : a "; " b }
    function q(s) { if (s ~ /[",\r\n]/) { gsub(/"/, "\"\"", s); return "\"" s "\"" } return s }
    $1 == "@want" { W[$2] = $3; next }
    { if (!($1 in SEEN)) { SEEN[$1] = 1; IDS[++nn] = $1 }; V[$1 SUBSEP $2] = $3 }
    END {
        nt = split(cmp_tags, CT, " ")
        # a setting held by more than half of the nodes is what the batch "should" be;
        # settings without such a majority are reported once for the whole batch
        for (t = 1; t <= nt; t++) {
            split("", cnt); nv = 0; nd = 0
            for (i = 1; i <= nn; i++) if (h(IDS[i], "sct." CT[t])) {
                x = g(IDS[i], "sct." CT[t]); if (!(x in cnt)) DV[++nd] = x; cnt[x]++; nv++ }
            if (nv == 0 || nd == 1) continue
            top = ""; tc = 0
            for (k = 1; k <= nd; k++) if (cnt[DV[k]] > tc) { tc = cnt[DV[k]]; top = DV[k] }
            if (2 * tc > nv) MAJ[CT[t]] = top
            else {
                for (a = 2; a <= nd; a++) { x = DV[a]; b = a - 1; while (b > 0 && DV[b] > x) { DV[b + 1] = DV[b]; b-- }; DV[b + 1] = x }
                l = DV[1]; for (k = 2; k <= nd; k++) l = l ", " DV[k]
                SPLIT = add(SPLIT, CT[t] " (" l ")")
            }
        }
        ncol = split("serial firmware device_type script output sample_rate_hz gains_db log_gains_db start status", COL, " ")
        for (c = 1; c <= ncol; c++) WD[c] = length(COL[c])
        nflag = 0
        for (i = 1; i <= nn; i++) {
            id = IDS[i]; fl = ""
            if (h(id, "sct_error")) fl = add(fl, g(id, "sct_error"))
            if (!h(id, "has_sct")) fl = add(fl, "no settings file")
            nch = isint(g(id, "sct.ChNumber")) ? g(id, "sct.ChNumber") + 0 : 0
            split("", SG); split("", LG); sgs = ""; nsg = 0; split("", seen); nds = 0
            for (c = 1; c <= nch; c++) { x = g(id, "sct.Channel_" c "_Gain")
                if (isint(x)) { SG[c] = x + 0; nsg++; sgs = sgs (sgs == "" ? "" : "/") (x + 0); if (!((x + 0) in seen)) { seen[x + 0] = 1; nds++ } } }
            lgs = ""
            for (c = 1; c <= 16; c++) if (h(id, "log.gain." c) && (nsg == 0 || (c in SG))) {
                LG[c] = g(id, "log.gain." c) + 0; lgs = lgs (lgs == "" ? "" : "/") LG[c] }
            if (nds > 1) {
                n = 0; for (c = 1; c <= nch; c++) if (c in SG) S[++n] = SG[c]
                for (a = 2; a <= n; a++) { x = S[a]; b = a - 1; while (b > 0 && S[b] > x) { S[b + 1] = S[b]; b-- }; S[b + 1] = x }
                l = S[1]; for (k = 2; k <= n; k++) l = l ", " S[k]
                fl = add(fl, "channel gains differ in settings [" l "]")
            }
            d = ""
            for (c = 1; c <= nch; c++) if ((c in SG) && (c in LG) && SG[c] != LG[c]) d = d (d == "" ? "" : ", ") "ch" c " " SG[c] "/" LG[c] " dB"
            if (d != "") fl = add(fl, "gain in sct_par.xml differs from log: " d " (the log is what the node recorded with)")
            sd = g(id, "sct.device_type"); ld = g(id, "log.device_type")
            if (sd != "" && ld != "" && sd != ld) fl = add(fl, "device type differs: settings \047" sd "\047, log \047" ld "\047")
            if (nn > 1) {
                o = ""
                for (t = 1; t <= nt; t++) if ((CT[t] in MAJ) && h(id, "sct." CT[t]) && g(id, "sct." CT[t]) != MAJ[CT[t]])
                    o = o (o == "" ? "" : ", ") CT[t] "=" g(id, "sct." CT[t])
                if (o != "") fl = add(fl, "differs from batch: " o)
            }
            if (against != "") {
                o = ""
                for (t = 1; t <= nt + 4; t++) {
                    tag = (t <= nt) ? CT[t] : "Channel_" (t - nt) "_Gain"
                    if ((tag in W) && (!h(id, "sct." tag) || g(id, "sct." tag) != W[tag]))
                        o = o (o == "" ? "" : ", ") tag "=" (h(id, "sct." tag) ? g(id, "sct." tag) : "(missing)") " (want " W[tag] ")"
                }
                if (o != "") fl = add(fl, "differs from " against ": " o)
            }
            if (fl != "") nflag++
            mo = g(id, "sct.MiniSeed_Output_Mode")
            sr = g(id, "sct.Sample_Rate"); t0 = g(id, "sct.begin_time"); gsub(/,/, ":", t0)
            st = g(id, "sct.begin_Day") " " t0; sub(/^ +/, "", st); sub(/ +$/, "", st)
            R[i, 1] = (g(id, "ini.sn") != "") ? g(id, "ini.sn") : id
            R[i, 2] = g(id, "ini.firmwareVersion")
            R[i, 3] = (sd != "") ? sd : ld
            R[i, 4] = g(id, "sct.script_file_name")
            R[i, 5] = !h(id, "has_sct") ? "" : (mo == "1") ? "MiniSEED" : (mo == "0") ? "DLD" : (mo == "") ? "DLD (default)" : "? (" mo ")"
            R[i, 6] = (sr ~ /^[0-9]+$/ && sr + 0 > 0) ? sprintf("%g", 1e5 / sr) : ""
            R[i, 7] = sgs; R[i, 8] = lgs; R[i, 9] = st; R[i, 10] = (fl != "") ? "FLAG" : "OK"
            NOTE[i] = fl; PATHS[i] = g(id, "path")
            for (c = 1; c <= ncol; c++) if (length(R[i, c]) > WD[c]) WD[c] = length(R[i, c])
        }
        line = ""; for (c = 1; c <= ncol; c++) line = line sprintf(c < ncol ? "%-" WD[c] "s  " : "%s", toupper(COL[c])); print line
        for (i = 1; i <= nn; i++) {
            line = ""; for (c = 1; c <= ncol; c++) line = line sprintf(c < ncol ? "%-" WD[c] "s  " : "%s", R[i, c]); print line
            if (NOTE[i] != "") print "    -> " NOTE[i]
        }
        if (SPLIT != "") print "\nSettings that differ across the batch with no majority: " SPLIT
        printf "\n%d node(s), %d flagged.\n", nn, nflag
        if (csv != "") {
            if (csvnew) print "check_time,serial,firmware,device_type,script,output,sample_rate_hz,gains_db,log_gains_db,start,status,notes,path" >> csv
            for (i = 1; i <= nn; i++) {
                line = now; for (c = 1; c <= ncol; c++) line = line "," q(R[i, c])
                print line "," q(NOTE[i]) "," q(PATHS[i]) >> csv
            }
            print "Appended to " csv
        }
        exit ((nflag > 0 || SPLIT != "") ? 1 : 0)
    }' "$BENCH/check.in"
}

# Newest finished dated harvest of a node that has a manifest (nothing if none).
latest_harvest() {  # $1 = serial
    local d
    [ -d "$OUT_ABS/$1" ] || return 0
    for d in "$OUT_ABS/$1"/*; do
        [ -d "$d" ] && is_stamp "$(basename "$d")" && [ -f "$d/$MANIFEST" ] && echo "$d"
    done | LC_ALL=C sort | tail -n 1
}

# rows of a manifest: path, size, mtime, stored_in (comment lines and header skipped)
manifest_rows() {
    awk -F'\t' '/^#/ { next }
        !hd { hd = 1; for (i = 1; i <= NF; i++) c[$i] = i; next }
        { s = $c["size_bytes"]; m = $c["mtime_unix"]; sub(/\.[0-9]*$/, "", m)
          if (s ~ /^[0-9]+$/ && m ~ /^-?[0-9]+$/) print $c["path"] "\t" s "\t" m "\t" $c["stored_in"] }' "$1"
}

# --archive: pack the latest finished harvest of a node into <dest>/<serial>_<stamp>.tar.gz
# with SHA256SUMS and the manifest, then unpack it into a temporary folder and check every file.
# Returns 0 OK (or exists already), 1 skipped, 2 failed.
archive_one() {  # $1 = serial
    local id="$1" h stamp rows tgt part stage vdir rel s m stored n=0 tot=0 bad=0 first=""
    h=$(latest_harvest "$id")
    if [ -z "$h" ]; then echo "SKIP  $id: no finished harvest with a manifest in $OUT_ABS"; return 1; fi
    stamp=$(basename "$h"); rows="$BENCH/$id.arows"
    manifest_rows "$h/$MANIFEST" > "$rows"
    while IFS="$TAB" read -r rel s m stored; do
        n=$((n + 1)); tot=$((tot + s))
        if [ "$(size_mtime "$OUT_ABS/$stored/$rel" | cut -d' ' -f1)" != "$s" ]; then
            bad=$((bad + 1)); [ -z "$first" ] && first="$rel"
        fi
    done < "$rows"
    if [ "$bad" -gt 0 ]; then
        echo "FAIL  $id: $bad file(s) in $stamp have no stored copy of the right size, e.g. $first"; return 2
    fi
    tgt="$ARCHIVE_DEST/${id}_$stamp.tar.gz"
    if [ -e "$tgt" ]; then echo "SKIP  $id: $tgt exists"; return 0; fi
    echo "$( [ "$DRY_RUN" -eq 1 ] && echo PLAN || echo PACK)  $id: $n files, $(human "$tot") -> $tgt"
    [ "$DRY_RUN" -eq 1 ] && return 0
    mkdir -p "$ARCHIVE_DEST" || { echo "FAIL  $id: cannot create $ARCHIVE_DEST"; return 2; }
    part="$tgt.part"; stage="$BENCH/stage_$id"; vdir="$ARCHIVE_DEST/.${id}_$stamp.verify"
    rm -rf "$stage" "$vdir"; mkdir -p "$stage/$id"; : > "$BENCH/$id.tarlist"; : > "$stage/$id/SHA256SUMS"
    # the archive is built from links to the stored copies; tar -h stores the files themselves
    while IFS="$TAB" read -r rel s m stored; do
        mkdir -p "$stage/$id/$(dirname "$rel")"
        ln -s "$OUT_ABS/$stored/$rel" "$stage/$id/$rel" || bad=1
        printf '%s  %s\n' "$(sha256_of "$OUT_ABS/$stored/$rel")" "$id/$rel" >> "$stage/$id/SHA256SUMS"
        printf '%s\n' "$id/$rel" >> "$BENCH/$id.tarlist"
    done < <(LC_ALL=C sort "$rows")
    cp "$h/$MANIFEST" "$stage/$id/$MANIFEST" || bad=1
    printf '%s\n%s\n' "$id/SHA256SUMS" "$id/$MANIFEST" >> "$BENCH/$id.tarlist"
    if [ "$bad" -eq 0 ] && (cd "$stage" && tar -chf - -T "$BENCH/$id.tarlist") | gzip -1 > "$part" \
       && gzip -t "$part" 2>/dev/null \
       && mkdir -p "$vdir" && gzip -dc "$part" | (cd "$vdir" && tar -xf -) \
       && [ "$(wc -l < "$vdir/$id/SHA256SUMS" | tr -d ' ')" -eq "$n" ] \
       && (cd "$vdir" && $SHA_CMD -c "$id/SHA256SUMS" >/dev/null 2>&1) \
       && mv "$part" "$tgt"; then
        rm -rf "$stage" "$vdir"
        echo "OK    $id: $tgt ($(human "$(size_mtime "$tgt" | cut -d' ' -f1)"), checksums verified)"
        return 0
    fi
    rm -rf "$stage" "$vdir"
    echo "FAIL  $id: archive could not be written or checked; kept as $(basename "$part")"
    return 2
}

# --wipe plan for one node. Writes $BENCH/<id>.wipe (relative paths to delete) and
# $BENCH/<id>.wipe_problems (one line per problem; any problem = the node is not wiped).
# $3 = 1: the copy of this run is only planned (dry run), so it would cover every file.
wipe_plan() {  # $1 = serial, $2 = mount point, $3 = planned copy (0/1)
    local id="$1" src="$2" f rel sm h s m ms mm stored copy
    : > "$BENCH/$id.wipe"; : > "$BENCH/$id.wipe_problems"; : > "$BENCH/$id.wipe_tsv"
    list_files "$src" | LC_ALL=C sort | while IFS= read -r f; do
        rel="${f#"$src"/}"
        case "$rel" in
            */*) ;;
            *) case " $WIPE_KEEP " in *" $(lc "$rel") "*) continue ;; esac ;;
        esac
        sm=$(size_mtime "$f")
        if [ -z "$sm" ]; then echo "$rel: cannot read" >> "$BENCH/$id.wipe_problems"; continue; fi
        printf '%s\t%s\t%s\n' "$rel" "${sm% *}" "${sm#* }" >> "$BENCH/$id.wipe_tsv"
        printf '%s\n' "$rel" >> "$BENCH/$id.wipe"
    done
    [ "$3" -eq 1 ] && return 0
    h=$(latest_harvest "$id")
    if [ -z "$h" ]; then echo "no finished harvest of $id in $OUT_ABS" >> "$BENCH/$id.wipe_problems"; return 0; fi
    manifest_rows "$h/$MANIFEST" > "$BENCH/$id.mrows"
    awk -F'\t' -v mf="$BENCH/$id.mrows" 'FILENAME == mf { s[$1] = $2; m[$1] = $3; w[$1] = $4; next }
        { if ($1 in s) print $1 "\t" $2 "\t" $3 "\t" s[$1] "\t" m[$1] "\t" w[$1]
          else print $1 "\t" $2 "\t" $3 "\t-\t-\t-" }' "$BENCH/$id.mrows" "$BENCH/$id.wipe_tsv" |
    while IFS="$TAB" read -r rel s m ms mm stored; do
        if [ "$ms" = "-" ]; then echo "$rel: not in latest harvest $(basename "$h")"; continue; fi
        copy="$OUT_ABS/$stored/$rel"
        if [ ! -f "$copy" ] || [ "$(size_mtime "$copy" | cut -d' ' -f1)" != "$s" ]; then
            echo "$rel: no stored copy of the same size"
        elif [ "$CHECKSUM" -eq 1 ]; then
            cmp -s "$src/$rel" "$copy" || echo "$rel: content differs from stored copy"
        elif [ "$s" != "$ms" ] || [ "$m" != "$mm" ]; then
            echo "$rel: size or time changed since harvest (try --checksum)"
        fi
    done >> "$BENCH/$id.wipe_problems"
}

# delete the planned files of one node, then its empty folders (OS folders are left alone)
wipe_node() {  # $1 = serial, $2 = mount point; prints the result line, returns 1 if a file could not be deleted
    local id="$1" src="$2" rel s n_del=0 freed=0 failed=0 d
    while IFS= read -r rel; do
        s=$(size_mtime "$src/$rel" | cut -d' ' -f1)
        rm -f -- "$src/$rel" 2>/dev/null
        if [ -e "$src/$rel" ]; then
            failed=$((failed + 1)); echo "  $id: could not delete $rel"
        else
            n_del=$((n_del + 1)); freed=$((freed + ${s:-0}))
        fi
    done < "$BENCH/$id.wipe"
    find "$src" -mindepth 1 \( -name .Spotlight-V100 -o -name .fseventsd -o -name .Trashes \
             -o -name .TemporaryItems -o -name .DocumentRevisions-V100 \
             -o -name 'System Volume Information' \) -prune -o -type d -print 2>/dev/null |
        awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2- |
        while IFS= read -r d; do rmdir "$d" 2>/dev/null; done
    if [ "$failed" -eq 0 ]; then
        echo "OK    $id: deleted $n_del files, $(human "$freed") freed"
    else
        echo "FAIL  $id: deleted $n_del files, $(human "$freed") freed, $failed could not be deleted"
    fi
    [ "$failed" -eq 0 ]
}

# write the settings file to one node as sct_par.xml: back up the old one, write to a
# temporary name, rename, read back
program_node() {  # $1 = serial, $2 = mount point
    local id="$1" src="$2" dest tmp bk
    dest=$(ci_file "$src" sct_par.xml) || dest="$src/sct_par.xml"
    if [ -f "$dest" ]; then
        bk="$BACKUP_DIR/${id}_${RUN_TS}_sct_par.xml"
        mkdir -p "$BACKUP_DIR" && cp -p "$dest" "$bk" || { echo "FAIL  $id: cannot back up $dest to $bk"; return 1; }
    fi
    tmp="$src/sct_par.xml.part"
    if cp "$PROGRAM" "$tmp" 2>/dev/null && sync && mv -f "$tmp" "$dest" 2>/dev/null && cmp -s "$PROGRAM" "$dest"; then
        echo "OK    $id: $dest"; return 0
    fi
    rm -f "$tmp" 2>/dev/null
    echo "FAIL  $id: could not write $dest, or the read-back does not match"
    return 1
}

# Nodes this script mounts are read-only. Make a node writable before --wipe or --program:
# unmount it and mount it again without the read-only flag (diskutil on macOS, udisksctl on
# Linux). Prints the (possibly new) mount point; prints the reason and returns 1 on failure.
make_writable() {  # $1 = mount point
    local mp="$1" mp_abs dev mnt new out
    [ -w "$mp" ] && { echo "$mp"; return 0; }
    mp_abs=$(cd "$mp" 2>/dev/null && pwd -P)
    dev=$(df -P "$mp" 2>/dev/null | awk 'NR == 2 { print $1 }')
    mnt=$(df -P "$mp" 2>/dev/null | awk 'NR == 2 { for (i = 6; i <= NF; i++) m = m (i > 6 ? " " : "") $i; print m }')
    if [ -z "$dev" ] || [ "$mnt" != "$mp_abs" ] || [ ! -b "$dev" ]; then
        echo "not writable, and not a mounted drive that could be remounted read-write"; return 1
    fi
    if [ "$OS" = "Darwin" ]; then
        out=$(diskutil unmount "$dev" 2>&1 && diskutil mount "$dev" 2>&1)
    elif command -v udisksctl >/dev/null 2>&1; then
        out=$(udisksctl unmount -b "$dev" --no-user-interaction 2>&1 && udisksctl mount -b "$dev" --no-user-interaction 2>&1)
    else
        echo "read-only, and udisksctl is not installed to remount it read-write"; return 1
    fi
    [ $? -eq 0 ] || { echo "remount failed: $(echo "$out" | tail -n 1)"; return 1; }
    sleep 1
    new=$(dev_mountpoint "$dev")
    if [ -n "$new" ] && [ -w "$new" ]; then echo "$new"; return 0; fi
    echo "remounted, but still not writable"; return 1
}

# ----------------------------------------------------------------------------- progress bar
# One line on the terminal (fd 3) while the workers copy: bytes copied of the new data,
# nodes done, rate and time left. Sizes come from the <stamp>.incomplete folders.
progress_line() {  # $1 = start (SECONDS)
    local id b done_b=0 n_done=0 n=0
    for id in "${TODO[@]}"; do
        n=$((n + 1))
        if [ -f "$RESULT_DIR/$id.result" ]; then
            n_done=$((n_done + 1)); b=$(cat "$RESULT_DIR/$id.newbytes")
        else
            b=$(du -sk "$(cat "$RESULT_DIR/$id.dest")$INCOMPLETE" 2>/dev/null | awk '{ printf "%.0f", $1 * 1024 }')
        fi
        done_b=$((done_b + ${b:-0}))
    done
    awk -v d="$done_b" -v t="$need_bytes" -v nd="$n_done" -v n="$n" -v el=$((SECONDS - $1)) '
    function hu(b,  u, i) { split("B KB MB GB TB", u, " "); i = 1; while (b >= 1024 && i < 5) { b /= 1024; i++ }
                            return (i == 1) ? sprintf("%d %s", b, u[i]) : sprintf("%.1f %s", b, u[i]) }
    BEGIN {
        if (d > t) d = t
        f = (t > 0) ? d / t : (n > 0 ? nd / n : 1)
        w = 20; k = int(f * w + 0.5); bar = ""
        for (i = 1; i <= w; i++) bar = bar (i <= k ? "#" : "-")
        rate = (el > 0) ? d / el : 0
        eta = (rate > 0 && t > d) ? (t - d) / rate : -1
        s = sprintf("[%s] %3d%%  %s of %s  nodes %d/%d  %s/s", bar, int(f * 100), hu(d), hu(t), nd, n, hu(rate))
        if (eta >= 0) s = s sprintf("  ETA %d:%02d", int(eta / 60), int(eta) % 60)
        printf "\r\033[K%s", s
    }' >&3
}

# Shows the worker lines (to the terminal and the run log) and the progress line, until the
# copy is finished. Runs in the background; it is the only writer to the terminal meanwhile.
progress_monitor() {  # $1 = start (SECONDS)
    local shown=0 n fin
    sleep 1
    while :; do
        fin=0; [ -f "$WORK/copy.done" ] && fin=1
        n=$(wc -l < "$WORK/copy.out" | tr -d ' ')
        if [ "$n" -gt "$shown" ]; then
            printf '\r\033[K' >&3
            sed -n "$((shown + 1)),${n}p" "$WORK/copy.out" | tee -a "$RUN_LOG" >&4
            shown=$n
        fi
        [ "$fin" -eq 1 ] && break
        progress_line "$1"
        sleep 1
    done
    printf '\r\033[K' >&3
}

# ============================================================================= main
OUT_PATH=""; CSV_PATH=""; JOBS=""; VOLUMES_ROOT=""; CONFIG="$CONFIG_DEFAULT"
DRY_RUN=0; ONLY_DRIVES=""; CONFIG_GIVEN=0; EJECT=""
SCAN=""; WAIT=""; EXPECT=""; ALLOW_MISSING=""; INTERACTIVE=0; CHECKSUM=""; LAYOUT=""
GATE_OVERRIDDEN=0
DO_CHECK=""; AGAINST=""; CHECK_CSV=""; DO_ARCHIVE=""; ARCHIVE_DEST=""; DO_COPY=1
DO_WIPE=0; PROGRAM=""; ASSUME_YES=0; PROGRESS=""

while [ $# -gt 0 ]; do
    case "$1" in
        -o|--out)          [ -n "${2:-}" ] || die "$1 needs a path"; OUT_PATH="$2"; shift 2 ;;
        -c|--config)       [ -n "${2:-}" ] || die "$1 needs a file"; CONFIG="$2"; CONFIG_GIVEN=1; shift 2 ;;
        --csv)             [ -n "${2:-}" ] || die "$1 needs a path"; CSV_PATH="$2"; shift 2 ;;
        -j|--jobs)         [ -n "${2:-}" ] || die "$1 needs a number"; JOBS="$2"; shift 2 ;;
        -d|--drive)        is_drive_id "${2:-}" || die "--drive needs a 9-digit serial"; ONLY_DRIVES="$ONLY_DRIVES $2"; shift 2 ;;
        -n|--dry-run)      DRY_RUN=1; shift ;;
        -e)                EJECT="auto"; shift ;;
        --eject)           case "${2:-}" in
                               auto|ask|no) EJECT="$2"; shift 2 ;;
                               *) die "--eject needs auto, ask or no" ;;
                           esac ;;
        --volumes-root)    [ -n "${2:-}" ] || die "$1 needs a dir"; VOLUMES_ROOT="$2"; shift 2 ;;
        --no-scan)         SCAN=0; shift ;;
        --wait)            [ -n "${2:-}" ] || die "$1 needs seconds"; WAIT="$2"; shift 2 ;;
        --expect)          [ -n "${2:-}" ] || die "$1 needs a number"; EXPECT="$2"; shift 2 ;;
        --allow-missing)   ALLOW_MISSING=1; shift ;;
        -i|--interactive)  INTERACTIVE=1; shift ;;
        --checksum)        CHECKSUM=1; shift ;;
        --legacy-layout)   LAYOUT="legacy"; shift ;;
        --no-progress)     PROGRESS=0; shift ;;
        --check)           DO_CHECK=1; shift ;;
        --against)         [ -n "${2:-}" ] || die "$1 needs a settings file"; AGAINST="$2"; shift 2 ;;
        --check-csv)       [ -n "${2:-}" ] || die "$1 needs a path"; CHECK_CSV="$2"; shift 2 ;;
        --no-copy)         DO_COPY=0; shift ;;
        --archive)         DO_ARCHIVE=1; shift ;;
        --archive-dest)    [ -n "${2:-}" ] || die "$1 needs a dir"; ARCHIVE_DEST="$2"; shift 2 ;;
        --wipe)            DO_WIPE=1; shift ;;
        --program)         [ -n "${2:-}" ] || die "$1 needs a settings file"; PROGRAM="$2"; shift 2 ;;
        --yes)             ASSUME_YES=1; shift ;;
        -h|--help)         usage; exit 0 ;;
        *)                 usage >&2; die "unknown option: $1" ;;
    esac
done

# ---- config file (command line values win)
yesno() { case "$1" in yes|YES|Yes|true|TRUE|1|on) echo 1 ;; no|NO|No|false|FALSE|0|off) echo 0 ;; *) echo "bad" ;; esac; }
if [ -f "$CONFIG" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line=$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -z "$line" ] && continue
        case "$line" in *=*) ;; *) warn "ignoring line without '=' in $CONFIG: $line"; continue ;; esac
        key=$(echo "${line%%=*}" | sed 's/[[:space:]]*$//')
        val=$(echo "${line#*=}"  | sed 's/^[[:space:]]*//;s/^"\(.*\)"$/\1/;s/^'"'"'\(.*\)'"'"'$/\1/')
        case "$key" in
            out_path)      [ -z "$OUT_PATH" ]      && OUT_PATH="$val" ;;
            csv_path)      [ -z "$CSV_PATH" ]      && CSV_PATH="$val" ;;
            jobs)          [ -z "$JOBS" ]          && JOBS="$val" ;;
            volumes_root)  [ -z "$VOLUMES_ROOT" ]  && VOLUMES_ROOT="$val" ;;
            eject)         [ -z "$EJECT" ]         && case "$val" in
                                                          auto|ask|no) EJECT="$val" ;;
                                                          yes|YES|true|1) EJECT="auto" ;;   # v1/v2.0 config files
                                                          false|0|off) EJECT="no" ;;
                                                          *) die "eject in $CONFIG must be auto, ask or no" ;;
                                                      esac ;;
            scan)          [ -z "$SCAN" ]          && SCAN=$(yesno "$val") ;;
            wait)          [ -z "$WAIT" ]          && WAIT="$val" ;;
            expect)        [ -z "$EXPECT" ]        && EXPECT="$val" ;;
            allow_missing) [ -z "$ALLOW_MISSING" ] && ALLOW_MISSING=$(yesno "$val") ;;
            checksum)      [ -z "$CHECKSUM" ]      && CHECKSUM=$(yesno "$val") ;;
            layout)        [ -z "$LAYOUT" ]        && LAYOUT="$val" ;;
            progress)      [ -z "$PROGRESS" ]      && PROGRESS=$(yesno "$val") ;;
            check)         [ -z "$DO_CHECK" ]      && DO_CHECK=$(yesno "$val") ;;
            against)       [ -z "$AGAINST" ]       && AGAINST="$val" ;;
            check_csv)     [ -z "$CHECK_CSV" ]     && CHECK_CSV="$val" ;;
            archive)       [ -z "$DO_ARCHIVE" ]    && DO_ARCHIVE=$(yesno "$val") ;;
            archive_dest)  [ -z "$ARCHIVE_DEST" ]  && ARCHIVE_DEST="$val" ;;
            wipe|program)  die "$key cannot be set in $CONFIG; use --$key on the command line" ;;
            *) warn "unknown key in $CONFIG: $key" ;;
        esac
    done < "$CONFIG"
elif [ "$CONFIG_GIVEN" -eq 1 ]; then
    die "config file not found: $CONFIG"
fi

[ -n "$OUT_PATH" ] || die "no output path. Use --out PATH or set out_path=... in $CONFIG"
OUT_PATH=$(expand_tilde "$OUT_PATH")
[ -n "$CSV_PATH" ] && CSV_PATH=$(expand_tilde "$CSV_PATH")
JOBS="${JOBS:-4}"; EJECT="${EJECT:-no}"; SCAN="${SCAN:-1}"; WAIT="${WAIT:-60}"
ALLOW_MISSING="${ALLOW_MISSING:-0}"; CHECKSUM="${CHECKSUM:-0}"; LAYOUT="${LAYOUT:-dated}"
PROGRESS="${PROGRESS:-1}"; DO_CHECK="${DO_CHECK:-0}"; DO_ARCHIVE="${DO_ARCHIVE:-0}"
for v in SCAN ALLOW_MISSING CHECKSUM PROGRESS DO_CHECK DO_ARCHIVE; do
    [ "$(eval echo \$$v)" = "bad" ] && die "$(echo $v | sed 's/^DO_//' | tr 'A-Z' 'a-z') in $CONFIG must be yes or no"
done
case "$JOBS" in ''|*[!0-9]*|0) die "jobs must be a positive integer" ;; esac
case "$WAIT" in ''|*[!0-9]*) die "wait must be a number of seconds" ;; esac
[ -z "$EXPECT" ] || case "$EXPECT" in *[!0-9]*|0) die "expect must be a positive number" ;; esac
case "$LAYOUT" in dated|legacy) ;; *) die "layout must be dated or legacy" ;; esac
[ -n "$AGAINST" ] && { AGAINST=$(expand_tilde "$AGAINST"); DO_CHECK=1; }
[ -n "$CHECK_CSV" ] && CHECK_CSV=$(expand_tilde "$CHECK_CSV")
[ -n "$PROGRAM" ] && PROGRAM=$(expand_tilde "$PROGRAM")
[ -n "$ARCHIVE_DEST" ] && ARCHIVE_DEST=$(expand_tilde "$ARCHIVE_DEST")
if [ "$DO_COPY" -eq 0 ] && [ "$DO_CHECK" -eq 0 ] && [ "$DO_ARCHIVE" -eq 0 ] && [ "$DO_WIPE" -eq 0 ] && [ -z "$PROGRAM" ]; then
    die "--no-copy needs at least one of --check, --archive, --wipe, --program"
fi
[ "$DO_WIPE" -eq 1 ] && [ "$LAYOUT" = "legacy" ] && die "--wipe needs the dated layout (it checks the harvest manifests)"
[ "$DO_ARCHIVE" -eq 1 ] && [ "$LAYOUT" = "legacy" ] && die "--archive needs the dated layout (it uses the harvest manifests)"
# --archive --no-copy on its own works on out_path only; no nodes need to be connected
ARCHIVE_ONLY=0
[ "$DO_COPY" -eq 0 ] && [ "$DO_ARCHIVE" -eq 1 ] && [ "$DO_CHECK" -eq 0 ] && [ "$DO_WIPE" -eq 0 ] && [ -z "$PROGRAM" ] && ARCHIVE_ONLY=1
[ "$INTERACTIVE" -eq 1 ] && [ ! -t 0 ] && { warn "--interactive needs a terminal; ignored"; INTERACTIVE=0; }
[ "$DRY_RUN" -eq 0 ] && [ "$EJECT" = "ask" ] && [ ! -t 0 ] && { warn "--eject ask needs a terminal; nodes will not be ejected"; EJECT="no"; }

# ---- where to look for drives
if [ -n "$VOLUMES_ROOT" ]; then
    ROOTS="$(expand_tilde "$VOLUMES_ROOT")"
elif [ "$OS" = "Darwin" ]; then
    ROOTS="/Volumes"
else
    ROOTS="/media/${USER:-$(id -un)} /run/media/${USER:-$(id -un)} /media /mnt"
fi

RUN_TS=$(date +%Y%m%d_%H%M%S)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/smartsolo_copy.XXXXXX") || die "mktemp failed"
SCAN_DIR="$WORK/scan"; RESULT_DIR="$WORK/results"; BENCH="$WORK/bench"; STATE="$WORK/state"
mkdir -p "$SCAN_DIR" "$RESULT_DIR" "$BENCH" "$STATE"
LOCK=""; MONPID=""
cleanup() { [ -n "$MONPID" ] && kill "$MONPID" 2>/dev/null; [ -n "$LOCK" ] && rm -rf "$LOCK"; rm -rf "$WORK"; }
trap cleanup EXIT
trap 'if [ -n "$MONPID" ]; then kill "$MONPID" 2>/dev/null; MONPID=""; printf "\r\033[K" >&3; fi
      echo; echo "Interrupted - harvest folders being written stay *.incomplete"; exit 130' INT TERM

# ---- settings files are checked before anything else happens
if [ -n "$AGAINST" ]; then
    if ! sct_validate "$AGAINST" "$BENCH/against"; then
        echo "ERROR: $AGAINST is not a valid settings file:" >&2; sed 's/^/  - /' "$BENCH/against.err" >&2
        exit "$EXIT_FAIL"
    fi
fi
if [ -n "$PROGRAM" ]; then
    if ! sct_validate "$PROGRAM" "$BENCH/program"; then
        echo "Settings file $PROGRAM:" >&2
        [ -s "$BENCH/program.kv" ] && grep -q '^T' "$BENCH/program.kv" && settings_summary "$BENCH/program.kv" >&2
        sed 's/^/  WARNING: /' "$BENCH/program.warn" >&2
        echo "  Not valid - nothing done:" >&2; sed 's/^/  - /' "$BENCH/program.err" >&2
        exit "$EXIT_FAIL"
    fi
fi

# ---- progress bar only on a terminal, written straight to it (fd 3), never to the run log
SHOW_PROGRESS=0
if [ "$PROGRESS" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] && [ "$DO_COPY" -eq 1 ] && [ -t 2 ]; then
    SHOW_PROGRESS=1; exec 3>&2 4>&1
fi

# ---- real run: output folder, lock, run log
if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p "$OUT_PATH" || die "cannot create $OUT_PATH"
    [ -w "$OUT_PATH" ] || die "cannot write to $OUT_PATH"
    OUT_ABS=$(cd "$OUT_PATH" && pwd -P)
    LOCK_TRY="$OUT_ABS/.smartsolo_copy.lock"
    if ! mkdir "$LOCK_TRY" 2>/dev/null; then
        old_pid=$(cat "$LOCK_TRY/pid" 2>/dev/null)
        if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
            echo "ERROR: another smartsolo_copy.sh (pid $old_pid) is writing to $OUT_ABS - wait for it to finish." >&2
            exit "$EXIT_LOCKED"
        fi
        warn "removing a stale lock left by an earlier run (pid ${old_pid:-unknown})"
        rm -rf "$LOCK_TRY"; mkdir "$LOCK_TRY" 2>/dev/null || die "cannot create lock $LOCK_TRY"
    fi
    LOCK="$LOCK_TRY"; echo $$ > "$LOCK/pid"
    mkdir -p "$OUT_ABS/_harvest_logs"
    RUN_LOG="$OUT_ABS/_harvest_logs/harvest_${RUN_TS}.log"
    exec > >(tee -a "$RUN_LOG") 2>&1
else
    OUT_ABS=$( [ -d "$OUT_PATH" ] && cd "$OUT_PATH" && pwd -P || echo "$OUT_PATH" )
fi
ARCHIVE_DEST="${ARCHIVE_DEST:-$OUT_ABS/_archives}"
BACKUP_DIR="$OUT_ABS/_sct_par_backups"
RC=$EXIT_OK
rc_at_least() { [ "$1" -gt "$RC" ] && RC=$1; return 0; }

TASKS=""
[ "$DO_CHECK" -eq 1 ]   && TASKS="$TASKS, check"
[ "$DO_COPY" -eq 1 ]    && TASKS="$TASKS, copy"
[ "$DO_ARCHIVE" -eq 1 ] && TASKS="$TASKS, archive"
[ "$DO_WIPE" -eq 1 ]    && TASKS="$TASKS, wipe"
[ -n "$PROGRAM" ]       && TASKS="$TASKS, program"
echo "smartsolo_copy.sh v$VERSION   $(date '+%Y-%m-%d %H:%M:%S')   $( [ "$DRY_RUN" -eq 1 ] && echo 'DRY RUN' )"
echo "Tasks      : ${TASKS#, }"
[ "$ARCHIVE_ONLY" -eq 0 ] && echo "Looking in : $ROOTS"
echo "Output to  : $OUT_ABS   (layout: $LAYOUT$( [ "$LAYOUT" = dated ] && echo ', <serial>/<harvest_time>/, only new or changed files'))"
echo "Compare    : $( [ "$CHECKSUM" -eq 1 ] && echo 'file contents' || echo 'size + modification time')"
[ -n "$EXPECT" ]      && echo "Expect     : $EXPECT node(s)$( [ "$ALLOW_MISSING" -eq 1 ] && echo ', start even if some are missing')"
[ -n "$ONLY_DRIVES" ] && echo "Only       :$ONLY_DRIVES"
[ -n "$CSV_PATH" ] && [ "$DO_COPY" -eq 1 ] && echo "QC CSV     : $CSV_PATH"
[ -n "$AGAINST" ]     && echo "Against    : $AGAINST"
[ "$DO_ARCHIVE" -eq 1 ] && echo "Archives   : $ARCHIVE_DEST"
[ -n "$PROGRAM" ]     && echo "Program    : $PROGRAM  (old sct_par.xml saved to $BACKUP_DIR)"
[ "$DRY_RUN" -eq 0 ] && [ "$EJECT" = "auto" ] && echo "Eject      : auto - nodes with QC status OK are ejected at the end"
[ "$DRY_RUN" -eq 0 ] && [ "$EJECT" = "ask" ]  && echo "Eject      : ask - you confirm before nodes with QC status OK are ejected"
[ "$DRY_RUN" -eq 0 ]  && echo "Run log    : $RUN_LOG"
n_inc=$(find "$OUT_ABS" -maxdepth 2 -type d -name "*$INCOMPLETE" 2>/dev/null | wc -l | tr -d ' ')
[ "$n_inc" -gt 0 ] && warn "$n_inc earlier harvest folder(s) *$INCOMPLETE in $OUT_ABS (failed or interrupted; not used as reference, kept for checking)"
echo

# ---- --archive --no-copy on its own: archive what is in out_path, no nodes needed
if [ "$ARCHIVE_ONLY" -eq 1 ]; then
    echo "------------------------------------ ARCHIVE ------------------------------------"
    serials="$ONLY_DRIVES"
    if [ -z "$serials" ]; then
        for d in "$OUT_ABS"/*; do [ -d "$d" ] && is_drive_id "$(basename "$d")" && serials="$serials $(basename "$d")"; done
    fi
    [ -n "$serials" ] || { echo "No node folders in $OUT_ABS - nothing archived."; exit "$EXIT_NOT_STARTED"; }
    for id in $serials; do archive_one "$id"; rc_at_least $?; done
    echo "Run log: ${RUN_LOG:-(dry run, none)}"
    exit "$RC"
fi

# ---- find nodes (mount what the system missed), then check against what is expected
[ "$SCAN" -eq 1 ] && scan_media
if [ "$INTERACTIVE" -eq 1 ]; then
    interactive_loop
elif ! check_found; then
    hints_missing
    if [ "$ALLOW_MISSING" -eq 1 ]; then
        warn "--allow-missing: starting with the ${#DRIVE_IDS[@]} node(s) found"; GATE_OVERRIDDEN=1
    elif [ "$DRY_RUN" -eq 1 ]; then
        echo "(a real run would stop here; showing the plan for the nodes found)"
        GATE_OVERRIDDEN=1
    else
        echo
        echo "NOT STARTED - nothing done. Reconnect the missing nodes and run again,"
        echo "or use --interactive to rescan, or --allow-missing to go on with what is found."
        exit "$EXIT_NOT_STARTED"
    fi
fi
find_drives

if [ ${#DRIVE_IDS[@]} -eq 0 ]; then
    echo "No nodes (drives with a 9-digit name) found - nothing done."
    hints_missing
    exit "$EXIT_NOT_STARTED"
fi

for s in "${DRIVE_SRCS[@]}"; do
    s_abs=$(cd "$s" && pwd -P)
    case "$OUT_ABS/" in "$s_abs/"*) die "out_path is on node $s" ;; esac
done

# state of each node in this run: $STATE/<id>.copy = OK, FAIL, SKIP, PLAN (dry run) or none
for id in "${DRIVE_IDS[@]}"; do echo "none" > "$STATE/$id.copy"; done

# ---- check (read-only)
if [ "$DO_CHECK" -eq 1 ] || [ -n "$PROGRAM" ]; then
    i=0; while [ $i -lt ${#DRIVE_IDS[@]} ]; do read_node "${DRIVE_IDS[$i]}" "${DRIVE_SRCS[$i]}"; i=$((i+1)); done
fi
if [ "$DO_CHECK" -eq 1 ]; then
    echo "------------------------------------- CHECK -------------------------------------"
    [ "$DRY_RUN" -eq 1 ] && [ -n "$CHECK_CSV" ] && { echo "(dry run: nothing appended to $CHECK_CSV)"; CHECK_CSV=""; }
    check_report "${DRIVE_IDS[@]}" || rc_at_least "$EXIT_WARN"
    echo
fi

# ============================================================================= copy + QC
if [ "$DO_COPY" -eq 1 ]; then
# ---- free space (KB)
p="$OUT_PATH"; while [ ! -d "$p" ]; do p=$(dirname "$p"); done
FREE_KB=$(df -Pk "$p" | awk 'NR==2{print $4}')
MARGIN_KB=$((1024 * 1024))   # keep 1 GB free
if command -v rsync >/dev/null 2>&1; then COPY_TOOL="rsync"; else COPY_TOOL="cp"; warn "rsync not found, using cp"; fi

printf '%-11s %6s %6s %11s %8s %-12s %s\n' "NODE" "FILES" "NEW" "NEW_SIZE" "EARLIER" "ACTION" "DESTINATION"
TODO=(); SKIPPED=(); need_total=0; need_bytes=0; i=0
while [ $i -lt ${#DRIVE_IDS[@]} ]; do
    id="${DRIVE_IDS[$i]}"; src="${DRIVE_SRCS[$i]}"; i=$((i+1))
    if [ "$LAYOUT" = "dated" ]; then
        dest="$OUT_ABS/$id/$RUN_TS"; k=2
        while [ -e "$dest" ] || [ -e "$dest$INCOMPLETE" ]; do dest="$OUT_ABS/$id/${RUN_TS}_$k"; k=$((k+1)); done
    else
        dest="$OUT_ABS/$id"; k=2
        if [ -e "$dest" ] || [ -e "$dest$INCOMPLETE" ]; then dest="$OUT_ABS/${id}_${RUN_TS}"; fi
        while [ -e "$dest" ] || [ -e "$dest$INCOMPLETE" ]; do dest="$OUT_ABS/${id}_${RUN_TS}_$k"; k=$((k+1)); done
    fi
    n_prev=$(plan_drive "$id" "$src" "$dest")
    n_all=$(wc -l < "$RESULT_DIR/$id.plan" | tr -d ' ')
    n_new=$(wc -l < "$RESULT_DIR/$id.new" | tr -d ' ')
    new_b=$(awk -F'\t' '$4=="new"{s+=$2} END{printf "%.0f", s}' "$RESULT_DIR/$id.plan")
    new_kb=$(awk -v b="$new_b" 'BEGIN{printf "%.0f", b/1024 + 1}')
    action="copy"; [ "$n_new" -eq 0 ] && action="manifest"
    if [ -s "$RESULT_DIR/$id.unreadable" ]; then
        action="SKIP(read)"; SKIPPED+=("$id:files on the node could not be read")
    elif [ "$n_all" -eq 0 ]; then
        action="SKIP(empty)"; SKIPPED+=("$id:no files on the node")
    elif [ $((need_total + new_kb + MARGIN_KB)) -gt "$FREE_KB" ]; then
        action="SKIP(space)"; SKIPPED+=("$id:not enough free space")
    else
        need_total=$((need_total + new_kb)); need_bytes=$(awk -v a="$need_bytes" -v b="$new_b" 'BEGIN{printf "%.0f", a+b}'); TODO+=("$id")
        echo "$src"  > "$RESULT_DIR/$id.src"; echo "$dest" > "$RESULT_DIR/$id.dest"; echo "$new_b" > "$RESULT_DIR/$id.newbytes"
    fi
    case "$action" in SKIP*) echo "SKIP" > "$STATE/$id.copy" ;; *) [ "$DRY_RUN" -eq 1 ] && echo "PLAN" > "$STATE/$id.copy" ;; esac
    printf '%-11s %6s %6s %11s %8s %-12s %s\n' "$id" "$n_all" "$n_new" "$(human "$new_b")" "$n_prev" "$action" "${dest#"$OUT_ABS"/}"
done
echo "Total new data: $(human "$need_bytes")   Free at destination: $(human $((FREE_KB * 1024)))"
echo "(EARLIER = earlier harvests of that node found; manifest = nothing new, only the file list is written)"

n_fail=0
if [ "$DRY_RUN" -eq 1 ]; then
    echo; echo "Dry run - nothing copied."
elif [ ${#TODO[@]} -eq 0 ]; then
    echo "Nothing to copy."
    for x in ${SKIPPED[@]+"${SKIPPED[@]}"}; do printf '%-11s SKIP    %s\n' "${x%%:*}" "${x#*:}"; done
    rc_at_least "$EXIT_WARN"
else
# ---- copy (parallel)
echo
echo "Copying ${#TODO[@]} node(s) with $COPY_TOOL, $JOBS at a time ... (do not disconnect nodes)"
export RESULT_DIR COPY_TOOL CHECKSUM
T0=$SECONDS
if [ "$SHOW_PROGRESS" -eq 1 ]; then
    # worker lines go to a file; the monitor shows them and the progress line (see progress_monitor)
    : > "$WORK/copy.out"
    progress_monitor "$T0" &
    MONPID=$!
    printf '%s\0' "${TODO[@]}" | xargs -0 -n 1 -P "$JOBS" "$BASH_BIN" "$SCRIPT_PATH" --_worker >> "$WORK/copy.out"
    touch "$WORK/copy.done"; wait "$MONPID"; MONPID=""
else
    printf '%s\0' "${TODO[@]}" | xargs -0 -n 1 -P "$JOBS" "$BASH_BIN" "$SCRIPT_PATH" --_worker
fi
T_TOTAL=$((SECONDS - T0))

# ---- QC summary
echo
echo "==================================== QC SUMMARY ===================================="
printf '%-11s %-6s %7s %7s %9s %11s  %s\n' "NODE" "STATUS" "FILES" "NEW" "UNCHANGED" "NEW_SIZE" "FILE TYPES"
n_ok=0; tot_new=0; tot_bytes=0
if [ -n "$CSV_PATH" ]; then
    mkdir -p "$(dirname "$CSV_PATH")"
    [ -s "$CSV_PATH" ] || echo "run_time,drive_id,source,destination,status,note,src_files,new_files,unchanged_files,src_bytes,new_bytes,duration_s,method,file_types" > "$CSV_PATH"
fi
q() { printf '"%s"' "$(echo "$1" | sed 's/"/""/g')"; }
for id in "${TODO[@]}"; do
    f="$RESULT_DIR/$id.result"
    if [ ! -f "$f" ]; then
        printf '%-11s %-6s  (copy did not finish)\n' "$id" "FAIL"; n_fail=$((n_fail+1)); echo "FAIL" > "$STATE/$id.copy"; continue
    fi
    IFS="$US" read -r r_id r_src r_dest r_status r_note n_src n_new n_same b_src b_new dur method types < "$f"
    printf '%-11s %-6s %7s %7s %9s %11s  %s\n' "$r_id" "$r_status" "$n_src" "$n_new" "$n_same" "$(human "$b_new")" "${types:--}"
    [ -n "$r_note" ] && echo "            -> $r_note"
    [ "$r_status" != "OK" ] && [ -s "$RESULT_DIR/$id.log" ] && sed 's/^/            | /' "$RESULT_DIR/$id.log" | tail -n 5
    echo "$r_status" > "$STATE/$id.copy"
    if [ "$r_status" = "OK" ]; then n_ok=$((n_ok+1)); else n_fail=$((n_fail+1)); fi
    [ "$r_status" = "OK" ] && { tot_new=$((tot_new + n_new)); tot_bytes=$(awk -v a="$tot_bytes" -v b="$b_new" 'BEGIN{printf "%.0f", a+b}'); }
    [ -n "$CSV_PATH" ] && echo "$RUN_TS,$r_id,$(q "$r_src"),$(q "$r_dest"),$r_status,$(q "$r_note"),$n_src,$n_new,$n_same,$b_src,$b_new,$dur,$method,$(q "$types")" >> "$CSV_PATH"
done
for x in ${SKIPPED[@]+"${SKIPPED[@]}"}; do
    printf '%-11s %-6s  not copied: %s\n' "${x%%:*}" "SKIP" "${x#*:}"
    [ -n "$CSV_PATH" ] && echo "$RUN_TS,${x%%:*},,,SKIP,$(q "${x#*:}"),,,,,,," >> "$CSV_PATH"
done
echo "------------------------------------------------------------------------------------"
echo "OK: $n_ok   FAIL: $n_fail   SKIPPED: ${#SKIPPED[@]}$( [ "$GATE_OVERRIDDEN" -eq 1 ] && echo '   (started with nodes missing)')"
echo "Copied and verified: $tot_new new files, $(human "$tot_bytes") in ${T_TOTAL}s"
[ -n "$CSV_PATH" ] && echo "QC rows appended to $CSV_PATH"
fi
[ $n_fail -gt 0 ] && rc_at_least "$EXIT_FAIL"
[ ${#SKIPPED[@]} -gt 0 ] && rc_at_least "$EXIT_WARN"
fi   # DO_COPY

# nodes that may be archived, wiped or programmed: not FAIL or SKIP in this run
copy_ok() { case "$(cat "$STATE/$1.copy")" in FAIL|SKIP) return 1 ;; esac; return 0; }
copy_state() { cat "$STATE/$1.copy"; }

# ---- archive
if [ "$DO_ARCHIVE" -eq 1 ]; then
    echo
    echo "------------------------------------ ARCHIVE ------------------------------------"
    for id in "${DRIVE_IDS[@]}"; do
        if ! copy_ok "$id"; then
            echo "SKIP  $id: copy status $(copy_state "$id") in this run - not archived"; rc_at_least "$EXIT_WARN"
        elif [ "$(copy_state "$id")" = "PLAN" ]; then
            echo "PLAN  $id: the harvest of this run -> $ARCHIVE_DEST/${id}_$(basename "$(cat "$RESULT_DIR/$id.dest")").tar.gz"
        else
            archive_one "$id"; rc_at_least $?
        fi
    done
fi

# ---- wipe and program: plan, one confirmation, then change the nodes
WIPE_OK=(); PROG_OK=(); n_bench_fail=0
if [ "$DO_WIPE" -eq 1 ] || [ -n "$PROGRAM" ]; then
    echo
    echo "----------------------------- CHANGES TO THE NODES -----------------------------"
    i=0
    while [ $i -lt ${#DRIVE_IDS[@]} ]; do
        id="${DRIVE_IDS[$i]}"; src="${DRIVE_SRCS[$i]}"; i=$((i+1))
        ro=""; [ -w "$src" ] || ro="  (read-only: will be remounted read-write)"
        echo "$ro" > "$STATE/$id.ro"
    done
fi
if [ "$DO_WIPE" -eq 1 ]; then
    echo "Wipe - keeping on each node: $(echo "$WIPE_KEEP" | sed 's/ /, /g')"
    n_ref=0; i=0
    while [ $i -lt ${#DRIVE_IDS[@]} ]; do
        id="${DRIVE_IDS[$i]}"; src="${DRIVE_SRCS[$i]}"; i=$((i+1))
        if ! copy_ok "$id"; then
            echo "REFUSED $id: copy status $(copy_state "$id") in this run"; n_ref=$((n_ref+1)); continue
        fi
        planned=0; [ "$(copy_state "$id")" = "PLAN" ] && planned=1
        wipe_plan "$id" "$src" "$planned"
        nf=$(wc -l < "$BENCH/$id.wipe" | tr -d ' ')
        nb=$(awk -F'\t' '{ s += $2 } END { printf "%.0f", s }' "$BENCH/$id.wipe_tsv")
        np=$(wc -l < "$BENCH/$id.wipe_problems" | tr -d ' ')
        if [ "$np" -gt 0 ]; then
            echo "REFUSED $id: $np problem(s), e.g. $(head -n 1 "$BENCH/$id.wipe_problems")"
            sed -n '2,5p' "$BENCH/$id.wipe_problems" | sed 's/^/          /'
            n_ref=$((n_ref+1))
        elif [ "$planned" -eq 1 ]; then
            echo "WIPE    $id: $nf files, $(human "$nb")  (if the copy of this run is OK)$(cat "$STATE/$id.ro")"
            WIPE_OK+=("$id")
        else
            echo "WIPE    $id: $nf files, $(human "$nb")  (all in the latest harvest)$(cat "$STATE/$id.ro")"
            WIPE_OK+=("$id")
        fi
    done
    [ "$n_ref" -gt 0 ] && rc_at_least "$EXIT_WARN"
    [ "$n_ref" -gt 0 ] && [ ${#WIPE_OK[@]} -eq 0 ] && rc_at_least "$EXIT_FAIL"
fi
if [ -n "$PROGRAM" ]; then
    [ "$DO_WIPE" -eq 1 ] && echo
    echo "Program - settings file $PROGRAM:"
    settings_summary "$BENCH/program.kv"
    sed 's/^/  WARNING: /' "$BENCH/program.warn"
    want_type=$(kv_get "$BENCH/program.kv" device_type)
    n_ref=0
    for id in "${DRIVE_IDS[@]}"; do
        nt=$(node_device_type "$id")
        if ! copy_ok "$id"; then
            echo "  REFUSED $id: copy status $(copy_state "$id") in this run"; n_ref=$((n_ref+1))
        elif [ -z "$nt" ]; then
            echo "  REFUSED $id: device type unknown (no settings file or log on the node)"; n_ref=$((n_ref+1))
        elif [ "$nt" != "$want_type" ]; then
            echo "  REFUSED $id: node is '$nt', file is for '$want_type'"; n_ref=$((n_ref+1))
        else
            PROG_OK+=("$id")
        fi
    done
    echo "Will program ${#PROG_OK[@]} node(s): $( [ ${#PROG_OK[@]} -gt 0 ] && echo "${PROG_OK[*]}" | sed 's/ /, /g' || echo none)"
    for id in ${PROG_OK[@]+"${PROG_OK[@]}"}; do r=$(cat "$STATE/$id.ro"); [ -n "$r" ] && echo "  $id$r"; done
    [ "$n_ref" -gt 0 ] && rc_at_least "$EXIT_WARN"
    [ ${#PROG_OK[@]} -eq 0 ] && rc_at_least "$EXIT_FAIL"
fi
n_change=$(( ${#WIPE_OK[@]} + ${#PROG_OK[@]} ))
if [ "$n_change" -gt 0 ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        echo; echo "Dry run - no node changed."
    else
        go=0
        if [ "$ASSUME_YES" -eq 1 ]; then go=1
        elif [ ! -t 0 ]; then
            echo; echo "No terminal to confirm on: no node changed. Use --yes in scripts."; rc_at_least "$EXIT_WARN"
        else
            echo
            q_txt=""
            [ ${#WIPE_OK[@]} -gt 0 ] && q_txt="delete the data on ${#WIPE_OK[@]} node(s) (this cannot be undone)"
            [ ${#PROG_OK[@]} -gt 0 ] && q_txt="${q_txt:+$q_txt and }write $(basename "$PROGRAM") to ${#PROG_OK[@]} node(s)"
            printf "This will %s. Type 'yes' to continue: " "$q_txt"
            read -r ans || ans=""
            if [ "$ans" = "yes" ]; then go=1; else echo "Not confirmed - no node changed."; rc_at_least "$EXIT_WARN"; fi
        fi
        if [ "$go" -eq 1 ]; then
            echo
            # make the nodes writable (remount read-write) where needed; update their mount points
            i=0
            while [ $i -lt ${#DRIVE_IDS[@]} ]; do
                id="${DRIVE_IDS[$i]}"
                case " ${WIPE_OK[*]:-} ${PROG_OK[*]:-} " in
                    *" $id "*)
                        if new_mp=$(make_writable "${DRIVE_SRCS[$i]}"); then
                            [ "$new_mp" != "${DRIVE_SRCS[$i]}" ] && echo "  $id: remounted read-write at $new_mp"
                            [ "$new_mp" = "${DRIVE_SRCS[$i]}" ] && [ -n "$(cat "$STATE/$id.ro")" ] && echo "  $id: remounted read-write"
                            DRIVE_SRCS[$i]="$new_mp"
                        else
                            echo "FAIL  $id: $new_mp - not changed"; echo 1 > "$STATE/$id.bad"
                            n_bench_fail=$((n_bench_fail+1))
                        fi ;;
                esac
                i=$((i+1))
            done
            i=0
            while [ $i -lt ${#DRIVE_IDS[@]} ]; do
                id="${DRIVE_IDS[$i]}"; src="${DRIVE_SRCS[$i]}"; i=$((i+1))
                [ -f "$STATE/$id.bad" ] && continue
                case " ${WIPE_OK[*]:-} " in *" $id "*)
                    wipe_node "$id" "$src" || { echo 1 > "$STATE/$id.bad"; n_bench_fail=$((n_bench_fail+1)); continue; } ;;
                esac
                case " ${PROG_OK[*]:-} " in *" $id "*)
                    program_node "$id" "$src" || { echo 1 > "$STATE/$id.bad"; n_bench_fail=$((n_bench_fail+1)); } ;;
                esac
            done
            sync
            [ "$n_bench_fail" -gt 0 ] && rc_at_least "$EXIT_FAIL"
        fi
    fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
    [ "$GATE_OVERRIDDEN" -eq 1 ] && [ "$ALLOW_MISSING" -eq 0 ] && exit "$EXIT_NOT_STARTED"
    exit "$RC"
fi

# ---- eject nodes that are OK (never the others): copy OK, or not copied in this run, and no
#      failed wipe/program
OK_SRCS=(); i=0
while [ $i -lt ${#DRIVE_IDS[@]} ]; do
    id="${DRIVE_IDS[$i]}"
    case "$(copy_state "$id")" in OK|none) [ -f "$STATE/$id.bad" ] || OK_SRCS+=("${DRIVE_SRCS[$i]}") ;; esac
    i=$((i+1))
done
n_eject_fail=0; n_ejected=0
do_eject() {  # $1 = mount point
    if eject_drive "$1"; then
        echo "Ejected      $(basename "$1")"; n_ejected=$((n_ejected+1))
    else
        echo "EJECT FAILED $(basename "$1")  (still mounted - eject it by hand)"; n_eject_fail=$((n_eject_fail+1))
    fi
}
if [ "$EJECT" != "no" ]; then
    echo
    if [ ${#OK_SRCS[@]} -eq 0 ]; then
        echo "Eject: no node with status OK - nothing ejected."
    else
        sync
        if [ "$EJECT" = "auto" ]; then
            for src in "${OK_SRCS[@]}"; do do_eject "$src"; done
        else
            echo "Nodes with status OK (${#OK_SRCS[@]}): $(for src in "${OK_SRCS[@]}"; do printf '%s ' "$(basename "$src")"; done)"
            printf "Eject them? a = all, o = one by one, n = none (default): "
            read -r ans || ans=n
            case "$ans" in
                a|A) for src in "${OK_SRCS[@]}"; do do_eject "$src"; done ;;
                o|O) for src in "${OK_SRCS[@]}"; do
                         printf "  eject %s? (y/N): " "$(basename "$src")"; read -r ans || ans=n
                         case "$ans" in y|Y|yes) do_eject "$src" ;; *) echo "Kept mounted $(basename "$src")" ;; esac
                     done ;;
                *)   echo "Nothing ejected." ;;
            esac
        fi
    fi
    n_left=$(( ${#DRIVE_IDS[@]} - ${#OK_SRCS[@]} ))
    [ $n_left -gt 0 ] && echo "$n_left node(s) not OK - left mounted for checking (never ejected)."
    [ $n_ejected -gt 0 ] && echo "Ejected $n_ejected node(s). They can be unplugged."
fi
echo "Run log: $RUN_LOG"

[ $n_eject_fail -gt 0 ] && rc_at_least "$EXIT_WARN"
[ "$GATE_OVERRIDDEN" -eq 1 ] && rc_at_least "$EXIT_WARN"
exit "$RC"
