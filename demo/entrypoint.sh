#!/bin/sh
# Container entrypoint: fake DNS for the mock clusters and mirror, then serve the mock APIs.
for c in prod-ist prod-ank stage-01 test-01 dev-01 dev-02 stage-02 lab-sno lab-new; do
    echo "127.0.0.1 api.$c.demo" >>/etc/hosts
done
echo "127.0.0.1 mirror.demo" >>/etc/hosts
for c in prod-ist prod-ank test-01 dev-01 dev-02 lab-sno lab-new; do
    echo "127.0.0.1 oauth-openshift.apps.$c.demo" >>/etc/hosts
done
# nothing listens on 127.0.0.2 => hub (API + OAuth) and stage-01 OAuth look down
echo "127.0.0.2 oauth-openshift.apps.stage-01.demo oauth-openshift.apps.stage-02.demo oauth-openshift.apps.hub.demo" >>/etc/hosts
echo "127.0.0.2 api.hub.demo" >>/etc/hosts
/usr/sbin/sshd
exec python3 /opt/mock-api.py
