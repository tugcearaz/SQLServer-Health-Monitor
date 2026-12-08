# SQL Server Health Monitor

Birden fazla SQL Server'ı tek merkezden izleyen yedekleme, sağlık kontrolü, performans izleme ve alarm sistemi. Bir DBA'in her gün elle kontrol ettiği işleri (yedekler alındı mı, log zinciri sağlam mı, disk doluyor mu, sunucu neden yavaş) otomatik hale getirir, sorunları olay (incident) olarak takip eder, e-posta ile bildirir ve Grafana panellerinde son 1 saatten son 12 aya kadar geriye dönük gösterir.

DBA stajımda gördüğüm izleme ve alarm süreçlerinden yola çıkarak tasarladım. Veri toplama ve iş mantığı tamamen T-SQL ile yazıldı, görselleştirme Grafana ile yapıldı.

## Özellikler

| Modül | Ne yapar? |
|---|---|
| **Otomatik yedekleme** | FULL / DIFF / LOG yedekleri, `CHECKSUM` ve `RESTORE VERIFYONLY` doğrulaması, saklama süresi dolan dosyaların silinmesi. SIMPLE modeli, kırık log zincirini ve full yedeği olmayan veritabanını kendisi algılar. |
| **Sağlık kontrolü** | 10 kontrol, her biri OK / WARNING / CRITICAL. Eşikler tablodan ayarlanır. |
| **Performans geçmişi** | CPU, bellek, Page Life Expectancy, istek/sn, bloklanma, deadlock, bekleme türleri, dosya bazında disk gecikmesi, veritabanı boyutu ve en çok CPU kullanan sorgular. |
| **Olay takibi ve e-posta** | Bulgular olaya dönüşür: yeni sorun, seviyesi yükselen sorun, hatırlatma ve "çözüldü" bildirimleri. Aynı sorun için tekrar tekrar mail atılmaz. Ortalama çözülme süresi (MTTR) hesaplanır. |
| **İndeks bakımı** | Parçalanma oranına göre REORGANIZE veya REBUILD (destekleyen sürümlerde ONLINE), öncesi/sonrası parçalanma kaydı. |
| **Çoklu sunucu** | İzlenen sunuculardaki veriler linked server üzerinden merkeze toplanır. Ulaşılamayan veya veri göndermeyen sunucu için alarm üretilir. |
| **Grafana panelleri** | 3 panel: Genel Bakış, Performans, Yedek ve Bakım. Sunucu seçimi ve zaman aralığı seçimi. |

### Sağlık kontrolleri

| Kontrol | Ne bakar? |
|---|---|
| `DB_STATE` | ONLINE olmayan veritabanları (SUSPECT, RECOVERY_PENDING, OFFLINE) |
| `FULL_BACKUP_AGE` | Son full yedeğin yaşı, hiç yedeği olmayan veritabanları |
| `LOG_BACKUP_AGE` | FULL modelde son log yedeğinin yaşı |
| `LOG_CHAIN` | Kırık log zinciri (SIMPLE'a geçilip dönülmesi) ve log yedekleri arasındaki LSN boşlukları |
| `LOG_SPACE_USED` | Transaction log doluluk oranı |
| `DISK_FREE` | Veri ve log dosyalarının bulunduğu disklerde boş alan |
| `BLOCKING` | Uzun süredir bloklanan oturumlar ve bloklayan oturum |
| `LONG_QUERY` | Uzun süredir çalışan kullanıcı sorguları |
| `FAILED_JOBS` | Son 24 saatte başarısız olan SQL Agent job'ları |
| `CHECKDB_AGE` | Son başarılı `DBCC CHECKDB` tarihi |
| `SERVER_UNREACHABLE` / `STALE_DATA` | Merkezin ulaşamadığı veya 30 dakikadır veri göndermeyen sunucular |

## Ekran görüntüleri

Test ortamında (SQL Server 2025 Developer Edition, Grafana 13) kontrollü arızalar üretilerek alındı: bloklanan oturum, gecikmiş log yedekleri, parçalanmış indeksler.

**Genel Bakış:** Sunucu KRİTİK durumda, açık olaylar ve zaman içindeki kritik / uyarı sayısı.

![Grafana - Genel Bakış](docs/grafana_genel_bakis.png)

**Performans:** CPU, istek/saniye, Page Life Expectancy, bellek ve bloklanma. Üstten son 1 saat, 24 saat, 30 gün veya 12 ay seçilebilir.

![Grafana - Performans](docs/grafana_performans.png)

**Yedek ve Bakım:** Veritabanı başına son full / diff / log yedeği ve yaşı, yedek boyutu ve seçili aralıktaki veritabanı büyümesi.

![Grafana - Yedek ve Bakım](docs/grafana_yedek_bakim.png)

**Olayların kapanması:** Kilit kaldırılıp log yedeği alındıktan sonra açık olaylar süreleriyle birlikte otomatik olarak kapanıyor (`usp_ProcessAlerts`).

![Olayların kapanması](docs/olay_kapanisi_ssms.png)

**Sağlık kontrolü, önce ve sonra:** Log yedeği eksik veritabanları CRITICAL; job'lar yedekleri aldıktan sonra bütün kontroller OK.

![Sağlık kontrolü - önce](docs/health_before.png)
![Sağlık kontrolü - sonra](docs/health_after.png)

## Mimari

```
   İzlenen sunucular                          Merkez sunucu
 ┌──────────────────────┐                 ┌───────────────────────────────┐
 │ DBAMonitor           │   linked server │ DBAMonitor                    │
 │  yedek, sağlık,      │ ──────────────> │  usp_CollectFromServers       │
 │  performans, bakım   │  yeni kayıtlar  │  (sadece yeni satırlar)       │
 │  (Agent / Görev Zam.)│                 │                               │
 └──────────────────────┘                 │  usp_ProcessAlerts ──> e-posta│
                                          │  (olay aç / yükselt / kapat)  │
                                          │                               │
                                          │  rapor fonksiyonları (fn_*)   │
                                          └───────────────┬───────────────┘
                                                          │ salt okunur kullanıcı
                                                          ▼
                                                       Grafana
```

### Veri saklama

Uzun dönem (aylık, yıllık) inceleme için ham veriler saatlik özetlere çevrilir. Grafana'da seçilen aralığa göre doğru kaynak otomatik kullanılır.

| Veri | Toplama sıklığı | Ham veri | Özet |
|---|---|---|---|
| CPU, bellek, istek/sn, bloklanma | her dakika | 14 gün | saatlik, 13 ay |
| Bekleme türleri, disk gecikmesi | her dakika | 14 gün | saatlik, 13 ay |
| Veritabanı boyutu | saatte bir | 13 ay | - |
| En pahalı sorgular | 15 dakikada bir | 90 gün | - |
| Sağlık kontrolü | 10 dakikada bir | 90 gün | kritik/uyarı sayıları 13 ay |
| Olaylar, yedek ve bakım geçmişi | - | 13 ay | - |

| Seçilen aralık | Kullanılan veri |
|---|---|
| 3 güne kadar | dakikalık ham veri |
| 60 güne kadar | saatlik özet |
| daha uzun | günlük (saatlik özetlerden) |

## Kurulum

SQL Server 2017 veya üzeri. Test ortamı: SQL Server 2025 Developer Edition, Grafana 13.

**1. Veritabanı nesneleri.** `sql` klasöründeki betikleri sırayla çalıştırın (SSMS'te dosyayı açıp F5):

| Betik | İçerik |
|---|---|
| `00_create_database.sql` | DBAMonitor veritabanı, temel tablolar, eşikler |
| `01_usp_BackupDatabases.sql` | Yedekleme |
| `02_usp_RunHealthChecks.sql` | Sağlık kontrolleri |
| `03_performance.sql` | Performans toplama ve saatlik özet |
| `04_index_maintenance.sql` | İndeks bakımı |
| `05_alerts.sql` | Olay takibi ve e-posta |
| `06_multi_server.sql` | Çoklu sunucu toplama |
| `07_reporting.sql` | Grafana rapor fonksiyonları ve veri saklama |
| `08_agent_jobs.sql` | Zamanlanmış job'lar (`@BackupRoot` ve `@IsCentral` değerlerini kontrol edin) |

Express sürümünde SQL Agent olmadığı için 08 yerine `scheduler\setup_windows_tasks.ps1` kullanılır.

**2. Grafana.**
1. SQL Server Configuration Manager'da TCP/IP protokolünü açın ve SQL Server hizmetini yeniden başlatın.
2. Sunucuyu karma kimlik doğrulama moduna alın (SSMS > sunucu > Properties > Security) ve `setup\grafana_reader.sql` ile salt okunur kullanıcıyı oluşturun.
3. Grafana'yı kurun, **Connections > Data sources > Microsoft SQL Server** ile veri kaynağını ekleyin (host `localhost:1433`, veritabanı `DBAMonitor`, kullanıcı `grafana_reader`).
4. **Dashboards > New > Import** ile `grafana` klasöründeki 3 JSON dosyasını yükleyin.

**3. E-posta (isteğe bağlı).** `setup\database_mail.sql` içindeki SMTP bilgilerini doldurup çalıştırın. Ayar yapılmazsa olaylar yine kaydedilir, yalnızca mail atılmaz.

**4. Başka sunucu eklemek (isteğe bağlı).** Uzak sunucuda 00-04 betiklerini ve zamanlanmış işleri kurun, `setup\remote_grant_collector.sql` ile okuma izni verin, merkezde `setup\add_remote_server.sql` çalıştırın.

## Demo senaryoları

`sql\09_demo_scenarios.sql` aracın sorunları gerçekten yakaladığını göstermek için kontrollü arızalar üretir:

1. Hiç yedeği olmayan veritabanı → `FULL_BACKUP_AGE` CRITICAL
2. Yedekler alınınca alarmın kapanması
3. Veritabanını SIMPLE'a alıp geri dönmek → `LOG_CHAIN` CRITICAL, yeni full yedekle düzelmesi
4. İki pencereyle bloklanma → `BLOCKING` WARNING / CRITICAL
5. Eşik değiştirerek alarm üretmek
6. Restore tatbikatı: son full yedekten başka adla geri yükleyip satır sayısını doğrulamak
7. Olay yaşam döngüsü: olayın açılması, mail ve sorun giderilince kapanması
8. GUID anahtarlı tabloyla indeks parçalanması ve otomatik bakım
9. Performans verisinin toplanması

`sql\10_load_generator.sql` performans grafiklerinde hareket görmek için birkaç dakikalık yük üretir.

## Proje yapısı

```
sql/          Veritabanı nesneleri (00-08), demo ve yük betikleri (09-10)
setup/        Grafana kullanıcısı, Database Mail, uzak sunucu ekleme
grafana/      Grafana panelleri (JSON)
scheduler/    Express sürümü için Windows Görev Zamanlayıcı kurulumu
docs/         Ekran görüntüleri
```

## Kullanılan teknolojiler

- **T-SQL:** stored procedure, inline table-valued function, dinamik SQL, `TRY/CATCH`, `MERGE`, `OUTPUT`, window fonksiyonları
- **SQL Server:** DMV'ler (`dm_os_performance_counters`, `dm_os_wait_stats`, `dm_io_virtual_file_stats`, `dm_exec_query_stats`, `dm_exec_requests`, ring buffer), msdb yedek geçmişi, SQL Server Agent, Database Mail, linked server
- **Grafana:** Microsoft SQL Server veri kaynağı, değişkenler, zaman serisi ve tablo panelleri
- **PowerShell:** Express sürümü için zamanlanmış görevler
