# proxmox-telegram-monitor

A bash script that watches one Proxmox VE host and writes to Telegram when something needs attention.

I look after six Proxmox VE hosts remotely. My own monitoring there is larger and tied to those servers, so this is a compact public rewrite of the same checks and alert rules. No company names, addresses or site-specific settings are included.

## What it checks

| Check | Alert |
|---|---|
| `disk` | a filesystem is over 85% (warning) or 95% (critical) |
| `memory` | RAM is over 92%, or swap is in use while RAM is really busy |
| `load` | the 15-minute load per CPU core is too high |
| `raid` | a software RAID array lost a member |
| `smart` | SMART status failed, bad sector or media error counters grew, an NVMe drive is worn out |
| `services` | a listed systemd service is down |
| `guests` | a VM or container with "start at boot" is stopped |
| `backups` | the last vzdump task failed, or the last good backup is too old |
| `ssh` | a login from an address that is not on the trusted list, and a summary of failed logins |
| `reboot` | the host was rebooted |

## How it alerts

- One message when a problem starts, one when it gets worse, one when it is over. A reminder every 12 hours while it lasts.
- Everything found in one run goes into one message.
- During quiet hours only critical alerts make a sound.
- If Telegram is not reachable, the message is kept and sent with the next run.

Example:

```
pve1
🔴 Software RAID is degraded: md2 [U_]
🟡 Filesystem /var/lib/vz is 87% full
✅ Resolved: Last successful backup is 31 h old
```

## Install

It needs `bash` 4.4 or newer, `jq` and `curl`. `smartmontools` is needed for the disk check. Run as root on the Proxmox host:

```bash
apt install jq curl smartmontools
git clone https://github.com/beatboyua/proxmox-telegram-monitor
cd proxmox-telegram-monitor

install -m 755 monitor.sh /usr/local/sbin/pve-monitor
install -m 600 pve-monitor.conf.example /etc/pve-monitor.conf
nano /etc/pve-monitor.conf          # bot token, chat ID, trusted addresses

pve-monitor --dry-run               # runs the checks and prints the message
pve-monitor --test-message          # checks the bot token and chat ID

cp systemd/pve-monitor.* /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now pve-monitor.timer
```

`pve-monitor --status` lists the problems that are open now.

## Settings

All settings are in `/etc/pve-monitor.conf`, see [pve-monitor.conf.example](pve-monitor.conf.example).

| Setting | Meaning | Default |
|---|---|---|
| `TG_TOKEN`, `TG_CHAT_ID` | Telegram bot and the chat that gets the alerts | |
| `CHECKS` | which checks run | all |
| `DISK_WARN`, `DISK_CRIT` | filesystem usage, % | 85, 95 |
| `MEM_WARN`, `MEM_CRIT` | RAM usage, % | 92, 97 |
| `LOAD_WARN` | 15-minute load per core | 1.5 |
| `NVME_WEAR_WARN` | NVMe wear, % | 90 |
| `SERVICES` | systemd services that must run | `pveproxy pvedaemon ssh cron` |
| `BACKUP_MAX_AGE_HOURS` | maximum age of the last good backup | 30 |
| `IGNORE_GUESTS` | guests that may stay stopped | |
| `TRUSTED_NETS` | IPv4 addresses and networks for SSH logins | |
| `REMIND_HOURS` | how often an open problem is repeated | 12 |
| `QUIET_HOURS` | for example `22-8` | off |

## Security

- The script only reads from the host. It writes to its own directory, `/var/lib/pve-monitor`.
- The bot token stays in a root-only file and goes to `curl` through stdin, so it does not show up in the process list.
- It does not listen on any port and does not accept commands from Telegram.

## Limits

- A host that is completely down cannot report itself. Watch the hosts from a second place too.
- SSH addresses are compared as IPv4 networks. An IPv6 address must be listed in full.

## Tests

```bash
bash tests/run.sh
```

The tests replace the system tools with fakes and check every alert, the reminders and the recovery messages. They change nothing on the machine.
