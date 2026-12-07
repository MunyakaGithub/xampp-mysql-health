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
  * A corrupted mysql.gtid_slave_pos
  * Junk replication files left behind by a broken CHANGE MASTER TO
  * Stale mysql.pid
  * A foreign process holding port 3306
  * General table corruption in application databases
  * Low disk space (warning only)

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
  -Dump            SQL dump when healthy
  -StartServer     start MySQL if stopped
  -NoBackup        skip backups (not recommended)
  -DbUser / -DbPass  account used for checks (default root / empty)
  -Port 3306       MySQL port
  -XamppDir C:\xampp
  -LogRetentionDays 30

Backups and logs
----------------
  mysql\backup\pre-repair_<timestamp>\        physical copy (server was stopped)
  mysql\backup\logical_<timestamp>\           SQL dump
  mysql\backup\logical-prerepair_<timestamp>\ SQL dump made before online repairs
  mysql\backup\mysql-system_<timestamp>\      copy of the mysql system tables
  mysql\backup\aria-logs_<timestamp>\         corrupt Aria logs moved aside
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
  * The script never stops a running MySQL. If MySQL is running it repairs online.
    If MySQL is stopped it repairs offline and then starts it when -Fix is used.
  * A physical backup is only made while the server is stopped (consistent copy).
    Online repairs get a SQL dump plus a copy of the mysql system tables instead.
  * All repairs are logged, and anything moved or deleted is first placed in
    mysql\backup\.
