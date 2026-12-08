/*
    SQL Server Health Monitor
    06 - Çoklu sunucu izleme

    Mimari
      Her izlenen sunucuda DBAMonitor kurulur (00-04 betikleri) ve kendi verisini toplar.
      Merkez sunucu, linked server üzerinden bu verileri belli aralıklarla kendi tablolarına çeker.
      Böylece tüm sunucular tek ekrandan (Grafana) izlenir, alarmlar tek yerden gönderilir.

          [Sunucu A] DBAMonitor ─┐
          [Sunucu B] DBAMonitor ─┼──> linked server ──> [Merkez] DBAMonitor ──> Grafana / mail
          [Merkez  ] DBAMonitor ─┘

      Sadece yeni kayıtlar çekilir: her tablo için uzak sunucudaki son alınan kimlik (SourceId)
      tutulur, bir sonraki çalıştırmada ondan büyük olanlar alınır.

      Uzak sunucuya ulaşılamazsa SERVER_UNREACHABLE (CRITICAL), 30 dakikadan uzun süredir yeni
      kontrol sonucu gelmiyorsa STALE_DATA (WARNING) olayı oluşturulur.

    Uzak sunucu eklemek için: setup\add_remote_server.sql

    Örnek
        EXEC dbo.usp_CollectFromServers;      -- Health Check job'u her 10 dakikada çalıştırır
*/

USE DBAMonitor;
GO

IF OBJECT_ID(N'dbo.MonitoredServer', N'U') IS NULL
CREATE TABLE dbo.MonitoredServer (
    ServerName        SYSNAME        NOT NULL PRIMARY KEY,   -- ekranda görünecek ad
    LinkedServerName  SYSNAME        NULL,                   -- NULL = bu sunucunun kendisi
    Environment       VARCHAR(20)    NOT NULL DEFAULT ('TEST'),
    IsEnabled         BIT            NOT NULL DEFAULT (1),
    AddedAt           DATETIME2(0)   NOT NULL DEFAULT (SYSDATETIME()),
    LastCollectedAt   DATETIME2(0)   NULL,
    LastError         NVARCHAR(2000) NULL
);
GO

/* Merkez sunucunun kendisi */
IF NOT EXISTS (SELECT 1 FROM dbo.MonitoredServer WHERE ServerName = @@SERVERNAME)
    INSERT INTO dbo.MonitoredServer (ServerName, LinkedServerName, Environment)
    VALUES (@@SERVERNAME, NULL, 'TEST');
GO

/* Uzaktan çekilen tabloların SourceId sorguları için indeksler */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_PerfSample_Source')
    CREATE INDEX IX_PerfSample_Source ON dbo.PerfSample (ServerName, SourceId);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_WaitStatsSample_Source')
    CREATE INDEX IX_WaitStatsSample_Source ON dbo.WaitStatsSample (ServerName, SourceId);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_FileIoSample_Source')
    CREATE INDEX IX_FileIoSample_Source ON dbo.FileIoSample (ServerName, SourceId);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_DatabaseSizeSample_Source')
    CREATE INDEX IX_DatabaseSizeSample_Source ON dbo.DatabaseSizeSample (ServerName, SourceId);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_TopQuerySample_Source')
    CREATE INDEX IX_TopQuerySample_Source ON dbo.TopQuerySample (ServerName, SourceId);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_IndexMaintenanceLog_Source')
    CREATE INDEX IX_IndexMaintenanceLog_Source ON dbo.IndexMaintenanceLog (ServerName, SourceId);
GO

/* =========================================================================
   Tek bir tabloyu uzak sunucudan çeker (yalnızca yeni satırlar)
   ========================================================================= */
CREATE OR ALTER PROCEDURE dbo.usp_PullTable
    @ServerName       SYSNAME,
    @LinkedServerName SYSNAME,
    @TableName        SYSNAME,      -- örn. PerfSample
    @Rows             INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @IdCol SYSNAME, @Cols NVARCHAR(MAX), @Watermark BIGINT, @Sql NVARCHAR(MAX);

    SELECT @IdCol = c.name
    FROM   sys.columns AS c
    WHERE  c.object_id = OBJECT_ID(N'dbo.' + @TableName) AND c.is_identity = 1;

    SELECT @Cols = STRING_AGG(CAST(QUOTENAME(c.name) AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY c.column_id)
    FROM   sys.columns AS c
    WHERE  c.object_id = OBJECT_ID(N'dbo.' + @TableName)
      AND  c.is_identity = 0 AND c.is_computed = 0
      AND  c.name NOT IN (N'ServerName', N'SourceId');

    SET @Sql = N'SELECT @wm = ISNULL(MAX(SourceId), 0) FROM dbo.' + QUOTENAME(@TableName) + N' WHERE ServerName = @srv;';
    EXEC sys.sp_executesql @Sql, N'@wm BIGINT OUTPUT, @srv SYSNAME', @wm = @Watermark OUTPUT, @srv = @ServerName;

    -- SourceId IS NULL: uzak sunucunun kendi ürettiği kayıtlar (zincirleme toplama yapılmaz)
    SET @Sql = N'INSERT INTO dbo.' + QUOTENAME(@TableName) + N' (ServerName, SourceId, ' + @Cols + N')
                 SELECT @srv, r.' + QUOTENAME(@IdCol) + N', ' + @Cols + N'
                 FROM   ' + QUOTENAME(@LinkedServerName) + N'.DBAMonitor.dbo.' + QUOTENAME(@TableName) + N' AS r
                 WHERE  r.' + QUOTENAME(@IdCol) + N' > ' + CAST(@Watermark AS NVARCHAR(20)) + N'
                   AND  r.SourceId IS NULL;
                 SET @n = @@ROWCOUNT;';
    EXEC sys.sp_executesql @Sql, N'@srv SYSNAME, @n INT OUTPUT', @srv = @ServerName, @n = @Rows OUTPUT;
END
GO

/* =========================================================================
   Tüm uzak sunuculardan veri toplar
   ========================================================================= */
CREATE OR ALTER PROCEDURE dbo.usp_CollectFromServers
    @StaleMinutes INT = 30
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Server SYSNAME, @Link SYSNAME, @Sql NVARCHAR(MAX), @n INT, @Total INT, @Err NVARCHAR(2000);
    DECLARE @Tables TABLE (TableName SYSNAME);
    INSERT INTO @Tables VALUES (N'BackupLog'), (N'PerfSample'), (N'WaitStatsSample'), (N'FileIoSample'),
                               (N'DatabaseSizeSample'), (N'TopQuerySample'), (N'IndexMaintenanceLog');

    CREATE TABLE #runs (RunId BIGINT PRIMARY KEY, RunTime DATETIME2(0), CriticalCount INT, WarningCount INT);
    CREATE TABLE #res  (RunId BIGINT, CheckName VARCHAR(50), Severity VARCHAR(10), DatabaseName SYSNAME NULL,
                        MeasuredValue DECIMAL(18,2), Message NVARCHAR(1000));

    DECLARE srv CURSOR LOCAL FAST_FORWARD FOR
        SELECT ServerName, LinkedServerName FROM dbo.MonitoredServer
        WHERE  IsEnabled = 1 AND LinkedServerName IS NOT NULL;
    OPEN srv;
    FETCH NEXT FROM srv INTO @Server, @Link;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Err = NULL;
        SET @Total = 0;

        BEGIN TRY
            EXEC sys.sp_testlinkedserver @Link;

            /* ---- Sağlık kontrolü çalıştırmaları ve sonuçları ---- */
            DECLARE @wm BIGINT = (SELECT ISNULL(MAX(SourceRunId), 0) FROM dbo.HealthCheckRun WHERE ServerName = @Server);

            TRUNCATE TABLE #runs;
            TRUNCATE TABLE #res;

            SET @Sql = N'INSERT INTO #runs SELECT RunId, RunTime, CriticalCount, WarningCount
                         FROM ' + QUOTENAME(@Link) + N'.DBAMonitor.dbo.HealthCheckRun
                         WHERE RunId > ' + CAST(@wm AS NVARCHAR(20)) + N' AND SourceRunId IS NULL;
                         INSERT INTO #res SELECT RunId, CheckName, Severity, DatabaseName, MeasuredValue, Message
                         FROM ' + QUOTENAME(@Link) + N'.DBAMonitor.dbo.HealthCheckResult
                         WHERE RunId > ' + CAST(@wm AS NVARCHAR(20)) + N';';
            EXEC sys.sp_executesql @Sql;

            BEGIN TRAN;
                INSERT INTO dbo.HealthCheckRun (ServerName, SourceRunId, RunTime, CriticalCount, WarningCount)
                SELECT @Server, RunId, RunTime, CriticalCount, WarningCount FROM #runs;
                SET @Total += @@ROWCOUNT;

                INSERT INTO dbo.HealthCheckResult (RunId, CheckName, Severity, DatabaseName, MeasuredValue, Message)
                SELECT c.RunId, r.CheckName, r.Severity, r.DatabaseName, r.MeasuredValue, r.Message
                FROM   #res AS r
                JOIN   dbo.HealthCheckRun AS c ON c.ServerName = @Server AND c.SourceRunId = r.RunId;
            COMMIT;

            /* ---- Diğer tablolar ---- */
            DECLARE @t SYSNAME;
            DECLARE tbl CURSOR LOCAL FAST_FORWARD FOR SELECT TableName FROM @Tables;
            OPEN tbl;
            FETCH NEXT FROM tbl INTO @t;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                EXEC dbo.usp_PullTable @ServerName = @Server, @LinkedServerName = @Link, @TableName = @t, @Rows = @n OUTPUT;
                SET @Total += ISNULL(@n, 0);
                FETCH NEXT FROM tbl INTO @t;
            END
            CLOSE tbl;
            DEALLOCATE tbl;

            UPDATE dbo.MonitoredServer SET LastCollectedAt = SYSDATETIME(), LastError = NULL WHERE ServerName = @Server;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK;
            IF CURSOR_STATUS('local', 'tbl') >= -1 BEGIN CLOSE tbl; DEALLOCATE tbl; END
            SET @Err = LEFT(ERROR_MESSAGE(), 2000);
            UPDATE dbo.MonitoredServer SET LastError = @Err WHERE ServerName = @Server;
        END CATCH

        /* ---- Ulaşılamayan veya veri göndermeyen sunucu için kontrol kaydı ---- */
        DECLARE @Check VARCHAR(50) = NULL, @Sev VARCHAR(10), @Msg NVARCHAR(1000), @LastRun DATETIME2(0);
        SELECT @LastRun = MAX(RunTime) FROM dbo.HealthCheckRun WHERE ServerName = @Server AND SourceRunId IS NOT NULL;

        IF @Err IS NOT NULL
            SELECT @Check = 'SERVER_UNREACHABLE', @Sev = 'CRITICAL',
                   @Msg = N'Sunucuya ulaşılamıyor: ' + LEFT(@Err, 900);
        ELSE IF @LastRun IS NULL OR @LastRun < DATEADD(MINUTE, -@StaleMinutes, SYSDATETIME())
            SELECT @Check = 'STALE_DATA', @Sev = 'WARNING',
                   @Msg = N'Sunucudan ' + CAST(@StaleMinutes AS NVARCHAR(10)) + N' dakikadır yeni sağlık kontrolü gelmiyor. '
                        + N'Sunucudaki zamanlanmış görevleri kontrol edin.';

        IF @Check IS NOT NULL
        BEGIN
            DECLARE @RunId BIGINT;
            BEGIN TRAN;
                INSERT INTO dbo.HealthCheckRun (ServerName, RunTime, CriticalCount, WarningCount)
                VALUES (@Server, SYSDATETIME(), CASE WHEN @Sev = 'CRITICAL' THEN 1 ELSE 0 END, CASE WHEN @Sev = 'WARNING' THEN 1 ELSE 0 END);
                SET @RunId = SCOPE_IDENTITY();
                INSERT INTO dbo.HealthCheckResult (RunId, CheckName, Severity, DatabaseName, MeasuredValue, Message)
                VALUES (@RunId, @Check, @Sev, NULL, NULL, @Msg);
            COMMIT;
        END

        FETCH NEXT FROM srv INTO @Server, @Link;
    END
    CLOSE srv;
    DEALLOCATE srv;
END
GO

PRINT N'MonitoredServer, usp_PullTable ve usp_CollectFromServers oluşturuldu.';
GO
