<#
.SYNOPSIS
    XAMPP MySQL / MariaDB health check and repair tool.

.DESCRIPTION
    Detects and (with -Fix) repairs the problems that stop XAMPP MySQL from
    starting, in particular:

      * Corrupt Aria tables and Aria log recovery failures
        ("Aria recovery failed", "Could not open mysql.plugin table")
      * mysql system tables reported as corrupted or "from another system"
      * A corrupted mysql.gtid_slave_pos
      * Junk replication files left by a broken CHANGE MASTER TO
      * Stale mysql.pid and a foreign process holding port 3306
      * General table corruption in application databases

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
    [int]$Port = 3306,
    [int]$LogRetentionDays = 30
)

# ---------------------------------------------------------------- paths ----
$script:Stamp       = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$script:MysqlDir    = Join-Path $XamppDir 'mysql'
$script:BinDir      = Join-Path $script:MysqlDir 'bin'
$script:DataDir     = Join-Path $script:MysqlDir 'data'
$script:MyIni       = Join-Path $script:BinDir 'my.ini'
$script:BackupRoot  = Join-Path $script:MysqlDir 'backup'
$script:LogDir      = Join-Path $script:BackupRoot 'health-logs'
$script:MySqlExe    = Join-Path $script:BinDir 'mysql.exe'
$script:MySqlAdmin  = Join-Path $script:BinDir 'mysqladmin.exe'
$script:MySqlCheck  = Join-Path $script:BinDir 'mysqlcheck.exe'
$script:MySqlDump   = Join-Path $script:BinDir 'mysqldump.exe'
$script:MySqldExe   = Join-Path $script:BinDir 'mysqld.exe'
$script:AriaChkExe  = Join-Path $script:BinDir 'aria_chk.exe'
$script:StartBat    = Join-Path $XamppDir 'mysql_start.bat'
$script:LogFile     = $null

$script:Issues   = New-Object System.Collections.ArrayList
$script:Warnings = New-Object System.Collections.ArrayList
$script:Fixed    = New-Object System.Collections.ArrayList
$script:Fatal    = $false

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

function Get-PortOwner {
    $c = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
         Select-Object -First 1
    if (-not $c) { return $null }
    $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
    return [pscustomobject]@{
        Pid  = $c.OwningProcess
        Name = if ($p) { $p.ProcessName } else { 'unknown' }
        Path = if ($p) { $p.Path } else { '' }
    }
}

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

# ----------------------------------------------------------- online checks -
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
$alive         = Test-ServerAlive
$portBlocked   = ($null -ne $portOwner) -and (-not $alive)
$recentLog     = Get-RecentErrorLog
$tail          = (($recentLog -split "`n") | Select-Object -Last 150) -join "`n"
$iReady  = $tail.LastIndexOf('ready for connections')
$iAria   = $tail.LastIndexOf('Aria recovery failed')
$iPlugin = $tail.LastIndexOf('Could not open mysql.plugin table')
$ariaEvidence = (-not $alive) -and ((($iAria -gt $iReady) -and $iAria -ge 0) -or (($iPlugin -gt $iReady) -and $iPlugin -ge 0))

Write-Log ("MySQL service: {0}" -f $(if ($alive) { 'RUNNING' } else { 'not running' })) 'INFO'
if ($portOwner) {
    Write-Log ("Port {0} owner: {1} (PID {2})" -f $Port, $portOwner.Name, $portOwner.Pid) 'INFO'
    if ($portBlocked) {
        Add-Issue ("Port {0} is held by {1} (PID {2}), not mysqld. Stop that process or change the port." -f $Port, $portOwner.Name, $portOwner.Pid)
    }
}

$badAria       = New-Object System.Collections.ArrayList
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
} else {
    # --- offline checks -----------------------------------------------------
    if ($ariaEvidence) {
        Add-Issue 'Last start failed with an Aria recovery / mysql.plugin error'
    }
    $badAria = Invoke-OfflineAriaScan
    foreach ($b in @($badAria)) {
        Add-Issue ("Aria table {0}: {1}" -f $b.Table, $b.Detail)
    }
    $junk = @(Get-JunkReplicationFiles)
    if ($junk.Count -gt 0) { Add-Warning ("$($junk.Count) junk replication file(s) present in the data directory") }
    $stalePid = Join-Path $script:DataDir 'mysql.pid'
    if (Test-Path -LiteralPath $stalePid) { Add-Warning 'Stale mysql.pid file present' }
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
if (-not $alive) {
    $needOffline = (@($badAria).Count -gt 0) -or $ariaEvidence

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

        [void](Remove-JunkReplicationFiles)
        $stalePid = Join-Path $script:DataDir 'mysql.pid'
        if (Test-Path -LiteralPath $stalePid) {
            try { Remove-Item -LiteralPath $stalePid -Force; Write-Log 'Removed stale mysql.pid' 'OK' } catch { }
        }
    } else {
        Write-Log 'No offline corruption found.' 'OK'
    }

    # Bring the server back up (after repairs, or when asked to).
    if (-not $portBlocked -and -not (Test-ServerAlive)) {
        if ($needOffline -or $StartServer -or $Fix) {
            if (Start-MySqlServer) {
                Add-Fixed 'MySQL started'
                $alive = $true
            } else {
                Add-Issue 'MySQL did not start. Check mysql\data\mysql_error.log'
            }
        }
    }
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
$remainingCount = @($finalFailures.Keys).Count
if (-not $serverUp) { $remainingCount++ }
Write-Log ("RESULT: {0} fixed, {1} warning(s), {2} remaining" -f `
    $script:Fixed.Count, $script:Warnings.Count, $remainingCount) 'STEP'

if ($script:Fixed.Count -gt 0) {
    Write-Log 'Fixed:' 'OK'
    foreach ($f in $script:Fixed) { Write-Log "  - $f" 'OK' }
}
if ($remainingCount -gt 0) {
    Write-Log 'Remaining problems:' 'ERROR'
    if (-not $serverUp) { Write-Log '  - MySQL is not running' 'ERROR' }
    foreach ($name in @($finalFailures.Keys)) { Write-Log "  - Table still failing: $name" 'ERROR' }
} else {
    Write-Log 'All checks passed - MySQL is healthy.' 'OK'
}
if ($backupDir) { Write-Log "Pre-repair backup: $backupDir" 'INFO' }
Write-Log ("Log file: {0}" -f $script:LogFile) 'INFO'

if ($Wait) { Read-Host 'Press Enter to close' | Out-Null }

if ($remainingCount -gt 0) { exit 2 }
exit 0
