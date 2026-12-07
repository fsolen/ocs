#!/bin/sh
# Build-time setup of the ocs demo image (runs as root).
set -eu

apk add -q --no-cache bash bash-completion curl fzf python3 less ncurses git openssh-keygen coreutils \
    openssh rsync findutils acl gawk >/dev/null
# RHEL's awk is gawk (built-in names like RS/RT): test with the same
ln -sf /usr/bin/gawk /usr/local/bin/awk
# real ssh for ocs sync between the two demo bastions; /usr/bin/ssh becomes the node mock below
mv /usr/bin/ssh /usr/bin/ssh.real
ssh-keygen -A >/dev/null
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config
sed -i 's/^root:[^:]*:/root:*:/' /etc/shadow
# bootstrap root key shared by both demo bastions (stands in for the admin's own ssh access)
mkdir -p /root/.ssh && chmod 0700 /root/.ssh
ssh-keygen -q -t ed25519 -N '' -C bootstrap -f /root/.ssh/id_ed25519
cp /root/.ssh/id_ed25519.pub /root/.ssh/authorized_keys
printf 'Host *\n  StrictHostKeyChecking accept-new\n' >/root/.ssh/config

install -m 0755 /src/demo/mock-oc /usr/bin/oc
install -m 0755 /src/demo/mock-ssh /usr/bin/ssh
install -m 0644 /src/demo/mock-api.py /opt/mock-api.py
install -d -m 1777 /var/tmp/mockcluster /var/tmp/mocknodes
install -d /etc/ocs
install -m 0644 /src/demo/clusters.conf /etc/ocs/clusters.conf
/src/install.sh -s >/dev/null 2>&1
echo 'OCS_SYNC_SSH=/usr/bin/ssh.real' >/etc/ocs/sync.env
# shells source ocs from ~/.bashrc below; avoid double sourcing via profile.d
rm -f /etc/profile.d/ocs.sh

for u in kni lab-sno fatih; do adduser -D -s /bin/bash "$u"; done
# kni and fatih administer the clusters; lab-sno does not
addgroup kni ocp-admins
addgroup fatih ocp-admins

mk_kc() { # file server user
    mkdir -p "$(dirname "$1")"
    printf '# mock kubeconfig\nserver: %s\nuser: %s\nnamespace: default\ncertificate-authority-data: %s\n' \
        "$2" "$3" "$(printf demo-ca | base64)" >"$1"
}
for c in prod-ist prod-ank stage-01 test-01 hub; do
    mk_kc "/home/kni/clusters/$c/auth/kubeconfig" "http://api.$c.demo:6443" system:admin
done
mk_kc /home/lab-sno/auth/kubeconfig http://api.lab-sno.demo:6443 system:admin

# old-style kni IPI install dirs (what `ocs migrate` imports): shared ~/.ssh key, consumed install-config backup
mkdir -p /home/kni/.ssh
ssh-keygen -q -t rsa -b 2048 -N '' -C kni@bastion01 -f /home/kni/.ssh/id_rsa
for c in prod-ist prod-ank stage-01 test-01; do
    d=/home/kni/clusters/$c
    mkdir -p "$d/openshift"
    echo "kubeadmin-$c-pass" >"$d/auth/kubeadmin-password"
    cat >"$d/install-config.yaml.bak" <<EOF
apiVersion: v1
baseDomain: demo
metadata:
  name: $c
controlPlane:
  name: master
  replicas: 3
platform:
  baremetal:
    apiVIPs: [10.0.0.5]
    hosts:
    - name: master-0
      role: master
      bmc:
        address: redfish-virtualmedia://10.0.1.10/redfish/v1/Systems/1
        username: admin
        password: S3cr3t-bmc
pullSecret: '{"auths":{"cloud.openshift.com":{"auth":"ZmFrZTpwdWxs","email":"ops@example.com"}}}'
sshKey: '$(cat /home/kni/.ssh/id_rsa.pub)'
EOF
    printf '{"clusterName":"%s","infraID":"%s-x7k2p","baremetal":{"libvirtURI":"qemu:///system"}}\n' "$c" "$c" >"$d/metadata.json"
    echo '{"*installconfig.InstallConfig": {}}' >"$d/.openshift_install_state.json"
    echo 'level=info msg="Install complete!"' >"$d/.openshift_install.log"
    cat >"$d/openshift/99-master-chrony.yaml" <<'EOF'
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  name: 99-master-chrony
  labels:
    machineconfiguration.openshift.io/role: master
EOF
done

for u in kni lab-sno fatih; do
    h=/home/$u
    cat >"$h/.bash_profile" <<'EOF'
[ -f ~/.bashrc ] && . ~/.bashrc
EOF
    cat >"$h/.bashrc" <<'EOF'
PS1='\[\e[1;32m\]\u@\h\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]\$ '
[ -r /usr/share/bash-completion/bash_completion ] && . /usr/share/bash-completion/bash_completion
export OCS_MIRROR=http://mirror.demo:6443/pub/openshift-v4/clients/ocp
EOF
    printf '[user]\n\tname = %s\n\temail = %s@bastion01\n' "$u" "$u" >"$h/.gitconfig"
done
# fatih uses the built-in menu instead of fzf, to show both pickers
echo 'export OCS_FZF=0' >>/home/fatih/.bashrc

for u in kni lab-sno fatih; do
    cat >>"/home/$u/.bashrc" <<'EOF'
. /usr/local/share/ocs/ocs.sh
cat <<'MOTD'

  ⎈ ocs demo  —  mock OpenShift clusters (nothing real is touched)

    ocs / ocs -m prod   pick a cluster          ocs ls / status       list / health check
    ocs dev             login cluster (any user/pass)    ocs logout -a / ocs off
    cluster folders (/opt/openshift):  prod-ist, stage-01 migrated; prod-ank, test-01 not yet
      ocs prod-ist; ocs cd            ocs tools 4.18.3          (mock mirror; bin/ → PATH)
      ocs ssh / ocs ssh master-0      ocs apply                 ocs backup etcd
      ocs migrate test-01 ~/clusters/test-01 --ssh-key ~/.ssh/id_rsa [--apply]
      ocs init lab-new --method sno --version 4.19.1 && ocs prepare lab-new
      git -C /opt/openshift log --stat

    Users: kni (fzf picker, ocp-admins) · fatih (built-in picker, ocp-admins)
           lab-sno (cluster-named user, not in ocp-admins)      switch: su - <user>
MOTD
EOF
done

# lab-sno user overrides its cluster with a path only it can read
mkdir -p /home/lab-sno/.config/ocs
echo 'lab-sno | ank | lab | http://api.lab-sno.demo:6443 | ~/auth/kubeconfig | SNO lab (my own cluster) |' \
    >/home/lab-sno/.config/ocs/clusters.conf

for u in kni lab-sno fatih; do chown -R "$u:$u" "/home/$u"; chmod 700 "/home/$u"; done

# import two clusters into /opt/openshift as kni, with day-2 manifests, and commit
# shellcheck disable=SC2016
su - kni -c '
set -e
/usr/local/bin/ocs migrate prod-ist ~/clusters/prod-ist --ssh-key ~/.ssh/id_rsa --version 4.18.3 --apply
/usr/local/bin/ocs migrate stage-01 ~/clusters/stage-01 --ssh-key ~/.ssh/id_rsa --apply
d=/opt/openshift/prod-ist/manifests
cat >"$d/mcp/infra.yaml" <<EOF
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfigPool
metadata:
  name: infra
spec:
  machineConfigSelector:
    matchExpressions:
    - {key: machineconfiguration.openshift.io/role, operator: In, values: [worker, infra]}
  nodeSelector:
    matchLabels:
      node-role.kubernetes.io/infra: ""
EOF
cat >"$d/operators/cluster-logging-ns.yaml" <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-logging
EOF
cd /opt/openshift && git add -A prod-ist stage-01 .gitignore && git commit -qm "import prod-ist, stage-01" && echo committed
' >/tmp/demo-migrate.log 2>&1 || { cat /tmp/demo-migrate.log >&2; echo "demo migration failed" >&2; exit 1; }
