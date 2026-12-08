/*
    SQL Server Health Monitor
    05 - Olay (incident) takibi ve e-posta alarmı

    Sağlık kontrolü her 10 dakikada bir çalışır ama aynı sorun için her seferinde mail atmak
    gürültü yaratır. Bu modül bulguları "olay"lara çevirir:

        Yeni sorun         -> olay açılır, mail gider
        WARNING -> CRITICAL -> olay yükselir, mail gider
        Sorun sürüyor      -> @RepeatMinutes dakikada bir hatırlatma maili
        Sorun düzeldi      -> olay kapanır, "çözüldü" maili gider (süresiyle birlikte)

    Olay geçmişi saklandığı için "son 30 günde kaç kritik olay oldu, ortalama ne kadar sürede
    çözüldü" gibi sorular da cevaplanabilir.

    Mail gönderimi için önce setup\database_mail.sql çalıştırılmalıdır. Mail ayarı yoksa olaylar
    yine kaydedilir, yalnızca mail atılmaz.

    Örnek
        EXEC dbo.usp_ProcessAlerts;     -- Health Check job'u her kontrolden sonra çalıştırır
*/

USE DBAMonitor;
GO

IF OBJECT_ID(N'dbo.AlertSetting', N'U') IS NULL
CREATE TABLE dbo.AlertSetting (
    SettingName   VARCHAR(50)    NOT NULL PRIMARY KEY,
    SettingValue  NVARCHAR(500)  NOT NULL,
    Description   NVARCHAR(300)  NOT NULL
);
GO
MERGE dbo.AlertSetting AS t
USING (VALUES
    ('MailProfile',       N'DBAMonitor', N'Database Mail profil adı'),
    ('Recipients',        N'',           N'Alarm alıcıları, noktalı virgülle ayrılır. Boşsa mail atılmaz.'),
    ('MinSeverity',       N'CRITICAL',   N'Bu seviye ve üstü için mail atılır: WARNING veya CRITICAL'),
    ('RepeatMinutes',     N'240',        N'Açık kalan olay için kaç dakikada bir hatırlatma yapılır (0 = hiç)'),
    ('NotifyOnResolve',   N'1',          N'Olay kapanınca "çözüldü" maili atılsın mı (1/0)')
) AS s (SettingName, SettingValue, Description)
ON t.SettingName = s.SettingName
WHEN NOT MATCHED THEN INSERT (SettingName, SettingValue, Description) VALUES (s.SettingName, s.SettingValue, s.Description);
GO

IF OBJECT_ID(N'dbo.Incident', N'U') IS NULL
CREATE TABLE dbo.Incident (
    IncidentId      BIGINT IDENTITY(1,1) PRIMARY KEY,
    ServerName      SYSNAME        NOT NULL,
    CheckName       VARCHAR(50)    NOT NULL,
    ObjectName      NVARCHAR(256)  NOT NULL DEFAULT (N''),   -- veritabanı adı; sunucu geneli için boş
    Severity        VARCHAR(10)    NOT NULL,                 -- şu anki seviye
    MaxSeverity     VARCHAR(10)    NOT NULL,                 -- olay boyunca ulaşılan en yüksek seviye
    OpenedAt        DATETIME2(0)   NOT NULL,
    LastSeenAt      DATETIME2(0)   NOT NULL,
    ResolvedAt      DATETIME2(0)   NULL,
    DurationMin     AS DATEDIFF(MINUTE, OpenedAt, ISNULL(ResolvedAt, SYSDATETIME())),
    LastValue       DECIMAL(18,2)  NULL,
    LastMessage     NVARCHAR(1000) NOT NULL,
    LastNotifiedAt  DATETIME2(0)   NULL,
    NotifyCount     INT            NOT NULL DEFAULT (0)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_Incident_Key')
    CREATE INDEX IX_Incident_Key ON dbo.Incident (ServerName, CheckName, ObjectName, ResolvedAt);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_Incident_Opened')
    CREATE INDEX IX_Incident_Opened ON dbo.Incident (OpenedAt) INCLUDE (ServerName, CheckName, MaxSeverity, ResolvedAt);
GO

IF OBJECT_ID(N'dbo.NotificationLog', N'U') IS NULL
CREATE TABLE dbo.NotificationLog (
    NotificationId  BIGINT IDENTITY(1,1) PRIMARY KEY,
    CreatedAt       DATETIME2(0)   NOT NULL DEFAULT (SYSDATETIME()),
    Recipients      NVARCHAR(500)  NULL,
    Subject         NVARCHAR(255)  NOT NULL,
    EventCount      INT            NOT NULL,
    Status          VARCHAR(20)    NOT NULL,   -- SENT / FAILED / NO_RECIPIENT / NO_PROFILE
    ErrorMessage    NVARCHAR(2000) NULL
);
GO

CREATE OR ALTER PROCEDURE dbo.usp_ProcessAlerts
    @ReturnEvents BIT = 0
AS
BEGIN
    SET NOCOUNT ON;
    -- XML işlemleri için gerekli ayarlar (Agent job'u / sqlcmd farklı varsayılanlarla çalışabilir)
    SET ANSI_WARNINGS ON; SET ARITHABORT ON; SET CONCAT_NULL_YIELDS_NULL ON; SET ANSI_PADDING ON;

    DECLARE @Now DATETIME2(0) = SYSDATETIME();

    DECLARE @Profile SYSNAME, @Recipients NVARCHAR(500), @MinSeverity VARCHAR(10), @RepeatMin INT, @NotifyResolve BIT;
    SELECT @Profile       = MAX(CASE SettingName WHEN 'MailProfile'     THEN SettingValue END),
           @Recipients    = MAX(CASE SettingName WHEN 'Recipients'      THEN SettingValue END),
           @MinSeverity   = MAX(CASE SettingName WHEN 'MinSeverity'     THEN SettingValue END),
           @RepeatMin     = TRY_CAST(MAX(CASE SettingName WHEN 'RepeatMinutes'   THEN SettingValue END) AS INT),
           @NotifyResolve = TRY_CAST(MAX(CASE SettingName WHEN 'NotifyOnResolve' THEN SettingValue END) AS BIT)
    FROM   dbo.AlertSetting;

    DECLARE @MinRank INT = CASE @MinSeverity WHEN 'WARNING' THEN 1 ELSE 2 END;

    /* ---------- Her sunucunun son kontrol sonucu ---------- */
    CREATE TABLE #latest (ServerName SYSNAME PRIMARY KEY, RunId BIGINT, RunTime DATETIME2(0), Unreachable BIT);
    INSERT INTO #latest (ServerName, RunId, RunTime, Unreachable)
    SELECT r.ServerName, r.RunId, r.RunTime,
           CASE WHEN EXISTS (SELECT 1 FROM dbo.HealthCheckResult AS x
                             WHERE x.RunId = r.RunId AND x.CheckName IN ('SERVER_UNREACHABLE', 'STALE_DATA') AND x.Severity <> 'OK')
                THEN 1 ELSE 0 END
    FROM   dbo.HealthCheckRun AS r
    WHERE  r.RunId IN (SELECT MAX(RunId) FROM dbo.HealthCheckRun GROUP BY ServerName);

    /* Aynı kontrol + nesne için birden fazla satır olabilir (örn. iki disk): en kötüsü alınır */
    CREATE TABLE #cur (
        ServerName SYSNAME, CheckName VARCHAR(50), ObjectName NVARCHAR(256),
        Severity VARCHAR(10), SevRank INT, MeasuredValue DECIMAL(18,2), Message NVARCHAR(1000), RunTime DATETIME2(0),
        PRIMARY KEY (ServerName, CheckName, ObjectName)
    );
    INSERT INTO #cur
    SELECT ServerName, CheckName, ObjectName, Severity, SevRank, MeasuredValue, Message, RunTime
    FROM (
        SELECT l.ServerName, res.CheckName, ISNULL(res.DatabaseName, N'') AS ObjectName, res.Severity,
               CASE res.Severity WHEN 'CRITICAL' THEN 2 WHEN 'WARNING' THEN 1 ELSE 0 END AS SevRank,
               res.MeasuredValue, res.Message, l.RunTime,
               ROW_NUMBER() OVER (PARTITION BY l.ServerName, res.CheckName, ISNULL(res.DatabaseName, N'')
                                  ORDER BY CASE res.Severity WHEN 'CRITICAL' THEN 2 WHEN 'WARNING' THEN 1 ELSE 0 END DESC,
                                           res.MeasuredValue DESC) AS rn
        FROM   #latest AS l
        JOIN   dbo.HealthCheckResult AS res ON res.RunId = l.RunId
        WHERE  res.Severity <> 'OK'
    ) AS x
    WHERE rn = 1;

    CREATE TABLE #events (
        EventType VARCHAR(12), IncidentId BIGINT, ServerName SYSNAME, CheckName VARCHAR(50), ObjectName NVARCHAR(256),
        Severity VARCHAR(10), Message NVARCHAR(1000), OpenedAt DATETIME2(0), DurationMin INT
    );

    /* ---------- 1) Açık olayları güncelle, seviye yükselenleri işaretle ---------- */
    UPDATE i
    SET    i.Severity    = c.Severity,
           i.MaxSeverity = CASE WHEN c.SevRank = 2 THEN 'CRITICAL' ELSE i.MaxSeverity END,
           i.LastSeenAt  = c.RunTime,
           i.LastValue   = c.MeasuredValue,
           i.LastMessage = c.Message
    OUTPUT CASE WHEN deleted.Severity = 'WARNING' AND inserted.Severity = 'CRITICAL' THEN 'ESCALATED' ELSE 'ONGOING' END,
           inserted.IncidentId, inserted.ServerName, inserted.CheckName, inserted.ObjectName,
           inserted.Severity, inserted.LastMessage, inserted.OpenedAt, inserted.DurationMin
    INTO   #events
    FROM   dbo.Incident AS i
    JOIN   #cur AS c ON c.ServerName = i.ServerName AND c.CheckName = i.CheckName AND c.ObjectName = i.ObjectName
    WHERE  i.ResolvedAt IS NULL;

    /* ---------- 2) Yeni olaylar ---------- */
    INSERT INTO dbo.Incident (ServerName, CheckName, ObjectName, Severity, MaxSeverity, OpenedAt, LastSeenAt, LastValue, LastMessage)
    OUTPUT 'NEW', inserted.IncidentId, inserted.ServerName, inserted.CheckName, inserted.ObjectName,
           inserted.Severity, inserted.LastMessage, inserted.OpenedAt, 0
    INTO   #events
    SELECT c.ServerName, c.CheckName, c.ObjectName, c.Severity, c.Severity, c.RunTime, c.RunTime, c.MeasuredValue, c.Message
    FROM   #cur AS c
    WHERE  NOT EXISTS (SELECT 1 FROM dbo.Incident AS i
                       WHERE i.ResolvedAt IS NULL AND i.ServerName = c.ServerName
                         AND i.CheckName = c.CheckName AND i.ObjectName = c.ObjectName);

    /* ---------- 3) Düzelen olayları kapat ----------
       Sunucuya ulaşılamıyorsa veya veri gelmiyorsa diğer olaylar hakkında bilgi yoktur; onlar kapatılmaz. */
    UPDATE i
    SET    i.ResolvedAt = l.RunTime
    OUTPUT 'RESOLVED', inserted.IncidentId, inserted.ServerName, inserted.CheckName, inserted.ObjectName,
           inserted.MaxSeverity, inserted.LastMessage, inserted.OpenedAt, inserted.DurationMin
    INTO   #events
    FROM   dbo.Incident AS i
    JOIN   #latest AS l ON l.ServerName = i.ServerName
    WHERE  i.ResolvedAt IS NULL
      AND  l.RunTime >= i.LastSeenAt
      AND  (l.Unreachable = 0 OR i.CheckName IN ('SERVER_UNREACHABLE', 'STALE_DATA'))
      AND  NOT EXISTS (SELECT 1 FROM #cur AS c
                       WHERE c.ServerName = i.ServerName AND c.CheckName = i.CheckName AND c.ObjectName = i.ObjectName);

    /* ---------- Hangi olaylar için mail atılacak? ---------- */
    CREATE TABLE #notify (IncidentId BIGINT, EventType VARCHAR(12), ServerName SYSNAME, CheckName VARCHAR(50),
                          ObjectName NVARCHAR(256), Severity VARCHAR(10), Message NVARCHAR(1000), DurationMin INT);

    INSERT INTO #notify
    SELECT e.IncidentId,
           CASE WHEN e.EventType = 'ONGOING' THEN 'REMINDER' ELSE e.EventType END,
           e.ServerName, e.CheckName, e.ObjectName, e.Severity, e.Message, e.DurationMin
    FROM   #events AS e
    JOIN   dbo.Incident AS i ON i.IncidentId = e.IncidentId
    WHERE  (e.EventType IN ('NEW', 'ESCALATED') AND CASE e.Severity WHEN 'CRITICAL' THEN 2 ELSE 1 END >= @MinRank)
       OR  (e.EventType = 'ONGOING' AND @RepeatMin > 0
            AND CASE e.Severity WHEN 'CRITICAL' THEN 2 ELSE 1 END >= @MinRank
            AND (i.LastNotifiedAt IS NULL OR i.LastNotifiedAt <= DATEADD(MINUTE, -@RepeatMin, @Now)))
       OR  (e.EventType = 'RESOLVED' AND @NotifyResolve = 1 AND i.LastNotifiedAt IS NOT NULL);   -- sadece haber verilmiş olaylar

    IF EXISTS (SELECT 1 FROM #notify)
    BEGIN
        DECLARE @Count INT = (SELECT COUNT(*) FROM #notify);
        DECLARE @Crit  INT = (SELECT COUNT(*) FROM #notify WHERE Severity = 'CRITICAL' AND EventType <> 'RESOLVED');
        DECLARE @Subject NVARCHAR(255) =
            N'[DBAMonitor] '
            + CASE WHEN @Crit > 0 THEN CAST(@Crit AS NVARCHAR(10)) + N' kritik sorun'
                   WHEN EXISTS (SELECT 1 FROM #notify WHERE EventType <> 'RESOLVED') THEN N'Uyarı'
                   ELSE N'Sorunlar çözüldü' END
            + N' - ' + CAST((SELECT COUNT(DISTINCT ServerName) FROM #notify) AS NVARCHAR(10)) + N' sunucu';

        -- Tablo satırları: FOR XML PATH özel karakterleri (<, >, &) otomatik kaçışlar
        DECLARE @Rows NVARCHAR(MAX);
        SET @Rows = CAST((
            SELECT CASE EventType WHEN 'NEW' THEN N'Yeni' WHEN 'ESCALATED' THEN N'Yükseldi'
                                  WHEN 'REMINDER' THEN N'Devam ediyor' ELSE N'Çözüldü' END  AS [td], N'',
                   ServerName  AS [td], N'',
                   Severity    AS [td], N'',
                   CheckName   AS [td], N'',
                   ObjectName  AS [td], N'',
                   CAST(DurationMin AS NVARCHAR(10)) + N' dk' AS [td], N'',
                   Message     AS [td]
            FROM   #notify
            ORDER BY CASE EventType WHEN 'RESOLVED' THEN 1 ELSE 0 END, CASE Severity WHEN 'CRITICAL' THEN 0 ELSE 1 END, ServerName
            FOR XML PATH('tr'), TYPE) AS NVARCHAR(MAX));

        DECLARE @Body NVARCHAR(MAX) =
            N'<html><body style="font-family:Segoe UI,Arial,sans-serif;font-size:13px;color:#222">'
          + N'<p>DBAMonitor aşağıdaki olayları tespit etti (' + CONVERT(NVARCHAR(16), @Now, 120) + N').</p>'
          + N'<table cellpadding="6" cellspacing="0" border="1" style="border-collapse:collapse;border-color:#ccc">'
          + N'<tr style="background:#f0f0f0"><th>Durum</th><th>Sunucu</th><th>Seviye</th><th>Kontrol</th>'
          + N'<th>Veritabanı</th><th>Süre</th><th>Açıklama</th></tr>'
          + ISNULL(@Rows, N'')
          + N'</table><p style="color:#777">Bu mail DBAMonitor tarafından otomatik gönderildi.</p></body></html>';

        DECLARE @Status VARCHAR(20), @Error NVARCHAR(2000);

        IF ISNULL(@Recipients, N'') = N''
            SET @Status = 'NO_RECIPIENT';
        ELSE IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysmail_profile WHERE name = @Profile)
            SET @Status = 'NO_PROFILE';
        ELSE
        BEGIN
            BEGIN TRY
                EXEC msdb.dbo.sp_send_dbmail
                     @profile_name = @Profile,
                     @recipients   = @Recipients,
                     @subject      = @Subject,
                     @body         = @Body,
                     @body_format  = 'HTML';
                SET @Status = 'SENT';
            END TRY
            BEGIN CATCH
                SET @Status = 'FAILED';
                SET @Error  = LEFT(ERROR_MESSAGE(), 2000);
            END CATCH
        END

        INSERT INTO dbo.NotificationLog (Recipients, Subject, EventCount, Status, ErrorMessage)
        VALUES (NULLIF(@Recipients, N''), @Subject, @Count, @Status, @Error);

        IF @Status = 'SENT'
            UPDATE i
            SET    i.LastNotifiedAt = @Now, i.NotifyCount = i.NotifyCount + 1
            FROM   dbo.Incident AS i
            JOIN   #notify AS n ON n.IncidentId = i.IncidentId;
    END

    IF @ReturnEvents = 1
        SELECT EventType, ServerName, Severity, CheckName, ObjectName, DurationMin, Message
        FROM   #events
        WHERE  EventType <> 'ONGOING'
        ORDER BY ServerName, CheckName;
END
GO

/* Açık olaylar */
CREATE OR ALTER VIEW dbo.vw_OpenIncidents
AS
SELECT IncidentId, ServerName, Severity, CheckName, ObjectName, OpenedAt, LastSeenAt, DurationMin, LastMessage, NotifyCount
FROM   dbo.Incident
WHERE  ResolvedAt IS NULL;
GO

PRINT N'Olay takibi ve e-posta alarmı (usp_ProcessAlerts) oluşturuldu.';
GO
