/*
    SQL Server Health Monitor
    00 - DBAMonitor veritabanı ve tablolar

    Tüm yedek kayıtları, sağlık kontrolü sonuçları ve eşik değerleri bu veritabanında tutulur.
*/

USE master;
GO

IF DB_ID(N'DBAMonitor') IS NULL
BEGIN
    CREATE DATABASE DBAMonitor;
END
GO

ALTER DATABASE DBAMonitor SET RECOVERY SIMPLE;
GO

USE DBAMonitor;
GO

/* Yedekleme ayarları: hangi veritabanı hangi türde yedeklenecek, kaç gün saklanacak */
IF OBJECT_ID(N'dbo.BackupConfig', N'U') IS NULL
CREATE TABLE dbo.BackupConfig (
    DatabaseName      SYSNAME       NOT NULL PRIMARY KEY,
    IsEnabled         BIT           NOT NULL DEFAULT (1),
    RetentionDays     INT           NOT NULL DEFAULT (7),
    TakeLogBackups    BIT           NOT NULL DEFAULT (1),   -- FULL recovery modelde log yedeği alınsın mı
    ModifiedAt        DATETIME2(0)  NOT NULL DEFAULT (SYSDATETIME())
);
GO

/* Alınan her yedeğin kaydı */
IF OBJECT_ID(N'dbo.BackupLog', N'U') IS NULL
CREATE TABLE dbo.BackupLog (
    BackupLogId     BIGINT IDENTITY(1,1) PRIMARY KEY,
    DatabaseName    SYSNAME         NOT NULL,
    BackupType      VARCHAR(4)      NOT NULL,          -- FULL / DIFF / LOG
    FilePath        NVARCHAR(400)   NULL,
    StartTime       DATETIME2(0)    NOT NULL,
    EndTime         DATETIME2(0)    NULL,
    DurationSec     AS DATEDIFF(SECOND, StartTime, EndTime),
    SizeMB          DECIMAL(12,2)   NULL,
    Status          VARCHAR(10)     NOT NULL,          -- SUCCESS / FAILED / SKIPPED
    Message         NVARCHAR(2000)  NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_BackupLog_Db_Time')
    CREATE INDEX IX_BackupLog_Db_Time ON dbo.BackupLog (DatabaseName, StartTime DESC);
GO

/* Sağlık kontrolü eşikleri: kodu değiştirmeden ayarlanabilir */
IF OBJECT_ID(N'dbo.HealthThreshold', N'U') IS NULL
CREATE TABLE dbo.HealthThreshold (
    CheckName       VARCHAR(50)     NOT NULL PRIMARY KEY,
    WarningValue    DECIMAL(12,2)   NOT NULL,
    CriticalValue   DECIMAL(12,2)   NOT NULL,
    Unit            VARCHAR(20)     NOT NULL,
    Description     NVARCHAR(300)   NOT NULL
);
GO

MERGE dbo.HealthThreshold AS t
USING (VALUES
    ('FULL_BACKUP_AGE',   26,   50,  'hours',   N'Son full yedekten bu yana geçen süre'),
    ('LOG_BACKUP_AGE',    60,  240,  'minutes', N'FULL modeldeki veritabanlarında son log yedeğinden bu yana geçen süre'),
    ('LOG_SPACE_USED',    70,   90,  'percent', N'Transaction log doluluk oranı'),
    ('DISK_FREE',         20,   10,  'percent', N'Veri ve log dosyalarının bulunduğu diskte boş alan (düşük = kötü)'),
    ('BLOCKING',          30,  120,  'seconds', N'Bloklanan bir oturumun bekleme süresi'),
    ('LONG_QUERY',         5,   30,  'minutes', N'Çalışmaya devam eden bir sorgunun süresi'),
    ('CHECKDB_AGE',        7,   14,  'days',    N'Son başarılı DBCC CHECKDB kontrolünden bu yana geçen süre'),
    ('FAILED_JOBS',        1,    3,  'count',   N'Son 24 saatte başarısız olan SQL Agent job sayısı')
) AS s (CheckName, WarningValue, CriticalValue, Unit, Description)
ON t.CheckName = s.CheckName
WHEN NOT MATCHED THEN
    INSERT (CheckName, WarningValue, CriticalValue, Unit, Description)
    VALUES (s.CheckName, s.WarningValue, s.CriticalValue, s.Unit, s.Description);
GO

/* Her sağlık kontrolü çalıştırması */
IF OBJECT_ID(N'dbo.HealthCheckRun', N'U') IS NULL
CREATE TABLE dbo.HealthCheckRun (
    RunId           BIGINT IDENTITY(1,1) PRIMARY KEY,
    RunTime         DATETIME2(0)    NOT NULL DEFAULT (SYSDATETIME()),
    ServerName      SYSNAME         NOT NULL DEFAULT (@@SERVERNAME),
    CriticalCount   INT             NULL,
    WarningCount    INT             NULL
);
GO

/* Kontrol sonuçları (alarm geçmişi) */
IF OBJECT_ID(N'dbo.HealthCheckResult', N'U') IS NULL
CREATE TABLE dbo.HealthCheckResult (
    ResultId        BIGINT IDENTITY(1,1) PRIMARY KEY,
    RunId           BIGINT          NOT NULL REFERENCES dbo.HealthCheckRun (RunId),
    CheckName       VARCHAR(50)     NOT NULL,
    Severity        VARCHAR(10)     NOT NULL CHECK (Severity IN ('OK', 'WARNING', 'CRITICAL')),
    DatabaseName    SYSNAME         NULL,
    MeasuredValue   DECIMAL(18,2)   NULL,
    Message         NVARCHAR(1000)  NOT NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_HealthCheckResult_Run')
    CREATE INDEX IX_HealthCheckResult_Run ON dbo.HealthCheckResult (RunId, Severity);
GO

/* ---------------------------------------------------------------------------
   Çoklu sunucu desteği için ek kolonlar (eski kurulumları da günceller)
   ServerName : kaydın ait olduğu sunucu
   SourceId   : kayıt uzak bir sunucudan toplandıysa, o sunucudaki kimliği
--------------------------------------------------------------------------- */
IF COL_LENGTH(N'dbo.BackupLog', N'ServerName') IS NULL
    ALTER TABLE dbo.BackupLog ADD ServerName SYSNAME NOT NULL
        CONSTRAINT DF_BackupLog_ServerName DEFAULT (@@SERVERNAME);
IF COL_LENGTH(N'dbo.BackupLog', N'SourceId') IS NULL
    ALTER TABLE dbo.BackupLog ADD SourceId BIGINT NULL;
IF COL_LENGTH(N'dbo.HealthCheckRun', N'SourceRunId') IS NULL
    ALTER TABLE dbo.HealthCheckRun ADD SourceRunId BIGINT NULL;
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_HealthCheckRun_Server')
    CREATE INDEX IX_HealthCheckRun_Server ON dbo.HealthCheckRun (ServerName, RunId) INCLUDE (RunTime, CriticalCount, WarningCount, SourceRunId);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_BackupLog_Server')
    CREATE INDEX IX_BackupLog_Server ON dbo.BackupLog (ServerName, SourceId);
GO

PRINT N'DBAMonitor veritabanı hazır.';
GO
