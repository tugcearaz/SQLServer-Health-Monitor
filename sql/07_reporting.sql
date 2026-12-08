/*
    SQL Server Health Monitor
    07 - Raporlama fonksiyonları (Grafana) ve veri saklama

    Grafana panelleri tabloları doğrudan okumaz, bu fonksiyonları çağırır. Böylece:
      - Panel sorguları kısa kalır, iş mantığı veritabanında durur.
      - Seçilen zaman aralığına göre doğru kaynak otomatik seçilir:
            3 güne kadar  -> ham veri (dakikalık)
            60 güne kadar -> saatlik özet
            daha uzun     -> günlük (saatlik özetlerden)
      - Grafana zamanları UTC bekler; tablolar sunucu saatiyle tutulur, dönüşüm burada yapılır.

    Ortak parametreler
      @From, @To   Grafana'daki zaman aralığı:  $__timeFrom(), $__timeTo()
      @Server      Sunucu adı; '*' tüm sunucular

    Örnek
      SELECT * FROM dbo.fn_Perf(DATEADD(DAY, -1, SYSDATETIMEOFFSET()), SYSDATETIMEOFFSET(), N'*');
*/

USE DBAMonitor;
GO

/* =========================================================================
   Zaman aralığı yardımcı fonksiyonu
   ========================================================================= */
CREATE OR ALTER FUNCTION dbo.fn_Range (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0))
RETURNS TABLE
AS
RETURN
SELECT o.TzOffset,
       DATEADD(MINUTE, o.TzOffset, CAST(SWITCHOFFSET(@From, 0) AS DATETIME2(0))) AS FromL,   -- sunucu saatine çevrilmiş başlangıç
       DATEADD(MINUTE, o.TzOffset, CAST(SWITCHOFFSET(@To,   0) AS DATETIME2(0))) AS ToL,
       DATEDIFF(HOUR, @From, @To)                                            AS RangeHours,
       CASE WHEN DATEDIFF(HOUR, @From, @To) <= 72   THEN 'raw'
            WHEN DATEDIFF(HOUR, @From, @To) <= 1440 THEN 'hour'
            ELSE 'day' END                                                   AS Grain
FROM  (SELECT DATEPART(TZOFFSET, SYSDATETIMEOFFSET()) AS TzOffset) AS o;
GO

/* Sunucu saatindeki bir zamanı UTC'ye çevirir */
CREATE OR ALTER FUNCTION dbo.fn_ToUtc (@Local DATETIME2(0))
RETURNS DATETIME2(0)
WITH SCHEMABINDING
AS
BEGIN
    RETURN DATEADD(MINUTE, -DATEPART(TZOFFSET, SYSDATETIMEOFFSET()), @Local);
END
GO

/* =========================================================================
   Sunucular ve genel durum
   ========================================================================= */
CREATE OR ALTER VIEW dbo.vw_ServerList
AS
SELECT ServerName FROM dbo.MonitoredServer WHERE IsEnabled = 1;
GO

CREATE OR ALTER VIEW dbo.vw_ServerOverview
AS
SELECT s.ServerName,
       s.Environment,
       CASE WHEN lr.RunTime IS NULL                    THEN N'VERİ YOK'
            WHEN ISNULL(inc.CriticalOpen, 0) > 0       THEN N'KRİTİK'
            WHEN ISNULL(inc.WarningOpen, 0)  > 0       THEN N'UYARI'
            ELSE N'SAĞLIKLI' END                                      AS Status,
       ISNULL(inc.CriticalOpen, 0)                                    AS CriticalOpen,
       ISNULL(inc.WarningOpen, 0)                                     AS WarningOpen,
       dbo.fn_ToUtc(lr.RunTime)                                       AS LastCheck,
       DATEDIFF(MINUTE, lr.RunTime, SYSDATETIME())                    AS MinutesSinceCheck,
       dbs.DatabaseCount,
       dbs.TotalSizeGB,
       s.LastError
FROM   dbo.MonitoredServer AS s
OUTER APPLY (SELECT MAX(RunTime) AS RunTime FROM dbo.HealthCheckRun AS r WHERE r.ServerName = s.ServerName) AS lr
OUTER APPLY (SELECT SUM(CASE WHEN Severity = 'CRITICAL' THEN 1 ELSE 0 END) AS CriticalOpen,
                    SUM(CASE WHEN Severity = 'WARNING'  THEN 1 ELSE 0 END) AS WarningOpen
             FROM   dbo.Incident AS i WHERE i.ServerName = s.ServerName AND i.ResolvedAt IS NULL) AS inc
OUTER APPLY (SELECT COUNT(*) AS DatabaseCount,
                    CAST(SUM(DataSizeMB + LogSizeMB) / 1024.0 AS DECIMAL(12,2)) AS TotalSizeGB
             FROM   dbo.DatabaseSizeSample AS d
             WHERE  d.ServerName = s.ServerName
               AND  d.SampleTime = (SELECT MAX(SampleTime) FROM dbo.DatabaseSizeSample AS d2 WHERE d2.ServerName = s.ServerName)) AS dbs
WHERE  s.IsEnabled = 1;
GO

/* =========================================================================
   Olaylar
   ========================================================================= */
CREATE OR ALTER FUNCTION dbo.fn_OpenIncidents (@Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT IncidentId, ServerName, Severity, CheckName,
       NULLIF(ObjectName, N'')           AS DatabaseName,
       dbo.fn_ToUtc(OpenedAt)            AS OpenedAt,
       DurationMin,
       LastMessage                       AS Message
FROM   dbo.Incident
WHERE  ResolvedAt IS NULL
  AND  (@Server = N'*' OR ServerName = @Server);
GO

CREATE OR ALTER FUNCTION dbo.fn_IncidentHistory (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT i.IncidentId, i.ServerName, i.MaxSeverity AS Severity, i.CheckName,
       NULLIF(i.ObjectName, N'')            AS DatabaseName,
       dbo.fn_ToUtc(i.OpenedAt)             AS OpenedAt,
       dbo.fn_ToUtc(i.ResolvedAt)           AS ResolvedAt,
       i.DurationMin,
       CASE WHEN i.ResolvedAt IS NULL THEN N'Açık' ELSE N'Çözüldü' END AS State,
       i.LastMessage                        AS Message
FROM   dbo.Incident AS i
CROSS APPLY dbo.fn_Range(@From, @To) AS r
WHERE  i.OpenedAt <= r.ToL
  AND  (i.ResolvedAt IS NULL OR i.ResolvedAt >= r.FromL)
  AND  (@Server = N'*' OR i.ServerName = @Server);
GO

/* Seçilen aralıkta açılan olayların özeti (MTTR = ortalama çözülme süresi) */
CREATE OR ALTER FUNCTION dbo.fn_IncidentStats (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT COUNT(*)                                                             AS Incidents,
       SUM(CASE WHEN i.MaxSeverity = 'CRITICAL' THEN 1 ELSE 0 END)          AS CriticalIncidents,
       SUM(CASE WHEN i.ResolvedAt IS NULL THEN 1 ELSE 0 END)                AS StillOpen,
       AVG(CASE WHEN i.ResolvedAt IS NOT NULL THEN CAST(i.DurationMin AS DECIMAL(12,1)) END) AS MttrMinutes
FROM   dbo.Incident AS i
CROSS APPLY dbo.fn_Range(@From, @To) AS r
WHERE  i.OpenedAt BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR i.ServerName = @Server);
GO

/* En sık tekrarlayan sorunlar */
CREATE OR ALTER FUNCTION dbo.fn_IncidentTop (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT i.CheckName, COUNT(*) AS Incidents, SUM(i.DurationMin) AS TotalMinutes
FROM   dbo.Incident AS i
CROSS APPLY dbo.fn_Range(@From, @To) AS r
WHERE  i.OpenedAt BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR i.ServerName = @Server)
GROUP BY i.CheckName;
GO

/* Zaman içinde kritik / uyarı sayısı */
CREATE OR ALTER FUNCTION dbo.fn_HealthTrend (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT dbo.fn_ToUtc(x.Bucket) AS [time], v.metric, SUM(v.value) AS value
FROM (
    SELECT hr.ServerName, b.Bucket, MAX(hr.CriticalCount) AS Crit, MAX(hr.WarningCount) AS Warn
    FROM   dbo.HealthCheckRun AS hr
    CROSS APPLY dbo.fn_Range(@From, @To) AS r
    CROSS APPLY (SELECT CASE r.Grain
                          WHEN 'raw'  THEN DATEADD(MINUTE, DATEDIFF(MINUTE, '2000-01-01', hr.RunTime) / 10 * 10, CAST('2000-01-01' AS DATETIME2(0)))
                          WHEN 'hour' THEN DATEADD(HOUR,   DATEDIFF(HOUR,   '2000-01-01', hr.RunTime), CAST('2000-01-01' AS DATETIME2(0)))
                          ELSE             DATEADD(DAY,    DATEDIFF(DAY,    '2000-01-01', hr.RunTime), CAST('2000-01-01' AS DATETIME2(0)))
                        END AS Bucket) AS b
    WHERE  hr.RunTime BETWEEN r.FromL AND r.ToL
      AND  (@Server = N'*' OR hr.ServerName = @Server)
    GROUP BY hr.ServerName, b.Bucket
) AS x
CROSS APPLY (VALUES (N'Kritik', x.Crit), (N'Uyarı', x.Warn)) AS v (metric, value)
GROUP BY x.Bucket, v.metric;
GO

/* =========================================================================
   Performans
   ========================================================================= */
CREATE OR ALTER FUNCTION dbo.fn_Perf (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
/* Ham veri (3 güne kadar) */
SELECT dbo.fn_ToUtc(p.SampleTime) AS [time], p.ServerName,
       CAST(p.SqlCpuPct AS DECIMAL(5,2))   AS SqlCpuPct,
       CAST(p.OtherCpuPct AS DECIMAL(5,2)) AS OtherCpuPct,
       p.BatchRequestsSec, p.CompilationsSec, p.TransactionsSec,
       p.PageLifeExpectancy, p.UserConnections, p.BlockedProcesses, p.MemoryGrantsPending,
       p.Deadlocks, p.TotalMemoryMB, p.TargetMemoryMB
FROM   dbo.PerfSample AS p
CROSS APPLY dbo.fn_Range(@From, @To) AS r
WHERE  r.Grain = 'raw'
  AND  p.SampleTime BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR p.ServerName = @Server)
UNION ALL
/* Saatlik özet (60 güne kadar) */
SELECT dbo.fn_ToUtc(h.HourStart), h.ServerName,
       h.AvgSqlCpuPct, h.AvgOtherCpuPct,
       h.AvgBatchRequestsSec, h.AvgCompilationsSec, h.AvgTransactionsSec,
       h.AvgPageLifeExpectancy, h.AvgUserConnections, h.MaxBlockedProcesses, h.MaxMemoryGrantsPending,
       h.Deadlocks, h.AvgTotalMemoryMB, h.AvgTargetMemoryMB
FROM   dbo.PerfHourly AS h
CROSS APPLY dbo.fn_Range(@From, @To) AS r
WHERE  r.Grain = 'hour'
  AND  h.HourStart BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR h.ServerName = @Server)
UNION ALL
/* Günlük (daha uzun aralıklar) */
SELECT dbo.fn_ToUtc(d.DayStart), d.ServerName,
       AVG(h.AvgSqlCpuPct), AVG(h.AvgOtherCpuPct),
       AVG(h.AvgBatchRequestsSec), AVG(h.AvgCompilationsSec), AVG(h.AvgTransactionsSec),
       AVG(h.AvgPageLifeExpectancy), AVG(h.AvgUserConnections), MAX(h.MaxBlockedProcesses), MAX(h.MaxMemoryGrantsPending),
       SUM(h.Deadlocks), AVG(h.AvgTotalMemoryMB), AVG(h.AvgTargetMemoryMB)
FROM   dbo.PerfHourly AS h
CROSS APPLY dbo.fn_Range(@From, @To) AS r
CROSS APPLY (SELECT h.ServerName, DATEADD(DAY, DATEDIFF(DAY, '2000-01-01', h.HourStart), CAST('2000-01-01' AS DATETIME2(0))) AS DayStart) AS d
WHERE  r.Grain = 'day'
  AND  h.HourStart BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR h.ServerName = @Server)
GROUP BY d.ServerName, d.DayStart;
GO

/* Bekleme türleri: seçilen aralıktaki toplam */
CREATE OR ALTER FUNCTION dbo.fn_WaitStats (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT w.WaitType, c.WaitCategory,
       CAST(SUM(w.WaitTimeMs) / 1000.0 AS DECIMAL(18,1))                                  AS WaitSec,
       CAST(100.0 * SUM(w.SignalWaitTimeMs) / NULLIF(SUM(w.WaitTimeMs), 0) AS DECIMAL(5,1)) AS SignalPct,
       SUM(w.WaitingTasks)                                                                AS WaitingTasks,
       CAST(1.0 * SUM(w.WaitTimeMs) / NULLIF(SUM(w.WaitingTasks), 0) AS DECIMAL(18,2))    AS AvgWaitMs
FROM (
    SELECT s.ServerName, s.WaitType, s.WaitTimeMs, s.SignalWaitTimeMs, s.WaitingTasks
    FROM   dbo.WaitStatsSample AS s CROSS APPLY dbo.fn_Range(@From, @To) AS r
    WHERE  r.Grain = 'raw' AND s.SampleTime BETWEEN r.FromL AND r.ToL
    UNION ALL
    SELECT h.ServerName, h.WaitType, h.WaitTimeMs, h.SignalWaitTimeMs, h.WaitingTasks
    FROM   dbo.WaitStatsHourly AS h CROSS APPLY dbo.fn_Range(@From, @To) AS r
    WHERE  r.Grain <> 'raw' AND h.HourStart BETWEEN r.FromL AND r.ToL
) AS w
CROSS APPLY dbo.fn_WaitCategory(w.WaitType) AS c
WHERE  (@Server = N'*' OR w.ServerName = @Server)
GROUP BY w.WaitType, c.WaitCategory;
GO

/* Bekleme süresinin kategorilere göre zaman içindeki dağılımı (saniye) */
CREATE OR ALTER FUNCTION dbo.fn_WaitCategorySeries (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT dbo.fn_ToUtc(w.Bucket) AS [time], c.WaitCategory AS metric,
       CAST(SUM(w.WaitTimeMs) / 1000.0 AS DECIMAL(18,1)) AS value
FROM (
    SELECT s.ServerName, s.WaitType, s.WaitTimeMs, s.SampleTime AS Bucket
    FROM   dbo.WaitStatsSample AS s CROSS APPLY dbo.fn_Range(@From, @To) AS r
    WHERE  r.Grain = 'raw' AND s.SampleTime BETWEEN r.FromL AND r.ToL
    UNION ALL
    SELECT h.ServerName, h.WaitType, h.WaitTimeMs,
           CASE r.Grain WHEN 'hour' THEN h.HourStart
                ELSE DATEADD(DAY, DATEDIFF(DAY, '2000-01-01', h.HourStart), CAST('2000-01-01' AS DATETIME2(0))) END
    FROM   dbo.WaitStatsHourly AS h CROSS APPLY dbo.fn_Range(@From, @To) AS r
    WHERE  r.Grain <> 'raw' AND h.HourStart BETWEEN r.FromL AND r.ToL
) AS w
CROSS APPLY dbo.fn_WaitCategory(w.WaitType) AS c
WHERE  (@Server = N'*' OR w.ServerName = @Server)
GROUP BY w.Bucket, c.WaitCategory;
GO

/* Disk gecikmesi: veritabanı ve dosya türü bazında (ms) */
CREATE OR ALTER FUNCTION dbo.fn_FileIo (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT f.ServerName, f.DatabaseName, f.FileType,
       SUM(f.Reads)                                                                   AS Reads,
       SUM(f.Writes)                                                                  AS Writes,
       CAST(1.0 * SUM(f.ReadStallMs)  / NULLIF(SUM(f.Reads), 0)  AS DECIMAL(12,2))    AS AvgReadMs,
       CAST(1.0 * SUM(f.WriteStallMs) / NULLIF(SUM(f.Writes), 0) AS DECIMAL(12,2))    AS AvgWriteMs,
       SUM(f.ReadMB)                                                                  AS ReadMB,
       SUM(f.WrittenMB)                                                               AS WrittenMB
FROM (
    SELECT s.ServerName, s.DatabaseName, s.FileType, s.Reads, s.ReadStallMs, s.ReadMB, s.Writes, s.WriteStallMs, s.WrittenMB
    FROM   dbo.FileIoSample AS s CROSS APPLY dbo.fn_Range(@From, @To) AS r
    WHERE  r.Grain = 'raw' AND s.SampleTime BETWEEN r.FromL AND r.ToL
    UNION ALL
    SELECT h.ServerName, h.DatabaseName, h.FileType, h.Reads, h.ReadStallMs, h.ReadMB, h.Writes, h.WriteStallMs, h.WrittenMB
    FROM   dbo.FileIoHourly AS h CROSS APPLY dbo.fn_Range(@From, @To) AS r
    WHERE  r.Grain <> 'raw' AND h.HourStart BETWEEN r.FromL AND r.ToL
) AS f
WHERE  (@Server = N'*' OR f.ServerName = @Server)
GROUP BY f.ServerName, f.DatabaseName, f.FileType;
GO

/* Ortalama okuma / yazma gecikmesinin zaman içindeki değişimi (ms) */
CREATE OR ALTER FUNCTION dbo.fn_FileIoLatencySeries (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT dbo.fn_ToUtc(f.Bucket) AS [time], v.metric, v.value
FROM (
    SELECT Bucket,
           CAST(1.0 * SUM(ReadStallMs)  / NULLIF(SUM(Reads), 0)  AS DECIMAL(12,2)) AS ReadMs,
           CAST(1.0 * SUM(WriteStallMs) / NULLIF(SUM(Writes), 0) AS DECIMAL(12,2)) AS WriteMs
    FROM (
        SELECT s.ServerName, s.SampleTime AS Bucket, s.Reads, s.ReadStallMs, s.Writes, s.WriteStallMs
        FROM   dbo.FileIoSample AS s CROSS APPLY dbo.fn_Range(@From, @To) AS r
        WHERE  r.Grain = 'raw' AND s.SampleTime BETWEEN r.FromL AND r.ToL
        UNION ALL
        SELECT h.ServerName,
               CASE r.Grain WHEN 'hour' THEN h.HourStart
                    ELSE DATEADD(DAY, DATEDIFF(DAY, '2000-01-01', h.HourStart), CAST('2000-01-01' AS DATETIME2(0))) END,
               h.Reads, h.ReadStallMs, h.Writes, h.WriteStallMs
        FROM   dbo.FileIoHourly AS h CROSS APPLY dbo.fn_Range(@From, @To) AS r
        WHERE  r.Grain <> 'raw' AND h.HourStart BETWEEN r.FromL AND r.ToL
    ) AS x
    WHERE  (@Server = N'*' OR x.ServerName = @Server)
    GROUP BY Bucket
) AS f
CROSS APPLY (VALUES (N'Okuma', f.ReadMs), (N'Yazma', f.WriteMs)) AS v (metric, value)
WHERE  v.value IS NOT NULL;
GO

/* Veritabanı boyutlarının zaman içindeki değişimi (MB) */
CREATE OR ALTER FUNCTION dbo.fn_DatabaseSizeSeries (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT dbo.fn_ToUtc(b.Bucket) AS [time],
       CASE WHEN @Server = N'*' THEN s.ServerName + N' / ' ELSE N'' END + s.DatabaseName AS metric,
       MAX(s.DataSizeMB + s.LogSizeMB) AS value
FROM   dbo.DatabaseSizeSample AS s
CROSS APPLY dbo.fn_Range(@From, @To) AS r
CROSS APPLY (SELECT CASE WHEN r.Grain = 'day'
                         THEN DATEADD(DAY,  DATEDIFF(DAY,  '2000-01-01', s.SampleTime), CAST('2000-01-01' AS DATETIME2(0)))
                         ELSE DATEADD(HOUR, DATEDIFF(HOUR, '2000-01-01', s.SampleTime), CAST('2000-01-01' AS DATETIME2(0))) END AS Bucket) AS b
WHERE  s.SampleTime BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR s.ServerName = @Server)
  AND  s.DatabaseName NOT IN (N'master', N'model', N'msdb', N'tempdb')
GROUP BY b.Bucket, s.ServerName, s.DatabaseName;
GO

/* Seçilen aralıkta veritabanı büyümesi (kapasite planlama)
   Boyut saatte bir ölçüldüğü için aralığın başındaki değer, başlangıçtan önceki son ölçümden alınır.
   Sadece aralığın sonunda hâlâ var olan veritabanları listelenir. */
CREATE OR ALTER FUNCTION dbo.fn_DatabaseGrowth (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT k.ServerName, k.DatabaseName,
       ISNULL(f0.SizeMB, f1.SizeMB)                                              AS SizeAtStartMB,
       k.SizeMB                                                                  AS SizeNowMB,
       k.SizeMB - ISNULL(f0.SizeMB, f1.SizeMB)                                   AS GrowthMB,
       CAST(100.0 * (k.SizeMB - ISNULL(f0.SizeMB, f1.SizeMB))
            / NULLIF(ISNULL(f0.SizeMB, f1.SizeMB), 0) AS DECIMAL(9,2))           AS GrowthPct,
       k.LogUsedPct
FROM (
    SELECT d.ServerName, d.DatabaseName, d.DataSizeMB + d.LogSizeMB AS SizeMB, d.LogUsedPct, r.FromL
    FROM   dbo.DatabaseSizeSample AS d
    CROSS APPLY dbo.fn_Range(@From, @To) AS r
    WHERE  (@Server = N'*' OR d.ServerName = @Server)
      AND  d.SampleTime = (SELECT MAX(d2.SampleTime) FROM dbo.DatabaseSizeSample AS d2
                           WHERE d2.ServerName = d.ServerName AND d2.SampleTime <= r.ToL)
) AS k
OUTER APPLY (SELECT TOP (1) s.DataSizeMB + s.LogSizeMB AS SizeMB FROM dbo.DatabaseSizeSample AS s
             WHERE s.ServerName = k.ServerName AND s.DatabaseName = k.DatabaseName AND s.SampleTime <= k.FromL
             ORDER BY s.SampleTime DESC) AS f0
OUTER APPLY (SELECT TOP (1) s.DataSizeMB + s.LogSizeMB AS SizeMB FROM dbo.DatabaseSizeSample AS s
             WHERE s.ServerName = k.ServerName AND s.DatabaseName = k.DatabaseName AND s.SampleTime > k.FromL
             ORDER BY s.SampleTime) AS f1;
GO

/* En çok kaynak tüketen sorgular */
CREATE OR ALTER FUNCTION dbo.fn_TopQueries (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT TOP (25)
       MAX(q.ServerName)                                                       AS ServerName,
       MAX(q.DatabaseName)                                                     AS DatabaseName,
       SUM(q.Executions)                                                       AS Executions,
       CAST(SUM(q.CpuMs) / 1000.0 AS DECIMAL(18,1))                            AS CpuSec,
       CAST(1.0 * SUM(q.CpuMs) / NULLIF(SUM(q.Executions), 0) AS DECIMAL(18,2))     AS AvgCpuMs,
       CAST(1.0 * SUM(q.ElapsedMs) / NULLIF(SUM(q.Executions), 0) AS DECIMAL(18,2)) AS AvgDurationMs,
       SUM(q.LogicalReads)                                                     AS LogicalReads,
       MAX(q.QueryText)                                                        AS QueryText,
       CONVERT(VARCHAR(18), q.QueryHash, 1)                                    AS QueryHash
FROM   dbo.TopQuerySample AS q
CROSS APPLY dbo.fn_Range(@From, @To) AS r
WHERE  q.SampleTime BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR q.ServerName = @Server)
GROUP BY q.QueryHash
ORDER BY SUM(q.CpuMs) DESC;
GO

/* =========================================================================
   Yedekler ve bakım
   ========================================================================= */
CREATE OR ALTER VIEW dbo.vw_BackupStatus
AS
SELECT b.ServerName, b.DatabaseName,
       dbo.fn_ToUtc(MAX(CASE WHEN b.BackupType = 'FULL' AND b.Status = 'SUCCESS' THEN b.EndTime END)) AS LastFull,
       dbo.fn_ToUtc(MAX(CASE WHEN b.BackupType = 'DIFF' AND b.Status = 'SUCCESS' THEN b.EndTime END)) AS LastDiff,
       dbo.fn_ToUtc(MAX(CASE WHEN b.BackupType = 'LOG'  AND b.Status = 'SUCCESS' THEN b.EndTime END)) AS LastLog,
       DATEDIFF(MINUTE, MAX(CASE WHEN b.BackupType = 'FULL' AND b.Status = 'SUCCESS' THEN b.EndTime END), SYSDATETIME()) / 60.0 AS FullAgeHours,
       DATEDIFF(MINUTE, MAX(CASE WHEN b.BackupType = 'LOG'  AND b.Status = 'SUCCESS' THEN b.EndTime END), SYSDATETIME())        AS LogAgeMinutes,
       SUM(CASE WHEN b.Status = 'FAILED' AND b.StartTime > DATEADD(DAY, -1, SYSDATETIME()) THEN 1 ELSE 0 END)                   AS FailedLast24h,
       CAST(MAX(CASE WHEN b.BackupType = 'FULL' AND b.Status = 'SUCCESS' THEN b.SizeMB END) AS DECIMAL(12,2))                   AS LargestFullMB
FROM   dbo.BackupLog AS b
WHERE  b.StartTime > DATEADD(DAY, -30, SYSDATETIME())
  -- silinmiş veritabanları listelenmesin: sunucunun son boyut ölçümünde olanlar
  AND  EXISTS (SELECT 1 FROM dbo.DatabaseSizeSample AS d
               WHERE d.ServerName = b.ServerName AND d.DatabaseName = b.DatabaseName
                 AND d.SampleTime = (SELECT MAX(SampleTime) FROM dbo.DatabaseSizeSample AS d2 WHERE d2.ServerName = b.ServerName))
GROUP BY b.ServerName, b.DatabaseName;
GO

CREATE OR ALTER FUNCTION dbo.fn_BackupHistory (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT dbo.fn_ToUtc(b.StartTime) AS StartTime, b.ServerName, b.DatabaseName, b.BackupType, b.Status,
       b.SizeMB, b.DurationSec, b.FilePath, b.Message
FROM   dbo.BackupLog AS b
CROSS APPLY dbo.fn_Range(@From, @To) AS r
WHERE  b.StartTime BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR b.ServerName = @Server);
GO

/* Toplam yedek boyutu (MB): 60 güne kadar saatlik, daha uzun aralıkta günlük */
CREATE OR ALTER FUNCTION dbo.fn_BackupSizeSeries (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT dbo.fn_ToUtc(d.Bucket) AS [time], b.BackupType AS metric, SUM(b.SizeMB) AS value
FROM   dbo.BackupLog AS b
CROSS APPLY dbo.fn_Range(@From, @To) AS r
CROSS APPLY (SELECT CASE WHEN r.Grain = 'day'
                         THEN DATEADD(DAY,  DATEDIFF(DAY,  '2000-01-01', b.StartTime), CAST('2000-01-01' AS DATETIME2(0)))
                         ELSE DATEADD(HOUR, DATEDIFF(HOUR, '2000-01-01', b.StartTime), CAST('2000-01-01' AS DATETIME2(0))) END AS Bucket) AS d
WHERE  b.StartTime BETWEEN r.FromL AND r.ToL
  AND  b.Status = 'SUCCESS'
  AND  (@Server = N'*' OR b.ServerName = @Server)
GROUP BY d.Bucket, b.BackupType;
GO

CREATE OR ALTER FUNCTION dbo.fn_IndexMaintenance (@From DATETIMEOFFSET(0), @To DATETIMEOFFSET(0), @Server NVARCHAR(128))
RETURNS TABLE
AS
RETURN
SELECT dbo.fn_ToUtc(m.StartTime) AS StartTime, m.ServerName, m.DatabaseName,
       m.SchemaName + N'.' + m.TableName AS TableName, m.IndexName, m.PageCount,
       m.FragmentationBefore, m.FragmentationAfter, m.Action, m.Status, m.DurationSec, m.Message
FROM   dbo.IndexMaintenanceLog AS m
CROSS APPLY dbo.fn_Range(@From, @To) AS r
WHERE  m.StartTime BETWEEN r.FromL AND r.ToL
  AND  (@Server = N'*' OR m.ServerName = @Server);
GO

/* =========================================================================
   Veri saklama: eski kayıtları siler (Agent job'u haftada bir çalıştırır)
   ========================================================================= */
CREATE OR ALTER PROCEDURE dbo.usp_PurgeHistory
    @RawDays      INT = 14,     -- dakikalık performans verisi
    @DetailDays   INT = 90,     -- sağlık kontrolü ayrıntıları, en pahalı sorgular, mail kayıtları
    @SummaryDays  INT = 400     -- saatlik özetler, olaylar, yedek ve bakım geçmişi (13 ay)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Raw     DATETIME2(0) = DATEADD(DAY, -@RawDays,     SYSDATETIME());
    DECLARE @Detail  DATETIME2(0) = DATEADD(DAY, -@DetailDays,  SYSDATETIME());
    DECLARE @Summary DATETIME2(0) = DATEADD(DAY, -@SummaryDays, SYSDATETIME());

    -- Silmeden önce son saatlerin özeti alınmış olsun
    EXEC dbo.usp_RollupPerformance @HoursBack = 3;

    DELETE FROM dbo.PerfSample       WHERE SampleTime < @Raw;
    DELETE FROM dbo.WaitStatsSample  WHERE SampleTime < @Raw;
    DELETE FROM dbo.FileIoSample     WHERE SampleTime < @Raw;

    DELETE res FROM dbo.HealthCheckResult AS res
    JOIN dbo.HealthCheckRun AS r ON r.RunId = res.RunId
    WHERE r.RunTime < @Detail;
    DELETE FROM dbo.TopQuerySample   WHERE SampleTime < @Detail;
    DELETE FROM dbo.NotificationLog  WHERE CreatedAt  < @Detail;

    -- Çalıştırma özetleri (kritik/uyarı sayıları) uzun dönem trend için saklanır
    DELETE r FROM dbo.HealthCheckRun AS r
    WHERE r.RunTime < @Summary
      AND NOT EXISTS (SELECT 1 FROM dbo.HealthCheckResult AS x WHERE x.RunId = r.RunId);
    DELETE FROM dbo.PerfHourly          WHERE HourStart < @Summary;
    DELETE FROM dbo.WaitStatsHourly     WHERE HourStart < @Summary;
    DELETE FROM dbo.FileIoHourly        WHERE HourStart < @Summary;
    DELETE FROM dbo.DatabaseSizeSample  WHERE SampleTime < @Summary;
    DELETE FROM dbo.BackupLog           WHERE StartTime < @Summary;
    DELETE FROM dbo.IndexMaintenanceLog WHERE StartTime < @Summary;
    DELETE FROM dbo.Incident            WHERE ResolvedAt < @Summary;
END
GO

PRINT N'Raporlama fonksiyonları ve usp_PurgeHistory oluşturuldu.';
GO
