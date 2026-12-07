XAMPP MySQL health check / repair
==================================

Files
-----
  C:\xampp\mysql-health.ps1    the script
  C:\xampp\mysql-health.bat    double-click wrapper (keeps the window open)

What it detects and fixes
-------------------------
  * Aria recovery failures ("Aria recovery failed",
    "Could not open mysql.plugin table") and corrupt aria_log files
  * Corrupt Aria tables (offline and online)
  * mysql system tables reported as corrupt or "from another system"
    (mysql_upgrade is tried before manual rebuilds)
  * A corrupted mysql.gtid_slave_pos
  * Junk replication files left behind by a broken CHANGE MASTER TO
  * InnoDB log files whose size no longer matches innodb_log_file_size
  * A leftover innodb_force_recovery setting in my.ini
  * Orphaned InnoDB .ibd tablespaces from failed DROP/IMPORT
  * my.ini problems: UTF-8 BOM, duplicate keys, missing datadir/basedir/
    tmpdir, skip-networking, unusual bind-address
  * Invalid auto.cnf (cloned server UUID)
  * A binary log index that lists files which do not exist
  * Low disk space, too many connections, temp-file failures (warnings)
  * Repeated InnoDB crash recoveries / unclean shutdowns (warning)
  * Corrupt MyISAM tables (offline myisamchk)
  * Lost or changed root password (guided reset)
  * Accounts using a non-native authentication plugin
  * A second XAMPP installation or foreign mysqld on port 3306
  * Stale mysql.pid and stale Windows MySQL service entries
  * Apache: ports 80/443 conflicts, IIS/W3SVC, httpd -t syntax,
    missing or expiring SSL certificate/key
  * PHP: extension_dir, common extensions, empty date.timezone
  * phpMyAdmin: short blowfish_secret, missing TempDir or config

Usage
-----
Check only (changes nothing):

  powershell -NoProfile -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1

Check and repair (makes a backup first, repairs, starts MySQL if stopped):

  powershell -NoProfile -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1 -Fix

Repair and also write a fresh full SQL dump:

  powershell -NoProfile -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1 -Fix -StartServer -Dump

Double-click C:\xampp\mysql-health.bat for a check (or drop "-Fix" after it for repair).

Optional parameters
-------------------
  -Dump                 SQL dump when healthy
  -StartServer          start MySQL if stopped
  -NoBackup             skip backups (not recommended)
  -DbUser / -DbPass     account used for checks (default root / empty)
  -Port 3306            MySQL port
  -XamppDir C:\xampp
  -MyIni <path>         inspect an alternative my.ini
  -NoApache             skip Apache / PHP / phpMyAdmin checks
  -StopForeignMysqld    with -Fix: stop a foreign mysqld holding the port
  -ResetRootPassword    with -Fix: reset local root accounts to empty password
  -DeepRecovery         with -Fix: innochecksum + force-recovery 1..6 salvage
  -MaxCheckFiles 25     with -DeepRecovery: tablespaces to checksum
  -LogRetentionDays 30

Risky options
-------------
  -StopForeignMysqld, -ResetRootPassword and -DeepRecovery are the only
  actions that stop or reconfigure MySQL, and only when you ask for them.
  Read the README (README.md) before using -DeepRecovery: it can start a
  damaged server at a level that hides data, dumps what it can, and leaves
  MySQL stopped.

Backups and logs
----------------
  mysql\backup\pre-repair_<timestamp>\        physical copy (server was stopped)
  mysql\backup\logical_<timestamp>\           SQL dump
  mysql\backup\logical-prerepair_<timestamp>\ SQL dump made before online repairs
  mysql\backup\mysql-system_<timestamp>\      copy of the mysql system tables
  mysql\backup\aria-logs_<timestamp>\         corrupt Aria logs moved aside
  mysql\backup\iblogs_<timestamp>\            InnoDB logs moved aside
  mysql\backup\binlog-index_<timestamp>\      old binary log index
  mysql\backup\config_<timestamp>\            my.ini copy before edits
  mysql\backup\recovery_<timestamp>\          force-recovery salvage dumps
  mysql\backup\health-logs\                   one log per run (auto-pruned)

Exit codes
----------
  0 = healthy or fully repaired
  2 = problems remain (or MySQL still not running)
  3 = fatal (XAMPP paths missing)

Schedule a weekly automatic check
---------------------------------
Open an elevated command prompt and run:

  schtasks /Create /TN "XAMPP MySQL Health" /SC WEEKLY /D SUN /ST 09:00 ^
    /TR "powershell -NoProfile -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1 -Fix"

Remove it with:

  schtasks /Delete /TN "XAMPP MySQL Health" /F

Notes
-----
  * The script never stops a running MySQL on its own. If MySQL is running it
    repairs online. If MySQL is stopped it repairs offline and then starts it
    when -Fix is used. Only -StopForeignMysqld, -ResetRootPassword and
    -DeepRecovery stop the server, and only when requested.
  * A physical backup is only made while the server is stopped (consistent copy).
    Online repairs get a SQL dump plus a copy of the mysql system tables instead.
  * All repairs are logged, and anything moved or deleted is first placed in
    mysql\backup\.
  * Root cause tip: repeated InnoDB crash recoveries usually mean MySQL is being
    closed with the console window or the machine is powered off while it runs.
    Always use the XAMPP Stop button (or mysqladmin shutdown).
