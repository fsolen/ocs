#!/bin/sh
# Build-time setup of the ocs demo image (runs as root).
set -eu

apk add -q --no-cache bash bash-completion curl fzf python3 less ncurses >/dev/null

install -m 0755 /src/demo/mock-oc /usr/bin/oc
install -m 0644 /src/demo/mock-api.py /opt/mock-api.py
install -d /etc/ocs
install -m 0644 /src/demo/clusters.conf /etc/ocs/clusters.conf
/src/install.sh -s >/dev/null
# shells source ocs from ~/.bashrc below; avoid double sourcing via profile.d
rm -f /etc/profile.d/ocs.sh

for u in kni lab-sno fatih; do adduser -D -s /bin/bash "$u"; done

mk_kc() { # file server user
    mkdir -p "$(dirname "$1")"
    printf '# mock kubeconfig\nserver: %s\nuser: %s\nnamespace: default\n' "$2" "$3" >"$1"
}
for c in prod-ist prod-ank stage-01 test-01 hub; do
    mk_kc "/home/kni/clusters/$c/auth/kubeconfig" "http://api.$c.demo:6443" system:admin
done
mk_kc /home/lab-sno/auth/kubeconfig http://api.lab-sno.demo:6443 system:admin

for u in kni lab-sno fatih; do
    h=/home/$u
    cat >"$h/.bash_profile" <<'EOF'
[ -f ~/.bashrc ] && . ~/.bashrc
EOF
    cat >"$h/.bashrc" <<'EOF'
PS1='\[\e[1;32m\]\u@\h\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]\$ '
[ -r /usr/share/bash-completion/bash_completion ] && . /usr/share/bash-completion/bash_completion
EOF
done
# fatih uses the built-in menu instead of fzf, to show both pickers
echo 'export OCS_FZF=0' >>/home/fatih/.bashrc

for u in kni lab-sno fatih; do
    cat >>"/home/$u/.bashrc" <<'EOF'
. /usr/local/share/ocs/ocs.sh
cat <<'MOTD'

  ⎈ ocs demo  —  mock OpenShift clusters (nothing real is touched)

    ocs                 pick a cluster (type to filter, arrows, enter, esc)
    ocs stage           direct switch (prefix match)      ocs -      previous cluster
    ocs ls / status     list / parallel health check       ocs ns     namespace picker
    ocs dev / ocs login dev        asks username + password (any), this terminal only
    ocs logout dev-01 / ocs logout -a                      ocs off    deselect
    ocs each -e prod -- oc get nodes                       ocs run test-01 -- oc get co
    oc get nodes / pods / co / clusterversion / projects   (mock oc)

    Users: kni (shared installer user, fzf picker) · lab-sno (cluster-named user)
           fatih (built-in picker)        switch with: su - <user>
MOTD
EOF
done

# lab-sno user overrides its cluster with a path only it can read
mkdir -p /home/lab-sno/.config/ocs
echo 'lab-sno | lab | http://api.lab-sno.demo:6443 | ~/auth/kubeconfig | SNO lab (my own cluster)' \
    >/home/lab-sno/.config/ocs/clusters.conf

for u in kni lab-sno fatih; do chown -R "$u:$u" "/home/$u"; chmod 700 "/home/$u"; done
# kni installer kubeconfigs readable by kni only; fatih is not in any shared group
