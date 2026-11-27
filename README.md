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

Prompt'a renkli bir rozet eklenir (prod = kırmızı, stage = sarı, test = yeşil, dev = cyan, lab = mavi):

```
 prod-ist fatih.solen:myapp $ oc get pods
```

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
sudo ./install.sh -s        # /usr/local/share/ocs, /etc/profile.d/ocs.sh, /etc/ocs/clusters.conf

# Sadece kendi kullanıcın için
./install.sh                # ~/.local/share/ocs, ~/.bashrc, ~/.config/ocs/clusters.conf

./install.sh -u [-s]        # kaldır (config dosyası korunur)
```

Ardından yeni bir terminal açın (veya `source /usr/local/share/ocs/ocs.sh`) ve `ocs edit` çalıştırın.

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
# name     | env   | api                                    | kubeconfig                                   | açıklama
prod-ist   | prod  | https://api.prod-ist.example.com:6443  | /home/kni/clusters/prod-ist/auth/kubeconfig  | Production Istanbul
stage-01   | stage | https://api.stage-01.example.com:6443  | /home/kni/clusters/stage-01/auth/kubeconfig  | Staging
lab-sno    | lab   | https://api.lab-sno.example.com:6443   | ~/auth/kubeconfig                            | SNO lab (lab-sno kullanıcısı)
dev-01     | dev   | https://api.dev-01.example.com:6443    | login                                        | OAuth/LDAP ile login
```

- **kubeconfig = dosya yolu**: statik kubeconfig (ör. installer'ın `auth/kubeconfig` dosyası). `~` desteklenir.
- **kubeconfig = `login`** (veya boş): statik kimlik yoktur. Bu cluster'a geçince doğrudan kullanıcı adı, ardından şifre sorulur.
- `ocs login` yalnızca `login` tanımlı cluster'larda çalışır; statik kubeconfig'li cluster'lar o dosyayı kullanır.
- Arama ve eşleşme yalnızca **cluster adına** göre yapılır; açıklama alanı aranmaz.
- **env** rengi ve prod korumasını belirler: `prod*`, `prd*` ve `live` prod sayılır.

## Kullanım

```bash
ocs                      # interaktif seçici: ready durumu, kullanıcı ve sürüm ile (yazarak filtrele, ↑↓, Enter, Esc)
ocs prod-ist             # doğrudan geçiş
ocs stage                # benzersiz önek/alt metin eşleşmesi yeterli; birden fazla eşleşirse menü açılır
ocs -m prod              # sadece adı regex ile eşleşen cluster'lar (grep -iE gibi); tek eşleşme varsa doğrudan geçer
ocs -                    # önceki cluster'a dön (namespace'i de hatırlar)
ocs ns                   # namespace seçici
ocs ns myapp             # doğrudan namespace
ocs ls [-m regex]        # cluster listesi ve credential durumu
ocs status [-m regex]    # tüm cluster'ların paralel kontrolü: /readyz, oc whoami, OCP versiyonu
ocs current              # aktif cluster, kullanıcı, namespace, KUBECONFIG
ocs select stage         # geçişin uzun hâli (alias: use)
ocs login dev-01         # kullanıcı adı ve şifre sorar (sertifika sorusu yok); sadece bu terminal
ocs login                # aktif cluster'a (yoksa seçiciden seçilene) login
ocs logout dev-01        # token'ı sunucuda iptal eder ve siler (ocs logout -a: bu oturumdaki tüm login'ler)
ocs run prod-ist -- oc get nodes            # geçiş yapmadan tek komut çalıştır
ocs each -e prod -- oc get clusterversion   # birden fazla cluster'da komut çalıştır (-m regex, -y)
ocs shell stage-01       # cluster'a bağlı alt kabuk aç (exit ile geri dön)
ocs off                  # bu kabukta cluster seçimini kaldır
ocs edit [-s]            # kullanıcı (-s: sistem) config'ini düzenle
ocs version / reload     # yüklü sürüm ve dosya yolu / ocs'yi bu shell'e yeniden yükle (bash yeniden başlamaz)
```

Tab tamamlama komutlar ve cluster isimleri için çalışır. `ocs.sh` doğrudan çalıştırılırsa
(ör. `/usr/local/bin/ocs stage-01`, sourcing olmadan) geçiş işlemi o cluster'a bağlı bir alt kabuk açar.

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
| `OCS_SYSTEM_CONFIG` / `OCS_USER_CONFIG` | `/etc/ocs/clusters.conf` / `~/.config/ocs/clusters.conf` | Config dosyalarının yolları |

## Mock demo (Docker)

Gerçek cluster'a dokunmadan denemek için [demo/](demo/) klasöründe sahte API'leri ve sahte `oc` komutunu içeren bir ortam var:

```bash
demo/run.sh                          # image'ı build eder, ocs-demo container'ını başlatır, kni olarak shell açar
docker exec -it ocs-demo su - kni    # tekrar bağlanmak için (lab-sno / fatih kullanıcıları da var)
demo/run.sh rm                       # demo'yu kaldırır
```

- `kni`: paylaşılan installer kullanıcısı, fzf seçici
- `lab-sno`: cluster adlı kullanıcı; kendi kubeconfig'ini görür, `kni` bu cluster'ı göremez (`✗ no kc`)
- `fatih`: yerleşik (fzf'siz) menü
- `hub` cluster'ı bilerek kapalı gösterilir. `dev-01` login modundadır ve herhangi bir kullanıcı adı/parola kabul eder.

## Ek öneriler

1. **`kni` ile doğrudan SSH yapılıyorsa kişiyi taşıyın.** `logname` bu durumda `kni` döner. İstemci tarafında
   `ssh -o SetEnv=OCS_OWNER=fatih kni@host` kullanın ve sunucuda `sshd_config` içine `AcceptEnv OCS_OWNER` ekleyin.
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
