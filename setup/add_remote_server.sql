/*
    SQL Server Health Monitor
    İzlenecek yeni bir sunucu ekleme (merkez sunucuda çalıştırılır)

    Ön koşul: Uzak sunucuda sql\00 - 04 betikleri çalıştırılmış ve zamanlanmış işler kurulmuş olmalı.
      - Developer / Standard / Enterprise: sql\08_agent_jobs.sql (@IsCentral = 0)
      - Express: scheduler\setup_windows_tasks.ps1

    Aşağıdaki üç değeri değiştirin:
      @Instance    Uzak sunucunun bağlantı adı. Aynı bilgisayardaki ikinci bir kurulum için örn. localhost\SQLEXPRESS
      @DisplayName Panelde görünecek ad. Uzak sunucudaki @@SERVERNAME ile aynı olması önerilir.
      @Environment PROD / TEST / DEV
*/

DECLARE @Instance    NVARCHAR(256) = N'localhost\SQLEXPRESS';
DECLARE @DisplayName SYSNAME       = N'ARAZ\SQLEXPRESS';
DECLARE @Environment VARCHAR(20)   = 'TEST';

DECLARE @Link SYSNAME = N'DBAMON_' + REPLACE(REPLACE(@DisplayName, N'\', N'_'), N'.', N'_');

/* Kurulu OLE DB sağlayıcısını seç: yeni sürümler MSOLEDBSQL19 / MSOLEDBSQL, eski sürümler SQLNCLI11 */
DECLARE @Providers TABLE (ProviderName NVARCHAR(256), ParseName NVARCHAR(256), Description NVARCHAR(512));
INSERT INTO @Providers EXEC master.dbo.sp_enum_oledb_providers;

DECLARE @Provider NVARCHAR(128) =
    CASE WHEN EXISTS (SELECT 1 FROM @Providers WHERE ProviderName = N'MSOLEDBSQL19') THEN N'MSOLEDBSQL19'
         WHEN EXISTS (SELECT 1 FROM @Providers WHERE ProviderName = N'MSOLEDBSQL')   THEN N'MSOLEDBSQL'
         ELSE N'SQLNCLI11' END;

IF EXISTS (SELECT 1 FROM sys.servers WHERE name = @Link)
    EXEC master.dbo.sp_dropserver @server = @Link, @droplogins = 'droplogins';

/* Test ortamında sertifika doğrulaması yapılmaz; gerçek ortamda güvenilir bir sertifika kullanılmalı */
EXEC master.dbo.sp_addlinkedserver
     @server     = @Link,
     @srvproduct = N'',
     @provider   = @Provider,
     @datasrc    = @Instance,
     @provstr    = N'Encrypt=Optional;TrustServerCertificate=Yes';

/* Bağlanan kullanıcının kendi Windows hesabıyla bağlan */
EXEC master.dbo.sp_addlinkedsrvlogin @rmtsrvname = @Link, @useself = N'True';

EXEC master.dbo.sp_serveroption @server = @Link, @optname = N'connect timeout', @optvalue = N'10';
EXEC master.dbo.sp_serveroption @server = @Link, @optname = N'query timeout',   @optvalue = N'120';

EXEC master.dbo.sp_testlinkedserver @Link;

MERGE DBAMonitor.dbo.MonitoredServer AS t
USING (SELECT @DisplayName AS ServerName, @Link AS LinkedServerName, @Environment AS Environment) AS s
ON t.ServerName = s.ServerName
WHEN MATCHED THEN UPDATE SET LinkedServerName = s.LinkedServerName, Environment = s.Environment, IsEnabled = 1
WHEN NOT MATCHED THEN INSERT (ServerName, LinkedServerName, Environment) VALUES (s.ServerName, s.LinkedServerName, s.Environment);

PRINT N'Sunucu eklendi: ' + @DisplayName + N' (linked server: ' + @Link + N', sağlayıcı: ' + @Provider + N')';

/* İlk toplama */
EXEC DBAMonitor.dbo.usp_CollectFromServers;
SELECT * FROM DBAMonitor.dbo.MonitoredServer;
GO
