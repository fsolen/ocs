# ocs — OpenShift Cluster Switcher

Tek bir Linux sunucudan birden fazla OpenShift cluster'ını **birbirinden bağımsız**
yönetmek için renkli TUI cluster seçici. Saf bash (≥ 4), ek bağımlılığı yok;
`fzf` kuruluysa onu kullanır (canlı API önizlemeli), değilse kendi ok-tuşlu menüsünü açar.

```
 ⎈ clusters  4/4
 ❯ sta▏

 ▶  STAGE  stage-01  api.stage-01.example.com:6443  Staging
    PROD   prod-ist  api.prod-ist.example.com:6443  Production Istanbul
```

Prompt iki satırdır: cluster rozeti (prod = kırmızı, stage = koyu turkuaz, test = yeşil, dev = cyan, lab = mavi),
oturum açmış kullanıcı:namespace, bulunulan dizin ve tarih/saat; komut ikinci satıra yazılır:

```
┌─ prod-ist  fatih.solen:myapp  /opt/openshift/prod-ist  2026-12-02 11:17:38
└─ $ oc get pods
```

Terminalin locale'i UTF-8 değilse çerçeve çizilmez, ikinci satır `> $` olur.

Cluster seçili değilken ilk satırda sadece dizin ve saat görünür. `OCS_PROMPT=0` orijinal prompt'u geri getirir.

## Neden güvenli? (paylaşılan `kni` / cluster-adlı kullanıcılar)

| Sorun | ocs çözümü |
|---|---|
| Aynı Linux kullanıcısını (ör. `kni`) birden fazla kişi/terminal kullanıyor | `~/.kube/config`'e **hiç dokunmaz**. Her kabuk kendi `KUBECONFIG`'ine sahiptir. |
| Birinin `oc project x` yapması diğerini etkiler | `OCS_ISOLATE=1`: kubeconfig, kabuğa özel bir kopyaya alınır (`$XDG_RUNTIME_DIR/ocs/<pid>/`). Namespace değişikliği sadece o kabukta kalır, kabuk kapanınca silinir. |
| Cluster seçmeden yanlışlıkla `~/.kube/config`'teki cluster'a komut gitmesi | `OCS_GUARD=1`: cluster seçili değilse `KUBECONFIG=/dev/null`. `oc` hiçbir yere gitmez. |
| Prod'a yanlışlıkla geçmek | Prod cluster'lar kırmızı gösterilir, geçişte ve `ocs each` öncesinde onay sorulur. |
| `kni` altında kimin ne yaptığı belli değil | Her switch/login/run işlemi `~/.local/state/ocs/audit.log` dosyasına ve syslog'a (`logger -t ocs`) **gerçek kişi** bilgisiyle yazılır (`SUDO_USER` / `logname` / `OCS_OWNER`). |
| Aynı Linux kullanıcısıyla bağlanan kişilerin login'leri karışıyor | `ocs login` kimlikleri **terminal oturumuna** özeldir (`$XDG_RUNTIME_DIR/ocs/<oturum>/creds/`). Her SSH bağlantısı, tmux pane'i veya `su -` yeni bir oturumdur; `ocs shell` alt kabukları ise kendi oturumlarının login'lerini görür. Oturum kapanınca token'lar sunucuda iptal edilir (`oc logout`) ve silinir. |

## Kurulum

```bash
# Sistem geneli (önerilir: tek merkezi cluster listesi, tüm kullanıcılar için)
sudo ./install.sh -s        # /usr/local/share/ocs, /etc/profile.d/ocs.sh, /etc/ocs/clusters.conf,
                            # /opt/openshift (ocp-admins grubu, git), etcd yedek timer'ı

# Sadece kendi kullanıcın için
./install.sh                # ~/.local/share/ocs, ~/.bashrc, ~/.config/ocs/clusters.conf

./install.sh -u [-s]        # kaldır (config dosyası korunur)
```

Ardından yeni bir terminal açın (veya `source /usr/local/share/ocs/ocs.sh`) ve `ocs edit` çalıştırın.
Installer'ı çalıştıran kişi (`sudo` kullanıcısı) `ocp-admins` grubuna otomatik eklenir. Diğer kişiler için:

- `/opt/openshift` yoksa ya da kişi grupta değilse, klasör gerektiren komutlar (`ocs init`, `migrate`, `tools`)
  bunu sudo ile düzeltmeyi önerir: klasörü oluşturur, kişiyi gruba ekler ve grubu `newgrp` ile aynı shell'de
  hemen aktif eder. Shell yeniden başlar ama cluster seçimi ve login'ler korunur.
- `ocs join`: kendini gruba ekle ve grubu bu shell'de aktif et.
- `sudo ocs root-setup [kullanıcı]`: `/opt/openshift`'i (grup, izinler, git) oluştur/onar, kullanıcıyı gruba ekle.

### Güncelleme

`git pull` sonrasında aynı komutu (`sudo ./install.sh -s` veya `./install.sh`) tekrar çalıştırın. Installer
config dosyaları (`/etc/ocs/clusters.conf`, `~/.config/ocs/clusters.conf`) dışındaki her şeyi yeniden kurar ve onarır:

- kütüphane, `ocs` komutu (symlink) ve shell hook'u (tek satır olacak şekilde) yeniden yazılır,
- bash sürümü kontrol edilir (≥ 4),
- sistem kurulumunda, kullanıcıların eski `~/.local/share/ocs` kopyaları sistem kütüphanesine yönlendirilir
  (aksi halde `~/.bashrc` eski kopyayı yükler ve `ocs` eski sürüm gibi davranır),
- eski sürümlerin kalıcı token dizini (`~/.local/state/ocs/kubeconfigs`) silinir.

Açık shell'ler (v0.1.0+) dosyanın değiştiğini fark eder ve bir sonraki `ocs` komutunda kendini yeniden yükler
(`✓ ocs updated: vX → vY`). Daha eski bir sürüm yüklü shell'lerde bir kez `source /usr/local/share/ocs/ocs.sh`
(ya da `ocs reload`) gerekir. Hangi dosyanın kullanıldığını `ocs version` gösterir.

## Cluster tanımları

`/etc/ocs/clusters.conf` önce, `~/.config/ocs/clusters.conf` sonra okunur. Aynı isimdeki tanımı kullanıcı dosyası ezer.

```
# name   | site | env   | api                                   | kubeconfig                                  | açıklama                      | backup
prod-ist | ist  | prod  | https://api.prod-ist.example.com:6443 |                                             | Production Istanbul           | 01:30
stage-01 | ist  | stage | https://api.stage-01.example.com:6443 | /home/kni/clusters/stage-01/auth/kubeconfig | Staging                       | 02:15
lab-sno  | ank  | lab   | https://api.lab-sno.example.com:6443  | ~/auth/kubeconfig                           | SNO lab (lab-sno kullanıcısı) |
dev-01   | ank  | dev   | https://api.dev-01.example.com:6443   | login                                       | OAuth/LDAP ile login          |
```

Sütun sırası: `name | site | env | api | kubeconfig | description | backup`. İsteğe bağlı sütunlar
boş bırakılabilir ama `|` ayraçlarının hepsi yazılmalıdır. `ocs`, `ocs ls` ve `ocs status` çıktıları da bu sırayla gösterilir
(NAME, SITE, ENV, API HOST, durum sütunları, DESCRIPTION, BACKUP).

- **name**: benzersiz ad, `ocs <ad>` ile kullanılır. Arama ve eşleşme yalnızca **cluster adına** göre yapılır; açıklama alanı aranmaz.
- **site** (isteğe bağlı): cluster'ın lokasyonu. `ocs -s`, `ls/status/each/login -s` ve yedek timer'ı bununla süzer.
- **env**: rengi ve prod korumasını belirler. `prod*`, `prd*` ve `live` prod sayılır.
- **api**: `https://api.<cluster>.<domain>:6443`
- **kubeconfig**:
  - **boş**: cluster klasörü varsa `/opt/openshift/<ad>/auth/kubeconfig` kullanılır, yoksa `login` gibi davranır.
  - **dosya yolu**: statik kubeconfig (ör. installer'ın `auth/kubeconfig` dosyası). `~` desteklenir.
  - **`login`**: statik kimlik yoktur. Bu cluster'a geçince doğrudan kullanıcı adı, ardından şifre sorulur.
- **description**: serbest metin.
- **backup** (isteğe bağlı, HH:MM): günlük etcd yedek saati. Boşsa otomatik yedek alınmaz.

Notlar:

- OAuth adresi config'te yazılmaz. `ocs status` 443 kontrolü ve `ocs login` öncesi uyarı için, `oc login` gibi API'nin
  `/.well-known/oauth-authorization-server` cevabındaki `issuer` adresini kullanır (özel OAuth route / farklı apps
  domain'i de doğru bulunur). Adres kullanıcı başına `~/.local/state/ocs/oauth/<cluster>` dosyasında saklanır; OAuth
  erişilemezse bu kayıt silinip bir sonraki kontrolde yeniden sorgulanır. API'ye ulaşılamazsa adres
  `api.<cluster>.<domain>` → `https://oauth-openshift.apps.<cluster>.<domain>` şeklinde türetilir.

- `ocs login` yalnızca `login` tanımlı cluster'larda çalışır; statik kubeconfig'li cluster'lar o dosyayı kullanır.
- Toplu login'de (`--all`, `-e`, `-s`, `-m`) kullanıcı adı ve parola bir kez sorulur. Parola `oc login`'e standart girdiden verilir
  (`ps` çıktısında görünmez, loglanmaz). OAuth (443) erişilemeyen cluster'lar denenmeden atlanır, sonunda özet gösterilir.
- Eski sıradaki satırlar (`name | env | api | kubeconfig | açıklama ...` ve `oauth` sütunlu 8 sütunlu biçim) hâlâ okunur
  ve uyarı verilir; `oauth` sütunu yok sayılır. `ocs config convert` dosyayı yedeğini alarak yeni sıraya çevirir (sistem dosyası için gerekirse sudo ile kendini çalıştırır).
  Dosya bastion'lar arasında sync edildiği için iki sunucuda da aynı ocs sürümü olmalı.

## Kullanım

```bash
ocs                      # interaktif seçici: ready durumu, kullanıcı ve sürüm ile (yazarak filtrele, ↑↓, Enter, Esc)
ocs prod-ist             # doğrudan geçiş
ocs stage                # benzersiz önek/alt metin eşleşmesi yeterli; birden fazla eşleşirse menü açılır
ocs -m prod              # sadece adı regex ile eşleşen cluster'lar (grep -iE gibi); tek eşleşme varsa doğrudan geçer
ocs -s ist [-e prod]     # bir sitenin (ve ortamın) cluster'ları; -s/-e/-m ls, status, each, login ve backup'ta da var
ocs -                    # önceki cluster'a dön (namespace'i de hatırlar)
ocs ns                   # namespace seçici
ocs ns myapp             # doğrudan namespace
ocs ls [-m regex]        # cluster listesi ve credential durumu
ocs status [-m regex]    # tüm cluster'ların paralel kontrolü: API (6443 /readyz), OAuth (443 /healthz), oc whoami, sürüm
ocs history [-n N] [-c cluster] [-g metin] [-v]   # zaman damgalı komut geçmişi (tablo; -v: kişi, Linux hesabı, oturum)
ocs current              # aktif cluster, kullanıcı, namespace, KUBECONFIG
ocs select stage         # geçişin uzun hâli (alias: use)
ocs login dev-01         # kullanıcı adı ve şifre sorar (sertifika sorusu yok); sadece bu terminal
ocs login                # aktif cluster'a (yoksa seçiciden seçilene) login
ocs login --all          # tüm login tipindeki cluster'lara tek kullanıcı adı/parola ile login
ocs login -e dev         # sadece dev ortamındakiler      ocs login -m '^(dev|test)'   # adı regex ile eşleşenler
ocs logout dev-01        # token'ı sunucuda iptal eder ve siler (ocs logout -a: bu oturumdaki tüm login'ler)
ocs run prod-ist -- oc get nodes            # geçiş yapmadan tek komut çalıştır
ocs each -e prod -- oc get clusterversion   # birden fazla cluster'da komut çalıştır (-m regex, -y)
ocs shell stage-01       # cluster'a bağlı alt kabuk aç (exit ile geri dön)
ocs off                  # bu kabukta cluster seçimini kaldır
ocs edit [-s]            # kullanıcı (-s: sistem) config'ini düzenle
ocs config convert       # eski sütun sırasındaki clusters.conf'u yeni sıraya çevir (yedek alır)
ocs version / reload     # yüklü sürüm ve dosya yolu / ocs'yi bu shell'e yeniden yükle (bash yeniden başlamaz)
```

Tab tamamlama komutlar ve cluster isimleri için çalışır. `ocs.sh` doğrudan çalıştırılırsa
(ör. `/usr/local/bin/ocs stage-01`, sourcing olmadan) geçiş işlemi o cluster'a bağlı bir alt kabuk açar.

## Cluster klasörleri (`/opt/openshift`)

Kurulumda kullanılan her şey cluster başına tek bir klasörde, `ocp-admins` grubuyla paylaşılır (dizinler `2770`,
dosyalar `g+rw`). Kök dizin bir git reposudur; yalnızca `install/` ve `manifests/` versiyonlanır.

```
/opt/openshift/
├── .git/  .gitignore            pre-commit: pull secret / şifre / private key içeren commit'leri engeller
├── tools/4.18.3/                oc, kubectl, openshift-install, openshift-baremetal-install
└── prod-ist/
    ├── install/                 [git] install-config.yaml ({{PULL_SECRET}}, {{BMC_PASSWORD}} placeholder'lı),
    │                                  agent-config.yaml, openshift/ (kuruluma eklenen manifestler), method, version
    ├── secrets/                 pull-secret.json, values.env ({{KEY}} değerleri), install-config.rendered.yaml
    ├── workdir/                 openshift-install --dir (state, ignition, log)
    ├── auth/                    kubeconfig, kubeadmin-password
    ├── ssh/                     id_ed25519 / id_rsa (core@node), known_hosts
    ├── manifests/               [git] day-2: mcp/ mc/ operators/ network/ → ocs apply
    ├── bin -> ../tools/4.18.3   bu cluster'a geçince PATH'in başına eklenir
    └── backup/etcd/<tarih>/     (OCS_BACKUP_ROOT verilmemişse)
```

| Komut | Ne yapar |
|---|---|
| `ocs init <ad> --method ipi\|upi\|assisted\|sno --version 4.18.3 [--env prod --domain example.com]` | Klasör iskeleti, node ssh anahtarı (ed25519), yönteme uygun `install-config.yaml` / `agent-config.yaml` şablonu; `clusters.conf` satırını önerir |
| `ocs init <ad> --dirs-only` (`-d`) | Sadece klasör yapısını oluşturur: anahtar, şablon, git işlemi yok. Var olan bir klasörde eksik alt klasörleri tamamlar, dosyalara dokunmaz |
| `ocs prepare [ad] [--force]` | `install/` şablonlarını `secrets/` değerleriyle `workdir/`'e yazar, sonraki openshift-install adımını gösterir. Kurulum yapılmış bir `workdir/` varsa durur (`--force` eskisini `workdir.<tarih>`'e taşır) |
| `ocs prepare [ad] --manifests` | `create manifests` sonrası `install/openshift/*` dosyalarını `workdir/openshift/`'e kopyalar |
| `ocs tools [sürüm] [--baremetal [ad]] [--use ad]` | mirror.openshift.com'dan `oc` + `openshift-install` indirir; `--baremetal` release image'dan `openshift-baremetal-install` çıkarır (cluster'ın pull secret'ı ile); `--use` cluster'ın `bin/` linkini bu sürüme çevirir. Parametresiz: yüklü sürümler ve kullanan cluster'lar |
| `ocs cd [ad] [alt-dizin]` / `ocs dir [ad]` | Cluster klasörüne geçer / yolunu yazar |
| `ocs ssh [node] [komut]` | Aktif cluster'ın anahtarıyla `core@<InternalIP>`. Node adı tam/kısmi verilebilir (`master-0`), verilmezse rol ve durumla seçici açılır. Anahtar oturuma özel `0600` kopyadan kullanılır (OpenSSH grup-okunur anahtarı reddeder) |
| `ocs apply [-y] [yol...]` | `manifests/` (veya verilen alt yol) için `oc diff` gösterir, onay alır, `oc apply` yapar. Prod'da cluster adını yazmak gerekir; MachineConfig/MCP değişikliklerinde reboot uyarısı verir |
| `ocs backup etcd [ad\|--all] [--keep N]` | Ready bir control-plane node'da `cluster-backup.sh`, sonucu ssh ile `<yedek kökü>/<ad>/etcd/<tarih>/` altına çeker, son N tanesini tutar (varsayılan 30) |
| `ocs migrate <ad> <eski-dizin> [--ssh-key f] [--version v] [--apply\|--link]` | Eski kurulum dizinini tanır (auth/, install-config*, metadata.json, state, *.ign, openshift/, ssh anahtarları), önce planı gösterir. `--apply` kopyalar, `--link` ayrıca eski dizini `<dizin>.pre-ocs-<tarih>` yapıp yerine symlink koyar. Pull secret ve BMC şifreleri `secrets/`'a ayrılır |
| `ocs fix-perms [ad\|--all]` | Grup/izin onarımı (başkasına ait dosyalar için `sudo`) |
| `ocs join` / `sudo ocs root-setup [kullanıcı]` | Gruba katıl (sudo, `newgrp` ile hemen aktif) / kök dizini oluştur-onar ve kullanıcıyı gruba ekle |

**etcd yedekleri (site bazlı):** `clusters.conf`'taki `site` ve `backup` (HH:MM) sütunları her cluster'ın
lokasyonunu ve günlük yedek saatini belirler; `backup` boşsa o cluster otomatik yedeklenmez. Her bastion yalnızca
kendi sitesinin timer'ını kurar:

```bash
ocs backup etcd set-timer -s ist      # bu bastion: ist sitesindeki cluster'lar (10 dk'da bir kontrol, --tick)
ocs backup etcd status [-s ist]       # cluster başına saat, son yedek, bugünkü durum
ocs backup etcd -s ist [-e prod]      # elle: eşleşen tüm cluster'lar, sırayla
ocs backup etcd prod-ist              # elle: tek cluster      (kısaltmalar: ocs etcd backup ..., ocs etcdbackup ...)
ocs backup etcd unset-timer
```

- Timer her turda `ocs backup etcd --due -s <site>` çalıştırır: saati geçmiş ve o saatten sonra yedeği olmayan
  cluster'lar sırayla (aynı anda değil) yedeklenir. Bastion kapalıyken kaçan yedek açılınca alınır; başarısız yedek
  sonraki turlarda tekrar denenir (günde en fazla `OCS_BACKUP_RETRIES=3`).
- Yedek her zaman `/opt/openshift/<cluster>/auth/kubeconfig` ve `ssh/` anahtarıyla alınır (kişisel login'ler değil).
- `/etc/ocs/backup.env` (senkronlanmaz): `OCS_BACKUP_ROOT` (ör. NFS, `<kök>/<cluster>/etcd/<tarih>`),
  `OCS_BACKUP_KEEP=30`, `OCS_BACKUP_RETRIES=3`. Elle çalıştırmalar da bu dosyayı okur.
- Eski sürümlerin kurduğu, tüm cluster'ları yedekleyen günlük timer `install.sh -s` tarafından kaldırılır.

**Mevcut kurulumları taşıma (kni IPI):**

```bash
ocs migrate prod-ist /home/kni/clusterconfigs-prod-ist --ssh-key /home/kni/.ssh/id_rsa --version 4.18.3   # plan
ocs migrate prod-ist /home/kni/clusterconfigs-prod-ist --ssh-key /home/kni/.ssh/id_rsa --version 4.18.3 --apply
sudo ocs edit -s                       # prod-ist satırında kubeconfig sütununu boşalt
git -C /opt/openshift commit -m "import prod-ist"
```

## Bastion'lar arası senkron (`ocs sync`)

İki lokasyondaki iki bastion arasında `/opt/openshift` ve `/etc/ocs` iki yönlü senkronlanır (root olarak, rsync + ssh).

```bash
sudo ocs sync setup bastion02 --interval 60   # bastion01'de (anahtar, peer'da yetki, timer)
sudo ocs sync setup bastion01 --interval 60   # bastion02'de
sudo ocs sync --dry-run                       # ne yapılacağını göster
sudo ocs sync                                 # elle çalıştır (timer da bunu çağırır)
sudo ocs sync interval 15                     # timer aralığını değiştir (dakika, 1-1440)
sudo ocs sync status | conflicts              # son çalışma, log / çakışma ve çöp kopyaları
```

Her çalıştırmada (iki tarafta da kilit alınarak):

| Durum | Sonuç |
|---|---|
| Sadece bir tarafta değişti / eklendi / silindi | Karşıya aktarılır (silme dahil) |
| İki tarafta farklı değişti (çakışma) | **mtime'ı yeni olan kazanır**, kaybeden `/var/lib/ocs/sync/conflicts/<tarih>/` altına alınır |
| Bir tarafta silindi, diğerinde değişti | Değişiklik kazanır |
| İlk çalıştırma | Birleştirme, yeni olan kazanır, hiçbir şey silinmez |

- Sadece değişen dosyalar aktarılır (rsync delta). İzin, sahip, grup, ACL, xattr, hard link ve mtime korunur
  (`-aHAX`). Dosyalar geçici isimle yazılıp yerine konduğu için yarım dosya oluşmaz.
- Silinenler karşı tarafta `/var/lib/ocs/sync/trash/<tarih>/` altına taşınır (14 gün).
- Son 15 saniyede yazılmış dosyalar bir sonraki tura bırakılır.
- Kesilen bir çalıştırma ortak durumu (baseline) güncellemez; bir sonraki tur kaldığı yerden devam eder.
- Korumalar: saat farkı > 5 sn (chrony), eksik/bağlanmamış klasör, bir taraftaki dosyaların %25'inden fazlasının
  ya da bütün bir cluster klasörünün silinmesi → çalıştırma yapılmaz (bilerek yapıldıysa `--force`).
  Peer meşgulse o tur atlanır.
- Sync anahtarı peer'da `command="ocs sync-agent"` ile kısıtlıdır: sadece tarama, kilit ve rsync yapılabilir.
  sshd'de root için `PermitRootLogin prohibit-password` (veya `forced-commands-only`) yeterlidir.
  Root ile ssh yapılamıyorsa setup, peer'daki `/root/.ssh/authorized_keys`'e eklenecek satırı yazar.
- Kullanıcı ve grup adları (`ocp-admins`, kişiler) iki sunucuda aynı olmalıdır. Sahiplik isimle eşlenir.
- Senkronlanmayanlar (her bastion'da yerel): `/opt/openshift/.git` (her bastion'ın kendi git geçmişi),
  `/etc/ocs/backup.env` (lokasyona göre farklı NFS yolu) ve `/etc/ocs/sync.env` (peer adı, aralık).
  Commit'lenen dosyaların kendisi (`install/`, `manifests/`) senkronlanır; her bastion'da `git status`
  diğer bastion'dan gelen değişiklikleri gösterir.
- etcd yedekleri (`backup/`) de senkronlanır. Yedek timer'ı iki bastion'da açıksa aynı cluster iki kez yedeklenir.

## Ayarlar (ortam değişkenleri)

`ocs.sh` source edilmeden önce (ör. `~/.bashrc` içinde) ayarlanır:

| Değişken | Varsayılan | Açıklama |
|---|---|---|
| `OCS_ISOLATE` | `1` | Kubeconfig'in kabuğa özel kopyasını kullan |
| `OCS_GUARD` | `1` | Cluster seçili değilken `KUBECONFIG=/dev/null` |
| `OCS_CONFIRM_PROD` | `1` | Prod için onay sor |
| `OCS_VERIFY` | `1` | Geçişten sonra `oc whoami` ile doğrula |
| `OCS_PROMPT` | `1` | PS1'e cluster:namespace rozeti ekle |
| `OCS_AUTO_RESTORE` | `0` | Yeni kabukta son kullanılan cluster'ı geri yükle (prod için yine onay sorar) |
| `OCS_AUDIT` | `1` | Audit log ve syslog kaydı |
| `OCS_FZF` | `auto` | `0` ile fzf kullanımını kapat |
| `OCS_TIMEOUT` | `3` | API kontrolleri için saniye cinsinden zaman aşımı |
| `OCS_PICK_STATUS` | `1` | Seçicide her cluster için hazır olma durumu, oturum açmış kullanıcı ve sürüm (paralel kontrol) |
| `OCS_PICK_TIMEOUT` | `2` | Seçicideki kontrol için zaman aşımı (sn) |
| `OCS_LOGIN_INSECURE` | `1` | `oc login --insecure-skip-tls-verify`: sertifika sorusu sorulmaz |
| `OCS_LOGIN_USER` | | Kullanıcı adı sorusunda varsayılan değer (Enter ile kabul edilir) |
| `OCS_LOGOUT_ON_EXIT` | `1` | Oturum kapanınca login token'larını sunucuda iptal et |
| `OCS_PROMPT_USER` | `1` | Prompt rozetinde oturum açmış kullanıcıyı göster |
| `OCS_LOGIN_ARGS` | | `oc login` için ek argümanlar |
| `OCS_OWNER` | | Paylaşılan kullanıcılarda gerçek kişiyi belirtir (aşağıya bakın) |
| `OCS_HISTORY` | `1` | `ocs` komutlarını ve cluster seçiliyken çalıştırılan tüm komutları `~/.local/state/ocs/history.log`'a yaz (zaman, cluster, namespace, OCP kullanıcısı, sonuç, süre, kişi, Linux hesabı, oturum) |
| `OCS_HISTORY_SYSLOG` | `1` | Geçmiş satırlarını syslog'a da gönder (`logger -t ocs-history`) |
| `OCS_HISTORY_MAX_MB` | `20` | Bu boyutun üstünde `history.log` → `history.log.1` |
| `OCS_ROOT` | `/opt/openshift` | Cluster klasörlerinin kökü |
| `OCS_GROUP` | `ocp-admins` | Klasörleri paylaşan grup |
| `OCS_PATH_TOOLS` | `1` | Cluster'a geçince `<klasör>/bin`'i PATH'in başına koy |
| `OCS_MIRROR` | `https://mirror.openshift.com/pub/openshift-v4/clients/ocp` | `ocs tools` indirme adresi |
| `OCS_RELEASE_IMAGE` | `quay.io/openshift-release-dev/ocp-release` | `--baremetal` için release image |
| `OCS_BACKUP_ROOT` | | etcd yedek kökü (boş: `<klasör>/backup`) |
| `OCS_BACKUP_KEEP` | `30` | Cluster başına tutulan etcd yedeği |
| `OCS_SYNC_SETTLE` / `OCS_SYNC_MAX_SKEW` / `OCS_SYNC_MAX_DELETE` / `OCS_SYNC_KEEP_DAYS` | `15` / `5` / `25` / `14` | sync: bekleme (sn), saat farkı (sn), silme eşiği (%), conflicts/trash saklama (gün) |
| `OCS_SYSTEM_CONFIG` / `OCS_USER_CONFIG` | `/etc/ocs/clusters.conf` / `~/.config/ocs/clusters.conf` | Config dosyalarının yolları |

## Mock demo (Docker)

Gerçek cluster'a dokunmadan denemek için [demo/](demo/) klasöründe sahte API'leri ve sahte `oc` komutunu içeren bir ortam var:

```bash
demo/run.sh                          # image'ı build eder, ocs-demo container'ını başlatır, kni olarak shell açar
docker exec -it ocs-demo su - kni    # tekrar bağlanmak için (lab-sno / fatih kullanıcıları da var)
demo/run.sh rm                       # demo'yu kaldırır
```

- `kni`: paylaşılan installer kullanıcısı, fzf seçici, `ocp-admins` üyesi
- `fatih`: yerleşik (fzf'siz) menü, `ocp-admins` üyesi
- `lab-sno`: cluster adlı kullanıcı, `ocp-admins` üyesi değil (`/opt/openshift`'e erişemez)
- `/opt/openshift`'te `prod-ist` ve `stage-01` hazır (migrate edilmiş, git'te). `prod-ank` ve `test-01` eski
  yapıda (`~kni/clusters/`), `ocs migrate` denemek için. `ocs tools` sahte bir mirror'dan indirir; `ocs ssh`
  ve `ocs backup etcd` sahte node'lara gider.
- İkinci bastion: `ocs-demo-b` (`bastion02`). Sync denemek için: `docker exec -it ocs-demo ocs sync setup bastion02` ve `docker exec -it ocs-demo-b ocs sync setup bastion01`, sonra iki tarafta değişiklik yapıp `ocs sync`.
- `hub` cluster'ı bilerek kapalı gösterilir. `dev-01` login modundadır ve herhangi bir kullanıcı adı/parola kabul eder.

## Ek öneriler

1. **`kni` ile doğrudan SSH yapılıyorsa kişiyi taşıyın.** `logname` bu durumda `kni` döner. İstemci tarafında
   `ssh -o SetEnv=OCS_OWNER=fatih.solen kni@host` kullanın ve sunucuda `sshd_config` içine `AcceptEnv OCS_OWNER` ekleyin.
   Böylece audit log'da kişi görünür. Daha da iyisi: herkes kendi kullanıcısıyla
   girsin, installer kubeconfig'lerini bir grup (ör. `ocp-admins`, mod `0640`) ile paylaşın.
2. **Installer kubeconfig'leri (system:admin) acil durum anahtarıdır.** Günlük işler için OAuth/LDAP + `login` modu
   kullanın. Admin kubeconfig'leri sadece break-glass senaryolarında kullanın.
3. **fzf kurun** (`dnf install fzf`, EPEL). Bulanık arama ve canlı `/readyz` önizlemesi sağlar.
4. **tmux ile birlikte kullanın.** Her pane bağımsız bir kabuk olduğu için farklı pane'lerde farklı cluster'lar
   aynı anda açık kalabilir.
5. **Cluster listesini merkezi tutun.** `/etc/ocs/clusters.conf` dosyasını Ansible/AWX ile dağıtın. Yeni cluster
   eklendiğinde herkesin listesi aynı anda güncellenir.
6. **Hızlı alias'lar:** `alias k=oc`, `alias oprod='ocs prod-ist'` gibi.
