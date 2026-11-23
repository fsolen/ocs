# Built from the local nginx alpine image because Docker Hub pulls are blocked by the corporate proxy.
ARG BASE_IMAGE=nginx:1.31.6-alpine
FROM ${BASE_IMAGE}

COPY . /src
RUN sh /src/demo/setup.sh && install -m 0755 /src/demo/entrypoint.sh /entrypoint.sh

WORKDIR /root
STOPSIGNAL SIGTERM
ENTRYPOINT ["/entrypoint.sh"]
