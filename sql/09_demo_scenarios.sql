/*
    SQL Server Health Monitor
    09 - Demo senaryoları

    Aracın sorunları gerçekten yakaladığını göstermek için kontrollü arızalar üretir.
    Her adımı ayrı ayrı çalıştırın (seçip F5). Test ortamında kullanın.
    Yedek klasörü: D:\SQLBackups (farklıysa aşağıda değiştirin)
*/

/* ===== Hazırlık: demo veritabanı ===== */
USE master;
GO
IF DB_ID(N'DemoShop') IS NOT NULL
BEGIN
    ALTER DATABASE DemoShop SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE DemoShop;
END
GO
CREATE DATABASE DemoShop;
ALTER DATABASE DemoShop SET RECOVERY FULL;
GO
USE DemoShop;
GO
CREATE TABLE dbo.Orders (
    OrderId    INT IDENTITY PRIMARY KEY,
    Customer   NVARCHAR(50),
    Amount     DECIMAL(10,2),
    CreatedAt  DATETIME2(0) DEFAULT SYSDATETIME()
);
INSERT INTO dbo.Orders (Customer, Amount)
SELECT TOP (5000) N'Customer ' + CAST(ABS(CHECKSUM(NEWID())) % 500 AS NVARCHAR(10)),
       ABS(CHECKSUM(NEWID())) % 10000 / 10.0
FROM   sys.all_objects a CROSS JOIN sys.all_objects b;
GO


/* ===== Senaryo 1: Hiç yedeği olmayan veritabanı ===== */
-- Beklenen: FULL_BACKUP_AGE = CRITICAL ("Hiç full yedek alınmamış"), LOG_BACKUP_AGE = CRITICAL
EXEC DBAMonitor.dbo.usp_RunHealthChecks;
GO


/* ===== Senaryo 2: Yedekleri al, sorun kapanır ===== */
EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType = 'FULL', @BackupRoot = N'D:\SQLBackups', @DatabaseName = N'DemoShop', @Verify = 1;
EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType = 'LOG',  @BackupRoot = N'D:\SQLBackups', @DatabaseName = N'DemoShop';
-- Beklenen: DemoShop için FULL_BACKUP_AGE ve LOG_BACKUP_AGE artık listede yok
EXEC DBAMonitor.dbo.usp_RunHealthChecks;
SELECT * FROM DBAMonitor.dbo.BackupLog WHERE DatabaseName = N'DemoShop' ORDER BY BackupLogId DESC;
GO


/* ===== Senaryo 3: Log zincirini kırmak ===== */
-- Birisi log dosyasını küçültmek için veritabanını SIMPLE'a alıp geri FULL yapıyor (sık yapılan bir hata)
ALTER DATABASE DemoShop SET RECOVERY SIMPLE;
ALTER DATABASE DemoShop SET RECOVERY FULL;
GO
-- Log yedeği artık alınamaz; prosedür bunu SKIPPED olarak kaydeder
EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType = 'LOG', @BackupRoot = N'D:\SQLBackups', @DatabaseName = N'DemoShop';
-- Beklenen: LOG_CHAIN = CRITICAL ("Yeni bir full yedek alınmalı")
EXEC DBAMonitor.dbo.usp_RunHealthChecks;
GO
-- Çözüm: yeni full yedek (zincir yeniden başlar)
EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType = 'FULL', @BackupRoot = N'D:\SQLBackups', @DatabaseName = N'DemoShop';
EXEC DBAMonitor.dbo.usp_RunHealthChecks;
GO


/* ===== Senaryo 4: Bloklanma ===== */
-- PENCERE 1 (yeni bir sorgu penceresinde çalıştırın ve COMMIT etmeyin):
--     USE DemoShop;
--     BEGIN TRAN;
--     UPDATE dbo.Orders SET Amount = Amount + 1 WHERE OrderId = 1;
--
-- PENCERE 2 (başka bir pencerede; bu sorgu bekleyecek):
--     SELECT * FROM DemoShop.dbo.Orders WHERE OrderId = 1;
--
-- 30 saniye bekledikten sonra BU pencerede:
EXEC DBAMonitor.dbo.usp_RunHealthChecks;    -- Beklenen: BLOCKING = WARNING (120 sn sonra CRITICAL)
-- Temizlik: PENCERE 1'de  ROLLBACK;
GO


/* ===== Senaryo 5: Eşikleri düşürüp alarm üretmek ===== */
-- Log yedeği eşiği 1 dakikaya çekilirse birkaç dakika sonra LOG_BACKUP_AGE uyarısı gelir
UPDATE DBAMonitor.dbo.HealthThreshold SET WarningValue = 1, CriticalValue = 3 WHERE CheckName = 'LOG_BACKUP_AGE';
WAITFOR DELAY '00:01:10';
EXEC DBAMonitor.dbo.usp_RunHealthChecks;
-- Geri al
UPDATE DBAMonitor.dbo.HealthThreshold SET WarningValue = 60, CriticalValue = 240 WHERE CheckName = 'LOG_BACKUP_AGE';
GO


/* ===== Senaryo 6: Yedeklerin gerçekten işe yaradığını kanıtlamak (restore tatbikatı) ===== */
-- Son full yedekten DemoShop_RestoreTest adıyla geri yükleme
DECLARE @File NVARCHAR(400) =
    (SELECT TOP (1) FilePath FROM DBAMonitor.dbo.BackupLog
     WHERE DatabaseName = N'DemoShop' AND BackupType = 'FULL' AND Status = 'SUCCESS'
     ORDER BY EndTime DESC);
DECLARE @Mdf NVARCHAR(400) = CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS NVARCHAR(400)) + N'DemoShop_RestoreTest.mdf';
DECLARE @Ldf NVARCHAR(400) = CAST(SERVERPROPERTY('InstanceDefaultLogPath')  AS NVARCHAR(400)) + N'DemoShop_RestoreTest_log.ldf';

RESTORE DATABASE DemoShop_RestoreTest
FROM DISK = @File
WITH MOVE N'DemoShop'     TO @Mdf,
     MOVE N'DemoShop_log' TO @Ldf,
     REPLACE, RECOVERY;
GO
SELECT COUNT(*) AS restored_rows FROM DemoShop_RestoreTest.dbo.Orders;   -- 5000 olmalı
GO
-- Tatbikat bitti: test veritabanını kaldır (kalırsa izleme aracı onu da gerçek veritabanı sayar)
DROP DATABASE IF EXISTS DemoShop_RestoreTest;
GO


/* ===== Senaryo 7: Olay (incident) yaşam döngüsü ===== */
-- Log yedeği eşiğini 1 dakikaya çekip sorun üret, olay açılsın
UPDATE DBAMonitor.dbo.HealthThreshold SET WarningValue = 1, CriticalValue = 2 WHERE CheckName = 'LOG_BACKUP_AGE';
WAITFOR DELAY '00:02:10';
EXEC DBAMonitor.dbo.usp_RunHealthChecks @ReturnResults = 0;
EXEC DBAMonitor.dbo.usp_ProcessAlerts @ReturnEvents = 1;          -- Beklenen: NEW (LOG_BACKUP_AGE)
SELECT * FROM DBAMonitor.dbo.vw_OpenIncidents;

-- Sorunu gider: eşiği geri al ve log yedeği al, olay kapansın
UPDATE DBAMonitor.dbo.HealthThreshold SET WarningValue = 60, CriticalValue = 240 WHERE CheckName = 'LOG_BACKUP_AGE';
EXEC DBAMonitor.dbo.usp_BackupDatabases @BackupType = 'LOG', @BackupRoot = N'D:\SQLBackups';
EXEC DBAMonitor.dbo.usp_RunHealthChecks @ReturnResults = 0;
EXEC DBAMonitor.dbo.usp_ProcessAlerts @ReturnEvents = 1;          -- Beklenen: RESOLVED
SELECT TOP (10) * FROM DBAMonitor.dbo.Incident ORDER BY IncidentId DESC;
SELECT TOP (10) * FROM DBAMonitor.dbo.NotificationLog ORDER BY NotificationId DESC;   -- mail ayarı yoksa NO_RECIPIENT
GO


/* ===== Senaryo 8: Parçalanmış indeks ve otomatik bakım ===== */
-- Rastgele GUID anahtarlı tabloya veri eklemek indeksleri hızla parçalar
USE DemoShop;
GO
DROP TABLE IF EXISTS dbo.Events;
CREATE TABLE dbo.Events (
    EventId   UNIQUEIDENTIFIER NOT NULL DEFAULT NEWID() PRIMARY KEY,
    Customer  NVARCHAR(50),
    Payload   CHAR(400) NOT NULL DEFAULT 'x'
);
-- Tek bir INSERT ile eklenirse SQL Server satırları önce sıralar ve parçalanma oluşmaz.
-- Gerçek hayattaki gibi küçük gruplar halinde ekliyoruz.
DECLARE @i INT = 0;
WHILE @i < 300
BEGIN
    INSERT INTO dbo.Events (Customer)
    SELECT TOP (200) N'Customer ' + CAST(ABS(CHECKSUM(NEWID())) % 500 AS NVARCHAR(10))
    FROM   sys.all_objects;
    SET @i += 1;
END
GO
-- Önce sadece ne yapılacağını gör, sonra gerçekten çalıştır
EXEC DBAMonitor.dbo.usp_IndexMaintenance @DatabaseName = N'DemoShop', @WhatIf = 1;
EXEC DBAMonitor.dbo.usp_IndexMaintenance @DatabaseName = N'DemoShop';   -- Önce % yüksek, Sonra % ~0
GO


/* ===== Senaryo 9: Performans verisi ===== */
-- Collect Performance job'u her dakika çalışır. Birkaç dakika sonra:
SELECT TOP (10) * FROM DBAMonitor.dbo.PerfSample ORDER BY PerfSampleId DESC;
SELECT TOP (10) * FROM DBAMonitor.dbo.WaitStatsSample ORDER BY WaitStatsSampleId DESC;
-- Grafikte hareket görmek için 10_load_generator.sql dosyasını ayrı bir pencerede çalıştırın.
GO


/* ===== Sonuçlara bakmak ===== */
SELECT * FROM DBAMonitor.dbo.vw_LatestHealthStatus ORDER BY Severity, CheckName;
SELECT * FROM DBAMonitor.dbo.vw_BackupSummary;
SELECT TOP (20) * FROM DBAMonitor.dbo.HealthCheckRun ORDER BY RunId DESC;
GO

/* ===== Temizlik =====
USE master;
ALTER DATABASE DemoShop SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
DROP DATABASE DemoShop;
*/
