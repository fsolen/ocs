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
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    docker rmi "$IMAGE" >/dev/null 2>&1 || true
    echo "removed $NAME"
    exit 0
fi

docker build -q -f demo/Dockerfile -t "$IMAGE" . >/dev/null
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" --hostname bastion01 "$IMAGE" >/dev/null

echo "container $NAME is running. Re-enter any time with:"
echo "  docker exec -it $NAME su - kni      (or lab-sno / fatih)"
echo
exec docker exec -it -e TERM="${TERM:-xterm-256color}" "$NAME" su - kni
