/*
    SQL Server Health Monitor
    02 - dbo.usp_RunHealthChecks

    Sunucudaki tüm veritabanlarını kontrol eder, her bulguyu OK / WARNING / CRITICAL olarak
    dbo.HealthCheckResult tablosuna yazar. Eşik değerleri dbo.HealthThreshold tablosundan okunur.

    Kontroller
      DB_STATE          Veritabanı ONLINE değil mi? (SUSPECT, RECOVERY_PENDING, OFFLINE ...)
      FULL_BACKUP_AGE   Son full yedek ne kadar eski? Hiç yok mu?
      LOG_BACKUP_AGE    FULL modeldeki veritabanlarında son log yedeği ne kadar eski?
      LOG_CHAIN         Log zinciri kırık mı? (FULL modelde log zinciri başlamamış / LSN boşluğu)
      LOG_SPACE_USED    Transaction log doluluk yüzdesi
      DISK_FREE         Veri/log dosyalarının bulunduğu disklerde boş alan yüzdesi
      BLOCKING          Başka bir oturum tarafından bloklanan ve uzun süredir bekleyen oturumlar
      LONG_QUERY        Uzun süredir çalışan kullanıcı sorguları
      FAILED_JOBS       Son 24 saatte başarısız olan SQL Agent job'ları (Express'te atlanır)
      CHECKDB_AGE       Son başarılı DBCC CHECKDB tarihi

    Örnek
        EXEC dbo.usp_RunHealthChecks;
*/

USE DBAMonitor;
GO

CREATE OR ALTER PROCEDURE dbo.usp_RunHealthChecks
    @ReturnResults BIT = 1
AS
BEGIN
    SET NOCOUNT ON;

    CREATE TABLE #r (
        CheckName     VARCHAR(50)    NOT NULL,
        Severity      VARCHAR(10)    NOT NULL,
        DatabaseName  SYSNAME        NULL,
        MeasuredValue DECIMAL(18,2)  NULL,
        Message       NVARCHAR(1000) NOT NULL
    );

    /* Eşikler */
    DECLARE @FullW DECIMAL(12,2), @FullC DECIMAL(12,2), @LogW DECIMAL(12,2), @LogC DECIMAL(12,2),
            @SpaceW DECIMAL(12,2), @SpaceC DECIMAL(12,2), @DiskW DECIMAL(12,2), @DiskC DECIMAL(12,2),
            @BlockW DECIMAL(12,2), @BlockC DECIMAL(12,2), @QueryW DECIMAL(12,2), @QueryC DECIMAL(12,2),
            @DbccW DECIMAL(12,2), @DbccC DECIMAL(12,2), @JobW DECIMAL(12,2), @JobC DECIMAL(12,2);

    SELECT
        @FullW  = MAX(CASE CheckName WHEN 'FULL_BACKUP_AGE' THEN WarningValue  END),
        @FullC  = MAX(CASE CheckName WHEN 'FULL_BACKUP_AGE' THEN CriticalValue END),
        @LogW   = MAX(CASE CheckName WHEN 'LOG_BACKUP_AGE'  THEN WarningValue  END),
        @LogC   = MAX(CASE CheckName WHEN 'LOG_BACKUP_AGE'  THEN CriticalValue END),
        @SpaceW = MAX(CASE CheckName WHEN 'LOG_SPACE_USED'  THEN WarningValue  END),
        @SpaceC = MAX(CASE CheckName WHEN 'LOG_SPACE_USED'  THEN CriticalValue END),
        @DiskW  = MAX(CASE CheckName WHEN 'DISK_FREE'       THEN WarningValue  END),
        @DiskC  = MAX(CASE CheckName WHEN 'DISK_FREE'       THEN CriticalValue END),
        @BlockW = MAX(CASE CheckName WHEN 'BLOCKING'        THEN WarningValue  END),
        @BlockC = MAX(CASE CheckName WHEN 'BLOCKING'        THEN CriticalValue END),
        @QueryW = MAX(CASE CheckName WHEN 'LONG_QUERY'      THEN WarningValue  END),
        @QueryC = MAX(CASE CheckName WHEN 'LONG_QUERY'      THEN CriticalValue END),
        @DbccW  = MAX(CASE CheckName WHEN 'CHECKDB_AGE'     THEN WarningValue  END),
        @DbccC  = MAX(CASE CheckName WHEN 'CHECKDB_AGE'     THEN CriticalValue END),
        @JobW   = MAX(CASE CheckName WHEN 'FAILED_JOBS'     THEN WarningValue  END),
        @JobC   = MAX(CASE CheckName WHEN 'FAILED_JOBS'     THEN CriticalValue END)
    FROM dbo.HealthThreshold;

    /* Kontrol edilecek veritabanları: tempdb ve snapshot'lar hariç */
    CREATE TABLE #db (DatabaseId INT PRIMARY KEY, Name SYSNAME, StateDesc NVARCHAR(60), RecoveryModel NVARCHAR(60));
    INSERT INTO #db
    SELECT database_id, name, state_desc, recovery_model_desc
    FROM   sys.databases
    WHERE  name <> N'tempdb' AND source_database_id IS NULL;

    /* ---------- 1) DB_STATE ---------- */
    INSERT INTO #r (CheckName, Severity, DatabaseName, Message)
    SELECT 'DB_STATE',
           CASE WHEN StateDesc IN (N'SUSPECT', N'RECOVERY_PENDING', N'EMERGENCY') THEN 'CRITICAL' ELSE 'WARNING' END,
           Name,
           N'Veritabanı durumu: ' + StateDesc
    FROM   #db
    WHERE  StateDesc <> N'ONLINE';

    /* ---------- 2) FULL_BACKUP_AGE ---------- */
    ;WITH last_full AS (
        SELECT database_name, MAX(backup_finish_date) AS last_full
        FROM   msdb.dbo.backupset
        WHERE  type = 'D'
        GROUP BY database_name
    )
    INSERT INTO #r (CheckName, Severity, DatabaseName, MeasuredValue, Message)
    SELECT 'FULL_BACKUP_AGE',
           CASE WHEN lf.last_full IS NULL THEN 'CRITICAL'
                WHEN x.age_h >= @FullC   THEN 'CRITICAL'
                ELSE 'WARNING' END,
           d.Name,
           x.age_h,
           CASE WHEN lf.last_full IS NULL THEN N'Hiç full yedek alınmamış.'
                ELSE N'Son full yedek ' + CAST(CAST(x.age_h AS INT) AS NVARCHAR(10)) + N' saat önce alınmış.' END
    FROM   #db AS d
    LEFT JOIN last_full AS lf ON lf.database_name = d.Name
    CROSS APPLY (SELECT CAST(DATEDIFF(MINUTE, lf.last_full, GETDATE()) / 60.0 AS DECIMAL(18,2)) AS age_h) AS x
    WHERE  d.StateDesc = N'ONLINE'
      AND  d.Name <> N'model'
      AND  (lf.last_full IS NULL OR x.age_h >= @FullW);

    /* ---------- 3) LOG_BACKUP_AGE ---------- */
    ;WITH last_log AS (
        SELECT database_name, MAX(backup_finish_date) AS last_log
        FROM   msdb.dbo.backupset
        WHERE  type = 'L'
        GROUP BY database_name
    )
    INSERT INTO #r (CheckName, Severity, DatabaseName, MeasuredValue, Message)
    SELECT 'LOG_BACKUP_AGE',
           CASE WHEN ll.last_log IS NULL OR x.age_m >= @LogC THEN 'CRITICAL' ELSE 'WARNING' END,
           d.Name,
           x.age_m,
           CASE WHEN ll.last_log IS NULL
                THEN N'FULL recovery modelde ama hiç log yedeği yok; log dosyası sürekli büyür.'
                ELSE N'Son log yedeği ' + CAST(CAST(x.age_m AS INT) AS NVARCHAR(10)) + N' dakika önce alınmış.' END
    FROM   #db AS d
    LEFT JOIN last_log AS ll ON ll.database_name = d.Name
    CROSS APPLY (SELECT CAST(DATEDIFF(MINUTE, ll.last_log, GETDATE()) AS DECIMAL(18,2)) AS age_m) AS x
    WHERE  d.StateDesc = N'ONLINE'
      AND  d.RecoveryModel <> N'SIMPLE'
      AND  d.DatabaseId > 4
      AND  (ll.last_log IS NULL OR x.age_m >= @LogW);

    /* ---------- 4) LOG_CHAIN ---------- */
    -- a) FULL modelde log zinciri hiç başlamamış ya da SIMPLE'a geçilip geri dönülmüş (yeni full gerekli)
    INSERT INTO #r (CheckName, Severity, DatabaseName, Message)
    SELECT 'LOG_CHAIN', 'CRITICAL', d.Name,
           N'Log zinciri başlamamış veya kırılmış (örn. SIMPLE modele geçilip geri dönülmüş). Yeni bir full yedek alınmalı.'
    FROM   #db AS d
    JOIN   sys.database_recovery_status AS rs ON rs.database_id = d.DatabaseId
    WHERE  d.StateDesc = N'ONLINE'
      AND  d.RecoveryModel <> N'SIMPLE'
      AND  d.DatabaseId > 4
      AND  rs.last_log_backup_lsn IS NULL
      AND  EXISTS (SELECT 1 FROM msdb.dbo.backupset AS b WHERE b.database_name = d.Name AND b.type = 'D');

    -- b) Son full yedekten sonraki log yedekleri arasında LSN boşluğu (kayıp log yedeği)
    ;WITH last_full AS (
        SELECT database_name, MAX(backup_finish_date) AS last_full
        FROM   msdb.dbo.backupset WHERE type = 'D' AND is_copy_only = 0
        GROUP BY database_name
    ), logs AS (
        SELECT b.database_name, b.backup_finish_date, b.first_lsn,
               LAG(b.last_lsn) OVER (PARTITION BY b.database_name ORDER BY b.backup_finish_date) AS prev_last_lsn
        FROM   msdb.dbo.backupset AS b
        JOIN   last_full AS lf ON lf.database_name = b.database_name
        WHERE  b.type = 'L' AND b.backup_finish_date > lf.last_full
    )
    INSERT INTO #r (CheckName, Severity, DatabaseName, Message)
    SELECT 'LOG_CHAIN', 'CRITICAL', l.database_name,
           N'Log yedekleri arasında LSN boşluğu var (' + CONVERT(NVARCHAR(19), MIN(l.backup_finish_date), 120)
           + N'). Bu noktadan sonrasına restore edilemez.'
    FROM   logs AS l
    WHERE  l.prev_last_lsn IS NOT NULL AND l.first_lsn <> l.prev_last_lsn
      AND  l.database_name IN (SELECT Name FROM #db)
    GROUP BY l.database_name;

    /* ---------- 5) LOG_SPACE_USED ---------- */
    INSERT INTO #r (CheckName, Severity, DatabaseName, MeasuredValue, Message)
    SELECT 'LOG_SPACE_USED',
           CASE WHEN pc.cntr_value >= @SpaceC THEN 'CRITICAL' ELSE 'WARNING' END,
           RTRIM(pc.instance_name),
           pc.cntr_value,
           N'Transaction log %' + CAST(pc.cntr_value AS NVARCHAR(10)) + N' dolu. Log yedeği ve log_reuse_wait_desc kontrol edilmeli.'
    FROM   sys.dm_os_performance_counters AS pc
    WHERE  pc.counter_name = N'Percent Log Used'
      AND  pc.object_name LIKE N'%:Databases%'
      AND  RTRIM(pc.instance_name) IN (SELECT Name FROM #db)
      AND  pc.cntr_value >= @SpaceW;

    /* ---------- 6) DISK_FREE ---------- */
    ;WITH vols AS (
        SELECT DISTINCT vs.volume_mount_point, vs.total_bytes, vs.available_bytes
        FROM   sys.master_files AS mf
        CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) AS vs
    )
    INSERT INTO #r (CheckName, Severity, DatabaseName, MeasuredValue, Message)
    SELECT 'DISK_FREE',
           CASE WHEN x.free_pct <= @DiskC THEN 'CRITICAL' ELSE 'WARNING' END,
           NULL,
           x.free_pct,
           N'Disk ' + v.volume_mount_point + N': %' + CAST(x.free_pct AS NVARCHAR(10)) + N' boş ('
           + CAST(CAST(v.available_bytes / 1073741824.0 AS DECIMAL(10,1)) AS NVARCHAR(12)) + N' GB).'
    FROM   vols AS v
    CROSS APPLY (SELECT CAST(100.0 * v.available_bytes / NULLIF(v.total_bytes, 0) AS DECIMAL(18,2)) AS free_pct) AS x
    WHERE  x.free_pct <= @DiskW;

    /* ---------- 7) BLOCKING ---------- */
    INSERT INTO #r (CheckName, Severity, DatabaseName, MeasuredValue, Message)
    SELECT 'BLOCKING',
           CASE WHEN r.wait_time / 1000.0 >= @BlockC THEN 'CRITICAL' ELSE 'WARNING' END,
           DB_NAME(r.database_id),
           CAST(r.wait_time / 1000.0 AS DECIMAL(18,2)),
           N'Oturum ' + CAST(r.session_id AS NVARCHAR(10)) + N', oturum ' + CAST(r.blocking_session_id AS NVARCHAR(10))
           + N' tarafından ' + CAST(r.wait_time / 1000 AS NVARCHAR(10)) + N' saniyedir bloklanıyor ('
           + ISNULL(s.login_name, N'?') + N').'
    FROM   sys.dm_exec_requests AS r
    JOIN   sys.dm_exec_sessions AS s ON s.session_id = r.session_id
    WHERE  r.blocking_session_id <> 0
      AND  r.wait_time / 1000.0 >= @BlockW;

    /* ---------- 8) LONG_QUERY ---------- */
    INSERT INTO #r (CheckName, Severity, DatabaseName, MeasuredValue, Message)
    SELECT 'LONG_QUERY',
           CASE WHEN r.total_elapsed_time / 60000.0 >= @QueryC THEN 'CRITICAL' ELSE 'WARNING' END,
           DB_NAME(r.database_id),
           CAST(r.total_elapsed_time / 60000.0 AS DECIMAL(18,2)),
           N'Oturum ' + CAST(r.session_id AS NVARCHAR(10)) + N' (' + s.login_name + N') '
           + CAST(r.total_elapsed_time / 60000 AS NVARCHAR(10)) + N' dakikadır çalışıyor: '
           + LEFT(REPLACE(REPLACE(ISNULL(t.text, N''), CHAR(13), N' '), CHAR(10), N' '), 200)
    FROM   sys.dm_exec_requests AS r
    JOIN   sys.dm_exec_sessions AS s ON s.session_id = r.session_id
    OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
    WHERE  s.is_user_process = 1
      AND  r.session_id <> @@SPID
      AND  r.command NOT IN (N'BACKUP DATABASE', N'BACKUP LOG', N'RESTORE DATABASE', N'DBCC', N'WAITFOR')
      AND  r.total_elapsed_time / 60000.0 >= @QueryW;

    /* ---------- 9) FAILED_JOBS (SQL Agent yoksa atlanır) ---------- */
    IF CAST(SERVERPROPERTY('EngineEdition') AS INT) <> 4
    BEGIN
        DECLARE @FailedJobs INT, @FailedNames NVARCHAR(1000);

        ;WITH failed AS (
            SELECT DISTINCT j.name
            FROM   msdb.dbo.sysjobhistory AS h
            JOIN   msdb.dbo.sysjobs AS j ON j.job_id = h.job_id
            WHERE  h.step_id = 0
              AND  h.run_status = 0
              AND  msdb.dbo.agent_datetime(h.run_date, h.run_time) > DATEADD(DAY, -1, GETDATE())
        )
        SELECT @FailedJobs  = COUNT(*),
               @FailedNames = STRING_AGG(CAST(name AS NVARCHAR(MAX)), N', ')
        FROM   failed;

        IF @FailedJobs >= @JobW
            INSERT INTO #r (CheckName, Severity, DatabaseName, MeasuredValue, Message)
            VALUES ('FAILED_JOBS',
                    CASE WHEN @FailedJobs >= @JobC THEN 'CRITICAL' ELSE 'WARNING' END,
                    NULL, @FailedJobs,
                    N'Son 24 saatte başarısız job: ' + LEFT(@FailedNames, 900));
    END

    /* ---------- 10) CHECKDB_AGE ---------- */
    INSERT INTO #r (CheckName, Severity, DatabaseName, MeasuredValue, Message)
    SELECT 'CHECKDB_AGE',
           CASE WHEN x.last_good <= '1900-01-02' OR x.age_d >= @DbccC THEN 'CRITICAL' ELSE 'WARNING' END,
           d.Name,
           CASE WHEN x.last_good <= '1900-01-02' THEN NULL ELSE x.age_d END,
           CASE WHEN x.last_good <= '1900-01-02' THEN N'Hiç başarılı DBCC CHECKDB kaydı yok.'
                ELSE N'Son başarılı CHECKDB ' + CAST(CAST(x.age_d AS INT) AS NVARCHAR(10)) + N' gün önce.' END
    FROM   #db AS d
    CROSS APPLY (SELECT CAST(DATABASEPROPERTYEX(d.Name, 'LastGoodCheckDbTime') AS DATETIME) AS last_good) AS g
    CROSS APPLY (SELECT g.last_good,
                        CAST(DATEDIFF(HOUR, g.last_good, GETDATE()) / 24.0 AS DECIMAL(18,2)) AS age_d) AS x
    WHERE  d.StateDesc = N'ONLINE'
      AND  d.Name NOT IN (N'model')
      AND  x.last_good IS NOT NULL                  -- eski sürümlerde bu özellik yok
      AND  (x.last_good <= '1900-01-02' OR x.age_d >= @DbccW);

    /* ---------- Sorun bulunmayan kontroller için OK satırı ---------- */
    INSERT INTO #r (CheckName, Severity, Message)
    SELECT c.CheckName, 'OK', N'Sorun yok.'
    FROM   (VALUES ('DB_STATE'), ('FULL_BACKUP_AGE'), ('LOG_BACKUP_AGE'), ('LOG_CHAIN'), ('LOG_SPACE_USED'),
                   ('DISK_FREE'), ('BLOCKING'), ('LONG_QUERY'), ('FAILED_JOBS'), ('CHECKDB_AGE')) AS c (CheckName)
    WHERE  NOT EXISTS (SELECT 1 FROM #r WHERE #r.CheckName = c.CheckName);

    IF CAST(SERVERPROPERTY('EngineEdition') AS INT) = 4
        UPDATE #r SET Message = N'Express sürümünde SQL Agent bulunmadığı için atlandı.'
        WHERE CheckName = 'FAILED_JOBS' AND Severity = 'OK';

    /* ---------- Sonuçları kaydet ---------- */
    DECLARE @RunId BIGINT;
    BEGIN TRAN;   -- uzak toplayıcı yarım yazılmış bir çalıştırmayı okumasın
    INSERT INTO dbo.HealthCheckRun (CriticalCount, WarningCount)
    SELECT SUM(CASE WHEN Severity = 'CRITICAL' THEN 1 ELSE 0 END),
           SUM(CASE WHEN Severity = 'WARNING'  THEN 1 ELSE 0 END)
    FROM   #r;
    SET @RunId = SCOPE_IDENTITY();

    INSERT INTO dbo.HealthCheckResult (RunId, CheckName, Severity, DatabaseName, MeasuredValue, Message)
    SELECT @RunId, CheckName, Severity, DatabaseName, MeasuredValue, Message
    FROM   #r;
    COMMIT;

    IF @ReturnResults = 1
        SELECT CheckName, Severity, DatabaseName, MeasuredValue, Message
        FROM   #r
        ORDER BY CASE Severity WHEN 'CRITICAL' THEN 1 WHEN 'WARNING' THEN 2 ELSE 3 END, CheckName, DatabaseName;
END
GO

/* Her sunucunun son kontrol sonuçları */
CREATE OR ALTER VIEW dbo.vw_LatestHealthStatus
AS
SELECT  r.ServerName, r.RunId, r.RunTime, res.CheckName, res.Severity, res.DatabaseName, res.MeasuredValue, res.Message
FROM    dbo.HealthCheckRun AS r
JOIN    dbo.HealthCheckResult AS res ON res.RunId = r.RunId
WHERE   r.RunId IN (SELECT MAX(RunId) FROM dbo.HealthCheckRun GROUP BY ServerName);
GO

PRINT N'usp_RunHealthChecks ve vw_LatestHealthStatus oluşturuldu.';
GO
