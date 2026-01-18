#!/bin/bash
# hdd_validate.sh
# Interactive: pick drives (shows size+model+SN). Phase 0 = SMART triage. Phase B = DESTRUCTIVE badblocks -w.
# Phase B supports up to 4 drives at once. Uses stable /dev/disk/by-id paths.

set -euo pipefail

# ------------------ CONFIG ------------------
MAX_TEMP="${MAX_TEMP:-45}"          # Celsius emergency stop threshold
MAX_BATCH="${MAX_BATCH:-4}"         # max drives allowed for Phase B at once
BLOCK_SIZE="${BLOCK_SIZE:-4096}"    # 4096 is a safe baseline for modern HDDs
LOG_ROOT="${LOG_ROOT:-/var/log}"    # where to store logs

RUN_ID="$(date +%Y%m%d_%H%M%S)"
LOG_DIR="$LOG_ROOT/hdd_validate_$RUN_ID"
mkdir -p "$LOG_DIR"
SUMMARY="$LOG_DIR/SUMMARY.txt"

# ------------------ DEP CHECK ------------------
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1"; exit 1; }; }
need smartctl
need badblocks
need lsblk
need udevadm
need findmnt
need awk
need sed
need sort
need readlink

if [[ $EUID -ne 0 ]]; then echo "Run as root (sudo)."; exit 1; fi

# ------------------ HELPERS ------------------
die() { echo "[FATAL] $*" | tee -a "$SUMMARY"; exit 1; }

root_base_disk() {
  local root_src base
  root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
  base="$(lsblk -no PKNAME "$root_src" 2>/dev/null || true)"
  [[ -n "$base" ]] && echo "/dev/$base" || echo ""
}

resolve_dev() {
  # Convert /dev/disk/by-id/... to /dev/sdX for checks
  readlink -f "$1" 2>/dev/null || echo "$1"
}

is_whole_disk() {
  [[ "$(lsblk -no TYPE "$1" 2>/dev/null || true)" == "disk" ]]
}

is_mounted_somewhere() {
  # any mountpoint on disk or its partitions?
  lsblk -no MOUNTPOINT "${1}"* 2>/dev/null | grep -qE '\S'
}

get_serial() {
  local d="$1"
  local sn=""
  sn="$(smartctl -i "$d" 2>/dev/null | awk -F: '/Serial Number/ {gsub(/^[ \t]+/,"",$2); print $2; exit}' || true)"
  if [[ -z "${sn:-}" ]]; then
    sn="$(udevadm info --query=property --name="$d" 2>/dev/null | awk -F= '/^ID_SERIAL_SHORT=/ {print $2; exit}' || true)"
  fi
  [[ -n "${sn:-}" ]] && echo "$sn" || echo "UNKNOWN_SN"
}

sanitize() { echo "$1" | tr -c 'A-Za-z0-9._-' '_' ; }

best_by_id() {
  # Prefer stable by-id names; skip partitions.
  local dev="$1"
  local p
  for p in /dev/disk/by-id/wwn-* /dev/disk/by-id/ata-* /dev/disk/by-id/scsi-*; do
    [[ -e "$p" ]] || continue
    [[ "$p" == *-part* ]] && continue
    if [[ "$(readlink -f "$p")" == "$dev" ]]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

temp_of() {
  local d="$1"
  smartctl -A "$d" 2>/dev/null | awk '
    /Temperature_Celsius|Temperature_Internal|Airflow_Temperature_Cel/ {print $10; exit}
    /Current Drive Temperature/ {print $4; exit}
    /^Temperature:/ {print $2; exit}
  ' | sed -E 's/[^0-9].*//' || true
}

SELECTED=()

check_temps_or_kill() {
  local -a pids=("$@")
  local d t
  [[ "${#SELECTED[@]}" -eq 0 ]] && return 0
  for d in "${SELECTED[@]}"; do
    t="$(temp_of "$(resolve_dev "$d")")"
    if [[ -n "${t:-}" && "$t" =~ ^[0-9]+$ && "$t" -ge "$MAX_TEMP" ]]; then
      echo "[EMERGENCY] $d hit ${t}C >= ${MAX_TEMP}C. Killing this run." | tee -a "$SUMMARY"
      for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
      exit 1
    fi
  done
}

first_int_or_zero() { sed -E 's/[^0-9]*([0-9]+).*/\1/; t; s/.*/0/'; }

smart_keyvals() {
  local d="$1"
  local realloc pending offline hours crc
  realloc="$(smartctl -A "$d" 2>/dev/null | awk '/Reallocated_Sector_Ct/ {print $10; exit}' | first_int_or_zero)"
  pending="$(smartctl -A "$d" 2>/dev/null | awk '/Current_Pending_Sector/ {print $10; exit}' | first_int_or_zero)"
  offline="$(smartctl -A "$d" 2>/dev/null | awk '/Offline_Uncorrectable/ {print $10; exit}' | first_int_or_zero)"
  hours="$(smartctl -A "$d" 2>/dev/null | awk '/Power_On_Hours/ {print $10; exit}' | first_int_or_zero)"
  crc="$(smartctl -A "$d" 2>/dev/null | awk '/UDMA_CRC_Error_Count/ {print $10; exit}' | first_int_or_zero)"
  echo "POH=$hours Realloc=$realloc Pending=$pending OfflineUnc=$offline UDMA_CRC=$crc"
}

selftest_in_progress() {
  smartctl -c "$1" 2>/dev/null | grep -qi "Self-test execution status:.*in progress"
}

# ------------------ INVENTORY ------------------
declare -a IDX
declare -A DEV SIZEB SIZEH MODEL SERIAL BYID

build_inventory() {
  IDX=()
  DEV=(); SIZEB=(); SIZEH=(); MODEL=(); SERIAL=(); BYID=()

  mapfile -t lines < <(lsblk -b -dn -o NAME,TYPE,SIZE | awk '$2=="disk"{print $1" "$3}' | sort -k2,2n -k1,1)

  local i=0 name bytes dev sizeh model sn byid
  for line in "${lines[@]}"; do
    name="$(awk '{print $1}' <<<"$line")"
    bytes="$(awk '{print $2}' <<<"$line")"
    dev="/dev/$name"
    sizeh="$(lsblk -dn -o SIZE "$dev" 2>/dev/null || echo "?")"
    model="$(lsblk -dn -o MODEL "$dev" 2>/dev/null | sed 's/[[:space:]]\+/ /g' || echo "?")"
    sn="$(get_serial "$dev")"
    byid="$(best_by_id "$dev" 2>/dev/null || echo "$dev")"

    i=$((i+1))
    IDX+=("$i")
    DEV["$i"]="$dev"
    SIZEB["$i"]="$bytes"
    SIZEH["$i"]="$sizeh"
    MODEL["$i"]="$model"
    SERIAL["$i"]="$sn"
    BYID["$i"]="$byid"
  done
}

print_inventory() {
  echo
  echo "Available disks (sorted by size):"
  printf "%-4s %-12s %-8s %-24s %-22s %s\n" "No." "Device" "Size" "Model" "Serial" "Stable by-id"
  printf "%-4s %-12s %-8s %-24s %-22s %s\n" "----" "------------" "--------" "------------------------" "----------------------" "---------------------------"
  local i
  for i in "${IDX[@]}"; do
    printf "%-4s %-12s %-8s %-24.24s %-22.22s %s\n" \
      "$i" "${DEV[$i]}" "${SIZEH[$i]}" "${MODEL[$i]}" "${SERIAL[$i]}" "${BYID[$i]}"
  done
  echo
}

# ------------------ SELECTION ------------------
select_drives() {
  local prompt="$1"
  local max_allowed="${2:-0}"   # 0 = no limit
  local input=()

  SELECTED=()
  echo "$prompt"
  echo "Enter numbers separated by spaces (e.g. 1 3 5). Empty = skip."
  read -r -a input || true
  [[ "${#input[@]}" -eq 0 ]] && return 0

  local seen=" "
  local n
  for n in "${input[@]}"; do
    [[ "$n" =~ ^[0-9]+$ ]] || die "Invalid selection: '$n'"
    [[ -n "${DEV[$n]:-}" ]] || die "No such disk number: $n"
    [[ "$seen" == *" $n "* ]] && continue
    seen+=" $n "
  done

  for n in "${input[@]}"; do
    [[ "$seen" != *" $n "* ]] && continue
    SELECTED+=("${BYID[$n]}")
    seen="${seen/ $n / }"
  done

  if [[ "$max_allowed" -gt 0 && "${#SELECTED[@]}" -gt "$max_allowed" ]]; then
    die "Selected ${#SELECTED[@]} drives, but max allowed is $max_allowed."
  fi
}

# ------------------ PHASE 0 ------------------
phase0() {
  local -a drives=("$@")
  [[ "${#drives[@]}" -gt 0 ]] || { echo "[INFO] Phase 0 skipped."; return 0; }

  echo "[PHASE 0] SMART triage starting..." | tee -a "$SUMMARY"
  local d dev sn s

  SELECTED=("${drives[@]}")

  for d in "${drives[@]}"; do
    dev="$(resolve_dev "$d")"
    sn="$(get_serial "$dev")"; s="$(sanitize "$sn")"
    echo "[INFO] Phase0 init: $d (SN=$sn)" | tee -a "$SUMMARY"
    smartctl -x "$dev" > "$LOG_DIR/phase0_smart_pre_${s}.log" || true
    smartctl -t short "$dev" >/dev/null || true
    smartctl -t conveyance "$dev" >/dev/null || true
  done

  echo "[INFO] Waiting 5 minutes for short/conveyance tests..." | tee -a "$SUMMARY"
  for _ in {1..5}; do check_temps_or_kill; sleep 60; done

  for d in "${drives[@]}"; do
    dev="$(resolve_dev "$d")"
    sn="$(get_serial "$dev")"; s="$(sanitize "$sn")"
    smartctl -l selftest "$dev" > "$LOG_DIR/phase0_selftest_after_short_${s}.log" || true
    smartctl -l error "$dev"    > "$LOG_DIR/phase0_errorlog_after_short_${s}.log" || true
  done

  echo "[INFO] Starting SMART long tests..." | tee -a "$SUMMARY"
  for d in "${drives[@]}"; do
    dev="$(resolve_dev "$d")"
    smartctl -t long "$dev" >/dev/null || true
  done

  echo "[INFO] Polling for long test completion (every 5 minutes)..." | tee -a "$SUMMARY"
  while :; do
    check_temps_or_kill
    any=0
    for d in "${drives[@]}"; do
      dev="$(resolve_dev "$d")"
      if selftest_in_progress "$dev"; then any=1; fi
    done
    [[ "$any" -eq 0 ]] && break
    sleep 300
  done

  for d in "${drives[@]}"; do
    dev="$(resolve_dev "$d")"
    sn="$(get_serial "$dev")"; s="$(sanitize "$sn")"
    smartctl -x "$dev"          > "$LOG_DIR/phase0_smart_post_${s}.log" || true
    smartctl -l selftest "$dev" > "$LOG_DIR/phase0_selftest_after_long_${s}.log" || true
    smartctl -l error "$dev"    > "$LOG_DIR/phase0_errorlog_after_long_${s}.log" || true
    echo "[PHASE 0 RESULT] $d : $(smart_keyvals "$dev")" | tee -a "$SUMMARY"
  done

  echo "[PHASE 0] Done." | tee -a "$SUMMARY"
  echo | tee -a "$SUMMARY"
}

# ------------------ PHASE B (DESTRUCTIVE) ------------------
phaseB() {
  local -a drives=("$@")
  [[ "${#drives[@]}" -gt 0 ]] || { echo "[INFO] Phase B skipped."; return 0; }
  [[ "${#drives[@]}" -le "$MAX_BATCH" ]] || die "Phase B max is $MAX_BATCH drives."

  echo "[PHASE B] DESTRUCTIVE surface test (badblocks -w) starting..." | tee -a "$SUMMARY"
  echo "[WARN] This WILL ERASE all data on selected drives." | tee -a "$SUMMARY"
  echo

  local root_disk; root_disk="$(root_base_disk)"
  local d dev
  for d in "${drives[@]}"; do
    dev="$(resolve_dev "$d")"
    [[ -b "$dev" ]] || die "Not a block device: $dev"
    is_whole_disk "$dev" || die "Not a whole disk: $dev"
    [[ -n "$root_disk" && "$dev" == "$root_disk" ]] && die "Refusing to test OS disk: $dev"
    is_mounted_somewhere "$dev" && die "Refusing: $dev (or partition) is mounted"
  done

  echo "Selected for Phase B:"
  for d in "${drives[@]}"; do
    dev="$(resolve_dev "$d")"
    echo " - $d  (dev=$dev  SN=$(get_serial "$dev")  SIZE=$(lsblk -dn -o SIZE "$dev"))"
  done
  echo
  echo "Type ERASE to proceed:"
  read -r confirm
  [[ "$confirm" == "ERASE" ]] || die "Aborted."

  declare -A PIDS
  local sn s bb_log bb_bad

  SELECTED=("${drives[@]}")

  for d in "${drives[@]}"; do
    dev="$(resolve_dev "$d")"
    sn="$(get_serial "$dev")"; s="$(sanitize "$sn")"

    smartctl -x "$dev" > "$LOG_DIR/phaseB_smart_pre_${s}.log" || true

    bb_log="$LOG_DIR/phaseB_badblocks_${s}.log"
    bb_bad="$LOG_DIR/phaseB_badblocks_${s}.bad"

    badblocks -b "$BLOCK_SIZE" -wsv -o "$bb_bad" "$dev" > "$bb_log" 2>&1 &
    PIDS["$d"]=$!
    echo "[INFO] badblocks started: $d pid=${PIDS[$d]} log=$bb_log" | tee -a "$SUMMARY"
  done

  while :; do
    check_temps_or_kill "${PIDS[@]}"
    any=0
    for d in "${drives[@]}"; do
      if kill -0 "${PIDS[$d]}" 2>/dev/null; then any=1; fi
    done
    [[ "$any" -eq 0 ]] && break
    sleep 60
  done

  bb_failed=0
  for d in "${drives[@]}"; do
    if ! wait "${PIDS[$d]}"; then
      echo "[!] badblocks exit non-zero: $d" | tee -a "$SUMMARY"
      bb_failed=1
    fi
  done

  echo "[INFO] badblocks complete. Capturing post SMART + verdicts..." | tee -a "$SUMMARY"
  for d in "${drives[@]}"; do
    dev="$(resolve_dev "$d")"
    sn="$(get_serial "$dev")"; s="$(sanitize "$sn")"
    bb_bad="$LOG_DIR/phaseB_badblocks_${s}.bad"

    smartctl -x "$dev" > "$LOG_DIR/phaseB_smart_post_${s}.log" || true

    echo "---- PHASE B RESULT: $d (SN=$sn) ----" | tee -a "$SUMMARY"
    echo "$(smart_keyvals "$dev")" | tee -a "$SUMMARY"
    if [[ -s "$bb_bad" ]]; then
      echo "[FAIL] badblocks found bad LBAs: $bb_bad" | tee -a "$SUMMARY"
      bb_failed=1
    else
      echo "[PASS] badblocks bad list empty" | tee -a "$SUMMARY"
    fi
    echo | tee -a "$SUMMARY"
  done

  echo "[PHASE B] Done." | tee -a "$SUMMARY"
  echo "Phase B exit code: $bb_failed" | tee -a "$SUMMARY"
  echo | tee -a "$SUMMARY"
  return "$bb_failed"
}

# ------------------ MAIN ------------------
echo "HDD Validation Run: $RUN_ID" > "$SUMMARY"
echo "Logs: $LOG_DIR" >> "$SUMMARY"
echo "MAX_TEMP=${MAX_TEMP}C MAX_BATCH=$MAX_BATCH BLOCK_SIZE=$BLOCK_SIZE" >> "$SUMMARY"
echo >> "$SUMMARY"

build_inventory
[[ "${#IDX[@]}" -gt 0 ]] || die "No disks found."

while :; do
  build_inventory
  print_inventory

  echo "Choose an action:"
  echo "  1) Run Phase 0 (SMART triage) on selected drives"
  echo "  2) Run Phase B (DESTRUCTIVE badblocks -w) on selected drives (max $MAX_BATCH)"
  echo "  3) Run BOTH (Phase 0 then Phase B) on selected drives (Phase B max $MAX_BATCH)"
  echo "  4) Exit"
  read -r choice

  case "$choice" in
    1)
      select_drives "[SELECT] Phase 0 drives:" 0
      phase0 "${SELECTED[@]}"
      ;;
    2)
      select_drives "[SELECT] Phase B drives (max $MAX_BATCH):" "$MAX_BATCH"
      phaseB "${SELECTED[@]}" || true
      ;;
    3)
      select_drives "[SELECT] Drives for BOTH (Phase B max $MAX_BATCH):" "$MAX_BATCH"
      phase0 "${SELECTED[@]}"
      phaseB "${SELECTED[@]}" || true
      ;;
    4)
      echo "Exiting. Summary: $SUMMARY"
      exit 0
      ;;
    *)
      echo "Invalid choice."
      ;;
  esac

  echo "Summary so far: $SUMMARY"
done
