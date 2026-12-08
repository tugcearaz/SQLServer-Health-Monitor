/*
    SQL Server Health Monitor
    10 - Yük üretici (sadece test ortamı için)

    Grafana'daki performans grafiklerinde hareket görmek için sunucuya birkaç dakika yük bindirir:
      - CPU kullanan ağır sorgular
      - Çok sayıda küçük sorgu (istek / saniye)
    Önce 09_demo_scenarios.sql ile DemoShop veritabanı oluşturulmuş olmalı.

    Ayrı bir sorgu penceresinde çalıştırın. Durdurmak için SSMS'te Cancel (Alt+Break).
*/

USE DemoShop;
GO

DECLARE @Minutes INT = 5;
DECLARE @End DATETIME2(0) = DATEADD(MINUTE, @Minutes, SYSDATETIME());
DECLARE @x BIGINT, @i INT = 0;

PRINT N'Yük üretiliyor: ' + CAST(@Minutes AS NVARCHAR(10)) + N' dakika';

WHILE SYSDATETIME() < @End
BEGIN
    /* Ağır sorgu: 5000 x 5000 satırlık birleştirme (CPU) */
    SELECT @x = COUNT_BIG(*)
    FROM   dbo.Orders AS a
    CROSS JOIN dbo.Orders AS b
    WHERE  a.Amount + b.Amount > 1999
    OPTION (MAXDOP 2);

    /* Çok sayıda küçük sorgu */
    SET @i = 0;
    WHILE @i < 2000
    BEGIN
        SELECT @x = Amount FROM dbo.Orders WHERE OrderId = 1 + (@i * 7) % 5000;
        SET @i += 1;
    END
END

PRINT N'Bitti.';
GO
