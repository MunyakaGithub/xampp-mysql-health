# XAMPP MySQL Health Check & Repair

A PowerShell tool that detects and repairs the failures that stop **XAMPP / MariaDB on Windows** from starting — especially the Aria storage-engine corruption that makes XAMPP's MySQL silently refuse to start with:

```
[ERROR] Aria recovery failed. Please run aria_chk
[ERROR] Could not open mysql.plugin table. Some plugins may be missing
[ERROR] Aborting
```

Written after repairing a real XAMPP install where repeated unclean shutdowns corrupted the Aria logs and five `mysql` system tables. It has been tested against genuine corruption, not just a happy path.

It also covers the related InnoDB, config, access and Apache/phpMyAdmin problems that leave XAMPP half-working.

## What it detects and fixes

| Area | Problem | Detection | Repair |
|---|---|---|---|
| Aria | Recovery failure / corrupt `aria_log.*` | error log + offline scan | moves corrupt Aria logs aside, repairs tables, restarts |
| Aria | Corrupt Aria tables (offline) | `aria_chk -c` from the datadir | `aria_chk -r --force` |
| Aria | Corrupt or `from another system` system tables | `mysqlcheck --all-databases --check` | `REPAIR TABLE`, `mysql_upgrade`, then `ALTER TABLE ... ENGINE=` via the server |
| Aria | Corrupted `mysql.gtid_slave_pos` | `mysqlcheck` | drop + recreate |
| Replication | Junk replication files from a broken `CHANGE MASTER TO` | encoded `@00` filenames in datadir | deleted (after backup) |
| Replication | Broken replication config (`Master_Host` = log text) | `SHOW SLAVE STATUS` | `STOP SLAVE; RESET SLAVE ALL` |
| InnoDB | Log size mismatch (`ib_logfile*` vs `innodb_log_file_size`) | file sizes vs `my.ini` | moves logs aside so MariaDB recreates them (server stopped) |
| InnoDB | Leftover `innodb_force_recovery` | `my.ini` | comments it out |
| InnoDB | Orphaned `.ibd` tablespaces from failed DROP/IMPORT | tablespace list vs files | reported |
| InnoDB | Page corruption | error log + `innochecksum` (with `-DeepRecovery`) | guided force-recovery salvage |
| Config | UTF-8 BOM at the start of `my.ini` | byte check | BOM removed |
| Config | Duplicate keys in `my.ini` | section/key grouping | warning (last value wins) |
| Config | Missing or unwritable `datadir`/`basedir`/`tmpdir` | `my.ini` paths | missing directory created |
| Config | `skip-networking` enabled | `my.ini` | commented out (PHP cannot connect over TCP) |
| Config | Suspicious `bind-address` | `my.ini` | warning |
| Config | Invalid `auto.cnf` (cloned server UUID) | contents check | moved aside; a new UUID is generated |
| Config | Binary log index lists missing files | `mysql-bin.index` | rewritten without dead entries (server stopped) |
| Config | Buffer pool larger than RAM / temp-file failures / too many connections | error log | warning |
| Config | Repeated crash recoveries / unclean shutdowns | error log + Windows events 41/6008 | warning |
| MyISAM | Corrupt MyISAM tables | offline `myisamchk -c` | `myisamchk -r --force` |
| Access | Lost/changed root password | connection probe | `-Fix -ResetRootPassword` reset |
| Access | Accounts using a non-native auth plugin | `mysql.user` | warning |
| Runtime | Peak connections near `max_connections` | status variables | warning |
| Host | A second XAMPP install / foreign `mysqld` on the port | drive scan + port owner | warning; `-StopForeignMysqld` to stop it |
| Host | Stale `mysql.pid` | file present with server down | removed |
| Host | Stale Windows MySQL service pointing at a missing binary | `Win32_Service` | warning (needs admin) |
| Apache | Ports 80/443 held by another program, IIS/W3SVC running | port + service check | warning |
| Apache | Config syntax | `httpd -t` | reported |
| Apache | Missing/expired SSL certificate or key | `httpd-ssl.conf` + certificate dates | warning |
| PHP | Bad `extension_dir`, missing common extensions, empty `date.timezone` | `php.ini` | warning |
| phpMyAdmin | Short/absent `blowfish_secret`, missing `TempDir`, missing config | `config.inc.php` | warning |

## Install

Copy the three files into your XAMPP directory:

```
mysql-health.ps1      -> C:\xampp\mysql-health.ps1
mysql-health.bat      -> C:\xampp\mysql-health.bat
mysql-health-README.txt -> C:\xampp\mysql-health-README.txt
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
| `-MyIni` | `mysql\bin\my.ini` | alternative config file to inspect |
| `-NoApache` | off | skip the Apache / PHP / phpMyAdmin checks |
| `-StopForeignMysqld` | off | with `-Fix`: stop a foreign `mysqld` holding the port |
| `-ResetRootPassword` | off | with `-Fix`: reset local root accounts to an empty password |
| `-DeepRecovery` | off | with `-Fix`: `innochecksum` + guided `innodb_force_recovery=1..6` salvage |
| `-MaxCheckFiles` | `25` | with `-DeepRecovery`: tablespaces to checksum |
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
- Normal runs never stop a running server, never kill processes, and never delete without copying first (corrupt logs and junk files are moved, not removed).
- `-StopForeignMysqld`, `-ResetRootPassword` and `-DeepRecovery` are the only actions that stop MySQL, and only when you ask for them.
- Everything is logged to `mysql\backup\health-logs\mysql-health-<timestamp>.log`.
- Only touches `mysql @00` encoded junk replication names — real replication files are ignored.

### Risky options

- **`-DeepRecovery`** tries `innodb_force_recovery=1` through `6`. It can start a damaged server at a level that hides or discards changes; it only dumps data to `mysql\backup\recovery_*` and then leaves MySQL stopped. Use it as a last resort before restoring a backup.
- **`-ResetRootPassword`** starts MySQL with `--skip-grant-tables` and sets `root@localhost`, `root@127.0.0.1` and `root@::1` to an empty password. That is convenient for local XAMPP development and unsafe on a shared machine.
- **`-StopForeignMysqld`** shuts down whatever `mysqld` owns the port, which may belong to another XAMPP installation with its own databases.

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

The same unclean shutdowns cause the InnoDB crash-recovery trend this tool warns about (and can eventually corrupt InnoDB pages). Fix in one line: **always stop MySQL with the XAMPP Stop button** (or `mysqladmin shutdown`), never by closing the console window or cutting power.

## License

MIT
