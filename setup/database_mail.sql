/*
    SQL Server Health Monitor
    Database Mail kurulumu (alarm maillerinin gönderilmesi için)

    <...> ile işaretli 4 değeri kendi bilgilerinizle değiştirip çalıştırın.

    Gmail kullanacaksanız:
      - Hesapta iki adımlı doğrulama açık olmalı.
      - Normal şifreniz çalışmaz. Google Hesabı > Güvenlik > Uygulama şifreleri bölümünden
        16 haneli bir "uygulama şifresi" oluşturup @SmtpPassword alanına onu yazın.
      - Outlook / Office 365 için: smtp.office365.com, port 587.

    Şifre msdb içinde şifrelenmiş olarak saklanır. Bu dosyayı şifre yazılmış haliyle
    GitHub'a yüklemeyin.
*/

DECLARE @SenderEmail   NVARCHAR(128) = N'<gönderen@gmail.com>';
DECLARE @SmtpPassword  NVARCHAR(128) = N'<uygulama-şifresi>';
DECLARE @Recipients    NVARCHAR(500) = N'<alıcı@ornek.com>';        -- birden fazlaysa: a@x.com;b@y.com
DECLARE @SmtpServer    NVARCHAR(128) = N'smtp.gmail.com';
DECLARE @SmtpPort      INT           = 587;

DECLARE @Profile SYSNAME = N'DBAMonitor';
DECLARE @Account SYSNAME = N'DBAMonitor SMTP';

/* 1) Database Mail özelliğini aç */
EXEC sp_configure 'show advanced options', 1;  RECONFIGURE;
EXEC sp_configure 'Database Mail XPs', 1;      RECONFIGURE;

/* 2) Varsa eski profil ve hesabı sil (betik tekrar çalıştırılabilsin) */
IF EXISTS (SELECT 1 FROM msdb.dbo.sysmail_profile WHERE name = @Profile)
    EXEC msdb.dbo.sysmail_delete_profile_sp @profile_name = @Profile;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysmail_account WHERE name = @Account)
    EXEC msdb.dbo.sysmail_delete_account_sp @account_name = @Account;

/* 3) SMTP hesabı, profil ve bağlantısı */
EXEC msdb.dbo.sysmail_add_account_sp
     @account_name    = @Account,
     @email_address   = @SenderEmail,
     @display_name    = N'DBAMonitor',
     @mailserver_name = @SmtpServer,
     @port            = @SmtpPort,
     @enable_ssl      = 1,
     @username        = @SenderEmail,
     @password        = @SmtpPassword;

EXEC msdb.dbo.sysmail_add_profile_sp
     @profile_name = @Profile,
     @description  = N'DBAMonitor alarm mailleri';

EXEC msdb.dbo.sysmail_add_profileaccount_sp
     @profile_name    = @Profile,
     @account_name    = @Account,
     @sequence_number = 1;

/* 4) Alıcıları DBAMonitor ayarlarına yaz */
UPDATE DBAMonitor.dbo.AlertSetting SET SettingValue = @Profile    WHERE SettingName = 'MailProfile';
UPDATE DBAMonitor.dbo.AlertSetting SET SettingValue = @Recipients WHERE SettingName = 'Recipients';

/* 5) Test maili */
EXEC msdb.dbo.sp_send_dbmail
     @profile_name = @Profile,
     @recipients   = @Recipients,
     @subject      = N'[DBAMonitor] Test maili',
     @body         = N'Database Mail kurulumu tamamlandı. Alarm mailleri bu adresten gelecek.';

PRINT N'Database Mail kuruldu. Birkaç saniye sonra gelen kutunuzu kontrol edin.';
PRINT N'Mail gelmezse: SELECT * FROM msdb.dbo.sysmail_event_log ORDER BY log_date DESC;';
GO
