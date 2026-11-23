#!/bin/sh
# Container entrypoint: fake DNS for the mock clusters, then serve the mock APIs.
for c in prod-ist prod-ank stage-01 test-01 dev-01 lab-sno; do
    echo "127.0.0.1 api.$c.demo" >>/etc/hosts
done
# nothing listens on 127.0.0.2 => hub looks down
echo "127.0.0.2 api.hub.demo" >>/etc/hosts
exec python3 /opt/mock-api.py
