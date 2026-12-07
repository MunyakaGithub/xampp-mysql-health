<#
.SYNOPSIS
    XAMPP MySQL / MariaDB health check and repair tool.

.DESCRIPTION
    Detects and (with -Fix) repairs the problems that stop XAMPP MySQL from
    starting and that break Apache / phpMyAdmin, in particular:

      * Corrupt Aria tables and Aria log recovery failures
        ("Aria recovery failed", "Could not open mysql.plugin table")
      * mysql system tables reported as corrupted or "from another system"
      * A corrupted mysql.gtid_slave_pos
      * Junk replication files left by a broken CHANGE MASTER TO
      * Stale mysql.pid and a foreign process holding port 3306
      * A second XAMPP installation serving port 3306
      * InnoDB log size mismatches, corrupt binary log indexes, invalid auto.cnf
      * Leftover innodb_force_recovery, missing or unwritable tmpdir
      * my.ini problems (UTF-8 BOM, duplicate keys, bad paths, skip-networking)
      * Corrupt MyISAM tables (myisamchk, offline)
      * Orphaned InnoDB .ibd tablespaces left by failed DROP/IMPORT
      * Lost root access (guided reset with -ResetRootPassword)
      * Repeated crash recoveries / unclean shutdowns (warning)
      * InnoDB page corruption with a guided force-recovery salvage (-DeepRecovery)
      * Apache port 80/443 conflicts, config syntax, SSL certificate expiry
      * php.ini extension_dir / required extensions, phpMyAdmin config
      * Stale MySQL Windows service entries

    A physical backup of the data directory is always made before offline
    repairs, and a logical SQL dump before online repairs (unless -NoBackup).
    Every action is written to mysql\backup\health-logs\.

    Without -Fix the script only reports problems and changes nothing.

.PARAMETER Fix
    Apply repairs. Without this switch the script is read-only.
    If MySQL is stopped, -Fix also starts it after repairing.

.PARAMETER Dump
    When the server is healthy, create a full SQL dump in
    mysql\backup\logical_<timestamp>\all-databases.sql.

.PARAMETER StartServer
    Start MySQL if it is not running (also during -Fix runs).

.PARAMETER NoBackup
    Skip the automatic backups. NOT recommended.

.PARAMETER NoApache
    Skip the Apache / phpMyAdmin checks (they run automatically when an
    Apache directory is present).

.PARAMETER DeepRecovery
    When MySQL will not start, try innodb_force_recovery levels 1-6 and dump
    whatever can be read into mysql\backup\recovery_*. Also runs innochecksum
    over ibdata1 and the largest tablespaces. Slow and lower-level; only use
    when normal repairs fail.

.PARAMETER ResetRootPassword
    With -Fix: reset the local root accounts (localhost, 127.0.0.1, ::1) to an
    empty password using --skip-grant-tables. Use when you are locked out.

.PARAMETER StopForeignMysqld
    With -Fix: if port 3306 is held by another mysqld (usually a second XAMPP
    installation), shut it down so this installation can start.

.PARAMETER MyIni
    Alternative my.ini to inspect. Default: mysql\bin\my.ini

.PARAMETER MaxCheckFiles
    With -DeepRecovery: how many tablespace files innochecksum verifies.
    Default: 25

.PARAMETER Wait
    Pause at the end so the window stays open (used by the .bat wrapper).

.PARAMETER XamppDir
    XAMPP installation directory. Default: C:\xampp

.PARAMETER DbUser / DbPass
    MySQL account used for checks. Default: root with empty password.

.PARAMETER Port
    MySQL TCP port. Default: 3306

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1

    Read-only health check.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File C:\xampp\mysql-health.ps1 -Fix -StartServer -Dump

    Repair anything found, start MySQL, and write a fresh SQL dump.

.NOTES
    Exit codes: 0 = healthy or fully fixed, 2 = problems remain, 3 = fatal error.
#>
[CmdletBinding()]
param(
    [string]$XamppDir = 'C:\xampp',
    [string]$DbUser = 'root',
    [string]$DbPass = '',
    [switch]$Fix,
    [switch]$Dump,
    [switch]$StartServer,
    [switch]$NoBackup,
    [switch]$Wait,
    [switch]$NoApache,
    [switch]$DeepRecovery,
    [switch]$ResetRootPassword,
    [switch]$StopForeignMysqld,
    [string]$MyIni = '',
    [int]$Port = 3306,
    [int]$MaxCheckFiles = 25,
    [int]$LogRetentionDays = 30
)

# ---------------------------------------------------------------- paths ----
$script:Stamp       = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$script:MysqlDir    = Join-Path $XamppDir 'mysql'
$script:BinDir      = Join-Path $script:MysqlDir 'bin'
$script:DataDir     = Join-Path $script:MysqlDir 'data'
$myIniOverride = $MyIni
$script:MyIni       = Join-Path $script:BinDir 'my.ini'
if ($myIniOverride) { $script:MyIni = $myIniOverride }
$script:BackupRoot  = Join-Path $script:MysqlDir 'backup'
$script:LogDir      = Join-Path $script:BackupRoot 'health-logs'
$script:MySqlExe    = Join-Path $script:BinDir 'mysql.exe'
$script:MySqlAdmin  = Join-Path $script:BinDir 'mysqladmin.exe'
$script:MySqlCheck  = Join-Path $script:BinDir 'mysqlcheck.exe'
$script:MySqlDump   = Join-Path $script:BinDir 'mysqldump.exe'
$script:MySqldExe   = Join-Path $script:BinDir 'mysqld.exe'
$script:AriaChkExe  = Join-Path $script:BinDir 'aria_chk.exe'
$script:StartBat    = Join-Path $XamppDir 'mysql_start.bat'
$script:ApacheDir   = Join-Path $XamppDir 'apache'
$script:HttpdExe    = Join-Path $script:ApacheDir 'bin\httpd.exe'
$script:HttpdConf   = Join-Path $script:ApacheDir 'conf\httpd.conf'
$script:PhpIni      = Join-Path $XamppDir 'php\php.ini'
$script:PmaDir      = Join-Path $XamppDir 'phpMyAdmin'
$script:MyIsamChk   = Join-Path $script:BinDir 'myisamchk.exe'
$script:InnoCheck   = Join-Path $script:BinDir 'innochecksum.exe'
$script:UpgradeExe  = Join-Path $script:BinDir 'mysql_upgrade.exe'
$script:LogFile     = $null

$script:Issues   = New-Object System.Collections.ArrayList
$script:Warnings = New-Object System.Collections.ArrayList
$script:Fixed    = New-Object System.Collections.ArrayList
$script:Fatal    = $false
$script:RecentLog            = ''
$script:IniIssues            = New-Object System.Collections.ArrayList
$script:ConfigProblems       = @{}
$script:InnoLogMismatch      = $null
$script:BinlogIndex          = $null
$script:ForceRecoveryLeftover = 0
$script:RootDenied           = $false
$script:Orphans              = @()
$script:ConfigBackupDir      = $null

# ------------------------------------------------------------- output ------
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','OK','WARN','ERROR','STEP','DEBUG')]
        [string]$Level = 'INFO'
    )
    $line = '[{0}] [{1,-5}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'OK'    { Write-Host $line -ForegroundColor Green }
        'WARN'  { Write-Host $line -ForegroundColor Yellow }
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'STEP'  { Write-Host $line -ForegroundColor Cyan }
        'DEBUG' { Write-Host $line -ForegroundColor DarkGray }
        default { Write-Host $line }
    }
    if ($script:LogFile) {
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    }
}
function Add-Issue([string]$m)   { [void]$script:Issues.Add($m);   Write-Log $m 'ERROR' }
function Add-Warning([string]$m) { [void]$script:Warnings.Add($m); Write-Log $m 'WARN' }
function Add-Fixed([string]$m)   { [void]$script:Fixed.Add($m);    Write-Log $m 'OK' }

# Drops warnings that a repair has just made obsolete.
function Remove-WarningsLike([string]$Pattern) {
    for ($i = $script:Warnings.Count - 1; $i -ge 0; $i--) {
        if ($script:Warnings[$i] -match $Pattern) { $script:Warnings.RemoveAt($i) }
    }
}

# ------------------------------------------------------------ helpers ------
function Resolve-LongPath([string]$Path) {
    if ($Path.StartsWith('\\?\')) { return $Path }
    return '\\?\' + $Path
}

function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $output = & $Exe @Arguments 2>&1 | ForEach-Object { "$_" }
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = @($output) }
}

function Get-DbArgs {
    $argv = @("--user=$DbUser")
    if ($DbPass) { $argv += "--password=$DbPass" }
    return $argv
}

function Invoke-MySql {
    param([string]$Query)
    $argv = @(Get-DbArgs) + @('--batch', '--skip-column-names', "--execute=$Query")
    return Invoke-Native $script:MySqlExe $argv
}

function Test-ServerAlive {
    $argv = @(Get-DbArgs) + @('ping')
    $r = Invoke-Native $script:MySqlAdmin $argv
    return ($r.ExitCode -eq 0)
}

function Get-ListenerOwner {
    param([int]$LocalPort)
    $c = Get-NetTCPConnection -LocalPort $LocalPort -State Listen -ErrorAction SilentlyContinue |
         Select-Object -First 1
    if (-not $c) { return $null }
    $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
    return [pscustomobject]@{
        Pid  = $c.OwningProcess
        Name = if ($p) { $p.ProcessName } else { 'unknown' }
        Path = if ($p) { $p.Path } else { '' }
    }
}

function Get-PortOwner { return Get-ListenerOwner -LocalPort $Port }

function Get-RecentErrorLog {
    param([int]$MaxBytes = 262144)
    $path = Join-Path $script:DataDir 'mysql_error.log'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $fs = $null; $sr = $null
    try {
        $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        $start = [Math]::Max(0, $fs.Length - $MaxBytes)
        [void]$fs.Seek($start, 'Begin')
        $sr = New-Object System.IO.StreamReader($fs)
        return $sr.ReadToEnd()
    } finally {
        if ($sr) { $sr.Dispose() }
        if ($fs) { $fs.Dispose() }
    }
}

function Copy-FileForced {
    param([string]$Source, [string]$Destination)
    try {
        Copy-Item -LiteralPath $Source -Destination $Destination -Force -ErrorAction Stop
    } catch {
        [System.IO.File]::Copy((Resolve-LongPath $Source), (Resolve-LongPath $Destination), $true)
    }
}

# Reads a my.ini-style file into Section/Key/Value entries. Bare flags
# ("skip-networking") are returned with the value "ON".
function Read-IniFile {
    param([string]$Path)
    $result = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $Path)) { return ,$result }
    $section = ''
    $n = 0
    foreach ($raw in [System.IO.File]::ReadAllLines($Path)) {
        $n++
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith(';') -or $line.StartsWith('#')) { continue }
        if ($line -match '^\[(.+?)\]') { $section = $matches[1].Trim().ToLower(); continue }
        if ($line -match '^([^=]+?)\s*=\s*(.*)$') {
            [void]$result.Add([pscustomobject]@{
                Section = $section
                Key     = $matches[1].Trim().ToLower()
                Value   = $matches[2].Trim().Trim('"').Trim("'")
                Line    = $n
            })
        } elseif ($line -match '^([A-Za-z0-9_.\-]+)$') {
            [void]$result.Add([pscustomobject]@{
                Section = $section
                Key     = $matches[1].ToLower()
                Value   = 'ON'
                Line    = $n
            })
        }
    }
    return ,$result
}

function Get-IniValue {
    param($Entries, [string]$Key, [string]$Section = '')
    $k = $Key.ToLower()
    $hits = @($Entries | Where-Object {
        $_.Key -eq $k -and ($Section -eq '' -or $_.Section -eq $Section.ToLower())
    })
    if ($hits.Count -eq 0) { return $null }
    return $hits[-1].Value
}

function ConvertTo-Bytes {
    param([string]$Value)
    if (-not $Value) { return $null }
    if ($Value -match '^\s*(\d+)\s*([KMG]?)B?\s*$') {
        $n = [int64]$matches[1]
        switch ($matches[2].ToUpper()) {
            'K' { return ($n * 1KB) }
            'M' { return ($n * 1MB) }
            'G' { return ($n * 1GB) }
            default { return $n }
        }
    }
    return $null
}

# Other XAMPP folders on fixed drives (a second install is a classic cause of
# "port 3306 in use" and of edits being made to the wrong data directory).
function Get-XamppInstalls {
    $found = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $d.IsReady) { continue }
        if ($d.DriveType -notin @('Fixed', 'Removable')) { continue }
        try {
            foreach ($x in Get-ChildItem -LiteralPath $d.RootDirectory.FullName -Directory -Filter '*xampp*' -ErrorAction Stop) {
                if (Test-Path -LiteralPath (Join-Path $x.FullName 'mysql\bin\mysqld.exe')) {
                    $k = $x.FullName.ToLowerInvariant()
                    if (-not $seen.ContainsKey($k)) { $seen[$k] = $true; [void]$found.Add($x.FullName) }
                }
            }
        } catch { }
    }
    return ,$found
}

# ------------------------------------------------------------ server -------
function Start-MySqlServer {
    Write-Log 'Starting MySQL...' 'STEP'
    if (Test-Path -LiteralPath $script:StartBat) {
        Start-Process -FilePath 'cmd.exe' `
            -ArgumentList '/c', 'start', '"MySQL - XAMPP"', '/min', "`"$($script:StartBat)`"" `
            -WindowStyle Hidden
    } else {
        Start-Process -FilePath $script:MySqldExe `
            -ArgumentList "--defaults-file=$($script:MyIni)" `
            -WorkingDirectory $script:BinDir -WindowStyle Hidden
    }
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 2
        if (Test-ServerAlive) { return $true }
    }
    return $false
}

function Stop-MySqlServer {
    if (Test-ServerAlive) {
        $argv = @(Get-DbArgs) + @('shutdown')
        [void](Invoke-Native $script:MySqlAdmin $argv)
    }
    for ($i = 0; $i -lt 20; $i++) {
        if (-not (Get-Process mysqld -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 500
    }
    Get-Process mysqld -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    return (-not (Get-Process mysqld -ErrorAction SilentlyContinue))
}

function Start-MySqlWithExtra {
    param([string[]]$ExtraArgs = @(), [int]$TimeoutSeconds = 90)
    Start-Process -FilePath $script:MySqldExe `
        -ArgumentList (@("--defaults-file=$($script:MyIni)") + $ExtraArgs) `
        -WorkingDirectory $script:BinDir -WindowStyle Hidden
    $loops = [math]::Max(1, [int]($TimeoutSeconds / 2))
    for ($i = 0; $i -lt $loops; $i++) {
        Start-Sleep -Seconds 2
        if (Test-ServerAlive) { return $true }
    }
    return $false
}

function Reset-RootPassword {
    Write-Log 'Resetting local root password via --skip-grant-tables...' 'STEP'
    if (-not (Stop-MySqlServer)) {
        Add-Issue 'Could not stop MySQL before the password reset.'
        return $false
    }
    if (-not (Start-MySqlWithExtra @('--skip-grant-tables') 60)) {
        Add-Issue 'MySQL did not start in skip-grant-tables mode.'
        [void](Stop-MySqlServer)
        return $false
    }

    $sql = @'
FLUSH PRIVILEGES;
CREATE USER IF NOT EXISTS 'root'@'localhost' IDENTIFIED BY '';
ALTER USER 'root'@'localhost' IDENTIFIED BY '';
CREATE USER IF NOT EXISTS 'root'@'127.0.0.1' IDENTIFIED BY '';
ALTER USER 'root'@'127.0.0.1' IDENTIFIED BY '';
CREATE USER IF NOT EXISTS 'root'@'::1' IDENTIFIED BY '';
ALTER USER 'root'@'::1' IDENTIFIED BY '';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'localhost' WITH GRANT OPTION;
GRANT ALL PRIVILEGES ON *.* TO 'root'@'127.0.0.1' WITH GRANT OPTION;
GRANT ALL PRIVILEGES ON *.* TO 'root'@'::1' WITH GRANT OPTION;
FLUSH PRIVILEGES;
'@
    $r = Invoke-MySql $sql
    [void](Stop-MySqlServer)
    if ($r.ExitCode -ne 0) {
        Add-Warning ('Password reset statements reported: ' + (($r.Output | Select-Object -First 3) -join ' '))
    }

    if (Start-MySqlServer -and (Test-ServerAlive)) {
        Add-Fixed "Root password reset to empty for localhost, 127.0.0.1 and ::1"
        return $true
    }
    Add-Issue 'Root password reset did not complete cleanly; check mysql\data\mysql_error.log'
    return $false
}

# Tries innodb_force_recovery=1..6 and dumps whatever can be read.
function Invoke-DeepRecovery {
    Write-Log 'Deep InnoDB recovery: trying force-recovery levels 1-6...' 'STEP'
    foreach ($lvl in 1..6) {
        Write-Log ("Trying innodb_force_recovery={0}" -f $lvl) 'STEP'
        if (Start-MySqlWithExtra @("--innodb-force-recovery=$lvl") 90) {
            Add-Fixed ("MySQL started with innodb_force_recovery={0}" -f $lvl)
            $dump = Backup-Logical -Label ("recovery_frc{0}" -f $lvl)
            [void](Stop-MySqlServer)
            if ($dump) {
                Add-Warning ("Salvaged data into {0}. Restore it into a clean data directory and remove innodb_force_recovery from my.ini." -f $dump)
            } else {
                Add-Warning 'Force recovery started the server but the SQL dump failed; try a lower level manually.'
            }
            return $true
        }
        [void](Stop-MySqlServer)
    }
    Add-Issue 'InnoDB did not start at any force-recovery level. Restore the data directory from backup.'
    return $false
}

# ------------------------------------------------------------ backups ------
function Backup-DataDirectory {
    $dest = Join-Path $script:BackupRoot ("pre-repair_{0}" -f $script:Stamp)
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Write-Log "Copying data directory to $dest (this can take a minute)..." 'STEP'

    $fails = New-Object System.Collections.ArrayList
    foreach ($d in Get-ChildItem -LiteralPath $script:DataDir -Directory -ErrorAction SilentlyContinue) {
        $null = robocopy $d.FullName (Join-Path $dest $d.Name) /E /COPY:DAT /R:0 /W:0 /NFL /NDL /NP /NJH /NJS
        if ($LASTEXITCODE -ge 8) { [void]$fails.Add("robocopy $($d.Name) exit $LASTEXITCODE") }
    }
    foreach ($f in Get-ChildItem -LiteralPath $script:DataDir -File -ErrorAction SilentlyContinue) {
        try {
            Copy-FileForced $f.FullName (Join-Path $dest $f.Name)
        } catch {
            [void]$fails.Add("$($f.Name): $($_.Exception.Message)")
        }
    }

    $cfg = Join-Path $dest '_config'
    New-Item -ItemType Directory -Force -Path $cfg | Out-Null
    if (Test-Path -LiteralPath $script:MyIni) { Copy-Item $script:MyIni (Join-Path $cfg 'bin-my.ini') -Force }
    $dataIni = Join-Path $script:DataDir 'my.ini'
    if (Test-Path -LiteralPath $dataIni) { Copy-Item $dataIni (Join-Path $cfg 'data-my.ini') -Force }
    if (Test-Path -LiteralPath $script:LogFile) { Copy-Item $script:LogFile (Join-Path $cfg 'health-log-partial.log') -Force }

    $src = @(Get-ChildItem -LiteralPath $script:DataDir -Recurse -File -ErrorAction SilentlyContinue)
    $dst = @(Get-ChildItem -LiteralPath $dest -Recurse -File -ErrorAction SilentlyContinue |
             Where-Object { $_.FullName -notmatch '\\_config\\' })
    $srcBytes = ($src | Measure-Object Length -Sum).Sum
    $dstBytes = ($dst | Measure-Object Length -Sum).Sum

    if ($fails.Count -gt 0 -or $src.Count -ne $dst.Count) {
        Add-Warning ("Physical backup is incomplete: {0}/{1} files copied, {2} errors. Folder: {3}" -f $dst.Count, $src.Count, $fails.Count, $dest)
        foreach ($f in ($fails | Select-Object -First 5)) { Write-Log "  $f" 'DEBUG' }
    } else {
        Add-Fixed ("Physical backup verified: {0} files, {1:N1} MB -> {2}" -f $dst.Count, ($dstBytes / 1MB), $dest)
    }
    return $dest
}

function Backup-Logical {
    param([string]$Label = 'logical')
    $dir = Join-Path $script:BackupRoot ("{0}_{1}" -f $Label, $script:Stamp)
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $file = Join-Path $dir 'all-databases.sql'

    $argv = @(Get-DbArgs) + @(
        '--all-databases', '--single-transaction', '--routines', '--events',
        '--triggers', '--hex-blob', '--default-character-set=utf8mb4',
        "--result-file=$file"
    )
    $r = Invoke-Native $script:MySqlDump $argv
    if ($r.ExitCode -eq 0 -and (Test-Path -LiteralPath $file)) {
        Add-Fixed ("SQL backup created: {0} ({1:N1} MB)" -f $file, ((Get-Item $file).Length / 1MB))
        return $file
    }
    Add-Warning ("SQL backup failed (exit {0}). First lines: {1}" -f $r.ExitCode, (($r.Output | Select-Object -First 3) -join ' '))
    return $null
}

function Backup-SystemTables {
    $src = Join-Path $script:DataDir 'mysql'
    if (-not (Test-Path -LiteralPath $src)) { return }
    $dir = Join-Path $script:BackupRoot ("mysql-system_{0}" -f $script:Stamp)
    $null = robocopy $src $dir /E /COPY:DAT /R:0 /W:0 /NFL /NDL /NP /NJH /NJS
    if ($LASTEXITCODE -lt 8) {
        Add-Fixed "mysql system tables backed up to $dir"
    } else {
        Add-Warning "Could not back up mysql system tables (robocopy exit $LASTEXITCODE)"
    }
}

# --------------------------------------------------------- aria (offline) --
function Get-AriaTables {
    $root = $script:DataDir.TrimEnd('\') + '\'
    Get-ChildItem -LiteralPath $script:DataDir -Recurse -File -Filter *.MAI -ErrorAction SilentlyContinue |
        ForEach-Object { ($_.FullName.Substring($root.Length)) -replace '\.MAI$', '' }
}

function Invoke-AriaChk {
    param([string]$RelBase, [switch]$Repair)
    Push-Location -LiteralPath $script:DataDir
    try {
        if ($Repair) {
            $r = Invoke-Native $script:AriaChkExe @('-r', '--force', $RelBase)
        } else {
            $r = Invoke-Native $script:AriaChkExe @('-c', '-s', $RelBase)
        }
    } finally {
        Pop-Location
    }
    return $r
}

function Test-AriaCorrupt {
    param($Result)
    $text = ($Result.Output -join "`n")
    return ($text -match 'is corrupted|from another system|error:')
}

function Invoke-OfflineAriaScan {
    $bad = New-Object System.Collections.ArrayList
    $tables = @(Get-AriaTables)
    if ($tables.Count -eq 0) { return ,$bad }
    Write-Log ("Checking {0} Aria tables offline..." -f $tables.Count) 'STEP'
    foreach ($t in $tables) {
        $r = Invoke-AriaChk $t
        if (Test-AriaCorrupt $r) {
            $detail = (($r.Output | Where-Object { $_ -match 'is corrupted|from another system|error:' }) -join '; ').Trim()
            [void]$bad.Add([pscustomobject]@{ Table = $t; Detail = $detail })
        }
    }
    return ,$bad
}

# --------------------------------------------------- myisam (offline) ------
function Get-MyIsamTables {
    $root = $script:DataDir.TrimEnd('\') + '\'
    Get-ChildItem -LiteralPath $script:DataDir -Recurse -File -Filter *.MYI -ErrorAction SilentlyContinue |
        ForEach-Object { ($_.FullName.Substring($root.Length)) -replace '\.MYI$', '' }
}

function Invoke-MyIsamChk {
    param([string]$RelBase, [switch]$Repair)
    if (-not (Test-Path -LiteralPath $script:MyIsamChk)) { return $null }
    Push-Location -LiteralPath $script:DataDir
    try {
        if ($Repair) {
            $r = Invoke-Native $script:MyIsamChk @('-r', '--force', $RelBase)
        } else {
            $r = Invoke-Native $script:MyIsamChk @('-c', '-s', $RelBase)
        }
    } finally {
        Pop-Location
    }
    return $r
}

function Invoke-OfflineMyIsamScan {
    $bad = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $script:MyIsamChk)) { return ,$bad }
    $tables = @(Get-MyIsamTables)
    if ($tables.Count -eq 0) { return ,$bad }
    Write-Log ("Checking {0} MyISAM tables offline..." -f $tables.Count) 'STEP'
    foreach ($t in $tables) {
        $r = Invoke-MyIsamChk $t
        if (-not $r) { continue }
        $text = $r.Output -join "`n"
        if ($text -match 'is corrupted|error:|not a MyISAM') {
            $detail = (($r.Output | Where-Object { $_ -match 'is corrupted|error:' }) -join '; ').Trim()
            [void]$bad.Add([pscustomobject]@{ Table = $t; Engine = 'MyISAM'; Detail = $detail })
        }
    }
    return ,$bad
}

# ------------------------------------------------------- config checks ------
function Invoke-ConfigChecks {
    param([bool]$ServerRunning)

    # UTF-8 BOM: XAMPP's own tools reject a my.ini that starts with one.
    try {
        $bytes = [System.IO.File]::ReadAllBytes($script:MyIni)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            Add-Warning 'my.ini starts with a UTF-8 BOM (some XAMPP tools reject this)'
            [void]$script:IniIssues.Add([pscustomobject]@{ Kind = 'Bom'; Detail = 'UTF-8 BOM at start of my.ini'; Path = $script:MyIni })
        }
    } catch { }

    $entries = Read-IniFile $script:MyIni

    # Duplicate keys: the last value silently wins, which makes edits confusing.
    $dupes = @($entries | Group-Object { "$($_.Section)|$($_.Key)" } | Where-Object { $_.Count -gt 1 })
    foreach ($d in $dupes) {
        $first = $d.Group[0]
        Add-Warning ("my.ini sets [{0}] {1} {2} times (lines {3}); only the last value is used" -f `
            $(if ($first.Section) { $first.Section } else { 'global' }), $first.Key, $d.Count,
            (($d.Group | ForEach-Object { $_.Line }) -join ', '))
    }

    # Directories referenced by the config.
    foreach ($key in @('datadir', 'basedir', 'tmpdir')) {
        $v = Get-IniValue $entries $key 'mysqld'
        if (-not $v) { $v = Get-IniValue $entries $key '' }
        if (-not $v) { continue }
        $full = [System.IO.Path]::GetFullPath($v.Replace('/', '\'))
        if (-not (Test-Path -LiteralPath $full)) {
            Add-Issue ("my.ini {0}={1} does not exist" -f $key, $v)
            $script:ConfigProblems[$key] = ("my.ini {0}={1} does not exist" -f $key, $v)
            if ($key -eq 'tmpdir') {
                [void]$script:IniIssues.Add([pscustomobject]@{ Kind = 'Mkdir'; Detail = $full; Path = $full })
            }
        } elseif ($key -eq 'tmpdir') {
            $probe = Join-Path $full ("healthprobe_{0}.tmp" -f $script:Stamp)
            try {
                Set-Content -LiteralPath $probe -Value 'x' -Encoding ASCII -ErrorAction Stop
                Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
            } catch {
                $msg = ("my.ini tmpdir={0} is not writable: {1}" -f $v, $_.Exception.Message)
                Add-Issue $msg
                $script:ConfigProblems['tmpdir_write'] = $msg
            }
        }
    }

    $iniData = Get-IniValue $entries 'datadir' 'mysqld'
    if ($iniData) {
        $iniDataFs = [System.IO.Path]::GetFullPath($iniData.Replace('/', '\'))
        if ($iniDataFs.TrimEnd('\') -ne $script:DataDir.TrimEnd('\')) {
            Add-Warning ("my.ini datadir is {0}, but this script inspects {1}" -f $iniDataFs, $script:DataDir)
        }
    }

    $skipNet = Get-IniValue $entries 'skip-networking' 'mysqld'
    if ($null -ne $skipNet -and $skipNet -notin @('0', 'OFF', 'FALSE')) {
        $msg = 'my.ini enables skip-networking - PHP and phpMyAdmin cannot connect over TCP'
        Add-Issue $msg
        $script:ConfigProblems['skip_networking'] = $msg
        [void]$script:IniIssues.Add([pscustomobject]@{ Kind = 'SkipNetworking'; Detail = $skipNet; Path = $script:MyIni })
    }

    $bind = Get-IniValue $entries 'bind-address' 'mysqld'
    if ($bind -and $bind -notin @('127.0.0.1', 'localhost', '*', '0.0.0.0', '::1')) {
        Add-Warning ("my.ini bind-address={0} - local clients may not be able to connect" -f $bind)
    }

    # Leftover innodb_force_recovery from an old repair attempt.
    $fr = Get-IniValue $entries 'innodb_force_recovery' 'mysqld'
    if (-not $fr) { $fr = Get-IniValue $entries 'innodb-force-recovery' 'mysqld' }
    if ($fr -and $fr -match '^\d+$' -and [int]$fr -gt 0) {
        $script:ForceRecoveryLeftover = [int]$fr
        $msg = ("my.ini still sets innodb_force_recovery={0} - the server runs read-only/limited" -f $fr)
        Add-Issue $msg
        $script:ConfigProblems['force_recovery'] = $msg
        [void]$script:IniIssues.Add([pscustomobject]@{ Kind = 'ForceRecovery'; Detail = $fr; Path = $script:MyIni })
    }

    # InnoDB log files must match innodb_log_file_size or the server refuses to start.
    $logSize = ConvertTo-Bytes (Get-IniValue $entries 'innodb_log_file_size' 'mysqld')
    $groups  = Get-IniValue $entries 'innodb_log_files_in_group' 'mysqld'
    if (-not $groups -or $groups -notmatch '^\d+$') { $groups = 2 }
    if ($logSize -and $logSize -gt 0) {
        $actual = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt [int]$groups; $i++) {
            $f = Join-Path $script:DataDir ("ib_logfile{0}" -f $i)
            if (Test-Path -LiteralPath $f) {
                [void]$actual.Add([pscustomobject]@{ Path = $f; Size = (Get-Item -LiteralPath $f).Length })
            }
        }
        if ($actual.Count -gt 0) {
            $bad = @($actual | Where-Object { $_.Size -ne $logSize })
            if ($bad.Count -gt 0) {
                $script:InnoLogMismatch = [pscustomobject]@{
                    Expected = $logSize
                    Files    = @($bad)
                    All      = @($actual)
                }
                Add-Issue ("InnoDB log size mismatch: {0} is {1:N0} bytes but innodb_log_file_size={2:N0} - MySQL will not start" -f `
                    (Split-Path -Leaf $bad[0].Path), $bad[0].Size, $logSize)
                $script:ConfigProblems['log_mismatch'] = 'InnoDB log file size does not match innodb_log_file_size'
            } else {
                Write-Log ("InnoDB log files match innodb_log_file_size ({0:N0} bytes x{1})" -f $logSize, $actual.Count) 'DEBUG'
            }
        }
    }

    # Binary log index that lists files which no longer exist.
    $logBin = Get-IniValue $entries 'log-bin' 'mysqld'
    if (-not $logBin) { $logBin = Get-IniValue $entries 'log_bin' 'mysqld' }
    $indexPath = Join-Path $script:DataDir 'mysql-bin.index'
    if ($logBin) {
        $base = [System.IO.Path]::GetFileName($logBin.Replace('\', '/'))
        if (-not $base -or $base -in @('1', 'ON')) { $base = 'mysql-bin' }
        $indexPath = Join-Path $script:DataDir ($base + '.index')
    }
    if (Test-Path -LiteralPath $indexPath) {
        $refs = @(Get-Content -LiteralPath $indexPath -ErrorAction SilentlyContinue | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $missing = New-Object System.Collections.ArrayList
        $existing = New-Object System.Collections.ArrayList
        foreach ($r in $refs) {
            $name = ($r -replace '^\.?[\\/]', '')
            $full = Join-Path $script:DataDir ($name -replace '/', '\')
            if (Test-Path -LiteralPath $full) { [void]$existing.Add($r) } else { [void]$missing.Add($r) }
        }
        if ($missing.Count -gt 0) {
            $script:BinlogIndex = [pscustomobject]@{
                Path     = $indexPath
                Missing  = @($missing)
                Existing = @($existing)
            }
            Add-Issue ("{0} lists {1} binary log file(s) that do not exist - MySQL fails with 'Could not find first log file name in binary log index file'" -f `
                (Split-Path -Leaf $indexPath), $missing.Count)
            $script:ConfigProblems['binlog_index'] = 'Binary log index references missing files'
        }
    }

    # auto.cnf must contain a UUID; a cloned/empty file breaks replication.
    $autoCnf = Join-Path $script:DataDir 'auto.cnf'
    if (Test-Path -LiteralPath $autoCnf) {
        $txt = Get-Content -LiteralPath $autoCnf -Raw -ErrorAction SilentlyContinue
        if (-not $txt -or $txt -notmatch 'server-uuid\s*=\s*[0-9a-fA-F-]{36}') {
            Add-Warning 'auto.cnf is empty or invalid (cloned server UUID)'
            [void]$script:IniIssues.Add([pscustomobject]@{ Kind = 'AutoCnf'; Detail = $autoCnf; Path = $autoCnf })
        }
    }

    # Error-log evidence for things the config alone cannot prove.
    if (-not $script:InnoLogMismatch -and $script:RecentLog -match 'log file .{0,4}ib_logfile\d is of different size') {
        Add-Issue 'Error log confirms an InnoDB log file size mismatch'
    }
    if (-not $script:BinlogIndex -and $script:RecentLog -match 'Could not find first log file name in binary log index file') {
        Add-Issue 'Error log shows a corrupt binary log index'
    }
    if ($script:RecentLog -match 'Cannot allocate memory for the buffer pool|Cannot allocate memory for the InnoDB buffer pool') {
        Add-Warning 'innodb_buffer_pool_size is larger than the available memory'
    }
    if ($script:RecentLog -match 'InnoDB: Database page corruption|InnoDB: Failed to find tablespace') {
        Add-Issue 'InnoDB reports page corruption - try -Fix -DeepRecovery'
    }
    if ($script:RecentLog -match "Too many connections") {
        Add-Warning 'The error log contains "Too many connections" - max_connections is too low for the load'
    }
    if ($script:RecentLog -match "Can.t create/write to file") {
        Add-Warning 'The error log shows temporary file failures - check tmpdir and disk space'
    }

    # A second XAMPP install is the usual reason edits land in the wrong place.
    $installs = @(Get-XamppInstalls)
    if ($installs.Count -gt 1) {
        Write-Log ("XAMPP installations found: {0}" -f ($installs -join '; ')) 'INFO'
        if ($ServerRunning -and $script:PortOwner -and $script:PortOwner.Path) {
            $ownerDir = $script:PortOwner.Path
            if (-not $ownerDir.ToLowerInvariant().StartsWith($XamppDir.ToLowerInvariant())) {
                Add-Issue ("Port {0} is served by mysqld from another installation: {1}" -f $Port, $ownerDir)
            }
        }
    }
}

function Repair-ConfigFindings {
    param([bool]$ServerRunning)
    $items = @($script:IniIssues)
    if ($items.Count -eq 0) { return }

    $dir = Join-Path $script:BackupRoot ("config_{0}" -f $script:Stamp)
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    if (Test-Path -LiteralPath $script:MyIni) { Copy-Item -LiteralPath $script:MyIni -Destination (Join-Path $dir 'my.ini') -Force }
    $script:ConfigBackupDir = $dir
    Write-Log "Config files backed up to $dir" 'INFO'

    $changes = 0

    if ($items | Where-Object { $_.Kind -eq 'Bom' }) {
        $bytes = [System.IO.File]::ReadAllBytes($script:MyIni)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            [System.IO.File]::WriteAllBytes($script:MyIni, $bytes[3..($bytes.Length - 1)])
            Write-Log 'Removed UTF-8 BOM from my.ini' 'OK'
            Remove-WarningsLike 'UTF-8 BOM'
            $changes++
        }
    }

    foreach ($f in @($items | Where-Object { $_.Kind -eq 'Mkdir' })) {
        New-Item -ItemType Directory -Force -Path $f.Path | Out-Null
        Write-Log "Created missing directory $($f.Path)" 'OK'
        [void]$script:ConfigProblems.Remove('tmpdir')
        $changes++
    }

    foreach ($f in @($items | Where-Object { $_.Kind -eq 'SkipNetworking' })) {
        $text = [System.IO.File]::ReadAllText($script:MyIni)
        $new = [regex]::Replace($text, '(?im)^(\s*)skip[-_]networking\s*(=.*)?$',
            '$1; disabled by mysql-health: skip-networking')
        if ($new -ne $text) {
            [System.IO.File]::WriteAllText($script:MyIni, $new)
            Write-Log 'Commented out skip-networking in my.ini (restart MySQL to apply)' 'OK'
            [void]$script:ConfigProblems.Remove('skip_networking')
            $changes++
        }
    }

    if ($script:ForceRecoveryLeftover -gt 0) {
        $text = [System.IO.File]::ReadAllText($script:MyIni)
        $new = [regex]::Replace($text, '(?im)^(\s*)innodb[-_]force[-_]recovery\s*=.*$',
            '$1; disabled by mysql-health: innodb_force_recovery')
        if ($new -ne $text) {
            [System.IO.File]::WriteAllText($script:MyIni, $new)
            Write-Log ("Commented out innodb_force_recovery={0} in my.ini (restart MySQL to apply)" -f $script:ForceRecoveryLeftover) 'OK'
            [void]$script:ConfigProblems.Remove('force_recovery')
            $changes++
        }
    }

    if ($script:InnoLogMismatch) {
        if ($ServerRunning) {
            Add-Warning 'InnoDB log size mismatch needs MySQL stopped - stop it and re-run -Fix'
        } else {
            $ibDir = Join-Path $script:BackupRoot ("iblogs_{0}" -f $script:Stamp)
            New-Item -ItemType Directory -Force -Path $ibDir | Out-Null
            $allMoved = $true
            foreach ($f in @($script:InnoLogMismatch.All)) {
                try {
                    Move-Item -LiteralPath $f.Path -Destination $ibDir -Force -ErrorAction Stop
                    Write-Log ("Moved {0} aside (will be recreated at the configured size)" -f (Split-Path -Leaf $f.Path)) 'OK'
                    $changes++
                } catch {
                    $allMoved = $false
                    Add-Issue "Could not move $($f.Path): $($_.Exception.Message)"
                }
            }
            if ($allMoved) { [void]$script:ConfigProblems.Remove('log_mismatch') }
        }
    }

    if ($script:BinlogIndex) {
        if ($ServerRunning) {
            Add-Warning 'Binary log index repair needs MySQL stopped - stop it and re-run -Fix'
        } else {
            $idxDir = Join-Path $script:BackupRoot ("binlog-index_{0}" -f $script:Stamp)
            New-Item -ItemType Directory -Force -Path $idxDir | Out-Null
            Copy-Item -LiteralPath $script:BinlogIndex.Path -Destination $idxDir -Force
            if (@($script:BinlogIndex.Existing).Count -gt 0) {
                Set-Content -LiteralPath $script:BinlogIndex.Path -Value @($script:BinlogIndex.Existing) -Encoding ASCII
            } else {
                Remove-Item -LiteralPath $script:BinlogIndex.Path -Force
            }
            Write-Log ("Rewrote {0} without {1} missing entr(ies)" -f `
                (Split-Path -Leaf $script:BinlogIndex.Path), @($script:BinlogIndex.Missing).Count) 'OK'
            [void]$script:ConfigProblems.Remove('binlog_index')
            $changes++
        }
    }

    foreach ($f in @($items | Where-Object { $_.Kind -eq 'AutoCnf' })) {
        if ($ServerRunning) {
            Add-Warning 'auto.cnf repair needs MySQL stopped - stop it and re-run -Fix'
            continue
        }
        $autoDir = Join-Path $script:BackupRoot ("auto-cnf_{0}" -f $script:Stamp)
        New-Item -ItemType Directory -Force -Path $autoDir | Out-Null
        Move-Item -LiteralPath $f.Path -Destination $autoDir -Force
        Write-Log 'Moved invalid auto.cnf aside; MySQL will generate a new server UUID' 'OK'
        Remove-WarningsLike 'auto\.cnf is empty or invalid'
        $changes++
    }

    if ($changes -gt 0) { Add-Fixed ("Applied {0} configuration fix(es)" -f $changes) }
}

# ------------------------------------------------------- inno (offline) -----
function Invoke-InnoChecksumScan {
    if (-not (Test-Path -LiteralPath $script:InnoCheck)) { return }
    $files = New-Object System.Collections.ArrayList
    $ib = Join-Path $script:DataDir 'ibdata1'
    if (Test-Path -LiteralPath $ib) { [void]$files.Add((Get-Item -LiteralPath $ib)) }
    foreach ($f in @(Get-ChildItem -LiteralPath $script:DataDir -Recurse -File -Filter *.ibd -ErrorAction SilentlyContinue |
                     Sort-Object Length -Descending | Select-Object -First $MaxCheckFiles)) {
        [void]$files.Add($f)
    }
    if ($files.Count -eq 0) { return }
    Write-Log ("Verifying InnoDB page checksums on {0} file(s) (this can take a while)..." -f $files.Count) 'STEP'
    $bad = New-Object System.Collections.ArrayList
    foreach ($f in $files) {
        $r = Invoke-Native $script:InnoCheck @($f.FullName)
        $text = ($r.Output -join "`n")
        if ($text -match 'being used by another process') { continue }
        if ($r.ExitCode -ne 0 -or $text -match 'invalid|corrupt|checksum mismatch|Fail') {
            [void]$bad.Add([pscustomobject]@{ File = $f.FullName.Substring($script:DataDir.Length).TrimStart('\'); Detail = (($r.Output | Select-Object -First 2) -join ' ') })
        }
    }
    if ($bad.Count -gt 0) {
        Add-Issue ("InnoDB checksum errors in {0} of {1} file(s): {2}" -f $bad.Count, $files.Count, (($bad | Select-Object -First 4 | ForEach-Object { $_.File }) -join ', '))
        Write-Log 'Run with -Fix -DeepRecovery to attempt a force-recovery salvage dump.' 'WARN'
    } else {
        Write-Log ("InnoDB page checksums OK on {0} file(s)" -f $files.Count) 'OK'
    }
}

# ------------------------------------------------------ orphan tablespaces --
function Invoke-OrphanTablespaceScan {
    $script:Orphans = @()
    $r = Invoke-MySql "SELECT LOWER(NAME) FROM information_schema.INNODB_SYS_TABLESPACES WHERE NAME NOT LIKE 'mysql/%'"
    if ($r.ExitCode -ne 0) { return }
    $known = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($l in @($r.Output)) { if ($l -and $l.Trim()) { [void]$known.Add($l.Trim()) } }
    $root = $script:DataDir.TrimEnd('\') + '\'
    $orphans = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath $script:DataDir -Recurse -File -Filter *.ibd -ErrorAction SilentlyContinue)) {
        $rel = $f.FullName.Substring($root.Length)
        if ($rel -match '^(mysql|performance_schema)\\') { continue }
        $name = ($rel -replace '\\', '/') -replace '\.ibd$', ''
        if (-not $known.Contains($name)) { [void]$orphans.Add($rel) }
    }
    $script:Orphans = @($orphans)
    if ($orphans.Count -gt 0) {
        Add-Warning ("{0} orphaned InnoDB tablespace file(s) left by failed DROP/IMPORT: {1}" -f `
            $orphans.Count, (($orphans | Select-Object -First 5) -join ', '))
    } else {
        Write-Log 'No orphaned InnoDB tablespace files.' 'DEBUG'
    }
}

# -------------------------------------------------------- auth / runtime ----
function Invoke-AuthChecks {
    $r = Invoke-MySql "SELECT user, host, plugin FROM mysql.user WHERE user NOT IN ('mariadb.sys')"
    if ($r.ExitCode -ne 0) { return }
    $odd = New-Object System.Collections.ArrayList
    foreach ($line in @($r.Output)) {
        $c = $line -split "`t"
        if ($c.Count -lt 3) { continue }
        if ($c[2] -and $c[2] -notin @('mysql_native_password')) {
            [void]$odd.Add(("{0}@{1} ({2})" -f $c[0], $c[1], $c[2]))
        }
    }
    if ($odd.Count -gt 0) {
        Add-Warning ("Account(s) using a non-native auth plugin may fail from PHP/phpMyAdmin: " + (($odd | Select-Object -First 4) -join ', '))
    }
}

function Invoke-RuntimeChecks {
    $r = Invoke-MySql "SHOW GLOBAL STATUS WHERE Variable_name IN ('Max_used_connections','Aborted_connects','Connection_errors_max_connections')"
    if ($r.ExitCode -ne 0) { return }
    $stats = @{}
    foreach ($line in @($r.Output)) {
        $c = $line -split "`t"
        if ($c.Count -ge 2) { $stats[$c[0]] = $c[1] }
    }
    $maxR = Invoke-MySql "SELECT @@max_connections"
    $max = 0
    if ($maxR.ExitCode -eq 0 -and $maxR.Output.Count -gt 0) { [void][int]::TryParse($maxR.Output[0].Trim(), [ref]$max) }
    $used = 0
    if ($stats.ContainsKey('Max_used_connections')) { [void][int]::TryParse($stats['Max_used_connections'], [ref]$used) }
    if ($max -gt 0 -and $used -ge [math]::Floor($max * 0.9)) {
        Add-Warning ("Peak connections {0}/{1} - consider raising max_connections" -f $used, $max)
    } else {
        Write-Log ("Peak connections since start: {0}/{1}" -f $used, $max) 'DEBUG'
    }
    $errs = 0
    if ($stats.ContainsKey('Connection_errors_max_connections')) { [void][int]::TryParse($stats['Connection_errors_max_connections'], [ref]$errs) }
    if ($errs -gt 0) { Add-Warning ("{0} connection(s) were refused because max_connections was reached" -f $errs) }
}

# ------------------------------------------------------------ crash trend ---
function Invoke-CrashTrendCheck {
    if (-not $script:RecentLog) { return }
    $dates = New-Object System.Collections.ArrayList
    foreach ($m in [regex]::Matches($script:RecentLog, '(?m)^(\d{4}-\d{2}-\d{2})\s+\d+:\d+:\d+\s+.*Starting crash recovery')) {
        try {
            $d = [datetime]::ParseExact($m.Groups[1].Value, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
            if ($d -ge (Get-Date).Date.AddDays(-7)) { [void]$dates.Add($d) }
        } catch { }
    }
    $uniq = @($dates | Sort-Object -Unique)
    if ($uniq.Count -ge 2) {
        Add-Warning ("{0} InnoDB crash recoveries in the last 7 days ({1}) - usually caused by closing MySQL or powering off without a clean shutdown" -f `
            $uniq.Count, (($uniq | ForEach-Object { $_.ToString('MM-dd') }) -join ', '))
    }
    try {
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 41, 6008; StartTime = (Get-Date).AddDays(-7) } -MaxEvents 10 -ErrorAction Stop)
        if ($ev.Count -gt 0) {
            Add-Warning ("Windows logged {0} unexpected shutdown/reboot event(s) in the last 7 days (Kernel-Power 41 / 6008)" -f $ev.Count)
        }
    } catch { }
}

# ---------------------------------------------------- apache / phpmyadmin ----
function Invoke-ApacheChecks {
    if ($NoApache) { Write-Log 'Apache checks skipped (-NoApache)' 'DEBUG'; return }
    if (-not (Test-Path -LiteralPath $script:HttpdExe)) {
        Write-Log 'Apache not found; skipping Apache/phpMyAdmin checks' 'DEBUG'
        return
    }
    Write-Log 'Checking Apache, PHP and phpMyAdmin...' 'STEP'

    $apacheRunning = @(Get-Process httpd -ErrorAction SilentlyContinue).Count -gt 0

    foreach ($p in @(80, 443)) {
        $o = Get-ListenerOwner -LocalPort $p
        if (-not $o) { continue }
        if ($o.Name -notmatch 'httpd|apache') {
            if (-not $apacheRunning) {
                Add-Issue ("Port {0} is held by {1} (PID {2}) while Apache is stopped" -f $p, $o.Name, $o.Pid)
            } else {
                Add-Warning ("Port {0} is held by {1} (PID {2}); Apache may be listening elsewhere" -f $p, $o.Name, $o.Pid)
            }
        }
    }
    foreach ($svcName in @('W3SVC', 'W3SVC-WP')) {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            Add-Warning ("IIS service {0} is running and commonly blocks Apache ports 80/443" -f $svcName)
        }
    }

    if (-not (Test-Path -LiteralPath $script:HttpdConf)) {
        Add-Issue "Apache config missing: $($script:HttpdConf)"
    } else {
        $r = Invoke-Native $script:HttpdExe @('-t', '-d', $script:ApacheDir, '-f', 'conf/httpd.conf')
        if ($r.ExitCode -ne 0) {
            $detail = (($r.Output | Where-Object { $_ -match 'error|Syntax' } | Select-Object -First 2) -join '; ')
            Add-Issue ("Apache config test failed: {0}" -f $detail)
        } else {
            Write-Log 'httpd -t: Syntax OK' 'OK'
        }

        # SSL checks only when httpd-ssl.conf is actually included.
        $httpdText = Get-Content -LiteralPath $script:HttpdConf -Raw -ErrorAction SilentlyContinue
        $sslConf = Join-Path $script:ApacheDir 'conf\extra\httpd-ssl.conf'
        if ($httpdText -match '(?m)^\s*Include\s+conf/extra/httpd-ssl\.conf' -and (Test-Path -LiteralPath $sslConf)) {
            $sslText = Get-Content -LiteralPath $sslConf -Raw
            foreach ($m in [regex]::Matches($sslText, '(?m)^\s*SSLCertificateFile\s+"?([^"\r\n]+)"?')) {
                $path = $m.Groups[1].Value.Trim()
                if ($path -notmatch '^[A-Za-z]:|^\\\\') { $path = Join-Path $script:ApacheDir $path }
                if (-not (Test-Path -LiteralPath $path)) {
                    Add-Issue "Apache SSL certificate not found: $path"
                    continue
                }
                try {
                    $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $path
                    $days = [int]($cert.NotAfter - (Get-Date)).TotalDays
                    if ($days -lt 0) {
                        Add-Warning ("Apache SSL certificate expired {0:yyyy-MM-dd}: {1}" -f $cert.NotAfter, $path)
                    } elseif ($days -lt 30) {
                        Add-Warning ("Apache SSL certificate expires in {0} day(s): {1}" -f $days, $path)
                    }
                } catch {
                    Add-Warning "Could not read Apache SSL certificate $path"
                }
            }
            foreach ($m in [regex]::Matches($sslText, '(?m)^\s*SSLCertificateKeyFile\s+"?([^"\r\n]+)"?')) {
                $path = $m.Groups[1].Value.Trim()
                if ($path -notmatch '^[A-Za-z]:|^\\\\') { $path = Join-Path $script:ApacheDir $path }
                if (-not (Test-Path -LiteralPath $path)) { Add-Issue "Apache SSL key not found: $path" }
            }
        }

        if (-not $apacheRunning) {
            $errLog = Join-Path $script:ApacheDir 'logs\error.log'
            if (Test-Path -LiteralPath $errLog) {
                $tailLines = @(Get-Content -LiteralPath $errLog -Tail 40 -ErrorAction SilentlyContinue)
                $bind = @($tailLines | Where-Object { $_ -match 'Address already in use|could not bind|AH00072|AH00451' })
                if ($bind.Count -gt 0) { Add-Warning ("Apache log shows bind failures: {0}" -f $bind[-1].Trim()) }
            }
        }
    }

    # php.ini
    if (Test-Path -LiteralPath $script:PhpIni) {
        $phpLines = @(Get-Content -LiteralPath $script:PhpIni -ErrorAction SilentlyContinue)
        $extDirLine = @($phpLines | Where-Object { $_ -match '^\s*extension_dir\s*=' }) | Select-Object -Last 1
        if ($extDirLine) {
            $extDir = ($extDirLine -split '=', 2)[1].Trim().Trim('"')
            $extDir = [Environment]::ExpandEnvironmentVariables($extDir)
            if (-not (Test-Path -LiteralPath $extDir)) { Add-Issue "php.ini extension_dir does not exist: $extDir" }
        } else {
            Add-Warning 'php.ini has no extension_dir (PHP cannot load extensions)'
        }

        $enabled = New-Object System.Collections.ArrayList
        foreach ($l in $phpLines) {
            if ($l -match '^\s*extension\s*=\s*([^\s;]+)') {
                $n = $matches[1].ToLower() -replace '^php_', '' -replace '\.dll$', ''
                [void]$enabled.Add($n)
            }
        }
        foreach ($need in @('mysqli', 'pdo_mysql', 'openssl', 'curl', 'mbstring')) {
            if ($enabled -notcontains $need) {
                Add-Warning ("php.ini does not enable the '{0}' extension (many XAMPP apps need it)" -f $need)
            }
        }

        $tzLine = @($phpLines | Where-Object { $_ -match '^\s*date\.timezone\s*=' }) | Select-Object -Last 1
        if (-not $tzLine -or (($tzLine -split '=', 2)[1].Trim().Trim('"')) -eq '') {
            Add-Warning 'php.ini does not set date.timezone (PHP emits warnings and time maths is wrong)'
        }
    } else {
        Write-Log 'php.ini not found; skipping PHP checks' 'DEBUG'
    }

    # phpMyAdmin
    $pmaCfg = Join-Path $script:PmaDir 'config.inc.php'
    if (Test-Path -LiteralPath $pmaCfg) {
        $cfgText = Get-Content -LiteralPath $pmaCfg -Raw
        if ($cfgText -match "blowfish_secret'\]\s*=\s*'([^']*)'") {
            $secret = $matches[1]
            if ($secret.Length -lt 32) {
                Add-Warning ("phpMyAdmin blowfish_secret is only {0} characters (32+ recommended)" -f $secret.Length)
            }
        } else {
            Add-Warning 'phpMyAdmin blowfish_secret is not set (cookie auth is insecure)'
        }
        if ($cfgText -match "TempDir'\]\s*=\s*'([^']*)'") {
            $tmp = $matches[1]
            if ($tmp -and -not (Test-Path -LiteralPath $tmp)) {
                Add-Issue "phpMyAdmin TempDir does not exist: $tmp"
            }
        }
    } elseif (Test-Path -LiteralPath $script:PmaDir) {
        Add-Warning 'phpMyAdmin folder exists but config.inc.php is missing'
    }

    # xampp-control.ini
    $ctl = Join-Path $XamppDir 'xampp-control.ini'
    if (Test-Path -LiteralPath $ctl) {
        $ctlText = Get-Content -LiteralPath $ctl -Raw -ErrorAction SilentlyContinue
        if (-not $ctlText -or $ctlText.Trim().Length -lt 20) {
            Add-Warning 'xampp-control.ini looks empty or corrupt (Control Panel settings lost)'
        }
    }

    # Stale Windows service pointing at a removed installation.
    try {
        foreach ($s in @(Get-CimInstance Win32_Service -ErrorAction Stop | Where-Object { $_.Name -match '^(mysql|mariadb)' })) {
            $exe = ''
            if ($s.PathName) {
                $exe = ($s.PathName -replace '^"', '')
                if ($exe -match '^([^\s"]+\.exe)') { $exe = $matches[1] }
            }
            if ($exe -and -not (Test-Path -LiteralPath $exe)) {
                Add-Warning ("Windows service '{0}' points at a missing binary - remove it with: sc delete {0}" -f $s.Name)
            } elseif ($s.State -eq 'Running' -and $exe -and -not $exe.ToLowerInvariant().StartsWith($XamppDir.ToLowerInvariant())) {
                Add-Warning ("Windows service '{0}' is running MySQL from {1}" -f $s.Name, $exe)
            }
        }
    } catch { }
}


function Invoke-MySqlCheck {
    $argv = @(Get-DbArgs) + @('--all-databases', '--check')
    return Invoke-Native $script:MySqlCheck $argv
}

function Get-CheckFailures {
    param($Result)
    $map = @{}
    $current = $null
    foreach ($line in $Result.Output) {
        if ($line -match '^\s*([A-Za-z0-9_$]+)\.([A-Za-z0-9_$]+)\s*$') {
            $current = "$($matches[1]).$($matches[2])"
            if (-not $map.ContainsKey($current)) { $map[$current] = New-Object System.Collections.ArrayList }
            continue
        }
        if ($line -match 'error\s*:\s*(.+)$' -and $current) {
            [void]$map[$current].Add($matches[1].Trim())
        }
    }
    $fail = @{}
    foreach ($k in @($map.Keys)) {
        if ($map[$k].Count -gt 0) { $fail[$k] = @($map[$k]) }
    }
    return $fail
}

function Get-TableEngine {
    param([string]$Db, [string]$Table)
    $q = "SELECT IFNULL(ENGINE,'') FROM information_schema.TABLES WHERE TABLE_SCHEMA='{0}' AND TABLE_NAME='{1}'" -f `
        $Db.Replace("'", "''"), $Table.Replace("'", "''")
    $r = Invoke-MySql $q
    if ($r.ExitCode -eq 0 -and $r.Output.Count -gt 0) { return $r.Output[0].Trim() }
    return ''
}

function Repair-GtidSlavePos {
    $q = @'
DROP TABLE IF EXISTS mysql.gtid_slave_pos;
CREATE TABLE mysql.gtid_slave_pos (
  domain_id INT UNSIGNED NOT NULL,
  sub_id BIGINT UNSIGNED NOT NULL,
  server_id INT UNSIGNED NOT NULL,
  seq_no BIGINT UNSIGNED NOT NULL,
  PRIMARY KEY (domain_id, sub_id)
) ENGINE=InnoDB DEFAULT CHARSET=latin1;
'@
    $r = Invoke-MySql $q
    if ($r.ExitCode -eq 0) { return $true }
    Write-Log ("gtid_slave_pos rebuild failed: {0}" -f (($r.Output | Select-Object -First 2) -join ' ')) 'WARN'
    return $false
}

function Repair-TableOnline {
    param([string]$Db, [string]$Table)

    $name = "$Db.$Table"
    if ($name -eq 'mysql.gtid_slave_pos') {
        if (Repair-GtidSlavePos) { Add-Fixed "Rebuilt corrupted $name"; return $true }
        Add-Issue "Could not rebuild $name"
        return $false
    }

    $engine = Get-TableEngine $Db $Table
    if (-not $engine) {
        Add-Warning "Skipping $name (not a base table / engine unknown)"
        return $false
    }

    # 1) REPAIR TABLE works for Aria / MyISAM corruption.
    if ($engine -in @('Aria', 'MyISAM')) {
        $r = Invoke-MySql ('REPAIR TABLE `{0}`.`{1}`' -f $Db, $Table)
        if ($r.ExitCode -eq 0 -and (($r.Output -join "`n") -match 'status\s+OK')) {
            Add-Fixed "Repaired $name ($engine)"
            return $true
        }
    }

    # 2) Rebuild through the server. Fixes "from another system" IDs and
    #    corruption the REPAIR path cannot handle.
    $alter = 'ALTER TABLE `{0}`.`{1}` ENGINE={2}' -f $Db, $Table, $engine
    $r = Invoke-MySql $alter
    if ($r.ExitCode -ne 0 -and (($r.Output -join "`n") -match 'Invalid default value')) {
        Write-Log "  retrying $name with relaxed sql_mode" 'DEBUG'
        $r = Invoke-MySql ("SET SESSION sql_mode=''; " + $alter)
    }
    if ($r.ExitCode -ne 0 -and $engine -eq 'InnoDB') {
        $r = Invoke-MySql ('ALTER TABLE `{0}`.`{1}` FORCE' -f $Db, $Table)
    }
    if ($r.ExitCode -ne 0) {
        Add-Issue ("Could not rebuild {0}: {1}" -f $name, (($r.Output | Select-Object -First 2) -join ' '))
        return $false
    }

    $chk = Invoke-MySql ('CHECK TABLE `{0}`.`{1}`' -f $Db, $Table)
    if (($chk.Output -join "`n") -match 'status\s+OK') {
        Add-Fixed "Rebuilt $name ($engine)"
        return $true
    }
    Add-Issue "Table $name still reports errors after rebuild"
    return $false
}

function Get-SlaveMasterHost {
    $argv = @(Get-DbArgs) + @('--batch', '--execute=SHOW SLAVE STATUS')
    $r = Invoke-Native $script:MySqlExe $argv
    if ($r.ExitCode -ne 0 -or $r.Output.Count -lt 2) { return $null }
    $headers = $r.Output[0] -split "`t"
    $values  = $r.Output[1] -split "`t"
    $i = [array]::IndexOf($headers, 'Master_Host')
    if ($i -lt 0 -or $i -ge $values.Count) { return $null }
    return $values[$i]
}

function Test-ReplicationBroken {
    $mh = Get-SlaveMasterHost
    if ($null -eq $mh) { return $false }
    if ($mh -eq '' -or $mh -match 'Version:|ready for connections|mariadb\.org') { return $true }
    return $false
}

function Reset-BrokenReplication {
    $r = Invoke-MySql "STOP SLAVE; RESET SLAVE ALL;"
    if ($r.ExitCode -eq 0) { Add-Fixed 'Broken replication configuration reset' }
    else { Add-Warning (("Could not reset replication: " + (($r.Output | Select-Object -First 2) -join ' '))) }
}

function Get-JunkReplicationFiles {
    Get-ChildItem -LiteralPath $script:DataDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^(master-|relay-log-|mysql-relay-bin-)' -and $_.Name -match '@00' }
}

function Remove-JunkReplicationFiles {
    $removed = 0
    $skipped = 0
    foreach ($f in @(Get-JunkReplicationFiles)) {
        try {
            [System.IO.File]::Delete((Resolve-LongPath $f.FullName))
            $removed++
        } catch {
            $skipped++
        }
    }
    if ($removed -gt 0) { Add-Fixed "Removed $removed junk replication file(s)" }
    if ($skipped -gt 0) { Add-Warning "$skipped junk replication file(s) could not be removed (in use?)" }
    return $removed
}

# ---------------------------------------------------------------- main -----
Write-Host ''
Write-Log '============================================================' 'STEP'
Write-Log ' XAMPP MySQL health check / repair' 'STEP'
Write-Log '============================================================' 'STEP'

try {
    if (-not (Test-Path -LiteralPath $script:LogDir)) {
        New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    }
    Get-ChildItem -LiteralPath $script:LogDir -File -Filter 'mysql-health-*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$LogRetentionDays) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
    $script:LogFile = Join-Path $script:LogDir ("mysql-health-{0}.log" -f $script:Stamp)
    Set-Content -LiteralPath $script:LogFile -Value '' -Encoding UTF8
} catch {
    Write-Host "WARNING: could not initialise log file: $($_.Exception.Message)" -ForegroundColor Yellow
}

Write-Log ("Mode: {0}" -f $(if ($Fix) { 'CHECK + FIX' } else { 'CHECK ONLY (use -Fix to repair)' })) 'INFO'
Write-Log ("XAMPP: {0}   Data: {1}" -f $XamppDir, $script:DataDir) 'INFO'
Write-Log ("Config: {0}" -f $script:MyIni) 'INFO'

# --- preflight -------------------------------------------------------------
foreach ($p in @($script:MySqlExe, $script:MySqlAdmin, $script:MySqlCheck,
                 $script:MySqlDump, $script:MySqldExe, $script:AriaChkExe, $script:MyIni, $script:DataDir)) {
    if (-not (Test-Path -LiteralPath $p)) {
        Add-Issue "Missing required path: $p"
        $script:Fatal = $true
    }
}
if ($script:Fatal) {
    Write-Log 'Cannot continue: XAMPP paths are incomplete.' 'ERROR'
    if ($Wait) { Read-Host 'Press Enter to close' | Out-Null }
    exit 3
}

try {
    $drive = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($script:DataDir))
    $freeGB = [math]::Round($drive.AvailableFreeSpace / 1GB, 2)
    if ($freeGB -lt 2) { Add-Warning "Low disk space on $($drive.Name): $freeGB GB free" }
    else { Write-Log "Free disk space: $freeGB GB" 'INFO' }
} catch { }

# --- state -----------------------------------------------------------------
$portOwner     = Get-PortOwner
$script:PortOwner = $portOwner
$alive         = Test-ServerAlive
$portBlocked   = ($null -ne $portOwner) -and (-not $alive)
$recentLog     = Get-RecentErrorLog
$script:RecentLog = $recentLog
$tail          = (($recentLog -split "`n") | Select-Object -Last 150) -join "`n"
$iReady  = $tail.LastIndexOf('ready for connections')
$iAria   = $tail.LastIndexOf('Aria recovery failed')
$iPlugin = $tail.LastIndexOf('Could not open mysql.plugin table')
$ariaEvidence = (-not $alive) -and ((($iAria -gt $iReady) -and $iAria -ge 0) -or (($iPlugin -gt $iReady) -and $iPlugin -ge 0))

Write-Log ("MySQL service: {0}" -f $(if ($alive) { 'RUNNING' } else { 'not running' })) 'INFO'
if ($portOwner) {
    Write-Log ("Port {0} owner: {1} (PID {2})" -f $Port, $portOwner.Name, $portOwner.Pid) 'INFO'
    if ($portOwner.Path) { Write-Log ("  executable: {0}" -f $portOwner.Path) 'INFO' }
    if ($portBlocked) {
        Add-Issue ("Port {0} is held by {1} (PID {2}), not mysqld. Stop that process or change the port." -f $Port, $portOwner.Name, $portOwner.Pid)
    }
}

# --- always-on checks ------------------------------------------------------
Invoke-CrashTrendCheck
Invoke-ConfigChecks -ServerRunning $alive
Invoke-ApacheChecks

# MySQL listening but refusing our account = changed root password.
if (-not $alive -and $portOwner -and $portOwner.Name -match 'mysqld') {
    $probe = Invoke-MySql 'SELECT 1'
    if (($probe.Output -join "`n") -match 'Access denied') {
        $script:RootDenied = $true
        Add-Issue ("MySQL is running but user '{0}' is denied access (password changed?)" -f $DbUser)
        Write-Log 'Use -Fix -ResetRootPassword to reset the local root password.' 'WARN'
    }
}

$badAria       = New-Object System.Collections.ArrayList
$badMyIsam     = New-Object System.Collections.ArrayList
$failures      = @{}
$finalFailures = @{}
$replBroken    = $false

if ($alive) {
    # --- online checks ------------------------------------------------------
    Write-Log 'Checking every table (mysqlcheck --all-databases --check)...' 'STEP'
    $checkResult = Invoke-MySqlCheck
    $failures = Get-CheckFailures $checkResult
    foreach ($name in @($failures.Keys | Sort-Object)) {
        Add-Issue ("Table {0}: {1}" -f $name, ($failures[$name] -join '; '))
    }
    $replBroken = Test-ReplicationBroken
    if ($replBroken) {
        Add-Issue ("Broken replication configuration (Master_Host='{0}')" -f (Get-SlaveMasterHost))
    }
    $junk = @(Get-JunkReplicationFiles)
    if ($junk.Count -gt 0) { Add-Warning ("$($junk.Count) junk replication file(s) present in the data directory") }
    Invoke-OrphanTablespaceScan
    Invoke-AuthChecks
    Invoke-RuntimeChecks
} else {
    # --- offline checks -----------------------------------------------------
    if ($ariaEvidence) {
        Add-Issue 'Last start failed with an Aria recovery / mysql.plugin error'
    }
    $badAria = Invoke-OfflineAriaScan
    foreach ($b in @($badAria)) {
        Add-Issue ("Aria table {0}: {1}" -f $b.Table, $b.Detail)
    }
    $badMyIsam = Invoke-OfflineMyIsamScan
    foreach ($b in @($badMyIsam)) {
        Add-Issue ("MyISAM table {0}: {1}" -f $b.Table, $b.Detail)
    }
    $junk = @(Get-JunkReplicationFiles)
    if ($junk.Count -gt 0) { Add-Warning ("$($junk.Count) junk replication file(s) present in the data directory") }
    $stalePid = Join-Path $script:DataDir 'mysql.pid'
    if (Test-Path -LiteralPath $stalePid) { Add-Warning 'Stale mysql.pid file present' }
    if ($DeepRecovery) { Invoke-InnoChecksumScan }
}

# --- report only -----------------------------------------------------------
if (-not $Fix) {
    Write-Log '------------------------------------------------------------' 'STEP'
    Write-Log ("Findings: {0} problem(s), {1} warning(s)" -f $script:Issues.Count, $script:Warnings.Count) 'STEP'
    if ($script:Issues.Count -eq 0) {
        Write-Log 'No problems found.' 'OK'
    } else {
        Write-Log 'Run again with -Fix to repair these problems.' 'WARN'
    }
    Write-Log ("Log file: {0}" -f $script:LogFile) 'INFO'
    if ($Wait) { Read-Host 'Press Enter to close' | Out-Null }
    if ($script:Issues.Count -eq 0) { exit 0 } else { exit 2 }
}

# --- FIX: offline phase ----------------------------------------------------
$backupDir = $null

# Optionally stop a mysqld from another installation that owns the port.
if ($portBlocked -and $StopForeignMysqld -and $portOwner -and $portOwner.Name -match 'mysqld') {
    Write-Log ("Stopping foreign mysqld PID {0} ({1})" -f $portOwner.Pid, $portOwner.Path) 'STEP'
    $ownerAdmin = $null
    if ($portOwner.Path) {
        $cand = Join-Path (Split-Path -Parent $portOwner.Path) 'mysqladmin.exe'
        if (Test-Path -LiteralPath $cand) { $ownerAdmin = $cand }
    }
    if ($ownerAdmin) {
        [void](Invoke-Native $ownerAdmin @('--user=root', 'shutdown'))
        Start-Sleep -Seconds 5
    }
    if (Get-Process -Id $portOwner.Pid -ErrorAction SilentlyContinue) {
        Stop-Process -Id $portOwner.Pid -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }
    if (-not (Get-Process -Id $portOwner.Pid -ErrorAction SilentlyContinue)) {
        Add-Fixed "Stopped another mysqld that held port $Port"
        $portOwner = $null
        $portBlocked = $false
    } else {
        Add-Issue "Could not stop the process holding port $Port"
    }
}

if (-not $alive) {
    $needOffline = (@($badAria).Count -gt 0) -or (@($badMyIsam).Count -gt 0) -or
                   $ariaEvidence -or ($null -ne $script:InnoLogMismatch) -or ($null -ne $script:BinlogIndex)

    if ($portBlocked) {
        Add-Issue 'Repairs and restart skipped because the MySQL port is blocked.'
    } elseif ($needOffline) {
        Write-Log 'Problems that need the server stopped were found.' 'STEP'

        if (-not $NoBackup) {
            $backupDir = Backup-DataDirectory
        } else {
            Add-Warning 'No backup requested (-NoBackup); continuing anyway'
        }

        # Aria log checkpoint corruption: quarantine the logs so Aria can start.
        if ($ariaEvidence) {
            $qdir = Join-Path $script:BackupRoot ("aria-logs_{0}" -f $script:Stamp)
            New-Item -ItemType Directory -Force -Path $qdir | Out-Null
            foreach ($f in @(Get-ChildItem -LiteralPath $script:DataDir -File -ErrorAction SilentlyContinue |
                             Where-Object { $_.Name -match '^aria_log\.' -or $_.Name -eq 'mysql.pid' })) {
                try {
                    Move-Item -LiteralPath $f.FullName -Destination (Join-Path $qdir $f.Name) -Force -ErrorAction Stop
                    Write-Log "Quarantined $($f.Name) -> $qdir" 'INFO'
                } catch {
                    Add-Warning "Could not quarantine $($f.Name): $($_.Exception.Message)"
                }
            }
            Write-Log 'Aria log files quarantined; new ones will be created on start.' 'OK'
        }

        # Repair corrupt Aria tables.
        foreach ($b in @($badAria)) {
            Write-Log ("Repairing {0} ..." -f $b.Table) 'STEP'
            $r = Invoke-AriaChk $b.Table -Repair
            if (Test-AriaCorrupt $r) {
                Add-Issue ("Still corrupt after repair: {0}" -f $b.Table)
            } else {
                Add-Fixed ("Repaired Aria table {0}" -f $b.Table)
            }
        }

        # Repair corrupt MyISAM tables.
        foreach ($b in @($badMyIsam)) {
            Write-Log ("Repairing MyISAM table {0} ..." -f $b.Table) 'STEP'
            $r = Invoke-MyIsamChk $b.Table -Repair
            $text = if ($r) { $r.Output -join "`n" } else { '' }
            if ($text -match 'is corrupted|error:') {
                Add-Issue ("Still corrupt after repair: {0}" -f $b.Table)
            } else {
                Add-Fixed ("Repaired MyISAM table {0}" -f $b.Table)
            }
        }

        [void](Remove-JunkReplicationFiles)
        $stalePid = Join-Path $script:DataDir 'mysql.pid'
        if (Test-Path -LiteralPath $stalePid) {
            try { Remove-Item -LiteralPath $stalePid -Force; Write-Log 'Removed stale mysql.pid' 'OK' } catch { }
        }
    } else {
        Write-Log 'No offline corruption found.' 'OK'
    }

    if (-not $portBlocked) {
        Repair-ConfigFindings -ServerRunning $false
    }

    # Guided root password reset (only when explicitly requested).
    if ($ResetRootPassword -and -not $portBlocked) {
        if (Reset-RootPassword) { $alive = $true }
    }

    # Bring the server back up (after repairs, or when asked to).
    if (-not $portBlocked -and -not (Test-ServerAlive)) {
        if ($needOffline -or $StartServer -or $Fix) {
            if (Start-MySqlServer) {
                Add-Fixed 'MySQL started'
                $alive = $true
            } else {
                Add-Issue 'MySQL did not start. Check mysql\data\mysql_error.log'
                if ($DeepRecovery) {
                    if (Invoke-DeepRecovery) {
                        Add-Warning 'A salvage dump was created; MySQL was left stopped on purpose.'
                    }
                }
                $alive = Test-ServerAlive
            }
        }
    }
} else {
    Repair-ConfigFindings -ServerRunning $true
}

# --- FIX: online phase -----------------------------------------------------
if ($alive) {
    Write-Log 'Re-checking tables with the server running...' 'STEP'
    $failures = Get-CheckFailures (Invoke-MySqlCheck)
    $replBroken = Test-ReplicationBroken

    if (Test-Path -LiteralPath (Join-Path $script:DataDir 'mysql.pid')) {
        Write-Log 'MySQL is running; mysql.pid is normal.' 'DEBUG'
    }

    if ($failures.Count -gt 0 -or $replBroken) {
        if (-not $NoBackup) {
            Backup-SystemTables
            $null = Backup-Logical -Label 'logical-prerepair'
        }

        # Prefer the official upgrade path for "from another system" tables;
        # only rebuild them by hand if mysql_upgrade cannot fix them.
        $sysTables = @($failures.Keys | Where-Object { $_ -like 'mysql.*' })
        if ($sysTables.Count -gt 0 -and (Test-Path -LiteralPath $script:UpgradeExe)) {
            Write-Log 'Trying mysql_upgrade before rebuilding system tables...' 'STEP'
            $up = Invoke-Native $script:UpgradeExe (@('--force') + @(Get-DbArgs))
            if ($up.ExitCode -eq 0) {
                Add-Fixed 'mysql_upgrade completed'
                $failures = Get-CheckFailures (Invoke-MySqlCheck)
            } else {
                Write-Log ('mysql_upgrade did not complete: ' + (($up.Output | Select-Object -Last 3) -join ' ')) 'WARN'
            }
        }

        if ($replBroken) { Reset-BrokenReplication }

        foreach ($name in @($failures.Keys | Sort-Object)) {
            $parts = $name.Split('.', 2)
            $db = $parts[0]; $tbl = $parts[1]
            Write-Log ("Repairing {0} ..." -f $name) 'STEP'
            [void](Repair-TableOnline -Db $db -Table $tbl)
        }

        [void](Remove-JunkReplicationFiles)
    }

    # Final verification.
    Write-Log 'Final verification...' 'STEP'
    $finalFailures = Get-CheckFailures (Invoke-MySqlCheck)
    foreach ($name in @($finalFailures.Keys)) { Add-Issue ("Table still failing: {0}" -f $name) }
    if (-not (Test-ReplicationBroken)) { $replBroken = $false }
} else {
    $finalFailures = @{}
}

# --- optional dump ---------------------------------------------------------
if ($Dump) {
    if (Test-ServerAlive) {
        $null = Backup-Logical -Label 'logical'
    } else {
        Add-Warning 'SQL dump skipped because MySQL is not running'
    }
}

# --- summary ---------------------------------------------------------------
Write-Log '============================================================' 'STEP'
$serverUp = Test-ServerAlive
$remainingCount = @($finalFailures.Keys).Count + $script:ConfigProblems.Count
if (-not $serverUp) { $remainingCount++ }
Write-Log ("RESULT: {0} fixed, {1} warning(s), {2} remaining" -f `
    $script:Fixed.Count, $script:Warnings.Count, $remainingCount) 'STEP'

if ($script:Fixed.Count -gt 0) {
    Write-Log 'Fixed:' 'OK'
    foreach ($f in $script:Fixed) { Write-Log "  - $f" 'OK' }
}
if ($script:Warnings.Count -gt 0) {
    Write-Log ("Warnings ({0}):" -f $script:Warnings.Count) 'WARN'
    foreach ($w in ($script:Warnings | Select-Object -First 12)) { Write-Log "  - $w" 'WARN' }
    if ($script:Warnings.Count -gt 12) { Write-Log ("  ... and {0} more (see the log file)" -f ($script:Warnings.Count - 12)) 'WARN' }
}
if ($remainingCount -gt 0) {
    Write-Log 'Remaining problems:' 'ERROR'
    if (-not $serverUp) { Write-Log '  - MySQL is not running' 'ERROR' }
    foreach ($p in @($script:ConfigProblems.Values | Sort-Object)) { Write-Log "  - $p" 'ERROR' }
    foreach ($name in @($finalFailures.Keys)) { Write-Log "  - Table still failing: $name" 'ERROR' }
} else {
    Write-Log 'All checks passed - MySQL is healthy.' 'OK'
}
if ($backupDir) { Write-Log "Pre-repair backup: $backupDir" 'INFO' }
Write-Log ("Log file: {0}" -f $script:LogFile) 'INFO'

if ($Wait) { Read-Host 'Press Enter to close' | Out-Null }

if ($remainingCount -gt 0) { exit 2 }
exit 0
