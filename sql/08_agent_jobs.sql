/*
    SQL Server Health Monitor
    08 - SQL Server Agent job'ları (Developer / Standard / Enterprise)

    Express sürümünde SQL Agent yoktur; onun yerine scheduler\setup_windows_tasks.ps1 kullanılır.

    Job                                  Zamanlama            Ne yapar
      DBAMonitor - Full Backup           Her gün 01:00        Full yedek + RESTORE VERIFYONLY
      DBAMonitor - Diff Backup           Her gün 13:00        Differential yedek
      DBAMonitor - Log Backup            15 dakikada bir      Transaction log yedeği
      DBAMonitor - Health Check          10 dakikada bir      Sağlık kontrolü (+ merkezde: uzak sunuculardan
                                                              veri toplama ve alarm/mail)
      DBAMonitor - Collect Performance   Her dakika           CPU, bellek, bekleme, disk, sorgu metrikleri
      DBAMonitor - Rollup Performance    Saatte bir (:05)     Saatlik özetler
      DBAMonitor - Index Maintenance     Cumartesi 02:00      REBUILD / REORGANIZE
      DBAMonitor - Weekly CHECKDB        Pazar 03:00          Tutarlılık kontrolü
      DBAMonitor - Purge History         Pazar 04:00          Saklama süresi dolan kayıtları siler

    @BackupRoot : yedek klasörü
    @IsCentral  : 1 = merkez sunucu (diğer sunuculardan veri toplar, mail atar), 0 = izlenen sunucu
*/

USE msdb;
GO

DECLARE @BackupRoot NVARCHAR(260) = N'D:\SQLBackups';
DECLARE @IsCentral  BIT           = 1;
DECLARE @Owner      SYSNAME       = SUSER_SNAME(0x01);    -- sa

DECLARE @HealthCmd NVARCHAR(MAX) =
    N'EXEC DBAMonitor.dbo.usp_RunHealthChecks @ReturnResults = 0;'
  + CASE WHEN @IsCentral = 1
         THEN N' EXEC DBAMonitor.dbo.usp_CollectFromServers; EXEC DBAMonitor.dbo.usp_ProcessAlerts;'
         ELSE N'' END;

DECLARE @Jobs TABLE (
    JobName        SYSNAME,
    Command        NVARCHAR(MAX),
    FreqType       INT,   -- 4 = günlük, 8 = haftalık
    FreqInterval   INT,   -- haftalıkta gün: 1 = Pazar, 64 = Cumartesi
    SubdayType     INT,   -- 1 = belirli saatte, 4 = dakikada bir, 8 = saatte bir
    SubdayInterval INT,
    StartTime      INT    -- HHMMSS
);

INSERT INTO @Jobs VALUES
 (N'DBAMonitor - Full Backup',          N'EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType = ''FULL'', @BackupRoot = N''' + @BackupRoot + N''', @Verify = 1;', 4, 1, 1, 0,  10000),
 (N'DBAMonitor - Diff Backup',          N'EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType = ''DIFF'', @BackupRoot = N''' + @BackupRoot + N''';',              4, 1, 1, 0, 130000),
 (N'DBAMonitor - Log Backup',           N'EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType = ''LOG'',  @BackupRoot = N''' + @BackupRoot + N''';',              4, 1, 4, 15,     0),
 (N'DBAMonitor - Health Check',         @HealthCmd,                                                                                                               4, 1, 4, 10,     0),
 (N'DBAMonitor - Collect Performance',  N'EXEC DBAMonitor.dbo.usp_CollectPerformance;',                                                                           4, 1, 4, 1,      0),
 (N'DBAMonitor - Rollup Performance',   N'EXEC DBAMonitor.dbo.usp_RollupPerformance;',                                                                            4, 1, 8, 1,    500),
 (N'DBAMonitor - Index Maintenance',    N'EXEC DBAMonitor.dbo.usp_IndexMaintenance;',                                                                             8, 64, 1, 0, 20000),
 (N'DBAMonitor - Weekly CHECKDB',       N'EXEC sp_MSforeachdb N''IF DB_ID(''''?'''') <> 2 AND DATABASEPROPERTYEX(''''?'''', ''''Status'''') = ''''ONLINE'''' DBCC CHECKDB([?]) WITH NO_INFOMSGS;'';', 8, 1, 1, 0, 30000),
 (N'DBAMonitor - Purge History',        N'EXEC DBAMonitor.dbo.usp_PurgeHistory;',                                                                                 8, 1, 1, 0, 40000);

DECLARE @Name SYSNAME, @Cmd NVARCHAR(MAX), @FT INT, @FI INT, @ST INT, @SI INT, @Start INT;

DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT * FROM @Jobs;
OPEN c;
FETCH NEXT FROM c INTO @Name, @Cmd, @FT, @FI, @ST, @SI, @Start;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @Name)
        EXEC msdb.dbo.sp_delete_job @job_name = @Name;

    EXEC msdb.dbo.sp_add_job        @job_name = @Name, @owner_login_name = @Owner,
                                    @description = N'SQL Server Health Monitor';
    EXEC msdb.dbo.sp_add_jobstep    @job_name = @Name, @step_name = N'Run', @subsystem = N'TSQL',
                                    @database_name = N'master', @command = @Cmd;
    EXEC msdb.dbo.sp_add_jobschedule @job_name = @Name, @name = @Name, @enabled = 1,
                                    @freq_type = @FT, @freq_interval = @FI,
                                    @freq_subday_type = @ST, @freq_subday_interval = @SI,
                                    @freq_recurrence_factor = 1,
                                    @active_start_time = @Start;
    EXEC msdb.dbo.sp_add_jobserver  @job_name = @Name, @server_name = N'(local)';

    FETCH NEXT FROM c INTO @Name, @Cmd, @FT, @FI, @ST, @SI, @Start;
END
CLOSE c;
DEALLOCATE c;

SELECT j.name AS JobName, j.enabled, s.next_run_date, s.next_run_time
FROM   msdb.dbo.sysjobs AS j
LEFT JOIN msdb.dbo.sysjobschedules AS s ON s.job_id = j.job_id
WHERE  j.name LIKE N'DBAMonitor - %'
ORDER BY j.name;
GO
