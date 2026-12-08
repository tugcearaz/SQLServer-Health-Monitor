<#
    SQL Server Health Monitor - Windows Görev Zamanlayıcı kurulumu (SQL Server Express için)

    Express sürümünde SQL Server Agent olmadığından yedekleme, sağlık kontrolü, performans
    toplama ve bakım işleri Windows Görev Zamanlayıcı ile sqlcmd üzerinden çalıştırılır.
    Bu sunucu bir merkez sunucu tarafından izlenecekse (çoklu sunucu), veri toplama ve mail
    merkezde yapılır; burada sadece yerel işler çalışır.

    Kullanım (PowerShell'i yönetici olarak açın):
        .\setup_windows_tasks.ps1 -SqlInstance ".\SQLEXPRESS" -BackupRoot "D:\SQLBackups"

    Kaldırmak için:
        .\setup_windows_tasks.ps1 -Remove
#>

param(
    [string]$SqlInstance = ".\SQLEXPRESS",
    [string]$BackupRoot  = "D:\SQLBackups",
    [switch]$Remove
)

$ErrorActionPreference = "Stop"
$TaskFolder = "\DBAMonitor\"

if ($Remove) {
    Get-ScheduledTask -TaskPath $TaskFolder -ErrorAction SilentlyContinue |
        Unregister-ScheduledTask -Confirm:$false
    Write-Host "DBAMonitor görevleri kaldırıldı."
    return
}

$sqlcmd = (Get-Command sqlcmd.exe -ErrorAction SilentlyContinue).Source
if (-not $sqlcmd) {
    throw "sqlcmd bulunamadı. SQL Server Command Line Utilities kurulu olmalı."
}

$LogDir = Join-Path $BackupRoot "_logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

function New-DbaTask {
    param([string]$Name, [string]$Query, $Trigger)

    $log  = Join-Path $LogDir (($Name -replace ' ', '_') + ".log")
    # -E: Windows kimlik doğrulama, -b: hata olursa sıfırdan farklı çıkış kodu, -I: QUOTED_IDENTIFIER ON
    $arguments = "-S `"$SqlInstance`" -E -b -I -Q `"$Query`" -o `"$log`""
    $action = New-ScheduledTaskAction -Execute $sqlcmd -Argument $arguments
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 2)

    Register-ScheduledTask -TaskName $Name -TaskPath $TaskFolder -Action $action -Trigger $Trigger `
        -Settings $settings -RunLevel Highest -Force | Out-Null
    Write-Host "Oluşturuldu: $Name"
}

$every = {
    param([int]$Minutes)
    $t = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes $Minutes)
    return $t
}

New-DbaTask "Full Backup" `
    "EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType='FULL', @BackupRoot=N'$BackupRoot', @Verify=1" `
    (New-ScheduledTaskTrigger -Daily -At 01:00)

New-DbaTask "Diff Backup" `
    "EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType='DIFF', @BackupRoot=N'$BackupRoot'" `
    (New-ScheduledTaskTrigger -Daily -At 13:00)

New-DbaTask "Log Backup" `
    "EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType='LOG', @BackupRoot=N'$BackupRoot'" `
    (& $every 15)

New-DbaTask "Health Check" `
    "EXEC DBAMonitor.dbo.usp_RunHealthChecks @ReturnResults=0" `
    (& $every 10)

New-DbaTask "Collect Performance" `
    "EXEC DBAMonitor.dbo.usp_CollectPerformance" `
    (& $every 1)

New-DbaTask "Rollup Performance" `
    "EXEC DBAMonitor.dbo.usp_RollupPerformance" `
    (& $every 60)

New-DbaTask "Index Maintenance" `
    "EXEC DBAMonitor.dbo.usp_IndexMaintenance" `
    (New-ScheduledTaskTrigger -Weekly -DaysOfWeek Saturday -At 02:00)

New-DbaTask "Weekly CHECKDB" `
    "EXEC sp_MSforeachdb N'IF DB_ID(''?'') <> 2 AND DATABASEPROPERTYEX(''?'',''Status'')=''ONLINE'' DBCC CHECKDB([?]) WITH NO_INFOMSGS'" `
    (New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 03:00)

New-DbaTask "Purge History" `
    "EXEC DBAMonitor.dbo.usp_PurgeHistory" `
    (New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 04:00)

Write-Host ""
Write-Host "Tamamlandı. Görevler Görev Zamanlayıcı > DBAMonitor klasöründe. Çıktılar: $LogDir"
