/*
    SQL Server Health Monitor
    04 - İndeks bakımı

    Parçalanmış (fragmented) indeksleri bulur ve parçalanma oranına göre bakım yapar:
        %5  - %30   REORGANIZE (çevrimiçi, hafif) + istatistik güncelleme
        %30 ve üstü REBUILD     (Enterprise/Developer'da ONLINE = ON)
    Küçük indeksler (varsayılan 1000 sayfadan az) atlanır; bunlarda parçalanma performansı etkilemez.
    Her işlem, öncesi ve sonrası parçalanma oranıyla dbo.IndexMaintenanceLog tablosuna yazılır.

    Örnekler
        EXEC dbo.usp_IndexMaintenance;                                     -- tüm kullanıcı veritabanları
        EXEC dbo.usp_IndexMaintenance @DatabaseName = N'DemoShop';
        EXEC dbo.usp_IndexMaintenance @WhatIf = 1;                         -- sadece ne yapılacağını göster
*/

USE DBAMonitor;
GO

IF OBJECT_ID(N'dbo.IndexMaintenanceLog', N'U') IS NULL
CREATE TABLE dbo.IndexMaintenanceLog (
    IndexMaintenanceLogId BIGINT IDENTITY(1,1) PRIMARY KEY,
    ServerName          SYSNAME        NOT NULL DEFAULT (@@SERVERNAME),
    DatabaseName        SYSNAME        NOT NULL,
    SchemaName          SYSNAME        NOT NULL,
    TableName           SYSNAME        NOT NULL,
    IndexName           SYSNAME        NOT NULL,
    PartitionNumber     INT            NOT NULL,
    PageCount           BIGINT         NOT NULL,
    FragmentationBefore DECIMAL(5,2)   NOT NULL,
    FragmentationAfter  DECIMAL(5,2)   NULL,
    Action              VARCHAR(20)    NOT NULL,   -- REBUILD / REBUILD OFFLINE / REORGANIZE / WHATIF
    Command             NVARCHAR(1000) NOT NULL,
    StartTime           DATETIME2(0)   NOT NULL,
    EndTime             DATETIME2(0)   NULL,
    DurationSec         AS DATEDIFF(SECOND, StartTime, EndTime),
    Status              VARCHAR(10)    NOT NULL,   -- SUCCESS / FAILED / SKIPPED
    Message             NVARCHAR(2000) NULL,
    SourceId            BIGINT         NULL
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_IndexMaintenanceLog_Server_Time')
    CREATE INDEX IX_IndexMaintenanceLog_Server_Time ON dbo.IndexMaintenanceLog (ServerName, StartTime);
GO

CREATE OR ALTER PROCEDURE dbo.usp_IndexMaintenance
    @DatabaseName     SYSNAME = NULL,     -- NULL: tüm kullanıcı veritabanları
    @ReorganizeAbove  FLOAT   = 5,
    @RebuildAbove     FLOAT   = 30,
    @MinPageCount     INT     = 1000,
    @MaxDurationMin   INT     = 120,      -- bu süre dolunca yeni indekse başlanmaz
    @WhatIf           BIT     = 0
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @StartedAt DATETIME2(0) = SYSDATETIME();
    -- EngineEdition 3 = Enterprise / Developer: ONLINE rebuild destekler
    DECLARE @CanOnline BIT = CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS INT) IN (3, 5, 8) THEN 1 ELSE 0 END;

    CREATE TABLE #idx (
        DatabaseName  SYSNAME, SchemaName SYSNAME, TableName SYSNAME, IndexName SYSNAME,
        ObjectId INT, IndexId INT, PartitionNumber INT, PartitionCount INT,
        Fragmentation FLOAT, PageCount BIGINT
    );

    /* ---------- Aday indeksleri topla ---------- */
    DECLARE @Db SYSNAME, @Sql NVARCHAR(MAX);
    DECLARE dbs CURSOR LOCAL FAST_FORWARD FOR
        SELECT name FROM sys.databases
        WHERE  database_id > 4
          AND  state_desc = N'ONLINE'
          AND  is_read_only = 0
          AND  source_database_id IS NULL
          AND  name NOT IN (N'DBAMonitor')
          AND  (@DatabaseName IS NULL OR name = @DatabaseName);
    OPEN dbs;
    FETCH NEXT FROM dbs INTO @Db;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Sql = N'USE ' + QUOTENAME(@Db) + N';
            SELECT DB_NAME(), s.name, o.name, i.name, ps.object_id, ps.index_id, ps.partition_number,
                   (SELECT COUNT(*) FROM sys.partitions AS p WHERE p.object_id = ps.object_id AND p.index_id = ps.index_id),
                   ps.avg_fragmentation_in_percent, ps.page_count
            FROM   sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, ''LIMITED'') AS ps
            JOIN   sys.indexes AS i ON i.object_id = ps.object_id AND i.index_id = ps.index_id
            JOIN   sys.objects AS o ON o.object_id = ps.object_id
            JOIN   sys.schemas AS s ON s.schema_id = o.schema_id
            WHERE  ps.index_id > 0
              AND  ps.alloc_unit_type_desc = N''IN_ROW_DATA''
              AND  o.is_ms_shipped = 0
              AND  i.is_disabled = 0
              AND  i.is_hypothetical = 0
              AND  i.type IN (1, 2)                         -- clustered / nonclustered rowstore
              AND  ps.page_count >= @MinPages
              AND  ps.avg_fragmentation_in_percent >= @Reorg;';
        BEGIN TRY
            INSERT INTO #idx
            EXEC sys.sp_executesql @Sql, N'@MinPages INT, @Reorg FLOAT', @MinPages = @MinPageCount, @Reorg = @ReorganizeAbove;
        END TRY
        BEGIN CATCH
            INSERT INTO dbo.IndexMaintenanceLog (DatabaseName, SchemaName, TableName, IndexName, PartitionNumber, PageCount,
                                                 FragmentationBefore, Action, Command, StartTime, EndTime, Status, Message)
            VALUES (@Db, N'-', N'-', N'-', 0, 0, 0, 'SCAN', N'dm_db_index_physical_stats', SYSDATETIME(), SYSDATETIME(),
                    'FAILED', LEFT(ERROR_MESSAGE(), 2000));
        END CATCH
        FETCH NEXT FROM dbs INTO @Db;
    END
    CLOSE dbs;
    DEALLOCATE dbs;

    /* ---------- Bakım: en çok parçalanmış olandan başla ---------- */
    DECLARE @Schema SYSNAME, @Table SYSNAME, @Index SYSNAME, @ObjectId INT, @IndexId INT,
            @Part INT, @PartCount INT, @Frag FLOAT, @Pages BIGINT,
            @Action VARCHAR(20), @Cmd NVARCHAR(1000), @LogId BIGINT, @After FLOAT;

    DECLARE idx_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT DatabaseName, SchemaName, TableName, IndexName, ObjectId, IndexId, PartitionNumber, PartitionCount, Fragmentation, PageCount
        FROM   #idx
        ORDER BY Fragmentation * PageCount DESC;
    OPEN idx_cursor;
    FETCH NEXT FROM idx_cursor INTO @Db, @Schema, @Table, @Index, @ObjectId, @IndexId, @Part, @PartCount, @Frag, @Pages;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        DECLARE @Target NVARCHAR(600) = QUOTENAME(@Index) + N' ON ' + QUOTENAME(@Db) + N'.' + QUOTENAME(@Schema) + N'.' + QUOTENAME(@Table);
        DECLARE @PartClause NVARCHAR(40) = CASE WHEN @PartCount > 1 THEN N' PARTITION = ' + CAST(@Part AS NVARCHAR(10)) ELSE N'' END;

        IF @Frag >= @RebuildAbove
        BEGIN
            SET @Action = 'REBUILD';
            SET @Cmd = N'ALTER INDEX ' + @Target + N' REBUILD' + @PartClause
                     + N' WITH (SORT_IN_TEMPDB = ON' + CASE WHEN @CanOnline = 1 THEN N', ONLINE = ON' ELSE N'' END + N');';
        END
        ELSE
        BEGIN
            SET @Action = 'REORGANIZE';
            SET @Cmd = N'ALTER INDEX ' + @Target + N' REORGANIZE' + @PartClause + N';';
        END

        IF @WhatIf = 1
            SET @Action = 'WHATIF';

        INSERT INTO dbo.IndexMaintenanceLog (DatabaseName, SchemaName, TableName, IndexName, PartitionNumber, PageCount,
                                             FragmentationBefore, Action, Command, StartTime, Status)
        VALUES (@Db, @Schema, @Table, @Index, @Part, @Pages, @Frag, @Action, @Cmd, SYSDATETIME(), 'RUNNING');
        SET @LogId = SCOPE_IDENTITY();

        IF @WhatIf = 1
            UPDATE dbo.IndexMaintenanceLog SET EndTime = SYSDATETIME(), Status = 'SKIPPED', Message = N'WhatIf modu: çalıştırılmadı.'
            WHERE  IndexMaintenanceLogId = @LogId;
        ELSE IF DATEDIFF(MINUTE, @StartedAt, SYSDATETIME()) >= @MaxDurationMin
            UPDATE dbo.IndexMaintenanceLog SET EndTime = SYSDATETIME(), Status = 'SKIPPED', Message = N'Bakım penceresi doldu.'
            WHERE  IndexMaintenanceLogId = @LogId;
        ELSE
        BEGIN
            BEGIN TRY
                EXEC sys.sp_executesql @Cmd;

                -- REORGANIZE istatistikleri güncellemez; REBUILD günceller
                IF @Action = 'REORGANIZE'
                BEGIN
                    DECLARE @Stats NVARCHAR(800) = N'UPDATE STATISTICS ' + QUOTENAME(@Db) + N'.' + QUOTENAME(@Schema) + N'.'
                                                 + QUOTENAME(@Table) + N' ' + QUOTENAME(@Index) + N';';
                    EXEC sys.sp_executesql @Stats;
                END

                UPDATE dbo.IndexMaintenanceLog SET EndTime = SYSDATETIME(), Status = 'SUCCESS'
                WHERE  IndexMaintenanceLogId = @LogId;
            END TRY
            BEGIN CATCH
                DECLARE @Err NVARCHAR(2000) = LEFT(ERROR_MESSAGE(), 2000);

                -- Online rebuild her indekste mümkün olmayabilir: çevrimdışı olarak bir kez daha dene
                IF @Action = 'REBUILD' AND @CanOnline = 1
                BEGIN
                    SET @Cmd = REPLACE(@Cmd, N', ONLINE = ON', N'');
                    BEGIN TRY
                        EXEC sys.sp_executesql @Cmd;
                        UPDATE dbo.IndexMaintenanceLog
                        SET    EndTime = SYSDATETIME(), Status = 'SUCCESS', Action = 'REBUILD OFFLINE', Command = @Cmd,
                               Message = N'Online rebuild başarısız oldu, çevrimdışı yapıldı: ' + LEFT(@Err, 1900)
                        WHERE  IndexMaintenanceLogId = @LogId;
                    END TRY
                    BEGIN CATCH
                        UPDATE dbo.IndexMaintenanceLog SET EndTime = SYSDATETIME(), Status = 'FAILED', Message = LEFT(ERROR_MESSAGE(), 2000)
                        WHERE  IndexMaintenanceLogId = @LogId;
                    END CATCH
                END
                ELSE
                    UPDATE dbo.IndexMaintenanceLog SET EndTime = SYSDATETIME(), Status = 'FAILED', Message = @Err
                    WHERE  IndexMaintenanceLogId = @LogId;
            END CATCH

            /* Bakım sonrası parçalanma oranı */
            SET @After = NULL;
            SELECT @After = avg_fragmentation_in_percent
            FROM   sys.dm_db_index_physical_stats(DB_ID(@Db), @ObjectId, @IndexId, @Part, 'LIMITED')
            WHERE  alloc_unit_type_desc = N'IN_ROW_DATA';

            UPDATE dbo.IndexMaintenanceLog SET FragmentationAfter = @After WHERE IndexMaintenanceLogId = @LogId;
        END

        FETCH NEXT FROM idx_cursor INTO @Db, @Schema, @Table, @Index, @ObjectId, @IndexId, @Part, @PartCount, @Frag, @Pages;
    END
    CLOSE idx_cursor;
    DEALLOCATE idx_cursor;

    SELECT DatabaseName, SchemaName + N'.' + TableName AS TableName, IndexName, PageCount,
           FragmentationBefore, FragmentationAfter, Action, Status, DurationSec, Message
    FROM   dbo.IndexMaintenanceLog
    WHERE  StartTime >= @StartedAt AND ServerName = @@SERVERNAME
    ORDER BY IndexMaintenanceLogId;
END
GO

PRINT N'IndexMaintenanceLog ve usp_IndexMaintenance oluşturuldu.';
GO
