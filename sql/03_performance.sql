/*
    SQL Server Health Monitor
    03 - Performans geçmişi

    Sunucunun performans metriklerini düzenli aralıklarla kaydeder ve saatlik özetler üretir.
    Böylece son 1 saat, son 24 saat, son 30 gün veya son 12 ay geriye dönük incelenebilir.

    Toplanan veriler                        Sıklık        Ham veri   Saatlik özet
      PerfSample          CPU, bellek, PLE,   her dakika    14 gün     13 ay (PerfHourly)
                          batch/sn, bağlantı,
                          bloklanma, deadlock
      WaitStatsSample     Bekleme türleri     her dakika    14 gün     13 ay (WaitStatsHourly)
      FileIoSample        Disk gecikmesi      her dakika    14 gün     13 ay (FileIoHourly)
      DatabaseSizeSample  Veritabanı boyutu   saatte bir    13 ay      -
      TopQuerySample      En pahalı sorgular  15 dakikada   30 gün     -

    Sayaçların çoğu SQL Server açıldığından beri birikerek artar (kümülatif). Prosedür bir önceki
    değeri *State tablolarında tutar ve iki ölçüm arasındaki farkı (gerçek değeri) kaydeder.

    Örnek
        EXEC dbo.usp_CollectPerformance;      -- Agent job her dakika çalıştırır
        EXEC dbo.usp_RollupPerformance;       -- Agent job saatte bir çalıştırır
*/

USE DBAMonitor;
GO

/* =========================================================================
   Tablolar
   ========================================================================= */

IF OBJECT_ID(N'dbo.PerfSample', N'U') IS NULL
CREATE TABLE dbo.PerfSample (
    PerfSampleId        BIGINT IDENTITY(1,1) PRIMARY KEY,
    ServerName          SYSNAME        NOT NULL DEFAULT (@@SERVERNAME),
    SampleTime          DATETIME2(0)   NOT NULL,
    SqlCpuPct           TINYINT        NULL,   -- SQL Server'ın kullandığı CPU
    OtherCpuPct         TINYINT        NULL,   -- diğer işlemlerin kullandığı CPU
    BatchRequestsSec    DECIMAL(12,2)  NULL,
    CompilationsSec     DECIMAL(12,2)  NULL,
    TransactionsSec     DECIMAL(12,2)  NULL,
    PageLifeExpectancy  BIGINT         NULL,   -- saniye; düşük olması bellek baskısı demektir
    UserConnections     INT            NULL,
    ActiveRequests      INT            NULL,
    BlockedProcesses    INT            NULL,
    MemoryGrantsPending INT            NULL,
    Deadlocks           INT            NULL,   -- iki ölçüm arasındaki deadlock sayısı
    TotalMemoryMB       INT            NULL,
    TargetMemoryMB      INT            NULL,
    SourceId            BIGINT         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_PerfSample_Server_Time')
    CREATE INDEX IX_PerfSample_Server_Time ON dbo.PerfSample (ServerName, SampleTime);
GO

IF OBJECT_ID(N'dbo.PerfHourly', N'U') IS NULL
CREATE TABLE dbo.PerfHourly (
    ServerName          SYSNAME        NOT NULL,
    HourStart           DATETIME2(0)   NOT NULL,
    Samples             INT            NOT NULL,
    AvgSqlCpuPct        DECIMAL(5,2)   NULL,
    MaxSqlCpuPct        TINYINT        NULL,
    AvgOtherCpuPct      DECIMAL(5,2)   NULL,
    AvgBatchRequestsSec DECIMAL(12,2)  NULL,
    MaxBatchRequestsSec DECIMAL(12,2)  NULL,
    AvgCompilationsSec  DECIMAL(12,2)  NULL,
    AvgTransactionsSec  DECIMAL(12,2)  NULL,
    AvgPageLifeExpectancy BIGINT       NULL,
    MinPageLifeExpectancy BIGINT       NULL,
    AvgUserConnections  INT            NULL,
    MaxUserConnections  INT            NULL,
    MaxBlockedProcesses INT            NULL,
    MaxMemoryGrantsPending INT         NULL,
    Deadlocks           INT            NULL,
    AvgTotalMemoryMB    INT            NULL,
    AvgTargetMemoryMB   INT            NULL,
    CONSTRAINT PK_PerfHourly PRIMARY KEY (ServerName, HourStart)
);
GO

IF OBJECT_ID(N'dbo.WaitStatsSample', N'U') IS NULL
CREATE TABLE dbo.WaitStatsSample (
    WaitStatsSampleId   BIGINT IDENTITY(1,1) PRIMARY KEY,
    ServerName          SYSNAME        NOT NULL DEFAULT (@@SERVERNAME),
    SampleTime          DATETIME2(0)   NOT NULL,
    WaitType            NVARCHAR(60)   NOT NULL,
    WaitTimeMs          BIGINT         NOT NULL,
    SignalWaitTimeMs    BIGINT         NOT NULL,
    WaitingTasks        BIGINT         NOT NULL,
    SourceId            BIGINT         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_WaitStatsSample_Server_Time')
    CREATE INDEX IX_WaitStatsSample_Server_Time ON dbo.WaitStatsSample (ServerName, SampleTime) INCLUDE (WaitType, WaitTimeMs);
GO

IF OBJECT_ID(N'dbo.WaitStatsHourly', N'U') IS NULL
CREATE TABLE dbo.WaitStatsHourly (
    ServerName          SYSNAME        NOT NULL,
    HourStart           DATETIME2(0)   NOT NULL,
    WaitType            NVARCHAR(60)   NOT NULL,
    WaitTimeMs          BIGINT         NOT NULL,
    SignalWaitTimeMs    BIGINT         NOT NULL,
    WaitingTasks        BIGINT         NOT NULL,
    CONSTRAINT PK_WaitStatsHourly PRIMARY KEY (ServerName, HourStart, WaitType)
);
GO

IF OBJECT_ID(N'dbo.FileIoSample', N'U') IS NULL
CREATE TABLE dbo.FileIoSample (
    FileIoSampleId      BIGINT IDENTITY(1,1) PRIMARY KEY,
    ServerName          SYSNAME        NOT NULL DEFAULT (@@SERVERNAME),
    SampleTime          DATETIME2(0)   NOT NULL,
    DatabaseName        SYSNAME        NOT NULL,
    FileType            VARCHAR(4)     NOT NULL,   -- DATA / LOG
    Reads               BIGINT         NOT NULL,
    ReadStallMs         BIGINT         NOT NULL,
    ReadMB              DECIMAL(18,2)  NOT NULL,
    Writes              BIGINT         NOT NULL,
    WriteStallMs        BIGINT         NOT NULL,
    WrittenMB           DECIMAL(18,2)  NOT NULL,
    SourceId            BIGINT         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_FileIoSample_Server_Time')
    CREATE INDEX IX_FileIoSample_Server_Time ON dbo.FileIoSample (ServerName, SampleTime);
GO

IF OBJECT_ID(N'dbo.FileIoHourly', N'U') IS NULL
CREATE TABLE dbo.FileIoHourly (
    ServerName          SYSNAME        NOT NULL,
    HourStart           DATETIME2(0)   NOT NULL,
    DatabaseName        SYSNAME        NOT NULL,
    FileType            VARCHAR(4)     NOT NULL,
    Reads               BIGINT         NOT NULL,
    ReadStallMs         BIGINT         NOT NULL,
    ReadMB              DECIMAL(18,2)  NOT NULL,
    Writes              BIGINT         NOT NULL,
    WriteStallMs        BIGINT         NOT NULL,
    WrittenMB           DECIMAL(18,2)  NOT NULL,
    CONSTRAINT PK_FileIoHourly PRIMARY KEY (ServerName, HourStart, DatabaseName, FileType)
);
GO

IF OBJECT_ID(N'dbo.DatabaseSizeSample', N'U') IS NULL
CREATE TABLE dbo.DatabaseSizeSample (
    DatabaseSizeSampleId BIGINT IDENTITY(1,1) PRIMARY KEY,
    ServerName          SYSNAME        NOT NULL DEFAULT (@@SERVERNAME),
    SampleTime          DATETIME2(0)   NOT NULL,
    DatabaseName        SYSNAME        NOT NULL,
    DataSizeMB          DECIMAL(18,2)  NOT NULL,
    LogSizeMB           DECIMAL(18,2)  NOT NULL,
    LogUsedPct          DECIMAL(5,2)   NULL,
    SourceId            BIGINT         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_DatabaseSizeSample_Server_Time')
    CREATE INDEX IX_DatabaseSizeSample_Server_Time ON dbo.DatabaseSizeSample (ServerName, SampleTime);
GO

IF OBJECT_ID(N'dbo.TopQuerySample', N'U') IS NULL
CREATE TABLE dbo.TopQuerySample (
    TopQuerySampleId    BIGINT IDENTITY(1,1) PRIMARY KEY,
    ServerName          SYSNAME        NOT NULL DEFAULT (@@SERVERNAME),
    SampleTime          DATETIME2(0)   NOT NULL,
    QueryHash           BINARY(8)      NOT NULL,
    DatabaseName        SYSNAME        NULL,
    Executions          BIGINT         NOT NULL,
    CpuMs               BIGINT         NOT NULL,
    ElapsedMs           BIGINT         NOT NULL,
    LogicalReads        BIGINT         NOT NULL,
    QueryText           NVARCHAR(2000) NULL,
    SourceId            BIGINT         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_TopQuerySample_Server_Time')
    CREATE INDEX IX_TopQuerySample_Server_Time ON dbo.TopQuerySample (ServerName, SampleTime);
GO

/* Kümülatif sayaçların bir önceki değerleri (yalnızca yerel sunucu için) */
IF OBJECT_ID(N'dbo.PerfCounterState', N'U') IS NULL
CREATE TABLE dbo.PerfCounterState (
    CounterName   NVARCHAR(128) NOT NULL PRIMARY KEY,
    RawValue      BIGINT        NOT NULL,
    SampleTime    DATETIME2(3)  NOT NULL
);
IF OBJECT_ID(N'dbo.WaitStatsState', N'U') IS NULL
CREATE TABLE dbo.WaitStatsState (
    WaitType         NVARCHAR(60) NOT NULL PRIMARY KEY,
    WaitTimeMs       BIGINT       NOT NULL,
    SignalWaitTimeMs BIGINT       NOT NULL,
    WaitingTasks     BIGINT       NOT NULL
);
IF OBJECT_ID(N'dbo.FileIoState', N'U') IS NULL
CREATE TABLE dbo.FileIoState (
    DatabaseId    INT     NOT NULL,
    FileId        INT     NOT NULL,
    Reads         BIGINT  NOT NULL,
    ReadStallMs   BIGINT  NOT NULL,
    BytesRead     BIGINT  NOT NULL,
    Writes        BIGINT  NOT NULL,
    WriteStallMs  BIGINT  NOT NULL,
    BytesWritten  BIGINT  NOT NULL,
    CONSTRAINT PK_FileIoState PRIMARY KEY (DatabaseId, FileId)
);
IF OBJECT_ID(N'dbo.QueryStatsState', N'U') IS NULL
CREATE TABLE dbo.QueryStatsState (
    QueryHash     BINARY(8) NOT NULL PRIMARY KEY,
    Executions    BIGINT    NOT NULL,
    CpuMs         BIGINT    NOT NULL,
    ElapsedMs     BIGINT    NOT NULL,
    LogicalReads  BIGINT    NOT NULL
);
GO

/* Önemsiz (sistemin boşta beklerken ürettiği) bekleme türleri: analizde gürültü yapar */
IF OBJECT_ID(N'dbo.IgnoredWaitType', N'U') IS NULL
CREATE TABLE dbo.IgnoredWaitType (WaitType NVARCHAR(60) NOT NULL PRIMARY KEY);
GO
MERGE dbo.IgnoredWaitType AS t
USING (VALUES
 (N'BROKER_EVENTHANDLER'), (N'BROKER_RECEIVE_WAITFOR'), (N'BROKER_TASK_STOP'), (N'BROKER_TO_FLUSH'),
 (N'BROKER_TRANSMITTER'), (N'CHECKPOINT_QUEUE'), (N'CHKPT'), (N'CLR_AUTO_EVENT'), (N'CLR_MANUAL_EVENT'),
 (N'CLR_SEMAPHORE'), (N'DBMIRROR_DBM_EVENT'), (N'DBMIRROR_EVENTS_QUEUE'), (N'DBMIRROR_WORKER_QUEUE'),
 (N'DBMIRRORING_CMD'), (N'DIRTY_PAGE_POLL'), (N'DISPATCHER_QUEUE_SEMAPHORE'), (N'EXECSYNC'), (N'FSAGENT'),
 (N'FT_IFTS_SCHEDULER_IDLE_WAIT'), (N'FT_IFTSHC_MUTEX'), (N'HADR_CLUSAPI_CALL'),
 (N'HADR_FILESTREAM_IOMGR_IOCOMPLETION'), (N'HADR_LOGCAPTURE_WAIT'), (N'HADR_NOTIFICATION_DEQUEUE'),
 (N'HADR_TIMER_TASK'), (N'HADR_WORK_QUEUE'), (N'KSOURCE_WAKEUP'), (N'LAZYWRITER_SLEEP'), (N'LOGMGR_QUEUE'),
 (N'MEMORY_ALLOCATION_EXT'), (N'ONDEMAND_TASK_QUEUE'), (N'PARALLEL_REDO_DRAIN_WORKER'),
 (N'PARALLEL_REDO_LOG_CACHE'), (N'PARALLEL_REDO_TRAN_LIST'), (N'PARALLEL_REDO_WORKER_SYNC'),
 (N'PARALLEL_REDO_WORKER_WAIT_WORK'), (N'PREEMPTIVE_OS_FLUSHFILEBUFFERS'),
 (N'PREEMPTIVE_XE_GETTARGETSTATE'), (N'PVS_PREALLOCATE'), (N'PWAIT_ALL_COMPONENTS_INITIALIZED'),
 (N'PWAIT_DIRECTLOGCONSUMER_GETNEXT'), (N'PWAIT_EXTENSIBILITY_CLEANUP_TASK'),
 (N'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP'), (N'QDS_ASYNC_QUEUE'), (N'QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP'),
 (N'QDS_SHUTDOWN_QUEUE'), (N'REDO_THREAD_PENDING_WORK'), (N'REQUEST_FOR_DEADLOCK_SEARCH'),
 (N'RESOURCE_QUEUE'), (N'SERVER_IDLE_CHECK'), (N'SLEEP_BPOOL_FLUSH'), (N'SLEEP_DBSTARTUP'),
 (N'SLEEP_DCOMSTARTUP'), (N'SLEEP_MASTERDBREADY'), (N'SLEEP_MASTERMDREADY'), (N'SLEEP_MASTERUPGRADED'),
 (N'SLEEP_MSDBSTARTUP'), (N'SLEEP_SYSTEMTASK'), (N'SLEEP_TASK'), (N'SLEEP_TEMPDBSTARTUP'),
 (N'SNI_HTTP_ACCEPT'), (N'SOS_WORK_DISPATCHER'), (N'SP_SERVER_DIAGNOSTICS_SLEEP'),
 (N'SQLTRACE_BUFFER_FLUSH'), (N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP'), (N'SQLTRACE_WAIT_ENTRIES'),
 (N'STARTUP_DEPENDENCY_MANAGER'), (N'UCS_SESSION_REGISTRATION'), (N'VDI_CLIENT_OTHER'),
 (N'WAIT_FOR_RESULTS'), (N'WAITFOR'), (N'WAITFOR_TASKSHUTDOWN'), (N'WAIT_XTP_RECOVERY'),
 (N'WAIT_XTP_HOST_WAIT'), (N'WAIT_XTP_OFFLINE_CKPT_NEW_LOG'), (N'WAIT_XTP_CKPT_CLOSE'),
 (N'XE_DISPATCHER_JOIN'), (N'XE_DISPATCHER_WAIT'), (N'XE_TIMER_EVENT'), (N'XE_LIVE_TARGET_TVF')
) AS s (WaitType)
ON t.WaitType = s.WaitType
WHEN NOT MATCHED THEN INSERT (WaitType) VALUES (s.WaitType);
GO

/* Bekleme türünü anlaşılır bir kategoriye çevirir (raporlarda kullanılır) */
CREATE OR ALTER FUNCTION dbo.fn_WaitCategory (@WaitType NVARCHAR(60))
RETURNS TABLE
AS
RETURN
SELECT CASE
         WHEN @WaitType = N'SOS_SCHEDULER_YIELD' OR @WaitType LIKE N'CX%'          THEN N'CPU / Paralellik'
         WHEN @WaitType LIKE N'LCK[_]%'                                            THEN N'Kilit (Lock)'
         WHEN @WaitType LIKE N'PAGEIOLATCH[_]%' OR @WaitType IN (N'IO_COMPLETION', N'ASYNC_IO_COMPLETION')
                                                                                  THEN N'Disk okuma'
         WHEN @WaitType IN (N'WRITELOG', N'LOGBUFFER') OR @WaitType LIKE N'LOG[_]RATE%' THEN N'Log yazma'
         WHEN @WaitType LIKE N'PAGELATCH[_]%' OR @WaitType LIKE N'LATCH[_]%'       THEN N'Latch'
         WHEN @WaitType LIKE N'RESOURCE_SEMAPHORE%' OR @WaitType = N'CMEMTHREAD'   THEN N'Bellek'
         WHEN @WaitType = N'ASYNC_NETWORK_IO'                                      THEN N'Ağ / İstemci'
         WHEN @WaitType LIKE N'BACKUP%'                                            THEN N'Yedekleme'
         WHEN @WaitType LIKE N'PREEMPTIVE[_]%'                                     THEN N'İşletim sistemi'
         ELSE N'Diğer'
       END AS WaitCategory;
GO

/* =========================================================================
   dbo.usp_CollectPerformance
   ========================================================================= */
CREATE OR ALTER PROCEDURE dbo.usp_CollectPerformance
AS
BEGIN
    SET NOCOUNT ON;
    -- XML işlemleri için gerekli ayarlar (Agent job'u / sqlcmd farklı varsayılanlarla çalışabilir)
    SET ANSI_WARNINGS ON; SET ARITHABORT ON; SET CONCAT_NULL_YIELDS_NULL ON; SET ANSI_PADDING ON;

    DECLARE @Now     DATETIME2(0) = SYSDATETIME();
    DECLARE @NowMs   DATETIME2(3) = SYSDATETIME();

    /* ---------- CPU: Scheduler Monitor ring buffer'ındaki son kayıt ---------- */
    DECLARE @SqlCpu INT, @Idle INT;
    SELECT TOP (1)
           @SqlCpu = x.rec.value('(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int'),
           @Idle   = x.rec.value('(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'int')
    FROM  (SELECT [timestamp], CONVERT(XML, record) AS rec
           FROM   sys.dm_os_ring_buffers
           WHERE  ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR'
             AND  record LIKE N'%<SystemHealth>%') AS x
    ORDER BY x.[timestamp] DESC;

    /* ---------- Performans sayaçları ---------- */
    DECLARE @c TABLE (CounterName NVARCHAR(128) PRIMARY KEY, Value BIGINT);
    INSERT INTO @c (CounterName, Value)
    SELECT k.CounterName, MAX(pc.cntr_value)
    FROM   (VALUES (N'Batch Requests/sec',        N'%SQL Statistics%',     N''),
                   (N'SQL Compilations/sec',      N'%SQL Statistics%',     N''),
                   (N'Transactions/sec',          N'%:Databases%',         N'_Total'),
                   (N'Number of Deadlocks/sec',   N'%:Locks%',             N'_Total'),
                   (N'Page life expectancy',      N'%Buffer Manager%',     N''),
                   (N'User Connections',          N'%General Statistics%', N''),
                   (N'Processes blocked',         N'%General Statistics%', N''),
                   (N'Memory Grants Pending',     N'%Memory Manager%',     N''),
                   (N'Total Server Memory (KB)',  N'%Memory Manager%',     N''),
                   (N'Target Server Memory (KB)', N'%Memory Manager%',     N'')) AS k (CounterName, ObjectLike, InstanceName)
    JOIN   sys.dm_os_performance_counters AS pc
           ON  RTRIM(pc.counter_name) = k.CounterName
           AND pc.object_name LIKE k.ObjectLike
           AND RTRIM(pc.instance_name) = k.InstanceName
    GROUP BY k.CounterName;

    /* Kümülatif sayaçlar için saniye başına değer = (şimdiki - önceki) / geçen saniye */
    DECLARE @rate TABLE (CounterName NVARCHAR(128) PRIMARY KEY, PerSec DECIMAL(12,2), Delta BIGINT);
    INSERT INTO @rate (CounterName, PerSec, Delta)
    SELECT c.CounterName,
           CASE WHEN c.Value >= s.RawValue AND DATEDIFF(MILLISECOND, s.SampleTime, @NowMs) > 0
                THEN CAST((c.Value - s.RawValue) * 1000.0 / DATEDIFF(MILLISECOND, s.SampleTime, @NowMs) AS DECIMAL(12,2)) END,
           CASE WHEN c.Value >= s.RawValue THEN c.Value - s.RawValue END
    FROM   @c AS c
    JOIN   dbo.PerfCounterState AS s ON s.CounterName = c.CounterName
    WHERE  c.CounterName IN (N'Batch Requests/sec', N'SQL Compilations/sec', N'Transactions/sec', N'Number of Deadlocks/sec');

    MERGE dbo.PerfCounterState AS t
    USING (SELECT CounterName, Value FROM @c
           WHERE CounterName IN (N'Batch Requests/sec', N'SQL Compilations/sec', N'Transactions/sec', N'Number of Deadlocks/sec')) AS s
    ON t.CounterName = s.CounterName
    WHEN MATCHED THEN UPDATE SET RawValue = s.Value, SampleTime = @NowMs
    WHEN NOT MATCHED THEN INSERT (CounterName, RawValue, SampleTime) VALUES (s.CounterName, s.Value, @NowMs);

    INSERT INTO dbo.PerfSample (SampleTime, SqlCpuPct, OtherCpuPct, BatchRequestsSec, CompilationsSec, TransactionsSec,
                                PageLifeExpectancy, UserConnections, ActiveRequests, BlockedProcesses,
                                MemoryGrantsPending, Deadlocks, TotalMemoryMB, TargetMemoryMB)
    SELECT @Now,
           @SqlCpu,
           CASE WHEN @Idle IS NULL THEN NULL WHEN 100 - @Idle - @SqlCpu > 0 THEN 100 - @Idle - @SqlCpu ELSE 0 END,
           (SELECT PerSec FROM @rate WHERE CounterName = N'Batch Requests/sec'),
           (SELECT PerSec FROM @rate WHERE CounterName = N'SQL Compilations/sec'),
           (SELECT PerSec FROM @rate WHERE CounterName = N'Transactions/sec'),
           (SELECT Value  FROM @c    WHERE CounterName = N'Page life expectancy'),
           (SELECT Value  FROM @c    WHERE CounterName = N'User Connections'),
           (SELECT COUNT(*) FROM sys.dm_exec_requests AS r
              JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
             WHERE s.is_user_process = 1 AND r.session_id <> @@SPID),
           (SELECT Value  FROM @c    WHERE CounterName = N'Processes blocked'),
           (SELECT Value  FROM @c    WHERE CounterName = N'Memory Grants Pending'),
           (SELECT Delta  FROM @rate WHERE CounterName = N'Number of Deadlocks/sec'),
           (SELECT Value / 1024 FROM @c WHERE CounterName = N'Total Server Memory (KB)'),
           (SELECT Value / 1024 FROM @c WHERE CounterName = N'Target Server Memory (KB)');

    /* ---------- Bekleme istatistikleri (fark) ---------- */
    SELECT ws.wait_type, ws.wait_time_ms, ws.signal_wait_time_ms, ws.waiting_tasks_count
    INTO   #w
    FROM   sys.dm_os_wait_stats AS ws
    WHERE  ws.wait_time_ms > 0
      AND  NOT EXISTS (SELECT 1 FROM dbo.IgnoredWaitType AS i WHERE i.WaitType = ws.wait_type);

    IF EXISTS (SELECT 1 FROM dbo.WaitStatsState)
        INSERT INTO dbo.WaitStatsSample (SampleTime, WaitType, WaitTimeMs, SignalWaitTimeMs, WaitingTasks)
        SELECT TOP (15) @Now, w.wait_type,
               w.wait_time_ms - s.WaitTimeMs,
               w.signal_wait_time_ms - s.SignalWaitTimeMs,
               w.waiting_tasks_count - s.WaitingTasks
        FROM   #w AS w
        JOIN   dbo.WaitStatsState AS s ON s.WaitType = w.wait_type
        WHERE  w.wait_time_ms > s.WaitTimeMs              -- sunucu yeniden başlarsa sayaç sıfırlanır
        ORDER BY w.wait_time_ms - s.WaitTimeMs DESC;

    DELETE FROM dbo.WaitStatsState;
    INSERT INTO dbo.WaitStatsState (WaitType, WaitTimeMs, SignalWaitTimeMs, WaitingTasks)
    SELECT wait_type, wait_time_ms, signal_wait_time_ms, waiting_tasks_count FROM #w;

    /* ---------- Dosya bazında disk gecikmesi (fark) ---------- */
    SELECT vfs.database_id, vfs.file_id, mf.type_desc,
           vfs.num_of_reads, vfs.io_stall_read_ms, vfs.num_of_bytes_read,
           vfs.num_of_writes, vfs.io_stall_write_ms, vfs.num_of_bytes_written
    INTO   #io
    FROM   sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
    JOIN   sys.master_files AS mf ON mf.database_id = vfs.database_id AND mf.file_id = vfs.file_id;

    IF EXISTS (SELECT 1 FROM dbo.FileIoState)
        INSERT INTO dbo.FileIoSample (SampleTime, DatabaseName, FileType, Reads, ReadStallMs, ReadMB, Writes, WriteStallMs, WrittenMB)
        SELECT @Now, DB_NAME(i.database_id),
               CASE WHEN i.type_desc = N'LOG' THEN 'LOG' ELSE 'DATA' END,
               SUM(i.num_of_reads - s.Reads),
               SUM(i.io_stall_read_ms - s.ReadStallMs),
               CAST(SUM(i.num_of_bytes_read - s.BytesRead) / 1048576.0 AS DECIMAL(18,2)),
               SUM(i.num_of_writes - s.Writes),
               SUM(i.io_stall_write_ms - s.WriteStallMs),
               CAST(SUM(i.num_of_bytes_written - s.BytesWritten) / 1048576.0 AS DECIMAL(18,2))
        FROM   #io AS i
        JOIN   dbo.FileIoState AS s ON s.DatabaseId = i.database_id AND s.FileId = i.file_id
        WHERE  i.num_of_reads >= s.Reads AND i.num_of_writes >= s.Writes
          AND  DB_NAME(i.database_id) IS NOT NULL
        GROUP BY i.database_id, CASE WHEN i.type_desc = N'LOG' THEN 'LOG' ELSE 'DATA' END
        HAVING SUM(i.num_of_reads - s.Reads) + SUM(i.num_of_writes - s.Writes) > 0;

    DELETE FROM dbo.FileIoState;
    INSERT INTO dbo.FileIoState (DatabaseId, FileId, Reads, ReadStallMs, BytesRead, Writes, WriteStallMs, BytesWritten)
    SELECT database_id, file_id, num_of_reads, io_stall_read_ms, num_of_bytes_read,
           num_of_writes, io_stall_write_ms, num_of_bytes_written
    FROM   #io;

    /* ---------- Veritabanı boyutu (saatte bir) ---------- */
    IF NOT EXISTS (SELECT 1 FROM dbo.DatabaseSizeSample
                   WHERE ServerName = @@SERVERNAME AND SampleTime > DATEADD(MINUTE, -59, @Now))
    BEGIN
        INSERT INTO dbo.DatabaseSizeSample (SampleTime, DatabaseName, DataSizeMB, LogSizeMB, LogUsedPct)
        SELECT @Now, d.name,
               CAST(SUM(CASE WHEN mf.type_desc <> N'LOG' THEN CAST(mf.size AS BIGINT) END) * 8 / 1024.0 AS DECIMAL(18,2)),
               CAST(SUM(CASE WHEN mf.type_desc =  N'LOG' THEN CAST(mf.size AS BIGINT) END) * 8 / 1024.0 AS DECIMAL(18,2)),
               MAX(CAST(pc.cntr_value AS DECIMAL(5,2)))
        FROM   sys.databases AS d
        JOIN   sys.master_files AS mf ON mf.database_id = d.database_id
        LEFT JOIN sys.dm_os_performance_counters AS pc
               ON  pc.counter_name = N'Percent Log Used'
               AND pc.object_name LIKE N'%:Databases%'
               AND RTRIM(pc.instance_name) = d.name
        WHERE  d.source_database_id IS NULL
        GROUP BY d.name;
    END

    /* ---------- En pahalı sorgular (15 dakikada bir, fark) ---------- */
    IF NOT EXISTS (SELECT 1 FROM dbo.TopQuerySample
                   WHERE ServerName = @@SERVERNAME AND SampleTime > DATEADD(MINUTE, -14, @Now))
    BEGIN
        ;WITH qs AS (
            SELECT query_hash, execution_count, total_worker_time, total_elapsed_time, total_logical_reads,
                   sql_handle, statement_start_offset, statement_end_offset,
                   ROW_NUMBER() OVER (PARTITION BY query_hash ORDER BY total_worker_time DESC) AS rn
            FROM   sys.dm_exec_query_stats
        )
        SELECT query_hash,
               SUM(execution_count)                                     AS Executions,
               SUM(total_worker_time) / 1000                            AS CpuMs,
               SUM(total_elapsed_time) / 1000                           AS ElapsedMs,
               SUM(total_logical_reads)                                 AS LogicalReads,
               MAX(CASE WHEN rn = 1 THEN sql_handle END)                AS SqlHandle,       -- metin için en pahalı plan
               MAX(CASE WHEN rn = 1 THEN statement_start_offset END)    AS StartOffset,
               MAX(CASE WHEN rn = 1 THEN statement_end_offset END)      AS EndOffset
        INTO   #q
        FROM   qs
        GROUP BY query_hash;

        IF EXISTS (SELECT 1 FROM dbo.QueryStatsState)
        BEGIN
            ;WITH d AS (
                SELECT q.query_hash, q.SqlHandle, q.StartOffset, q.EndOffset,
                       -- plan bellekten düştüyse önceki değer geçersizdir, şimdiki değer kullanılır
                       CASE WHEN s.QueryHash IS NULL OR q.Executions < s.Executions THEN q.Executions   ELSE q.Executions   - s.Executions   END AS Executions,
                       CASE WHEN s.QueryHash IS NULL OR q.Executions < s.Executions THEN q.CpuMs        ELSE q.CpuMs        - s.CpuMs        END AS CpuMs,
                       CASE WHEN s.QueryHash IS NULL OR q.Executions < s.Executions THEN q.ElapsedMs    ELSE q.ElapsedMs    - s.ElapsedMs    END AS ElapsedMs,
                       CASE WHEN s.QueryHash IS NULL OR q.Executions < s.Executions THEN q.LogicalReads ELSE q.LogicalReads - s.LogicalReads END AS LogicalReads
                FROM   #q AS q
                LEFT JOIN dbo.QueryStatsState AS s ON s.QueryHash = q.query_hash
            )
            INSERT INTO dbo.TopQuerySample (SampleTime, QueryHash, DatabaseName, Executions, CpuMs, ElapsedMs, LogicalReads, QueryText)
            SELECT TOP (25) @Now, d.query_hash, DB_NAME(t.dbid), d.Executions, d.CpuMs, d.ElapsedMs, d.LogicalReads,
                   LEFT(LTRIM(REPLACE(REPLACE(
                       SUBSTRING(t.text, d.StartOffset / 2 + 1,
                                 (CASE WHEN d.EndOffset = -1 THEN DATALENGTH(t.text) ELSE d.EndOffset END - d.StartOffset) / 2 + 1),
                       CHAR(13), N' '), CHAR(10), N' ')), 2000)
            FROM   d
            OUTER APPLY sys.dm_exec_sql_text(d.SqlHandle) AS t
            WHERE  d.Executions > 0 AND d.CpuMs > 0
              AND  ISNULL(DB_NAME(t.dbid), N'') <> N'DBAMonitor'     -- izleme aracının kendi sorguları hariç
            ORDER BY d.CpuMs DESC;
        END

        DELETE FROM dbo.QueryStatsState;
        INSERT INTO dbo.QueryStatsState (QueryHash, Executions, CpuMs, ElapsedMs, LogicalReads)
        SELECT query_hash, Executions, CpuMs, ElapsedMs, LogicalReads FROM #q;
    END
END
GO

/* =========================================================================
   dbo.usp_RollupPerformance
   Ham verileri saatlik özetlere çevirir. Son @HoursBack saati yeniden hesaplar
   (geç gelen veriler için). Özet tablosu boşsa tüm ham veriyi işler.
   ========================================================================= */
CREATE OR ALTER PROCEDURE dbo.usp_RollupPerformance
    @HoursBack INT = 3
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @HourNow DATETIME2(0) = DATEADD(HOUR, DATEDIFF(HOUR, '2000-01-01', SYSDATETIME()), CAST('2000-01-01' AS DATETIME2(0)));
    DECLARE @From    DATETIME2(0) = DATEADD(HOUR, -@HoursBack, @HourNow);

    IF NOT EXISTS (SELECT 1 FROM dbo.PerfHourly)
        SET @From = '2000-01-01';

    BEGIN TRAN;

    DELETE FROM dbo.PerfHourly      WHERE HourStart >= @From;
    DELETE FROM dbo.WaitStatsHourly WHERE HourStart >= @From;
    DELETE FROM dbo.FileIoHourly    WHERE HourStart >= @From;

    INSERT INTO dbo.PerfHourly (ServerName, HourStart, Samples, AvgSqlCpuPct, MaxSqlCpuPct, AvgOtherCpuPct,
                                AvgBatchRequestsSec, MaxBatchRequestsSec, AvgCompilationsSec, AvgTransactionsSec,
                                AvgPageLifeExpectancy, MinPageLifeExpectancy, AvgUserConnections, MaxUserConnections,
                                MaxBlockedProcesses, MaxMemoryGrantsPending, Deadlocks, AvgTotalMemoryMB, AvgTargetMemoryMB)
    SELECT ServerName, h.HourStart, COUNT(*),
           AVG(CAST(SqlCpuPct AS DECIMAL(5,2))), MAX(SqlCpuPct), AVG(CAST(OtherCpuPct AS DECIMAL(5,2))),
           AVG(BatchRequestsSec), MAX(BatchRequestsSec), AVG(CompilationsSec), AVG(TransactionsSec),
           AVG(PageLifeExpectancy), MIN(PageLifeExpectancy), AVG(UserConnections), MAX(UserConnections),
           MAX(BlockedProcesses), MAX(MemoryGrantsPending), SUM(Deadlocks), AVG(TotalMemoryMB), AVG(TargetMemoryMB)
    FROM   dbo.PerfSample
    CROSS APPLY (SELECT DATEADD(HOUR, DATEDIFF(HOUR, '2000-01-01', SampleTime), CAST('2000-01-01' AS DATETIME2(0))) AS HourStart) AS h
    WHERE  SampleTime >= @From
    GROUP BY ServerName, h.HourStart;

    INSERT INTO dbo.WaitStatsHourly (ServerName, HourStart, WaitType, WaitTimeMs, SignalWaitTimeMs, WaitingTasks)
    SELECT ServerName, h.HourStart, WaitType, SUM(WaitTimeMs), SUM(SignalWaitTimeMs), SUM(WaitingTasks)
    FROM   dbo.WaitStatsSample
    CROSS APPLY (SELECT DATEADD(HOUR, DATEDIFF(HOUR, '2000-01-01', SampleTime), CAST('2000-01-01' AS DATETIME2(0))) AS HourStart) AS h
    WHERE  SampleTime >= @From
    GROUP BY ServerName, h.HourStart, WaitType;

    INSERT INTO dbo.FileIoHourly (ServerName, HourStart, DatabaseName, FileType, Reads, ReadStallMs, ReadMB, Writes, WriteStallMs, WrittenMB)
    SELECT ServerName, h.HourStart, DatabaseName, FileType,
           SUM(Reads), SUM(ReadStallMs), SUM(ReadMB), SUM(Writes), SUM(WriteStallMs), SUM(WrittenMB)
    FROM   dbo.FileIoSample
    CROSS APPLY (SELECT DATEADD(HOUR, DATEDIFF(HOUR, '2000-01-01', SampleTime), CAST('2000-01-01' AS DATETIME2(0))) AS HourStart) AS h
    WHERE  SampleTime >= @From
    GROUP BY ServerName, h.HourStart, DatabaseName, FileType;

    COMMIT;
END
GO

PRINT N'Performans tabloları, usp_CollectPerformance ve usp_RollupPerformance oluşturuldu.';
GO
