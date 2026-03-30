FROM alpine:3.19

ARG ETCD_VERSION=v3.5.12

# Install aws-cli v2 dependencies + curl
RUN apk add --no-cache \
    bash \
    curl \
    python3 \
    py3-pip \
    groff \
    less \
  && pip3 install --no-cache-dir awscli --break-system-packages

# Install etcdctl
RUN curl -sL "https://github.com/etcd-io/etcd/releases/download/${ETCD_VERSION}/etcd-${ETCD_VERSION}-linux-amd64.tar.gz" \
    | tar -xz --strip-components=1 -C /usr/local/bin etcd-${ETCD_VERSION}-linux-amd64/etcdctl

COPY etcd-backup.sh /scripts/etcd-backup.sh
RUN chmod +x /scripts/etcd-backup.sh

CMD ["/scripts/etcd-backup.sh"]
