/*
    SQL Server Health Monitor
    Grafana için salt okunur kullanıcı

    Grafana SQL Server'a kullanıcı adı ve şifreyle bağlanır. Bu kullanıcı sadece DBAMonitor
    veritabanını okuyabilir; hiçbir tabloyu değiştiremez ve başka veritabanlarını göremez.

    Ön koşul: Sunucu "SQL Server and Windows Authentication mode" (karma kimlik doğrulama)
    modunda olmalı. SSMS'te sunucuya sağ tık > Properties > Security bölümünden açılır ve
    SQL Server hizmeti yeniden başlatılır. Bu betik mevcut modu kontrol edip uyarı verir.

    <şifre> kısmını güçlü bir şifreyle değiştirin (en az 8 karakter, büyük/küçük harf, rakam).
    Aynı şifreyi Grafana'da veri kaynağı eklerken kullanacaksınız.
*/

DECLARE @Password NVARCHAR(128) = N'<şifre>';

IF SERVERPROPERTY('IsIntegratedSecurityOnly') = 1
    PRINT N'UYARI: Sunucu sadece Windows kimlik doğrulamasına izin veriyor. Karma modu açıp hizmeti yeniden başlatmadan Grafana bağlanamaz.';

DECLARE @Sql NVARCHAR(MAX);
IF SUSER_ID(N'grafana_reader') IS NULL
    SET @Sql = N'CREATE LOGIN grafana_reader WITH PASSWORD = N' + QUOTENAME(@Password, '''')
             + N', DEFAULT_DATABASE = DBAMonitor, CHECK_POLICY = ON, CHECK_EXPIRATION = OFF;';
ELSE
    SET @Sql = N'ALTER LOGIN grafana_reader WITH PASSWORD = N' + QUOTENAME(@Password, '''') + N';';
EXEC (@Sql);
GO

USE DBAMonitor;
GO
IF USER_ID(N'grafana_reader') IS NULL
    CREATE USER grafana_reader FOR LOGIN grafana_reader;
ALTER ROLE db_datareader ADD MEMBER grafana_reader;      -- tablolar ve view'lar
GRANT SELECT ON SCHEMA::dbo TO grafana_reader;           -- tablo döndüren fonksiyonlar
GRANT EXECUTE ON dbo.fn_ToUtc TO grafana_reader;         -- skaler fonksiyon
GO

PRINT N'grafana_reader kullanıcısı hazır.';
GO
