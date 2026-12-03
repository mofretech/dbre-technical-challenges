/*
    Schema:      dbo
    Purpose:     Nightly appointment export to analytics, refactored to run on Amazon RDS for SQL Server
                 (and on the current EC2 instances, so it can be deployed and proven BEFORE cutover).
    Author:      Moses Efretuei
    Deployment:  Flyway via Octopus. For Flyway, PART A and PART B go in separate files:
                   V<version>__appointment_export_rds_refactor.sql   (PART A)
                   R or V<version+1>__appointment_export_rollback.sql (PART B, applied only if we roll back)
                 In this single review file, PART B is guarded and will NOT execute unless the session
                 sets the confirm_rollback flag (see PART B header).

    What changed vs the original, and why:
      1. xp_cmdshell + bcp + xp_fileexist + forfiles were removed. RDS does not support extended stored
         procedures or OS access. File creation moves to a small worker outside the database (ECS Fargate
         task started by EventBridge Scheduler / Step Functions at 01:00 UTC). The worker:
           a) EXEC dbo.APPOINTMENT_Export_NightlyAnalytics           -> stages the snapshot, returns batch info
           b) bcp "EXEC dbo.APPOINTMENT_Export_GetRows @ExportDate=..." queryout appointments_YYYYMMDD.csv -c -t,
           c) aws s3 cp ... --sse aws:kms                             -> s3://<bucket>/<@OutputPath><file>
           d) loads the summary row into ANALYTICS-DW (idempotent MERGE on export_date)
           e) EXEC dbo.APPOINTMENT_Export_ConfirmShipped             -> logs SUCCESS + sends the same email
           On any failure: EXEC dbo.APPOINTMENT_Export_ReportFailure -> logs FAILED + sends the same email.
         The S3 PUT is the durable "file exists" check (ETag + row count verified), replacing xp_fileexist.
         An S3 lifecycle rule (expire after 30 days) replaces the forfiles cleanup.
         An S3 event notification to SQS tells the analytics side a new file has landed.
         RDS native S3 procedures (msdb.dbo.rds_upload_to_s3, rds_backup_database) only move existing
         files or .bak backups. T-SQL on RDS cannot write a CSV, so a worker is the right tool. I borrow the
         rds_* pattern itself: queue the work, track its status in a table, confirm completion.
      2. The linked server [ANALYTICS-DW] call was removed. Linked servers to SQL Server do work on RDS with
         limits, but this call ran a distributed (MSDTC) write inside the local transaction, built its SQL by
         string concatenation, and failed the whole export when the DW was down. The summary is now written
         to a local outbox table in the SAME local transaction (transactional outbox). The worker delivers it.
         APPLICATION / ANALYTICS TEAM CHANGES REQUIRED:
           - Analytics DW: accept the daily summary from the worker (or read the S3 manifest) and make the load
             idempotent: MERGE on export_date instead of blind INSERT, because retries may deliver twice.
           - Analytics ingestion: read the CSV from s3://<bucket>/analytics/appointments/ instead of the
             D:\SQLExports\Analytics share. Same file name, same columns, same order, same delimiter, no header.
           - Grant the analytics reader role s3:GetObject + kms:Decrypt on that prefix only.
      3. SQL Agent: RDS does run SQL Agent T-SQL jobs, but Agent operators/alerts are not supported, so the old
         "notify operator DBA-OnCall" on failure would silently stop working. Scheduling moves to Step Functions
         (retry 2 times, 5 minutes apart, same as the old job) with failure routed to PagerDuty via SNS.
         The old job "Nightly_Export_Analytics" is disabled as a deployment step (not in this DDL).
      4. Bugs in the original, fixed here:
           - bcp ran in its own session and could not see the caller's #ExportStaging temp table.
           - SELECT * in the bcp query (standards violation).
           - The transaction stayed open across an OS command and a remote call.
      5. Business logic kept identical: same date default (yesterday, GETDATE()), same filter, same columns
         and order, same file name, same summary values (COUNT, cancelled count, integer AVG), same EXPORT_LOG
         rows and statuses, same email subjects/bodies. The only visible difference: the SUCCESS row and the
         email arrive after the file is confirmed in S3, a few minutes after staging.
      6. Database Mail is supported on RDS (needs 'database mail xps' = 1 in the parameter group and the
         'DBA Notifications' profile recreated). It stays.
      7. GETDATE() keeps its original meaning only if the RDS instance is created in the same time zone as
         the EC2 host. That is a Terraform setting (timezone). Moving to SYSUTCDATETIME() is a separate,
         deliberate change.
*/

-- =============================================================================
-- PART A: DEPLOY (idempotent, safe to re-run)
-- =============================================================================
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

-- A1. Staging table for the nightly snapshot.
--     Created with SELECT TOP (0) ... INTO so every column has EXACTLY the source data type. That keeps the
--     CSV output byte-for-byte identical (e.g. DATETIME vs DATETIME2 formatting). Because the SELECT has a
--     join, SQL Server does not copy an IDENTITY property onto appointment_id.
--     Only a new table is created. No locks are taken on production tables beyond normal metadata reads.
IF OBJECT_ID(N'dbo.APPOINTMENT_EXPORT_STAGE', N'U') IS NULL
BEGIN
    SELECT TOP (0)
        CAST(NULL AS DATE) AS export_date,
        a.id AS appointment_id,
        a.appointment_date,
        a.duration_minutes,
        a.status,
        a.provider_id,
        p.last_name AS provider_name,
        p.specialty,
        a.location_id,
        a.created_at,
        a.cancelled_at
    INTO dbo.APPOINTMENT_EXPORT_STAGE
    FROM dbo.APPOINTMENT AS a
    INNER JOIN dbo.PROVIDER AS p ON a.provider_id = p.provider_id;
END;
GO

IF NOT EXISTS (
    SELECT 1
    FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'dbo.APPOINTMENT_EXPORT_STAGE')
      AND name = N'CIX_APPOINTMENT_EXPORT_STAGE_export_date'
)
BEGIN
    CREATE CLUSTERED INDEX CIX_APPOINTMENT_EXPORT_STAGE_export_date
        ON dbo.APPOINTMENT_EXPORT_STAGE (export_date, appointment_id);
END;
GO

-- A2. Outbox table: one row per export date. It replaces the linked server push and tracks the worker's
--     progress (READY -> SHIPPED or FAILED).
--     avg_duration is INT because AVG over an INT column returns INT in the original. If duration_minutes
--     is not INT in production, align this type before deploying.
IF OBJECT_ID(N'dbo.APPOINTMENT_EXPORT_OUTBOX', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.APPOINTMENT_EXPORT_OUTBOX (
        export_date DATE NOT NULL,
        export_datetime DATETIME NOT NULL,
        file_name VARCHAR(200) NOT NULL,
        s3_key VARCHAR(700) NOT NULL,
        total_appointments INT NOT NULL,
        cancelled_count INT NOT NULL,
        avg_duration INT NULL,
        status VARCHAR(20) NOT NULL,
        staged_at DATETIME NOT NULL,
        shipped_at DATETIME NULL,
        s3_etag VARCHAR(100) NULL,
        attempt_count INT NOT NULL,
        last_error NVARCHAR(4000) NULL,
        CONSTRAINT PK_APPOINTMENT_EXPORT_OUTBOX PRIMARY KEY CLUSTERED (export_date),
        CONSTRAINT CK_APPOINTMENT_EXPORT_OUTBOX_status
            CHECK (status IN ('READY', 'SHIPPED', 'FAILED'))
    );
END;
GO

-- A3. Main procedure: same name and parameters as the original so existing callers keep working.
--     @OutputPath now means the S3 key prefix (the old default was a local D:\ path).
CREATE OR ALTER PROCEDURE dbo.APPOINTMENT_Export_NightlyAnalytics
    @ExportDate DATETIME = NULL,
    @OutputPath VARCHAR(500) = 'analytics/appointments/'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    -- Default to yesterday (unchanged logic)
    IF @ExportDate IS NULL
        SET @ExportDate = DATEADD(DAY, -1, CAST(GETDATE() AS DATE));

    DECLARE @FileName VARCHAR(200);
    DECLARE @S3Key VARCHAR(700);
    DECLARE @ExportDay DATE;
    DECLARE @RowCount INT;
    DECLARE @CancelledCount INT;
    DECLARE @AvgDuration INT;

    SET @ExportDay = CAST(@ExportDate AS DATE);
    SET @FileName = 'appointments_' + CONVERT(VARCHAR(8), @ExportDate, 112) + '.csv';
    SET @S3Key = @OutputPath + @FileName;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Step 1: Re-runnable snapshot. Clear any earlier attempt for this date, then stage.
        DELETE FROM dbo.APPOINTMENT_EXPORT_STAGE
        WHERE export_date = @ExportDay;

        INSERT INTO dbo.APPOINTMENT_EXPORT_STAGE (
            export_date,
            appointment_id,
            appointment_date,
            duration_minutes,
            status,
            provider_id,
            provider_name,
            specialty,
            location_id,
            created_at,
            cancelled_at
        )
        SELECT
            @ExportDay,
            a.id,
            a.appointment_date,
            a.duration_minutes,
            a.status,
            a.provider_id,
            p.last_name,
            p.specialty,
            a.location_id,
            a.created_at,
            a.cancelled_at
        FROM dbo.APPOINTMENT AS a
        INNER JOIN dbo.PROVIDER AS p ON a.provider_id = p.provider_id
        WHERE a.appointment_date >= @ExportDate
          AND a.appointment_date < DATEADD(DAY, 1, @ExportDate);

        SET @RowCount = @@ROWCOUNT;

        -- Step 2: Summary values, computed exactly as the original linked-server statement did.
        SELECT @CancelledCount = COUNT(*)
        FROM dbo.APPOINTMENT_EXPORT_STAGE
        WHERE export_date = @ExportDay
          AND status = 'cancelled';

        SELECT @AvgDuration = AVG(duration_minutes)
        FROM dbo.APPOINTMENT_EXPORT_STAGE
        WHERE export_date = @ExportDay
          AND status != 'cancelled';

        -- Step 3: Upsert the outbox row in the SAME local transaction (no MSDTC, no remote dependency).
        UPDATE dbo.APPOINTMENT_EXPORT_OUTBOX WITH (UPDLOCK, SERIALIZABLE)
        SET export_datetime = @ExportDate,
            file_name = @FileName,
            s3_key = @S3Key,
            total_appointments = @RowCount,
            cancelled_count = @CancelledCount,
            avg_duration = @AvgDuration,
            status = 'READY',
            staged_at = GETDATE(),
            shipped_at = NULL,
            s3_etag = NULL,
            attempt_count = attempt_count + 1,
            last_error = NULL
        WHERE export_date = @ExportDay;

        IF @@ROWCOUNT = 0
        BEGIN
            INSERT INTO dbo.APPOINTMENT_EXPORT_OUTBOX (
                export_date,
                export_datetime,
                file_name,
                s3_key,
                total_appointments,
                cancelled_count,
                avg_duration,
                status,
                staged_at,
                attempt_count
            )
            VALUES (
                @ExportDay,
                @ExportDate,
                @FileName,
                @S3Key,
                @RowCount,
                @CancelledCount,
                @AvgDuration,
                'READY',
                GETDATE(),
                1
            );
        END;

        COMMIT TRANSACTION;

        -- Step 4: Hand the batch to the worker.
        SELECT
            o.export_date,
            o.file_name,
            o.s3_key,
            o.total_appointments,
            o.cancelled_count,
            o.avg_duration,
            o.status
        FROM dbo.APPOINTMENT_EXPORT_OUTBOX AS o
        WHERE o.export_date = @ExportDay;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        -- Log failure (same columns and status as the original)
        INSERT INTO dbo.EXPORT_LOG (export_date, file_name, row_count, status, error_message, completed_at)
        VALUES (@ExportDate, @FileName, 0, 'FAILED', ERROR_MESSAGE(), GETDATE());

        -- Notify failure (same subject and body as the original)
        DECLARE @ErrSubject VARCHAR(200) = 'FAILED: Nightly Export ' + ISNULL(@FileName, 'unknown');
        DECLARE @ErrBody VARCHAR(1000) = 'Error: ' + ERROR_MESSAGE();

        EXEC msdb.dbo.sp_send_dbmail
            @profile_name = 'DBA Notifications',
            @recipients = 'dba-team@company.com',
            @subject = @ErrSubject,
            @body = @ErrBody,
            @importance = 'High';

        THROW;
    END CATCH;
END;
GO

-- A4. Rows for the CSV. The column list and order match the original #ExportStaging exactly. The worker
--     calls this through bcp queryout, which fixes the original temp-table visibility bug.
CREATE OR ALTER PROCEDURE dbo.APPOINTMENT_Export_GetRows
    @ExportDate DATETIME
AS
BEGIN
    SET NOCOUNT ON;

    SELECT
        s.appointment_id,
        s.appointment_date,
        s.duration_minutes,
        s.status,
        s.provider_id,
        s.provider_name,
        s.specialty,
        s.location_id,
        s.created_at,
        s.cancelled_at
    FROM dbo.APPOINTMENT_EXPORT_STAGE AS s
    WHERE s.export_date = CAST(@ExportDate AS DATE)
    ORDER BY s.appointment_id;
END;
GO

-- A5. Called by the worker after the S3 PUT succeeded. It verifies the row count that reached S3, logs
--     SUCCESS, and sends the same completion email the original sent. It also prunes staging rows older
--     than 30 days (the old forfiles step), in small batches so it never holds long locks.
CREATE OR ALTER PROCEDURE dbo.APPOINTMENT_Export_ConfirmShipped
    @ExportDate DATETIME,
    @S3ETag VARCHAR(100),
    @RowsInFile INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @ExportDay DATE = CAST(@ExportDate AS DATE);
    DECLARE @FileName VARCHAR(200);
    DECLARE @RowCount INT;
    DECLARE @Deleted INT = 1;

    BEGIN TRY
        SELECT
            @FileName = o.file_name,
            @RowCount = o.total_appointments
        FROM dbo.APPOINTMENT_EXPORT_OUTBOX AS o
        WHERE o.export_date = @ExportDay
          AND o.status = 'READY';

        IF @FileName IS NULL
            THROW 50001, 'No READY export batch found for this date.', 1;

        IF @RowsInFile <> @RowCount
            THROW 50002, 'Row count in S3 file does not match staged row count.', 1;

        BEGIN TRANSACTION;

        UPDATE dbo.APPOINTMENT_EXPORT_OUTBOX
        SET status = 'SHIPPED',
            shipped_at = GETDATE(),
            s3_etag = @S3ETag
        WHERE export_date = @ExportDay;

        -- Same SUCCESS row the original wrote
        INSERT INTO dbo.EXPORT_LOG (export_date, file_name, row_count, status, completed_at)
        VALUES (@ExportDate, @FileName, @RowCount, 'SUCCESS', GETDATE());

        COMMIT TRANSACTION;

        -- Retention: keep 30 days of staged rows (S3 lifecycle handles the files)
        WHILE @Deleted > 0
        BEGIN
            DELETE TOP (5000) FROM dbo.APPOINTMENT_EXPORT_STAGE
            WHERE export_date < DATEADD(DAY, -30, CAST(GETDATE() AS DATE));

            SET @Deleted = @@ROWCOUNT;
        END;

        -- Same completion email as the original
        DECLARE @Subject VARCHAR(200) = 'Nightly Export Complete: ' + @FileName;
        DECLARE @Body VARCHAR(500) = 'Exported ' + CAST(@RowCount AS VARCHAR(12)) + ' rows for '
            + CONVERT(VARCHAR(10), @ExportDate, 120);

        EXEC msdb.dbo.sp_send_dbmail
            @profile_name = 'DBA Notifications',
            @recipients = 'dba-team@company.com',
            @subject = @Subject,
            @body = @Body;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO

-- A6. Called by the worker when bcp, S3, or the DW load fails. Same FAILED log row and email as the original.
CREATE OR ALTER PROCEDURE dbo.APPOINTMENT_Export_ReportFailure
    @ExportDate DATETIME,
    @ErrorMessage NVARCHAR(4000)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @ExportDay DATE = CAST(@ExportDate AS DATE);
    DECLARE @FileName VARCHAR(200) = 'appointments_' + CONVERT(VARCHAR(8), @ExportDate, 112) + '.csv';

    BEGIN TRY
        BEGIN TRANSACTION;

        UPDATE dbo.APPOINTMENT_EXPORT_OUTBOX
        SET status = 'FAILED',
            last_error = @ErrorMessage
        WHERE export_date = @ExportDay;

        INSERT INTO dbo.EXPORT_LOG (export_date, file_name, row_count, status, error_message, completed_at)
        VALUES (@ExportDate, @FileName, 0, 'FAILED', @ErrorMessage, GETDATE());

        COMMIT TRANSACTION;

        DECLARE @ErrSubject VARCHAR(200) = 'FAILED: Nightly Export ' + @FileName;
        DECLARE @ErrBody VARCHAR(1000) = 'Error: ' + CAST(@ErrorMessage AS VARCHAR(990));

        EXEC msdb.dbo.sp_send_dbmail
            @profile_name = 'DBA Notifications',
            @recipients = 'dba-team@company.com',
            @subject = @ErrSubject,
            @body = @ErrBody,
            @importance = 'High';
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO

-- A7. Least privilege for the worker's SQL login (contained in its own role)
IF DATABASE_PRINCIPAL_ID(N'role_appointment_export_worker') IS NULL
BEGIN
    CREATE ROLE role_appointment_export_worker;
END;
GO

GRANT EXECUTE ON OBJECT::dbo.APPOINTMENT_Export_NightlyAnalytics TO role_appointment_export_worker;
GRANT EXECUTE ON OBJECT::dbo.APPOINTMENT_Export_GetRows TO role_appointment_export_worker;
GRANT EXECUTE ON OBJECT::dbo.APPOINTMENT_Export_ConfirmShipped TO role_appointment_export_worker;
GRANT EXECUTE ON OBJECT::dbo.APPOINTMENT_Export_ReportFailure TO role_appointment_export_worker;
GO

-- A8. Post-deploy smoke test (read-only, run manually in lower environments):
--     EXEC dbo.APPOINTMENT_Export_NightlyAnalytics @ExportDate = '2026-11-29';
--     EXEC dbo.APPOINTMENT_Export_GetRows @ExportDate = '2026-11-29';
--     Compare the row count and checksum with the original export file for the same date.


-- =============================================================================
-- PART B: ROLLBACK. Restores the original procedure exactly as it was.
--
-- Only valid on the EC2 instances (the original depends on xp_cmdshell). On RDS, rolling back the
-- procedure is not possible by design. There, the fallback is to rerun the worker.
--
-- Guard: this part does nothing unless the session first runs:
--     EXEC sys.sp_set_session_context @key = N'confirm_rollback', @value = 'YES';
-- Without that flag, SET NOEXEC ON makes SQL Server compile but not execute the batches below, so running
-- the whole file by accident can't roll anything back.
--
-- Tables APPOINTMENT_EXPORT_STAGE / APPOINTMENT_EXPORT_OUTBOX are kept on purpose (they hold audit
-- history). Dropping them is a separate, approved change; the statements are at the end, commented out.
-- After rollback: re-enable SQL Agent job "Nightly_Export_Analytics" and stop the Step Functions schedule.
-- =============================================================================
IF ISNULL(CONVERT(VARCHAR(10), SESSION_CONTEXT(N'confirm_rollback')), '') <> 'YES'
BEGIN
    PRINT 'Rollback skipped: confirm_rollback session flag not set.';
    SET NOEXEC ON;
END;
GO

DROP PROCEDURE IF EXISTS dbo.APPOINTMENT_Export_GetRows;
DROP PROCEDURE IF EXISTS dbo.APPOINTMENT_Export_ConfirmShipped;
DROP PROCEDURE IF EXISTS dbo.APPOINTMENT_Export_ReportFailure;
GO

-- Original procedure, unchanged (CREATE OR ALTER so the rollback is re-runnable)
CREATE OR ALTER PROCEDURE dbo.APPOINTMENT_Export_NightlyAnalytics
    @ExportDate DATETIME = NULL,
    @OutputPath VARCHAR(500) = 'D:\SQLExports\Analytics\'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    -- Default to yesterday
    IF @ExportDate IS NULL
        SET @ExportDate = DATEADD(DAY, -1, CAST(GETDATE() AS DATE));

    DECLARE @FileName VARCHAR(200);
    DECLARE @FullPath VARCHAR(700);
    DECLARE @CMD VARCHAR(2000);
    DECLARE @RowCount INT;
    DECLARE @LinkedServerQuery NVARCHAR(MAX);

    SET @FileName = 'appointments_' + CONVERT(VARCHAR(8), @ExportDate, 112) + '.csv';
    SET @FullPath = @OutputPath + @FileName;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Step 1: Create staging table with export data
        IF OBJECT_ID('tempdb..#ExportStaging') IS NOT NULL
            DROP TABLE #ExportStaging;

        SELECT
            a.id AS appointment_id,
            a.appointment_date,
            a.duration_minutes,
            a.status,
            a.provider_id,
            p.last_name AS provider_name,
            p.specialty,
            a.location_id,
            a.created_at,
            a.cancelled_at
        INTO #ExportStaging
        FROM dbo.APPOINTMENT a
        INNER JOIN dbo.PROVIDER p ON a.provider_id = p.provider_id
        WHERE a.appointment_date >= @ExportDate
          AND a.appointment_date < DATEADD(DAY, 1, @ExportDate);

        SET @RowCount = @@ROWCOUNT;

        -- Step 2: Export to CSV using xp_cmdshell + bcp
        SET @CMD = 'bcp "SELECT * FROM #ExportStaging" queryout "' + @FullPath + '" -c -t"," -T -S ' + @@SERVERNAME;

        EXEC master.dbo.xp_cmdshell @CMD, no_output = 1;

        -- Step 3: Verify file exists
        DECLARE @FileExists INT;
        EXEC master.dbo.xp_fileexist @FullPath, @FileExists OUTPUT;

        IF @FileExists = 0
        BEGIN
            RAISERROR('Export file was not created: %s', 16, 1, @FullPath);
        END

        -- Step 4: Push summary to analytics data warehouse via linked server
        SET @LinkedServerQuery = '
            INSERT INTO [ANALYTICS-DW].AnalyticsDB.dbo.APPOINTMENT_DAILY_SUMMARY
            (export_date, total_appointments, cancelled_count, avg_duration, export_file, exported_at)
            VALUES (
                ''' + CONVERT(VARCHAR(10), @ExportDate, 120) + ''',
                ' + CAST(@RowCount AS VARCHAR) + ',
                (SELECT COUNT(*) FROM #ExportStaging WHERE status = ''cancelled''),
                (SELECT AVG(duration_minutes) FROM #ExportStaging WHERE status != ''cancelled''),
                ''' + @FileName + ''',
                GETDATE()
            )';

        EXEC (@LinkedServerQuery);

        -- Step 5: Log success to SQL Agent job history (custom table)
        INSERT INTO dbo.EXPORT_LOG (export_date, file_name, row_count, status, completed_at)
        VALUES (@ExportDate, @FileName, @RowCount, 'SUCCESS', GETDATE());

        -- Step 6: Clean up old export files (keep 30 days)
        SET @CMD = 'forfiles /p "D:\SQLExports\Analytics" /m *.csv /d -30 /c "cmd /c del @file"';
        EXEC master.dbo.xp_cmdshell @CMD, no_output = 1;

        COMMIT TRANSACTION;

        -- Step 7: Notify via Database Mail
        DECLARE @Subject VARCHAR(200) = 'Nightly Export Complete: ' + @FileName;
        DECLARE @Body VARCHAR(500) = 'Exported ' + CAST(@RowCount AS VARCHAR) + ' rows for ' + CONVERT(VARCHAR(10), @ExportDate, 120);

        EXEC msdb.dbo.sp_send_dbmail
            @profile_name = 'DBA Notifications',
            @recipients = 'dba-team@company.com',
            @subject = @Subject,
            @body = @Body;

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        -- Log failure
        INSERT INTO dbo.EXPORT_LOG (export_date, file_name, row_count, status, error_message, completed_at)
        VALUES (@ExportDate, @FileName, 0, 'FAILED', ERROR_MESSAGE(), GETDATE());

        -- Notify failure
        DECLARE @ErrSubject VARCHAR(200) = 'FAILED: Nightly Export ' + ISNULL(@FileName, 'unknown');
        DECLARE @ErrBody VARCHAR(1000) = 'Error: ' + ERROR_MESSAGE();

        EXEC msdb.dbo.sp_send_dbmail
            @profile_name = 'DBA Notifications',
            @recipients = 'dba-team@company.com',
            @subject = @ErrSubject,
            @body = @ErrBody,
            @importance = 'High';

        THROW;
    END CATCH
END
GO

-- Optional, separate approval only (destroys export audit history):
-- DROP TABLE IF EXISTS dbo.APPOINTMENT_EXPORT_OUTBOX;
-- DROP TABLE IF EXISTS dbo.APPOINTMENT_EXPORT_STAGE;
-- DROP ROLE IF EXISTS role_appointment_export_worker;

SET NOEXEC OFF;
GO
