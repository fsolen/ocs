#!/usr/bin/env bash
#
# ocs mock demo
#   demo/run.sh          build image, start container "ocs-demo", open a shell as kni
#   demo/run.sh rm       remove the container and image
#
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

NAME=ocs-demo
IMAGE=ocs-demo:latest

if [[ ${1:-} == rm ]]; then
    docker rm -f "$NAME" "$NAME-b" >/dev/null 2>&1 || true
    docker network rm ocs-net >/dev/null 2>&1 || true
    docker rmi "$IMAGE" >/dev/null 2>&1 || true
    echo "removed $NAME"
    exit 0
fi

docker build -q -f demo/Dockerfile -t "$IMAGE" . >/dev/null
docker network inspect ocs-net >/dev/null 2>&1 || docker network create ocs-net >/dev/null
docker rm -f "$NAME" "$NAME-b" >/dev/null 2>&1 || true
# two bastions for `ocs sync`: bastion01 (this one) and bastion02
docker run -d --name "$NAME" --hostname bastion01 --network ocs-net --network-alias bastion01 "$IMAGE" >/dev/null
docker run -d --name "$NAME-b" --hostname bastion02 --network ocs-net --network-alias bastion02 "$IMAGE" >/dev/null

echo "containers $NAME (bastion01) and $NAME-b (bastion02) are running. Re-enter any time with:"
echo "  docker exec -it $NAME su - kni      (or lab-sno / fatih; $NAME-b for the second bastion)"
echo "  sync demo:  docker exec -it $NAME ocs sync setup bastion02   (and the reverse on $NAME-b)"
echo
exec docker exec -it -e TERM="${TERM:-xterm-256color}" "$NAME" su - kni
