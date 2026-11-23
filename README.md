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
 prod-ist :myapp $ oc get pods
```

## Neden güvenli? (paylaşılan `kni` / cluster-adlı kullanıcılar)

| Sorun | ocs çözümü |
|---|---|
| Aynı Linux kullanıcısını (ör. `kni`) birden fazla kişi/terminal kullanıyor | `~/.kube/config`'e **hiç dokunmaz**. Her kabuk kendi `KUBECONFIG`'ine sahiptir. |
| Birinin `oc project x` yapması diğerini etkiler | `OCS_ISOLATE=1`: kubeconfig, kabuğa özel bir kopyaya alınır (`$XDG_RUNTIME_DIR/ocs/<pid>/`). Namespace değişikliği sadece o kabukta kalır, kabuk kapanınca silinir. |
| Cluster seçmeden yanlışlıkla `~/.kube/config`'teki cluster'a komut gitmesi | `OCS_GUARD=1`: cluster seçili değilse `KUBECONFIG=/dev/null`. `oc` hiçbir yere gitmez. |
| Prod'a yanlışlıkla geçmek | Prod cluster'lar kırmızı gösterilir, geçişte ve `ocs each` öncesinde onay sorulur. |
| `kni` altında kimin ne yaptığı belli değil | Her switch/login/run işlemi `~/.local/state/ocs/audit.log` dosyasına ve syslog'a (`logger -t ocs`) **gerçek kişi** bilgisiyle yazılır (`SUDO_USER` / `logname` / `OCS_OWNER`). |
| Token ile login'lerde kişilerin token'ları karışıyor | `login` modundaki cluster'larda token'lar kişi başına saklanır: `~/.local/state/ocs/kubeconfigs/<kişi>/<cluster>.kubeconfig` |

## Kurulum

```bash
# Sistem geneli (önerilir: tek merkezi cluster listesi, tüm kullanıcılar için)
sudo ./install.sh -s        # /usr/local/share/ocs, /etc/profile.d/ocs.sh, /etc/ocs/clusters.conf

# Sadece kendi kullanıcın için
./install.sh                # ~/.local/share/ocs, ~/.bashrc, ~/.config/ocs/clusters.conf

./install.sh -u [-s]        # kaldır (config dosyası korunur)
```

Ardından yeni bir terminal açın (veya `source /usr/local/share/ocs/ocs.sh`) ve `ocs edit` çalıştırın.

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
- **kubeconfig = `login`** (veya boş): `ocs login <cluster>` ile `oc login` yapılır, token kişiye özel dosyada saklanır.
- **env** rengi ve prod korumasını belirler: `prod*`, `prd*` ve `live` prod sayılır.

## Kullanım

```bash
ocs                      # interaktif seçici (yazarak filtrele, ↑↓, Enter, Esc)
ocs prod-ist             # doğrudan geçiş
ocs stage                # benzersiz önek/alt metin eşleşmesi yeterli; birden fazla eşleşirse menü açılır
ocs -                    # önceki cluster'a dön (namespace'i de hatırlar)
ocs ns                   # namespace seçici
ocs ns myapp             # doğrudan namespace
ocs ls                   # cluster listesi ve credential durumu
ocs status               # tüm cluster'ların paralel kontrolü: /readyz, oc whoami, OCP versiyonu
ocs current              # aktif cluster, kullanıcı, namespace, KUBECONFIG
ocs login dev-01         # login modundaki cluster'a oc login (ek argümanlar oc login'e gider)
ocs run prod-ist -- oc get nodes            # geçiş yapmadan tek komut çalıştır
ocs each -e prod -- oc get clusterversion   # birden fazla cluster'da komut çalıştır (-m 'glob', -y)
ocs shell stage-01       # cluster'a bağlı alt kabuk aç (exit ile geri dön)
ocs off                  # bu kabukta cluster seçimini kaldır
ocs edit [-s]            # kullanıcı (-s: sistem) config'ini düzenle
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
| `OCS_LOGIN_ARGS` | | `oc login` için ek argümanlar, ör. `--insecure-skip-tls-verify` |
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
   Böylece audit log'da kişi görünür ve login token'ları kişiye özel tutulur. Daha da iyisi: herkes kendi kullanıcısıyla
   girsin, installer kubeconfig'lerini bir grup (ör. `ocp-admins`, mod `0640`) ile paylaşın.
2. **Installer kubeconfig'leri (system:admin) acil durum anahtarıdır.** Günlük işler için OAuth/LDAP + `login` modu
   kullanın. Admin kubeconfig'leri sadece break-glass senaryolarında kullanın.
3. **fzf kurun** (`dnf install fzf`, EPEL). Bulanık arama ve canlı `/readyz` önizlemesi sağlar.
4. **tmux ile birlikte kullanın.** Her pane bağımsız bir kabuk olduğu için farklı pane'lerde farklı cluster'lar
   aynı anda açık kalabilir.
5. **Cluster listesini merkezi tutun.** `/etc/ocs/clusters.conf` dosyasını Ansible/AWX ile dağıtın. Yeni cluster
   eklendiğinde herkesin listesi aynı anda güncellenir.
6. **Hızlı alias'lar:** `alias k=oc`, `alias oprod='ocs prod-ist'` gibi.
