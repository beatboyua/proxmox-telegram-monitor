#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables are read inside the conditions passed to ok()
# Runs monitor.sh against fake system tools and a fake /proc. Changes nothing on the host.
# Usage: bash tests/run.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/bin" "$T/proc/sys/kernel/random" "$T/state" "$T/fx"
FAILS=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; FAILS=$((FAILS + 1)); fi; }

# --- fake tools: each prints a fixture file
fake() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$T/bin/$1"; chmod +x "$T/bin/$1"; }
fake df 'cat "$FX/df"'
fake nproc 'echo 4'
fake hostname 'echo pve-test'
fake systemctl '[[ " $(cat "$FX/dead" 2>/dev/null) " != *" ${*: -1} "* ]]'
fake smartctl 'if [[ $1 == --scan ]]; then echo "/dev/nvme0 -d nvme # /dev/nvme0, NVMe device"; echo "/dev/sda -d sat # /dev/sda [SAT], ATA device"
  elif [[ $* == *nvme0* ]]; then cat "$FX/nvme"; else cat "$FX/ata"; fi'
fake pvesh 'case $2 in */tasks) cat "$FX/tasks" ;; */qemu) cat "$FX/qemu" ;; */lxc) echo "[]" ;; esac'
fake qm '[[ $2 == 100 || $2 == 101 ]] && echo "onboot: 1"; echo "memory: 1024"'
fake pct 'exit 0'
fake journalctl 'if [[ $* == *--after-cursor* ]]; then cat "$FX/journal"; echo "-- cursor: s=2"; else echo "last line"; echo "-- cursor: s=1"; fi'
fake curl 'while (($#)); do [[ $1 == --data-binary ]] && echo "$2" >>"$FX/sent"; [[ $1 == *TOKEN* ]] && echo leaked >"$FX/leak"; shift; done
  cat >"$FX/curl_stdin"; [[ ! -e $FX/offline ]]'
export FX="$T/fx" PATH="$T/bin:$PATH" PROC="$T/proc" CONFIG="$T/conf"

healthy() {
  cat >"$FX/df" <<<"Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/md2 100 40 60 40% /
/dev/md3 100 50 50 50% /var/lib/my data"
  printf 'MemTotal: 64000000 kB\nMemAvailable: 32000000 kB\nSwapTotal: 8000000 kB\nSwapFree: 8000000 kB\n' >"$PROC/meminfo"
  echo '0.50 0.60 0.70 1/100 1' >"$PROC/loadavg"
  echo '90000.0 1.0' >"$PROC/uptime"
  echo boot-1 >"$PROC/sys/kernel/random/boot_id"
  printf 'md2 : active raid1 sda1[0] sdb1[1]\n      1000 blocks super 1.2 [2/2] [UU]\n' >"$PROC/mdstat"
  echo '{"serial_number":"N1","model_name":"NVMe X","smart_status":{"passed":true},"nvme_smart_health_information_log":{"media_errors":0,"percentage_used":12}}' >"$FX/nvme"
  echo '{"serial_number":"A1","model_name":"HDD Y","smart_status":{"passed":true},"ata_smart_attributes":{"table":[{"id":5,"name":"Reallocated_Sector_Ct","raw":{"value":8}}]}}' >"$FX/ata"
  echo '[{"vmid":100,"status":"running","name":"app"},{"vmid":101,"status":"running","name":"db"},{"vmid":102,"status":"stopped","name":"lab"}]' >"$FX/qemu"
  local t; t=$(($(date +%s) - 3600))
  echo "[{\"endtime\":$t,\"status\":\"OK\"},{\"endtime\":$((t - 86400)),\"status\":\"OK\"}]" >"$FX/tasks"
  : >"$FX/journal"; : >"$FX/dead"
}
run() { rm -f "$FX/sent"; bash "$HERE/../monitor.sh" "$@" >"$T/out" 2>"$T/err"; RC=$?; SENT=$(jq -r .text "$FX/sent" 2>/dev/null); }

cat >"$CONFIG" <<EOF
TG_TOKEN="TOKEN123"; TG_CHAT_ID="42"; HOST_NAME="pve <1>"
STATE_DIR="$T/state"; TRUSTED_NETS="192.0.2.10 198.51.100.0/24"
EOF

healthy; run
ok "healthy host sends nothing" '[[ $RC == 0 && -z $SENT ]]'
run --test-message
ok "test message goes out, host name is escaped" '[[ $SENT == *"pve &lt;1&gt;"* ]]'
ok "token is passed through stdin only" '[[ ! -e $FX/leak ]] && grep -q botTOKEN123 "$FX/curl_stdin"'

sed -i 's/ 40% / 91% /; s/ 50% / 96% /' "$FX/df"; run
ok "full filesystem: warning and critical" '[[ $SENT == *"🟡 Filesystem / is 91% full"* && $SENT == *"🔴 Filesystem /var/lib/my data is 96% full"* ]]'
run; ok "same problem is not repeated" '[[ -z $SENT ]]'
sed -i 's/ 91% / 97% /' "$FX/df"; run
ok "worse problem is reported again" '[[ $SENT == *"🔴 Filesystem / is 97% full"* && $SENT != *"my data"* ]]'
f="$T/state/problems/disk__"; awk -F'\t' -v OFS='\t' '{$2=$2-13*3600; print}' "$f" >"$f.x"; mv "$f.x" "$f"; run
ok "reminder after REMIND_HOURS" '[[ $SENT == *"Still open since"* ]]'
run --status; ok "--status lists open problems" '[[ $(wc -l <"$T/out") == 2 ]]'
healthy; run; ok "recovery is reported" '[[ $(grep -c "✅ Resolved" <<<"$SENT") == 2 ]]'

sed -i 's/\[UU\]/[U_]/' "$PROC/mdstat"; run
ok "degraded RAID" '[[ $SENT == *"🔴 Software RAID is degraded: md2 [U_]"* ]]'
healthy; run
printf 'MemTotal: 64000000 kB\nMemAvailable: 32000000 kB\nSwapTotal: 8000000 kB\nSwapFree: 1000000 kB\n' >"$PROC/meminfo"; run
ok "used swap with free RAM is not an alert" '[[ -z $SENT ]]'
sed -i 's/32000000/6000000/' "$PROC/meminfo"; run
ok "used swap with busy RAM is" '[[ $SENT == *"Memory 91% used"* ]]'
healthy; run
echo '9 9 9.00 1/100 1' >"$PROC/loadavg"; run; ok "load per core" '[[ $SENT == *"15-minute load is 9.00 on 4 cores"* ]]'
healthy; run
sed -i 's/"value":8/"value":9/' "$FX/ata"; run
ok "growing sector counter (old value is the baseline)" '[[ $SENT == *"Reallocated_Sector_Ct grew from 8 to 9"* && $SENT != *NVMe* ]]'
healthy; run
sed -i 's/true/false/' "$FX/nvme"; run; ok "SMART status FAILED" '[[ $SENT == *"🔴 Disk /dev/nvme0 (NVMe X): SMART status FAILED"* ]]'
healthy; run
sed -i 's/running/stopped/g' "$FX/qemu"; echo ssh >"$FX/dead"; run
ok "stopped guests with onboot, the lab VM is ignored" '[[ $SENT == *"Guest 100 (app)"* && $SENT == *"Guest 101 (db)"* && $SENT != *lab* ]]'
ok "dead service" '[[ $SENT == *"Service ssh is not running"* ]]'
echo '[]' >"$FX/qemu"; : >"$FX/dead"; run; ok "problem of a deleted guest is closed" '[[ $SENT == *"Resolved: Guest 100"* ]]'
healthy
t=$(date +%s); echo "[{\"endtime\":$((t - 60)),\"status\":\"job errors\"},{\"endtime\":$((t - 40 * 3600)),\"status\":\"OK\"}]" >"$FX/tasks"; run
ok "failed and stale backup" '[[ $SENT == *"Last backup task ended with: job errors"* && $SENT == *"Last successful backup is 40 h old"* ]]'
echo "[{\"endtime\":$((t - 60)),\"status\":\"WARNINGS: 1\"}]" >"$FX/tasks"; run
ok "backup with warnings counts as a backup" '[[ $(cut -f3,4 "$T/state/problems/backup_failed") == *"WARNINGS: 1"* && $SENT == *"Resolved: Last successful backup"* ]]'
echo '[]' >"$FX/tasks"; run; ok "no backup at all" '[[ $(cut -f4 "$T/state/problems/backup_age") == "No successful backup"* ]]'
healthy; run
cat >"$FX/journal" <<'EOF'
Accepted publickey for root from 192.0.2.10 port 50000 ssh2: ED25519 SHA256:x
Accepted publickey for root from 198.51.100.77 port 50000 ssh2: ED25519 SHA256:x
Accepted password for admin from 203.0.113.5 port 50000 ssh2
Failed password for invalid user test from 203.0.113.9 port 1 ssh2
Failed password for root from 203.0.113.9 port 1 ssh2
EOF
run
ok "SSH login from an unknown address only" '[[ $(grep -c "SSH login from an unknown" <<<"$SENT") == 1 && $SENT == *"admin from 203.0.113.5 (password)"* ]]'
ok "failed SSH logins are summed up" '[[ $SENT == *"Failed SSH logins: 2 from 203.0.113.9"* ]]'
ok "journal position is saved" '[[ $(cat "$T/state/ssh.cursor") == s=2 ]]'
healthy; run; echo boot-2 >"$PROC/sys/kernel/random/boot_id"; run
ok "reboot" '[[ $SENT == *"Host was rebooted, uptime 1500 min"* ]]'

sed -i 's/ 40% / 91% /' "$FX/df"; before=$(cd "$T/state" && find . -type f | sort | xargs cksum); run --dry-run
ok "dry run prints, sends nothing, keeps the state" '[[ $(cat "$T/out") == *"91% full"* && -z $SENT && $before == "$(cd "$T/state" && find . -type f | sort | xargs cksum)" ]]'
touch "$FX/offline"; run; ok "Telegram offline: exit 1, message kept" '[[ $RC == 1 && -s $T/state/unsent ]]'
rm "$FX/offline"; run; ok "kept message is sent next time" '[[ $SENT == *"91% full"* && ! -e $T/state/unsent ]]'

echo "failed: $FAILS"; ((FAILS == 0))
