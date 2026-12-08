/*
    SQL Server Health Monitor
    01 - dbo.usp_BackupDatabases

    Tüm uygun veritabanlarının (veya tek bir veritabanının) FULL, DIFF ya da LOG yedeğini alır,
    sonucu dbo.BackupLog tablosuna yazar ve saklama süresi dolmuş yedek dosyalarını siler.

    Kurallar
    - ONLINE olmayan veritabanları atlanır.
    - LOG yedeği yalnızca FULL / BULK_LOGGED modelde ve daha önce full yedeği alınmış veritabanlarında alınır.
    - DIFF istenip veritabanının hiç full yedeği yoksa otomatik olarak FULL alınır (diff'in tabanı olmadan restore edilemez).
    - Sistem veritabanlarından yalnızca master ve msdb'nin FULL yedeği alınır; tempdb ve model atlanır.
    - Express sürümü yedek sıkıştırmayı desteklemediği için COMPRESSION sadece destekleyen sürümlerde kullanılır.

    Örnek
        EXEC dbo.usp_BackupDatabases @BackupType = 'FULL', @BackupRoot = N'D:\SQLBackups';
        EXEC dbo.usp_BackupDatabases @BackupType = 'LOG',  @BackupRoot = N'D:\SQLBackups';
        EXEC dbo.usp_BackupDatabases @BackupType = 'DIFF', @BackupRoot = N'D:\SQLBackups', @DatabaseName = N'AdventureWorks2025';
*/

USE DBAMonitor;
GO

CREATE OR ALTER PROCEDURE dbo.usp_BackupDatabases
    @BackupType    VARCHAR(4),                  -- 'FULL' | 'DIFF' | 'LOG'
    @BackupRoot    NVARCHAR(260),               -- örn. D:\SQLBackups
    @DatabaseName  SYSNAME = NULL,              -- NULL ise tüm uygun veritabanları
    @CleanupOld    BIT     = 1,                 -- saklama süresi dolan yedekleri sil
    @Verify        BIT     = 0                  -- yedekten sonra RESTORE VERIFYONLY çalıştır
AS
BEGIN
    SET NOCOUNT ON;

    IF @BackupType NOT IN ('FULL', 'DIFF', 'LOG')
    BEGIN
        RAISERROR(N'@BackupType FULL, DIFF veya LOG olmalıdır.', 16, 1);
        RETURN;
    END

    IF RIGHT(@BackupRoot, 1) = N'\' SET @BackupRoot = LEFT(@BackupRoot, LEN(@BackupRoot) - 1);

    /* Yeni kullanıcı veritabanlarını ayar tablosuna varsayılan değerlerle ekle */
    INSERT INTO dbo.BackupConfig (DatabaseName)
    SELECT d.name
    FROM   sys.databases AS d
    WHERE  d.name NOT IN (N'tempdb', N'model')
      AND  d.source_database_id IS NULL                 -- snapshot'lar hariç
      AND  NOT EXISTS (SELECT 1 FROM dbo.BackupConfig AS c WHERE c.DatabaseName = d.name);

    DECLARE @SupportsCompression BIT =
        CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS INT) = 4 THEN 0 ELSE 1 END;   -- 4 = Express

    DECLARE @Stamp NVARCHAR(20) = FORMAT(SYSDATETIME(), N'yyyyMMdd_HHmmss');
    DECLARE @Failures INT = 0;

    DECLARE @Db SYSNAME, @Recovery NVARCHAR(60), @Retention INT, @TakeLog BIT,
            @HasFullBase BIT, @HasLogChain BIT, @IsReadOnly BIT;

    DECLARE db_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT  d.name,
                d.recovery_model_desc,
                c.RetentionDays,
                c.TakeLogBackups,
                CASE WHEN mf.differential_base_lsn IS NULL THEN 0 ELSE 1 END,
                CASE WHEN rs.last_log_backup_lsn  IS NULL THEN 0 ELSE 1 END,
                d.is_read_only
        FROM    sys.databases AS d
        JOIN    dbo.BackupConfig AS c ON c.DatabaseName = d.name
        JOIN    sys.master_files AS mf ON mf.database_id = d.database_id AND mf.file_id = 1
        JOIN    sys.database_recovery_status AS rs ON rs.database_id = d.database_id
        WHERE   c.IsEnabled = 1
          AND   d.state_desc = N'ONLINE'
          AND   (@DatabaseName IS NULL OR d.name = @DatabaseName)
          AND   d.name NOT IN (N'tempdb', N'model')
          -- master ve msdb için yalnızca FULL
          AND   (@BackupType = 'FULL' OR d.database_id > 4)
        ORDER BY d.name;

    OPEN db_cursor;
    FETCH NEXT FROM db_cursor INTO @Db, @Recovery, @Retention, @TakeLog, @HasFullBase, @HasLogChain, @IsReadOnly;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        DECLARE @Type VARCHAR(4) = @BackupType,
                @Skip NVARCHAR(400) = NULL,
                @Note NVARCHAR(400) = NULL;

        /* Uygunluk kontrolleri */
        IF @Type = 'LOG'
        BEGIN
            IF @Recovery = N'SIMPLE'         SET @Skip = N'SIMPLE recovery model: log yedeği alınamaz.';
            ELSE IF @TakeLog = 0             SET @Skip = N'BackupConfig ile log yedeği kapatılmış.';
            ELSE IF @IsReadOnly = 1          SET @Skip = N'Veritabanı salt okunur.';
            ELSE IF @HasLogChain = 0         SET @Skip = N'Henüz full yedek yok, log zinciri başlamamış.';
        END
        ELSE IF @Type = 'DIFF' AND @HasFullBase = 0
        BEGIN
            SET @Type = 'FULL';
            SET @Note = N'Diff tabanı (full yedek) bulunamadı, FULL alındı.';
        END

        IF @Skip IS NOT NULL
        BEGIN
            INSERT INTO dbo.BackupLog (DatabaseName, BackupType, StartTime, EndTime, Status, Message)
            VALUES (@Db, @BackupType, SYSDATETIME(), SYSDATETIME(), 'SKIPPED', @Skip);
        END
        ELSE
        BEGIN
            DECLARE @Folder NVARCHAR(400) = @BackupRoot + N'\' + @Db;
            DECLARE @Ext    NVARCHAR(4)   = CASE @Type WHEN 'LOG' THEN N'trn' ELSE N'bak' END;
            DECLARE @File   NVARCHAR(400) = @Folder + N'\' + @Db + N'_' + @Type + N'_' + @Stamp + N'.' + @Ext;
            DECLARE @Start  DATETIME2(0)  = SYSDATETIME();
            DECLARE @LogId  BIGINT;

            INSERT INTO dbo.BackupLog (DatabaseName, BackupType, FilePath, StartTime, Status, Message)
            VALUES (@Db, @Type, @File, @Start, 'RUNNING', @Note);
            SET @LogId = SCOPE_IDENTITY();

            BEGIN TRY
                EXEC master.dbo.xp_create_subdir @Folder;

                DECLARE @Sql NVARCHAR(MAX) =
                      CASE @Type WHEN 'LOG' THEN N'BACKUP LOG ' ELSE N'BACKUP DATABASE ' END
                    + QUOTENAME(@Db)
                    + N' TO DISK = N''' + REPLACE(@File, N'''', N'''''') + N''''
                    + N' WITH CHECKSUM, INIT'
                    + CASE WHEN @Type = 'DIFF' THEN N', DIFFERENTIAL' ELSE N'' END
                    + CASE WHEN @SupportsCompression = 1 THEN N', COMPRESSION' ELSE N'' END
                    + N', NAME = N''' + REPLACE(@Db, N'''', N'''''') + N' ' + @Type + N' ' + @Stamp + N''';';

                EXEC sys.sp_executesql @Sql;

                IF @Verify = 1
                BEGIN
                    DECLARE @VerifySql NVARCHAR(MAX) =
                        N'RESTORE VERIFYONLY FROM DISK = N''' + REPLACE(@File, N'''', N'''''') + N''' WITH CHECKSUM;';
                    EXEC sys.sp_executesql @VerifySql;
                END

                UPDATE dbo.BackupLog
                SET    EndTime = SYSDATETIME(),
                       Status  = 'SUCCESS',
                       SizeMB  = (SELECT TOP (1) CAST(bs.backup_size / 1048576.0 AS DECIMAL(12,2))
                                  FROM   msdb.dbo.backupset AS bs
                                  JOIN   msdb.dbo.backupmediafamily AS bmf ON bmf.media_set_id = bs.media_set_id
                                  WHERE  bmf.physical_device_name = @File
                                  ORDER BY bs.backup_finish_date DESC)
                WHERE  BackupLogId = @LogId;
            END TRY
            BEGIN CATCH
                SET @Failures += 1;
                UPDATE dbo.BackupLog
                SET    EndTime = SYSDATETIME(),
                       Status  = 'FAILED',
                       Message = LEFT(ERROR_MESSAGE(), 2000)
                WHERE  BackupLogId = @LogId;
            END CATCH

            /* Saklama süresi dolan yedekleri sil (yalnızca SQL Server yedek dosyalarını siler) */
            IF @CleanupOld = 1
            BEGIN
                BEGIN TRY
                    DECLARE @Cutoff NVARCHAR(19) = CONVERT(NVARCHAR(19), DATEADD(DAY, -@Retention, SYSDATETIME()), 126);
                    EXEC master.dbo.xp_delete_file 0, @Folder, @Ext, @Cutoff, 0;
                END TRY
                BEGIN CATCH
                    INSERT INTO dbo.BackupLog (DatabaseName, BackupType, StartTime, EndTime, Status, Message)
                    VALUES (@Db, @Type, SYSDATETIME(), SYSDATETIME(), 'FAILED',
                            N'Eski yedekler silinemedi: ' + LEFT(ERROR_MESSAGE(), 1900));
                END CATCH
            END
        END

        FETCH NEXT FROM db_cursor INTO @Db, @Recovery, @Retention, @TakeLog, @HasFullBase, @HasLogChain, @IsReadOnly;
    END

    CLOSE db_cursor;
    DEALLOCATE db_cursor;

    /* Job veya zamanlanmış görev başarısız görünsün diye hata fırlat */
    IF @Failures > 0
        RAISERROR(N'%d veritabanının yedeği başarısız oldu. Ayrıntı için dbo.BackupLog tablosuna bakın.', 16, 1, @Failures);
END
GO

/* Son yedeklerin özeti */
CREATE OR ALTER VIEW dbo.vw_BackupSummary
AS
SELECT  c.DatabaseName,
        d.recovery_model_desc                                                         AS RecoveryModel,
        MAX(CASE WHEN l.BackupType = 'FULL' AND l.Status = 'SUCCESS' THEN l.EndTime END) AS LastFull,
        MAX(CASE WHEN l.BackupType = 'DIFF' AND l.Status = 'SUCCESS' THEN l.EndTime END) AS LastDiff,
        MAX(CASE WHEN l.BackupType = 'LOG'  AND l.Status = 'SUCCESS' THEN l.EndTime END) AS LastLog,
        SUM(CASE WHEN l.Status = 'FAILED' AND l.StartTime > DATEADD(DAY, -1, SYSDATETIME()) THEN 1 ELSE 0 END) AS FailedLast24h
FROM    dbo.BackupConfig AS c
LEFT JOIN sys.databases AS d ON d.name = c.DatabaseName
LEFT JOIN dbo.BackupLog AS l ON l.DatabaseName = c.DatabaseName
GROUP BY c.DatabaseName, d.recovery_model_desc;
GO

PRINT N'usp_BackupDatabases ve vw_BackupSummary oluşturuldu.';
GO
