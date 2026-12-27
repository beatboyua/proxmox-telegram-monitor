#!/usr/bin/env bash
# monitor.sh - health checks for one Proxmox VE / Debian host with Telegram alerts.
#
# Runs from a systemd timer. Every run executes all checks, compares the result
# with the saved state and sends one message only if something changed:
#   a problem started, got worse, is still there after REMIND_HOURS, or is over.
#
# Read-only for the host: the script writes only to STATE_DIR.
set -uo pipefail

CONFIG=${CONFIG:-/etc/pve-monitor.conf}
DRY_RUN=0
PROC=${PROC:-/proc}                 # overridden by the tests

# ---------------------------------------------------------------- defaults
HOST_NAME=$(hostname -s 2>/dev/null || echo host)
STATE_DIR=/var/lib/pve-monitor
TG_TOKEN="" TG_CHAT_ID=""
CHECKS="reboot disk memory load raid smart services guests backups ssh"
DISK_WARN=85 DISK_CRIT=95           # percent
MEM_WARN=92 MEM_CRIT=97             # percent
SWAP_WARN_MB=2048 SWAP_MEM_PCT=80   # swap counts only while RAM is this busy
LOAD_WARN=1.5                       # 15-minute load per CPU core
NVME_WEAR_WARN=90                   # percentage_used reported by the drive
SERVICES="pveproxy pvedaemon ssh cron"
BACKUP_MAX_AGE_HOURS=30
IGNORE_GUESTS=""                    # VMIDs that may stay stopped
TRUSTED_NETS=""                     # IPv4 addresses or CIDRs allowed to log in over SSH
REMIND_HOURS=12
QUIET_HOURS=""                      # for example 22-8: only critical alerts make a sound

usage() {
  cat <<EOF
Usage: ${0##*/} [--dry-run] [--status] [--test-message] [--config FILE]
  --dry-run       run the checks and print the message instead of sending it
  --status        list the problems that are open now
  --test-message  send a test message to the configured chat
EOF
}

now() { date +%s; }
have() { command -v "$1" >/dev/null 2>&1; }
warn() { printf '%s\n' "$*" >&2; }
# The replacements are quoted: since bash 5.2 a bare & there means "the matched text".
html() { local s=${1//&/"&amp;"}; s=${s//</"&lt;"}; printf '%s' "${s//>/"&gt;"}"; }

# ---------------------------------------------------------------- Telegram
# The token goes to curl through stdin, so it never shows up in `ps`.
tg_send() {  # text silent(true|false)
  local body
  body=$(jq -n --arg c "$TG_CHAT_ID" --arg t "$1" --argjson s "$2" \
    '{chat_id:$c, text:$t, parse_mode:"HTML", disable_notification:$s}') || return 1
  curl -fsS --max-time 20 --retry 2 -o /dev/null \
    -H 'Content-Type: application/json' --data-binary "$body" --config - \
    <<<"url = \"https://api.telegram.org/bot${TG_TOKEN}/sendMessage\""
}

is_quiet() {
  [[ $QUIET_HOURS =~ ^([0-9]+)-([0-9]+)$ ]] || return 1
  local a=$((10#${BASH_REMATCH[1]})) b=$((10#${BASH_REMATCH[2]})) h
  h=$((10#$(date +%H)))
  if ((a > b)); then ((h >= a || h < b)); else ((h >= a && h < b)); fi
}

# ---------------------------------------------------------------- alerts
LINES=() TOP=info
icon() { case $1 in crit) printf '🔴' ;; warn) printf '🟡' ;; ok) printf '✅' ;; *) printf 'ℹ️' ;; esac; }
rank() { case $1 in crit) echo 2 ;; warn) echo 1 ;; *) echo 0 ;; esac; }

event() {  # severity text - one line of the message, no state
  LINES+=("$(icon "$1") $(html "${2:0:300}")")
  if (($(rank "$1") > $(rank "$TOP"))); then TOP=$1; fi
}

# A condition that lasts: reported when it starts, when it gets worse,
# every REMIND_HOURS while it lasts, and once more when it is over.
problem() {  # key active(0|1) severity text
  local key=${1//[^A-Za-z0-9_.-]/_} active=$2 sev=$3 text=$4
  local file="$STATE_DIR/problems/$key" since last old_sev _
  if ((active)); then
    if [[ -f $file ]]; then
      IFS=$'\t' read -r since last old_sev _ <"$file"
      if (($(rank "$sev") > $(rank "$old_sev"))); then
        event "$sev" "$text"; last=$(now)
      elif (($(now) - last >= REMIND_HOURS * 3600)); then
        event "$sev" "Still open since $(date -d "@$since" '+%d.%m %H:%M'): $text"; last=$(now)
      fi
    else
      since=$(now) last=$(now)
      event "$sev" "$text"
    fi
    printf '%s\t%s\t%s\t%s\n' "$since" "$last" "$sev" "$text" >"$file"
  elif [[ -f $file ]]; then
    IFS=$'\t' read -r since last old_sev text <"$file"
    rm -f -- "$file"
    event ok "Resolved: $text"
  fi
}

# Closes problems of a check whose object is gone (disk removed, VM deleted, ...).
close_missing() {  # prefix seen-keys...
  local prefix=$1 f k; shift
  for f in "$STATE_DIR/problems/$prefix"*; do
    [[ -e $f ]] || continue
    k=${f##*/}
    [[ " $* " == *" $k "* ]] || problem "$k" 0 ok ""
  done
}

# ---------------------------------------------------------------- checks
check_reboot() {
  local id file="$STATE_DIR/boot_id"
  id=$(<"$PROC/sys/kernel/random/boot_id") || return
  if [[ -f $file && $(<"$file") != "$id" ]]; then
    event warn "Host was rebooted, uptime $(($(cut -d. -f1 "$PROC/uptime") / 60)) min"
  fi
  printf '%s' "$id" >"$file"
}

check_disk() {
  local pct mount sev seen=() key
  while read -r pct mount; do
    pct=${pct%\%}
    key="disk_${mount//\//_}"; key=${key//[^A-Za-z0-9_.-]/_}
    seen+=("$key")
    sev=warn; ((pct >= DISK_CRIT)) && sev=crit
    problem "$key" $((pct >= DISK_WARN)) "$sev" "Filesystem $mount is ${pct}% full"
  done < <(df -P -x tmpfs -x devtmpfs -x efivarfs -x overlay -x squashfs -x fuse 2>/dev/null |
    awk 'NR>1 && $5 ~ /%$/ {p=$5; $1=$2=$3=$4=$5=""; sub(/^ +/,""); print p, $0}')
  close_missing disk_ "${seen[@]}"
}

check_memory() {
  local total avail st sf pct swap sev=warn active=0
  read -r total avail st sf < <(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2}
    /^SwapTotal:/{s=$2} /^SwapFree:/{f=$2} END{print t,a,s+0,f+0}' "$PROC/meminfo")
  pct=$((100 - 100 * avail / total)) swap=$(((st - sf) / 1024))
  # Swap that stays used while RAM is free is not a shortage: pages pushed out
  # during a night backup stay there until somebody needs them.
  if ((pct >= MEM_WARN || (pct >= SWAP_MEM_PCT && swap >= SWAP_WARN_MB))); then active=1; fi
  ((pct >= MEM_CRIT)) && sev=crit
  problem memory "$active" "$sev" "Memory ${pct}% used, $((avail / 1024)) MB free, swap ${swap} MB"
}

check_load() {
  local l15 cores active
  read -r _ _ l15 _ <"$PROC/loadavg"
  cores=$(nproc)
  active=$(awk -v l="$l15" -v c="$cores" -v w="$LOAD_WARN" 'BEGIN{print (l/c >= w) ? 1 : 0}')
  problem load "$active" warn "15-minute load is $l15 on $cores cores"
}

check_raid() {  # software RAID: [UU] is healthy, [U_] has lost a member
  local bad
  [[ -r $PROC/mdstat ]] || return 0
  bad=$(awk '/^md/{d=$1} /blocks/ && match($0,/\[[U_]+\]/){s=substr($0,RSTART,RLENGTH)
    if (s ~ /_/) printf "%s %s ", d, s}' "$PROC/mdstat")
  problem raid "$([[ -n $bad ]] && echo 1 || echo 0)" crit "Software RAID is degraded: ${bad% }"
}

check_smart() {
  local dev type json serial model file bad sev old new name key seen=()
  have smartctl || return 0
  while read -r dev _ type _; do
    [[ $dev == /dev/* ]] || continue
    # smartctl uses exit bits for disk findings, so the JSON is what counts
    json=$(smartctl -j -H -A -i -d "$type" "$dev" 2>/dev/null)
    serial=$(jq -r '.serial_number // empty' <<<"$json" 2>/dev/null)
    [[ -n $serial ]] || continue
    model=$(jq -r '.model_name // "disk"' <<<"$json")
    key="smart_${serial//[^A-Za-z0-9_.-]/_}"; seen+=("$key")
    file="$STATE_DIR/smart/${serial//[^A-Za-z0-9_.-]/_}"
    bad="" sev=warn
    if [[ $(jq -r '.smart_status.passed' <<<"$json") == false ]]; then bad+="SMART status FAILED, "; sev=crit; fi
    # Counters matter when they grow. The value seen first is the baseline,
    # so an old disk with a few remapped sectors does not alert forever.
    while read -r name new; do
      old=$(awk -v n="$name" '$1==n{print $2}' "$file" 2>/dev/null)
      if [[ -n $old ]] && ((new > old)); then bad+="$name grew from $old to $new, "; sev=crit; fi
      [[ -n $old ]] || printf '%s %s\n' "$name" "$new" >>"$file"
    done < <(jq -r '
      (.nvme_smart_health_information_log.media_errors // empty | "media_errors \(.)"),
      (.ata_smart_attributes.table // [] | .[] | select(.id==5 or .id==197 or .id==198)
        | "\(.name) \(.raw.value)")' <<<"$json")
    new=$(jq -r '.nvme_smart_health_information_log.percentage_used // 0' <<<"$json")
    ((new >= NVME_WEAR_WARN)) && bad+="wear ${new}%, "
    problem "$key" "$([[ -n $bad ]] && echo 1 || echo 0)" "$sev" "Disk $dev ($model): ${bad%, }"
  done < <(smartctl --scan 2>/dev/null)
  close_missing smart_ "${seen[@]}"
}

check_services() {
  local s
  have systemctl || return 0
  for s in $SERVICES; do
    if systemctl is-active --quiet "$s"; then problem "service_$s" 0 ok ""
    else problem "service_$s" 1 crit "Service $s is not running"; fi
  done
}

check_guests() {  # a guest with "start at boot" that is stopped
  local kind tool vmid status name key seen=()
  for kind in qemu lxc; do
    tool=qm; [[ $kind == lxc ]] && tool=pct
    have "$tool" || continue
    while IFS=$'\t' read -r vmid status name; do
      [[ " $IGNORE_GUESTS " == *" $vmid "* ]] && continue
      key="guest_$vmid"; seen+=("$key")
      if [[ $status == stopped && $("$tool" config "$vmid" 2>/dev/null) == *"onboot: 1"* ]]; then
        problem "$key" 1 crit "Guest $vmid ($name) is stopped but should be running"
      else
        problem "$key" 0 ok ""
      fi
    done < <(pvesh get "/nodes/$(hostname -s)/$kind" --output-format json 2>/dev/null |
      jq -r '.[] | select(.template != 1) | [.vmid, .status, .name] | @tsv')
  done
  close_missing guest_ "${seen[@]}"
}

check_backups() {  # last vzdump task and the age of the last good one
  local json last_status last_end ok_end age bad=0 sev=crit
  have pvesh || return 0
  json=$(pvesh get "/nodes/$(hostname -s)/tasks" --typefilter vzdump --source archive --limit 100 \
    --output-format json 2>/dev/null) || { event warn "Cannot read the Proxmox task list"; return; }
  read -r last_end ok_end last_status < <(jq -r '
    [.[] | select(.endtime)] | sort_by(.endtime) |
    "\(last.endtime // 0) \(map(select(.status | test("^(OK|WARNINGS)"))) | last.endtime // 0) \(last.status // "none")"' <<<"$json")
  if [[ $last_status != OK && $last_end != 0 ]]; then bad=1; fi
  if [[ $last_status == WARNINGS* ]]; then sev=warn; fi
  problem backup_failed "$bad" "$sev" "Last backup task ended with: $last_status"
  age=$((($(now) - ok_end) / 3600))
  if ((ok_end == 0)); then problem backup_age 1 crit "No successful backup in the task history"
  else problem backup_age $((age >= BACKUP_MAX_AGE_HOURS)) crit "Last successful backup is ${age} h old"; fi
}

ip2int() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(((10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d)); }

is_trusted() {
  local ip=${1#::ffff:} net bits mask v4='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
  for net in $TRUSTED_NETS; do
    [[ $ip == "$net" ]] && return 0
    [[ $ip =~ $v4 && ${net%/*} =~ $v4 && $net == */* ]] || continue
    bits=${net#*/}
    mask=$((bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF))
    (((($(ip2int "$ip")) & mask) == (($(ip2int "${net%/*}")) & mask))) && return 0
  done
  return 1
}

check_ssh() {
  local line file="$STATE_DIR/ssh.cursor" failed=0 ips=() ip user method
  have journalctl || return 0
  if [[ ! -s $file ]]; then         # the first run only remembers the position
    journalctl -q -n 1 -o cat --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p' >"$file"
    return
  fi
  while IFS= read -r line; do
    if [[ $line == "-- cursor: "* ]]; then
      printf '%s\n' "${line#-- cursor: }" >"$file.new"
    elif [[ $line =~ ^Accepted\ ([a-z/-]+)\ for\ ([^\ ]+)\ from\ ([^\ ]+)\ port ]]; then
      method=${BASH_REMATCH[1]} user=${BASH_REMATCH[2]} ip=${BASH_REMATCH[3]}
      is_trusted "$ip" || event crit "SSH login from an unknown address: $user from $ip ($method)"
    elif [[ $line =~ ^Failed\ [a-z/-]+\ for\ .*\ from\ ([^\ ]+)\ port ]]; then
      ip=${BASH_REMATCH[1]}
      is_trusted "$ip" || { failed=$((failed + 1)); ips+=("$ip"); }
    fi
  done < <(journalctl -q -o cat -t sshd -t sshd-session --show-cursor --after-cursor="$(<"$file")" 2>/dev/null)
  if [[ -s $file.new ]]; then mv -f -- "$file.new" "$file"; fi
  if ((failed)); then
    event warn "Failed SSH logins: $failed from $(printf '%s\n' "${ips[@]}" | sort -u | head -5 | paste -sd ' ')"
  fi
}

# ---------------------------------------------------------------- main
main() {
  local mode=run c text silent
  while (($#)); do
    case $1 in
      --dry-run) DRY_RUN=1 ;;
      --status) mode=status ;;
      --test-message) mode="test" ;;
      --config) CONFIG=${2:?--config needs a file}; shift ;;
      -h | --help) usage; return 0 ;;
      *) usage >&2; return 2 ;;
    esac
    shift
  done
  if [[ -r $CONFIG ]]; then
    # shellcheck source=/dev/null
    . "$CONFIG"
  elif ((!DRY_RUN)); then warn "Cannot read $CONFIG"; return 2; fi
  if ! have jq || ! have curl; then warn "jq and curl are required"; return 2; fi

  mkdir -p "$STATE_DIR/problems" "$STATE_DIR/smart" || return 2
  if [[ $mode == status ]]; then
    for c in "$STATE_DIR"/problems/*; do [[ -e $c ]] && cut -f3- "$c"; done
    return 0
  fi
  if ((!DRY_RUN)) && [[ -z $TG_TOKEN || -z $TG_CHAT_ID ]]; then
    warn "Set TG_TOKEN and TG_CHAT_ID in $CONFIG"; return 2
  fi
  if [[ $mode == test ]]; then tg_send "✅ <b>$(html "$HOST_NAME")</b>: test message" false; return; fi

  if ((DRY_RUN)); then              # work on a copy, so a dry run changes nothing
    c=$(mktemp -d) || return 2
    cp -a "$STATE_DIR/." "$c/" && STATE_DIR=$c
    # shellcheck disable=SC2064
    trap "rm -rf -- '$c'" EXIT
  fi

  exec 9>"$STATE_DIR/lock"
  flock -n 9 || { warn "Another run is still active"; return 0; }

  for c in $CHECKS; do
    if declare -F "check_$c" >/dev/null; then "check_$c"; else warn "Unknown check: $c"; fi
  done

  # A message that could not be delivered is kept and sent with the next run.
  local queue="$STATE_DIR/unsent"
  ((${#LINES[@]})) || [[ -s $queue ]] || return 0
  text=$(cat "$queue" 2>/dev/null; ((${#LINES[@]})) && printf '%s\n' "${LINES[@]}")
  if ((DRY_RUN)); then printf '%s\n%s\n' "$HOST_NAME" "$text"; return 0; fi
  silent=false
  if is_quiet && [[ $TOP != crit ]]; then silent=true; fi
  # Telegram takes up to 4096 characters; cut by whole lines to keep the HTML valid
  if tg_send "<b>$(html "$HOST_NAME")</b>"$'\n'"$(awk '(n+=length($0)+1) < 3900' <<<"$text")" "$silent"; then
    rm -f -- "$queue"
  else
    warn "Telegram is not reachable, the message is kept for the next run"
    printf '%s\n' "$text" >"$queue"
    return 1
  fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
