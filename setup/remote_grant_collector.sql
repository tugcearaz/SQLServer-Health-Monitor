/*
    SQL Server Health Monitor
    UZAK sunucuda çalıştırılır: merkez sunucunun veri okuyabilmesi için izin verir.

    Merkez sunucudaki toplama işi SQL Server Agent hizmet hesabıyla bağlanır.
      - Merkez varsayılan kurulumsa (MSSQLSERVER) bu hesap: NT SERVICE\SQLSERVERAGENT
      - Merkez adlandırılmış kurulumsa:                    NT SERVICE\SQLAgent$<KURULUM_ADI>
      - Farklı bilgisayarlardaysa: Agent'ın çalıştığı domain hesabı (örn. SIRKET\svc_sqlagent)

    Hesap sadece DBAMonitor veritabanını okuyabilir; başka hiçbir yetkisi yoktur.
*/

DECLARE @CollectorAccount SYSNAME = N'NT SERVICE\SQLSERVERAGENT';
DECLARE @Sql NVARCHAR(MAX);

IF SUSER_ID(@CollectorAccount) IS NULL
BEGIN
    SET @Sql = N'CREATE LOGIN ' + QUOTENAME(@CollectorAccount) + N' FROM WINDOWS;';
    EXEC (@Sql);
END

SET @Sql = N'USE DBAMonitor;
IF USER_ID(N''DBAMonitorCollector'') IS NULL
    CREATE USER DBAMonitorCollector FOR LOGIN ' + QUOTENAME(@CollectorAccount) + N';
ALTER ROLE db_datareader ADD MEMBER DBAMonitorCollector;';
EXEC (@Sql);

PRINT N'Okuma izni verildi: ' + @CollectorAccount;
GO
