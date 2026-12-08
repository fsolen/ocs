# ocs — OpenShift Cluster Supertool

A colorful TUI cluster picker for managing multiple OpenShift clusters **independently of each other**
from a single Linux server. Pure bash (≥ 4), no extra dependencies;
uses `fzf` if installed (with a live API preview), otherwise opens its own arrow-key menu.

```
 ⎈ clusters  4/4
 ❯ sta▏

 ▶  STAGE  stage-01  api.stage-01.example.com:6443  Staging
    PROD   prod-ist  api.prod-ist.example.com:6443  Production Istanbul
```

The prompt has two lines: the cluster badge (prod = red, stage = dark teal, test = green, dev = cyan, lab = blue),
the logged-in user:namespace, the current directory and the date/time; the command is typed on the second line:

```
┌─ prod-ist  fatih.solen:myapp  /opt/openshift/prod-ist  2026-12-02 11:17:38
└─ $ oc get pods
```

If the terminal locale is not UTF-8, the frame is not drawn and the second line becomes `> $`.

When no cluster is selected, the first line shows only the directory and time. `OCS_PROMPT=0` restores the original prompt.

## Why is it safe? (shared `kni` / cluster-named users)

| Problem | ocs solution |
|---|---|
| Several people/terminals use the same Linux user (e.g. `kni`) | **Never touches** `~/.kube/config`. Each shell has its own `KUBECONFIG`. |
| One person's `oc project x` affects the others | `OCS_ISOLATE=1`: the kubeconfig is copied to a shell-private location (`$XDG_RUNTIME_DIR/ocs/<pid>/`). Namespace changes stay in that shell only and are deleted when the shell exits. |
| Commands accidentally going to the cluster in `~/.kube/config` when no cluster is selected | `OCS_GUARD=1`: if no cluster is selected, `KUBECONFIG=/dev/null`. `oc` goes nowhere. |
| Accidentally switching to prod | Prod clusters are shown in red; confirmation is asked when switching and before `ocs each`. |
| Unclear who did what under `kni` | Every switch/login/run is written to `~/.local/state/ocs/audit.log` and to syslog (`logger -t ocs`) with the **real person** (`SUDO_USER` / `logname` / `OCS_OWNER`). |
| Logins of people connecting as the same Linux user get mixed up | `ocs login` credentials are private to the **terminal session** (`$XDG_RUNTIME_DIR/ocs/<session>/creds/`). Every SSH connection, tmux pane or `su -` is a new session; `ocs shell` subshells see the logins of their own session. When the session ends, tokens are revoked on the server (`oc logout`) and deleted. |

## Installation

```bash
# System-wide (recommended: a single central cluster list for all users)
sudo ./install.sh -s        # /usr/local/share/ocs, /etc/profile.d/ocs.sh, /etc/ocs/clusters.conf,
                            # /opt/openshift (ocp-admins group, git), etcd backup timer

# Only for your own user
./install.sh                # ~/.local/share/ocs, ~/.bashrc, ~/.config/ocs/clusters.conf

./install.sh -u [-s]        # uninstall (config file is kept)
```

Then open a new terminal (or `source /usr/local/share/ocs/ocs.sh`) and run `ocs edit`.
The person running the installer (the `sudo` user) is automatically added to the `ocp-admins` group. For other people:

- If `/opt/openshift` does not exist or the person is not in the group, commands that need the directory (`ocs init`, `migrate`, `tools`)
  offer to fix this with sudo: they create the directory, add the person to the group and activate the group
  immediately in the same shell with `newgrp`. The shell restarts, but the cluster selection and logins are kept.
- `ocs join`: add yourself to the group and activate the group in this shell.
- `sudo ocs root-setup [user]`: create/repair `/opt/openshift` (group, permissions, git) and add the user to the group.

### Updating

After `git pull`, run the same command again (`sudo ./install.sh -s` or `./install.sh`). The installer
reinstalls and repairs everything except the config files (`/etc/ocs/clusters.conf`, `~/.config/ocs/clusters.conf`):

- the library, the `ocs` command (symlink) and the shell hook (as a single line) are rewritten,
- the bash version is checked (≥ 4),
- on a system install, users' old `~/.local/share/ocs` copies are redirected to the system library
  (otherwise `~/.bashrc` loads the old copy and `ocs` behaves like the old version),
- the persistent token directory of old versions (`~/.local/state/ocs/kubeconfigs`) is deleted.

Open shells (v0.1.0+) notice that the file has changed and reload themselves on the next `ocs` command
(`✓ ocs updated: vX → vY`). Shells with an older version loaded need a one-time `source /usr/local/share/ocs/ocs.sh`
(or `ocs reload`). `ocs version` shows which file is in use.

## Cluster definitions

`/etc/ocs/clusters.conf` is read first, then `~/.config/ocs/clusters.conf`. The user file overrides a definition with the same name.

```
# name   | site | env   | api                                   | kubeconfig                                  | description              | backup
prod-ist | ist  | prod  | https://api.prod-ist.example.com:6443 |                                             | Production Istanbul      | 01:30
stage-01 | ist  | stage | https://api.stage-01.example.com:6443 | /home/kni/clusters/stage-01/auth/kubeconfig | Staging                  | 02:15
lab-sno  | ank  | lab   | https://api.lab-sno.example.com:6443  | ~/auth/kubeconfig                           | SNO lab (lab-sno user)   |
dev-01   | ank  | dev   | https://api.dev-01.example.com:6443   | login                                       | Login via OAuth/LDAP     |
```

Column order: `name | site | env | api | kubeconfig | description | backup`. Optional columns
may be left empty, but all `|` separators must be written. The output of `ocs`, `ocs ls` and `ocs status` is shown in this order too
(NAME, SITE, ENV, API HOST, status columns, DESCRIPTION, BACKUP).

- **name**: unique name, used with `ocs <name>`. Search and matching are done on the **cluster name** only; the description field is not searched.
- **site** (optional): the cluster's location. `ocs -s`, `ls/status/each/login -s` and the backup timer filter by it.
- **env**: determines the color and prod protection. `prod*`, `prd*` and `live` count as prod.
- **api**: `https://api.<cluster>.<domain>:6443`
- **kubeconfig**:
  - **empty**: if the cluster directory exists, `/opt/openshift/<name>/auth/kubeconfig` is used; otherwise it behaves like `login`.
  - **file path**: a static kubeconfig (e.g. the installer's `auth/kubeconfig` file). `~` is supported.
  - **`login`**: no static credentials. When switching to this cluster, you are asked directly for a username, then a password.
- **description**: free text.
- **backup** (optional, HH:MM): daily etcd backup time. If empty, no automatic backup is taken.

Notes:

- The OAuth address is not written in the config. For the `ocs status` 443 check and the warning before `ocs login`, ocs uses,
  like `oc login`, the `issuer` address from the API's `/.well-known/oauth-authorization-server` response (a custom OAuth route / different apps
  domain is detected correctly too). The address is stored per user in `~/.local/state/ocs/oauth/<cluster>`; if OAuth
  is unreachable, this record is deleted and queried again on the next check. If the API is unreachable, the address is
  derived as `api.<cluster>.<domain>` → `https://oauth-openshift.apps.<cluster>.<domain>`.

- `ocs login` only works on clusters defined as `login`; clusters with a static kubeconfig use that file.
- For bulk login (`--all`, `-e`, `-s`, `-m`) the username and password are asked once. The password is passed to `oc login` via standard input
  (not visible in `ps` output, not logged). Clusters whose OAuth (443) is unreachable are skipped without trying; a summary is shown at the end.
- Lines in an older column order (e.g. `name | env | api | kubeconfig | description ...` or the 8-column layout with an `oauth` column) are still read,
  with a warning; the `oauth` value is ignored. `install.sh` converts such files automatically to the current order (idempotent: only when
  something changes, keeping a `clusters.conf.bak-<timestamp>` copy). The system install converts `/etc/ocs/clusters.conf` and every user's
  `~/.config/ocs/clusters.conf`; a user install converts `~/.config/ocs/clusters.conf`. `/etc/ocs/clusters.conf` is synced between the
  bastions, so install the same ocs version on both before converting.

## Usage

```bash
ocs                      # interactive picker: with ready status, user and version (type to filter, ↑↓, Enter, Esc)
ocs prod-ist             # switch directly
ocs stage                # a unique prefix/substring match is enough; if several match, a menu opens
ocs -m prod              # only clusters whose name matches the regex (like grep -iE); switches directly on a single match
ocs -s ist [-e prod]     # clusters of a site (and environment); -s/-e/-m also exist for ls, status, each, login and backup
ocs -                    # go back to the previous cluster (also remembers the namespace)
ocs ns                   # namespace picker
ocs ns myapp             # namespace directly
ocs ls [-m regex]        # cluster list and credential status
ocs status [-m regex]    # parallel check of all clusters: API (6443 /readyz), OAuth (443 /healthz), oc whoami, version
ocs history [-n N] [-c cluster] [-g text] [-v]   # timestamped command history (table; -v: person, Linux account, session)
ocs current              # active cluster, user, namespace, KUBECONFIG
ocs select stage         # long form of switching (alias: use)
ocs login dev-01         # asks for username and password (no certificate prompt); this terminal only
ocs login                # log in to the active cluster (or the one chosen in the picker)
ocs login --all          # log in to all login-type clusters with a single username/password
ocs login -e dev         # only those in the dev environment      ocs login -m '^(dev|test)'   # those whose name matches the regex
ocs logout dev-01        # revokes the token on the server and deletes it (ocs logout -a: all logins in this session)
ocs run prod-ist -- oc get nodes            # run a single command without switching
ocs each -e prod -- oc get clusterversion   # run a command on multiple clusters (-m regex, -y)
ocs shell stage-01       # open a subshell bound to the cluster (return with exit)
ocs off                  # clear the cluster selection in this shell
ocs edit [-s]            # edit the user (-s: system) config
ocs version / reload     # installed version and file path / reload ocs into this shell (bash is not restarted)
ocs <command> --help     # detailed usage of a command
```

Tab completion works for commands and cluster names. If `ocs.sh` is executed directly
(e.g. `/usr/local/bin/ocs stage-01`, without sourcing), switching opens a subshell bound to that cluster.

## Cluster directories (`/opt/openshift`)

Everything used for installation lives in a single directory per cluster, shared with the `ocp-admins` group (directories `2770`,
files `g+rw`). The root directory is a git repo; only `install/` and `manifests/` are versioned.

```
/opt/openshift/
├── .git/  .gitignore            pre-commit: blocks commits containing a pull secret / password / private key
├── tools/4.18.3/                oc, kubectl, openshift-install, openshift-baremetal-install
└── prod-ist/
    ├── install/                 [git] install-config.yaml (with {{PULL_SECRET}}, {{BMC_PASSWORD}} placeholders),
    │                                  agent-config.yaml, openshift/ (manifests added to the install), method, version
    ├── secrets/                 pull-secret.json, values.env ({{KEY}} values), install-config.rendered.yaml
    ├── workdir/                 openshift-install --dir (state, ignition, log)
    ├── auth/                    kubeconfig, kubeadmin-password
    ├── ssh/                     id_ed25519 / id_rsa (core@node), known_hosts
    ├── manifests/               [git] day-2: mcp/ mc/ operators/ network/ → ocs apply
    ├── bin -> ../tools/4.18.3   prepended to PATH when switching to this cluster
    └── backup/etcd/<date>/      (if OCS_BACKUP_ROOT is not set)
```

| Command | What it does |
|---|---|
| `ocs init <name> --method ipi\|upi\|assisted\|sno --version 4.18.3 [--env prod --domain example.com]` | Directory skeleton, node ssh key (ed25519), `install-config.yaml` / `agent-config.yaml` template for the method; suggests the `clusters.conf` line |
| `ocs init <name> --dirs-only` (`-d`) | Only creates the directory structure: no key, template or git operations. In an existing directory it adds missing subdirectories without touching files |
| `ocs prepare [name] [--force]` | Renders the `install/` templates with the `secrets/` values into `workdir/` and shows the next openshift-install step. Stops if an installed `workdir/` exists (`--force` moves the old one to `workdir.<date>`) |
| `ocs prepare [name] --manifests` | After `create manifests`, copies the `install/openshift/*` files into `workdir/openshift/` |
| `ocs tools [version] [--baremetal [name]] [--use name]` | Downloads `oc` + `openshift-install` from mirror.openshift.com; `--baremetal` extracts `openshift-baremetal-install` from the release image (with the cluster's pull secret); `--use` points the cluster's `bin/` link to this version. Without arguments: installed versions and the clusters using them |
| `ocs cd [name] [subdir]` / `ocs dir [name]` | Changes to the cluster directory / prints its path |
| `ocs ssh [node] [command]` | `core@<InternalIP>` with the active cluster's key. The node name can be full/partial (`master-0`); if omitted, a picker with role and status opens. The key is used from a session-private `0600` copy (OpenSSH rejects group-readable keys) |
| `ocs apply [-y] [path...]` | Shows `oc diff` for `manifests/` (or the given subpath), asks for confirmation, runs `oc apply`. On prod the cluster name must be typed; warns about reboots for MachineConfig/MCP changes |
| `ocs backup etcd [name\|--all] [--keep N] [--with-current-user]` | Runs `cluster-backup.sh` on a Ready control-plane node, pulls the result via ssh to `<backup root>/<name>/etcd/<date>/`, keeps the last N (default 30) |
| `ocs migrate <name> <old-dir> [--ssh-key f] [--version v] [--apply\|--link]` | Recognizes an old install directory (auth/, install-config*, metadata.json, state, *.ign, openshift/, ssh keys) and shows the plan first. `--apply` copies; `--link` additionally renames the old directory to `<dir>.pre-ocs-<date>` and puts a symlink in its place. Pull secret and BMC passwords are separated into `secrets/` |
| `ocs fix-perms [name\|--all]` | Group/permission repair (`sudo` for files owned by others) |
| `ocs join` / `sudo ocs root-setup [user]` | Join the group (sudo, active immediately via `newgrp`) / create-repair the root directory and add the user to the group |

**etcd backups (per site):** the `site` and `backup` (HH:MM) columns in `clusters.conf` define each cluster's
location and daily backup time; if `backup` is empty, that cluster is not backed up automatically. Each bastion only
installs the timer for its own site:

```bash
ocs backup etcd set-timer -s ist      # this bastion: clusters in site ist (checks every 10 min, --tick)
ocs backup etcd status [-s ist]       # per cluster: time, last backup, kept/retention (e.g. 5/30), today's status
ocs backup etcd -s ist [-e prod]      # manual: all matching clusters, one after another
ocs backup etcd prod-ist              # manual: single cluster      (shortcuts: ocs etcd backup ..., ocs etcdbackup ...)
ocs backup etcd prod-ist --with-current-user   # manual: with this shell's login instead of auth/kubeconfig
ocs backup etcd unset-timer
```

- On each tick the timer runs `ocs backup etcd --due -s <site>`: clusters whose time has passed and that have no backup since that time
  are backed up one after another (not simultaneously). A backup missed while the bastion was down is taken when it comes back up
  (also yesterday's, before today's time has come); a failed backup is retried on later ticks (at most `OCS_BACKUP_RETRIES=3` per day).
- Only a complete backup counts: a folder with a non-empty `snapshot_*.db` and `static_kuberesources_*.tar.gz` (a folder
  still being copied, e.g. by `ocs sync`, does not). The copy from the node fails when either side of the transfer fails.
- One backup per cluster at a time: timer and manual runs take a lock (`flock` on `<backup folder>/.ocs-backup.lock`,
  not synced); a second run for the same cluster is skipped with a warning.
- The snapshot itself is taken over ssh with the cluster's `ssh/` key. Credentials are only needed to find a Ready
  control-plane node, in this order:
  1. `auth/kubeadmin-password` (or `auth/kubeadmin`): `oc login -u kubeadmin` into a temporary kubeconfig (password on
     stdin, never on the command line or in a log); the token is revoked (`oc logout`) right after the lookup.
  2. `auth/kubeconfig` when there is no kubeadmin password file, or when the kubeadmin login fails (e.g. the kubeadmin
     user was removed): a warning is printed and the backup continues with the kubeconfig.
- TLS: the lookup verifies the API certificate (the kubeadmin login uses the CA in `auth/kubeconfig`). Only when that
  fails with a certificate error (x509, e.g. a custom API certificate, or no kubeconfig to take the CA from) is it
  retried once without verification, on temporary files. The run prints a warning (journal of the timer) and the
  audit log gets `tls=insecure` (and `as=kubeadmin` when kubeadmin was used). Other errors (unauthorized,
  unreachable API) are shown as returned by `oc`.
- `--with-current-user` (manual runs only, not with `--due`): the node is looked up with the credentials of this shell
  instead of kubeadmin / `auth/kubeconfig` — the active cluster's KUBECONFIG, or this terminal session's `ocs login` for other clusters. Useful when
  `auth/kubeconfig` is missing or expired. The user must be allowed to list nodes (e.g. `cluster-reader`); the user
  name is shown and written to the audit log (~/.local/state/ocs/audit.log, syslog tag ocs). Clusters without a session login fail with a hint to `ocs login`.
- `/etc/ocs/backup.env` (not synced): `OCS_BACKUP_ROOT` (e.g. NFS, `<root>/<cluster>/etcd/<date>`),
  `OCS_BACKUP_KEEP=30`, `OCS_BACKUP_RETRIES=3`. Manual runs read this file too.
- The daily timer installed by old versions, which backed up all clusters, is removed by `install.sh -s`.

**Migrating existing installations (kni IPI):**

```bash
ocs migrate prod-ist /home/kni/clusterconfigs-prod-ist --ssh-key /home/kni/.ssh/id_rsa --version 4.18.3   # plan
ocs migrate prod-ist /home/kni/clusterconfigs-prod-ist --ssh-key /home/kni/.ssh/id_rsa --version 4.18.3 --apply
sudo ocs edit -s                       # clear the kubeconfig column in the prod-ist line
git -C /opt/openshift commit -m "import prod-ist"
```

## Sync between bastions (`ocs sync`)

`/opt/openshift` and `/etc/ocs` are synced bidirectionally between two bastions in two locations (as root, rsync + ssh).

```bash
sudo ocs sync setup bastion02 --interval 60   # on bastion01 (key, authorization on the peer, timer)
sudo ocs sync setup bastion01 --interval 60   # on bastion02
sudo ocs sync --dry-run                       # show what would be done
sudo ocs sync                                 # run manually (the timer calls this too)
sudo ocs sync interval 15                     # change the timer interval (minutes, 1-1440)
sudo ocs sync status | conflicts              # last run, log / conflicts and trash copies
```

On every run (with a lock taken on both sides):

| Situation | Result |
|---|---|
| Changed / added / deleted on one side only | Transferred to the other side (including deletions) |
| Changed differently on both sides (conflict) | **The newer mtime wins**; the loser is moved to `/var/lib/ocs/sync/conflicts/<date>/` |
| Changed on both sides to the same size and mtime second | Contents are compared (sha256); different contents are a conflict as above |
| Deleted on one side, changed on the other | The change wins |
| First run | Merge; the newer wins; nothing is deleted |

- Only changed files are transferred (rsync delta). Permissions, owner, group, ACLs, xattrs, hard links and mtime are preserved
  (`-aHAX`). Files are written under a temporary name and then moved into place, so no partial files are created.
- Changes are detected by type, size, mtime, mode, owner, group, SELinux label and ACL entries, so a `chmod`, `chown`,
  `setfacl` or `chcon` alone is synced too. Labels / ACLs are only compared when both bastions can report them
  (SELinux enabled, `getfacl` installed). Not detected on their own: changes of other xattrs and of hard-link
  relationships (they are carried along with the next content change of the file).
- Right before each transfer the destination files are checked again: a file edited on the destination after the
  scan is not overwritten; it is handled by the next run.
- Deleted files are moved on the other side to `/var/lib/ocs/sync/trash/<date>/` (14 days).
- Files written in the last 15 seconds are left for the next run.
- An interrupted run does not update the shared state (baseline); the next run continues where it left off.
- Safeguards → the run is not performed (use `--force` if intentional):
  - clock skew > 5 s (chrony);
  - a missing directory, or a tree (`/opt/openshift`, `/etc/ocs`) that had files but is empty on one side
    (e.g. an unmounted file system);
  - deletion of more than 25% of a tree on one side (more than 20 paths), or of an entire cluster directory;
  - moving replaced / deleted files aside (`conflicts/`, `trash/`) fails, e.g. a full disk: nothing is transferred.
- Both sides are locked during a run. A lock of a running process is never taken over; a lock of the other bastion is a
  lease renewed every 5 minutes and is considered stale after 30 minutes without renewal. If the peer is busy, that
  run is skipped.
- Sync protocol 3 (ocs ≥ 0.5.3): update both bastions together; a bastion with another protocol is refused.
- The sync key is restricted on the peer with `command="ocs sync-agent"`: only scanning, locking and rsync are possible.
  In sshd, `PermitRootLogin prohibit-password` (or `forced-commands-only`) for root is sufficient.
  If ssh as root is not possible, setup prints the line to add to `/root/.ssh/authorized_keys` on the peer.
- User and group names (`ocp-admins`, people) must be the same on both servers. Ownership is mapped by name.
- Not synced (local to each bastion): `/opt/openshift/.git` (each bastion's own git history),
  `/etc/ocs/backup.env` (different NFS path per location) and `/etc/ocs/sync.env` (peer name, interval).
  The committed files themselves (`install/`, `manifests/`) are synced; on each bastion `git status`
  shows the changes coming from the other bastion.
- etcd backups (`backup/`) are synced too. If the backup timer is enabled on both bastions, the same cluster is backed up twice.

## Settings (environment variables)

Set before `ocs.sh` is sourced (e.g. in `~/.bashrc`):

| Variable | Default | Description |
|---|---|---|
| `OCS_ISOLATE` | `1` | Use a shell-private copy of the kubeconfig |
| `OCS_GUARD` | `1` | `KUBECONFIG=/dev/null` when no cluster is selected |
| `OCS_CONFIRM_PROD` | `1` | Ask for confirmation for prod |
| `OCS_VERIFY` | `1` | Verify with `oc whoami` after switching |
| `OCS_PROMPT` | `1` | Add a cluster:namespace badge to PS1 |
| `OCS_AUTO_RESTORE` | `0` | Restore the last used cluster in a new shell (still asks for confirmation for prod) |
| `OCS_AUDIT` | `1` | Audit log and syslog records |
| `OCS_FZF` | `auto` | Set to `0` to disable fzf |
| `OCS_TIMEOUT` | `3` | Timeout in seconds for API checks |
| `OCS_PICK_STATUS` | `1` | In the picker, readiness, logged-in user and version for each cluster (parallel check) |
| `OCS_PICK_TIMEOUT` | `2` | Timeout for the picker check (s) |
| `OCS_LOGIN_INSECURE` | `1` | `oc login --insecure-skip-tls-verify`: no certificate prompt |
| `OCS_LOGIN_USER` | | Default value for the username prompt (accepted with Enter) |
| `OCS_LOGOUT_ON_EXIT` | `1` | Revoke login tokens on the server when the session ends |
| `OCS_PROMPT_USER` | `1` | Show the logged-in user in the prompt badge |
| `OCS_LOGIN_ARGS` | | Extra arguments for `oc login` |
| `OCS_OWNER` | | Identifies the real person on shared users (see below) |
| `OCS_HISTORY` | `1` | Write `ocs` commands and all commands run while a cluster is selected to `~/.local/state/ocs/history.log` (time, cluster, namespace, OCP user, result, duration, person, Linux account, session) |
| `OCS_HISTORY_SYSLOG` | `1` | Also send history lines to syslog (`logger -t ocs-history`). Credentials in commands (`--token`, `--password`, `-p` of login commands, Bearer / `sha256~` tokens, `*PASSWORD*=` / `*TOKEN*=` / `*SECRET*=` values) are masked as `***` in history, syslog and audit |
| `OCS_HISTORY_MAX_MB` | `20` | Above this size `history.log` → `history.log.1` |
| `OCS_ROOT` | `/opt/openshift` | Root of the cluster directories |
| `OCS_GROUP` | `ocp-admins` | Group sharing the directories |
| `OCS_PATH_TOOLS` | `1` | Prepend `<dir>/bin` to PATH when switching to a cluster |
| `OCS_MIRROR` | `https://mirror.openshift.com/pub/openshift-v4/clients/ocp` | Download URL for `ocs tools` |
| `OCS_RELEASE_IMAGE` | `quay.io/openshift-release-dev/ocp-release` | Release image for `--baremetal` |
| `OCS_BACKUP_ROOT` | | etcd backup root (empty: `<dir>/backup`) |
| `OCS_BACKUP_KEEP` | `30` | etcd backups kept per cluster |
| `OCS_SYNC_SETTLE` / `OCS_SYNC_MAX_SKEW` / `OCS_SYNC_MAX_DELETE` / `OCS_SYNC_KEEP_DAYS` | `15` / `5` / `25` / `14` | sync: settle time (s), clock skew (s), deletion threshold (%), conflicts/trash retention (days) |
| `OCS_SYSTEM_CONFIG` / `OCS_USER_CONFIG` | `/etc/ocs/clusters.conf` / `~/.config/ocs/clusters.conf` | Paths of the config files |

## Mock demo (Docker)

To try it without touching a real cluster, the [demo/](demo/) directory contains an environment with fake APIs and a fake `oc` command:

```bash
demo/run.sh                          # builds the image, starts the ocs-demo container, opens a shell as kni
docker exec -it ocs-demo su - kni    # to reconnect (lab-sno / fatih users also exist)
demo/run.sh rm                       # removes the demo
```

- `kni`: shared installer user, fzf picker, member of `ocp-admins`
- `fatih`: built-in (non-fzf) menu, member of `ocp-admins`
- `lab-sno`: cluster-named user, not a member of `ocp-admins` (cannot access `/opt/openshift`)
- `prod-ist` and `stage-01` are ready in `/opt/openshift` (migrated, in git). `prod-ank` and `test-01` use the old
  layout (`~kni/clusters/`) for trying `ocs migrate`. `ocs tools` downloads from a fake mirror; `ocs ssh`
  and `ocs backup etcd` go to fake nodes.
- Second bastion: `ocs-demo-b` (`bastion02`). To try sync: `docker exec -it ocs-demo ocs sync setup bastion02` and `docker exec -it ocs-demo-b ocs sync setup bastion01`, then make changes on both sides and run `ocs sync`.
- The `hub` cluster is intentionally shown as down. `dev-01` is in login mode and accepts any username/password.

## Additional recommendations

1. **If people SSH directly as `kni`, carry the person along.** In that case `logname` returns `kni`. On the client side use
   `ssh -o SetEnv=OCS_OWNER=fatih.solen kni@host` and add `AcceptEnv OCS_OWNER` to `sshd_config` on the server.
   This way the person shows up in the audit log. Even better: have everyone log in with their own user
   and share the installer kubeconfigs via a group (e.g. `ocp-admins`, mode `0640`).
2. **Installer kubeconfigs (system:admin) are emergency keys.** Use OAuth/LDAP + `login` mode for daily work.
   Use admin kubeconfigs only in break-glass scenarios.
3. **Install fzf** (`dnf install fzf`, EPEL). It provides fuzzy search and a live `/readyz` preview.
4. **Use it with tmux.** Since each pane is an independent shell, different clusters can be open
   in different panes at the same time.
5. **Keep the cluster list central.** Distribute `/etc/ocs/clusters.conf` with Ansible/AWX. When a new cluster
   is added, everyone's list is updated at the same time.
6. **Quick aliases:** e.g. `alias k=oc`, `alias oprod='ocs prod-ist'`.
