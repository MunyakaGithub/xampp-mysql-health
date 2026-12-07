# XAMPP MySQL Health Check & Repair

A PowerShell tool that detects and repairs the failures that stop **XAMPP / MariaDB on Windows** from starting — especially the Aria storage-engine corruption that makes XAMPP's MySQL silently refuse to start with:

```
[ERROR] Aria recovery failed. Please run aria_chk
[ERROR] Could not open mysql.plugin table. Some plugins may be missing
[ERROR] Aborting
```

Written after repairing a real XAMPP install where repeated unclean shutdowns corrupted the Aria logs and five `mysql` system tables. It has been tested against genuine corruption, not just a happy path.

## What it detects and fixes

| Problem | Detection | Repair |
|---|---|---|
| Aria recovery failure / corrupt `aria_log.*` | error log + offline scan | moves corrupt Aria logs aside, repairs tables, restarts |
| Corrupt Aria tables (offline) | `aria_chk -c` from the datadir | `aria_chk -r --force` |
| Corrupt or `from another system` system tables | `mysqlcheck --all-databases --check` | `REPAIR TABLE`, then `ALTER TABLE ... ENGINE=` via the server |
| Corrupted `mysql.gtid_slave_pos` | `mysqlcheck` | drop + recreate |
| Junk replication files from a broken `CHANGE MASTER TO` | encoded `@00` filenames in datadir | deleted (after backup) |
| Broken replication config (`Master_Host` = log text) | `SHOW SLAVE STATUS` | `STOP SLAVE; RESET SLAVE ALL` |
| Stale `mysql.pid` | file present with server down | removed |
| Foreign process holding port 3306 | `Get-NetTCPConnection` | reported, never killed |
| Low disk space | free-space check | warning only |
| General table corruption in app databases | `mysqlcheck` | `REPAIR TABLE` / `ALTER ... FORCE` |

## Install

Copy the three files into your XAMPP directory:

```
mysql-health.ps1      -> C:\xampp\mysql-health.ps1
mysql-health.bat      -> C:\xampp\mysql-health.bat
README.md             -> C:\xampp\mysql-health-README.txt
```

Or run the installer:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

## Usage

**Check only — changes nothing:**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1
```

**Check and repair** (backs up first, repairs, starts MySQL if it was stopped):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1 -Fix
```

**Repair, start, and write a fresh SQL dump:**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1 -Fix -StartServer -Dump
```

Or double-click `mysql-health.bat` (add `-Fix` for repair). The wrapper keeps the window open and shows the result.

### Parameters

| Parameter | Default | Purpose |
|---|---|---|
| `-Fix` | off | apply repairs (otherwise read-only) |
| `-Dump` | off | write `all-databases.sql` when healthy |
| `-StartServer` | off | start MySQL if it is not running |
| `-NoBackup` | off | skip backups (not recommended) |
| `-Wait` | off | pause at the end (used by the `.bat`) |
| `-XamppDir` | `C:\xampp` | XAMPP install directory |
| `-DbUser` / `-DbPass` | `root` / empty | account used for checks |
| `-Port` | `3306` | MySQL TCP port |
| `-LogRetentionDays` | `30` | prune old logs from `mysql\backup\health-logs` |

### Exit codes

| Code | Meaning |
|---|---|
| `0` | healthy, or everything found was repaired |
| `2` | problems remain (or MySQL still is not running) |
| `3` | fatal — XAMPP paths missing |

## Safety

- **Server stopped:** verifies a full physical copy of `mysql\data` under `mysql\backup\pre-repair_<timestamp>\` before touching anything.
- **Server running:** takes a SQL dump plus a copy of the `mysql` system tables before online repairs.
- Never stops a running server, never kills processes, never deletes without copying first (corrupt logs and junk files are moved, not removed).
- Everything is logged to `mysql\backup\health-logs\mysql-health-<timestamp>.log`.
- Only touches `mysql @00` encoded junk replication names — real replication files are ignored.

## Scheduling a weekly check

From an elevated prompt:

```bat
schtasks /Create /TN "XAMPP MySQL Health" /SC WEEKLY /D SUN /ST 09:00 ^
  /TR "powershell -NoProfile -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1 -Fix"
```

Remove with `schtasks /Delete /TN "XAMPP MySQL Health" /F`.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7+
- XAMPP with MySQL/MariaDB in `C:\xampp` (or pass `-XamppDir`)
- No admin rights required: MySQL is treated as a user process, not a service

## How the Aria failure happens

XAMPP's MariaDB keeps several internal tables (`mysql.plugin`, `mysql.db`, `mysql.global_priv`, ...) in the Aria engine. Aria needs a consistent checkpoint in `aria_log_control` / `aria_log.00000001`. When Windows is powered off or MySQL is killed mid-write, those files can be left inconsistent. On the next start the engine refuses to register, `mysql.plugin` cannot be opened, and `mysqld` aborts — which the XAMPP Control Panel only shows as "MySQL stopped".

Fix in one line: **always stop MySQL with the XAMPP Stop button** (or `mysqladmin shutdown`), never by closing the console window or cutting power.

## License

MIT
