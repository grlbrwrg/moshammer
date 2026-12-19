# Moshammer App Review host: OpenSSH + mosh-server + zellij for Apple's reviewers.
# Unlike docker/Dockerfile, nothing secret is in this image: host keys are made when the
# image is built, and the password is read at start from a file that is not in the repo.
# See docker/review/README.md.

ARG DEBIAN_IMAGE=docker.io/library/debian:trixie-slim

# Stage 1: the pinned zellij release binary, as in docker/Dockerfile.
FROM ${DEBIAN_IMAGE} AS zellij

ARG ZELLIJ_VERSION=0.45.1
# sha256 of the release tarballs (computed from the v0.45.1 GitHub release assets)
ARG ZELLIJ_TGZ_SHA256_X86_64=40bcc2e03f5d5ae8e054e39f676081fe12ab70871506996ba595834c3718eefc
ARG ZELLIJ_TGZ_SHA256_AARCH64=05f0802afadd53f8db9514e7cae53c9ae8432fed1b35b8294aa816ee3044a16b
# sha256 of the extracted binary, as published upstream in zellij-<arch>-unknown-linux-musl.sha256sum
ARG ZELLIJ_BIN_SHA256_X86_64=d006c521dcb475a6005d741e9dd7c5758e5a23b28dd60a5c10cebfa4876319dd
ARG ZELLIJ_BIN_SHA256_AARCH64=2a2c0621e6f3b11ecbb05d66939a48000a2508604620aa20727a5fd61c49f451

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl; \
    rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    arch="$(uname -m)"; \
    case "$arch" in \
      x86_64)  tgz_sha="$ZELLIJ_TGZ_SHA256_X86_64";  bin_sha="$ZELLIJ_BIN_SHA256_X86_64" ;; \
      aarch64) tgz_sha="$ZELLIJ_TGZ_SHA256_AARCH64"; bin_sha="$ZELLIJ_BIN_SHA256_AARCH64" ;; \
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    url="https://github.com/zellij-org/zellij/releases/download/v${ZELLIJ_VERSION}/zellij-${arch}-unknown-linux-musl.tar.gz"; \
    curl -fsSL --retry 3 -o /tmp/zellij.tar.gz "$url"; \
    echo "${tgz_sha}  /tmp/zellij.tar.gz" | sha256sum -c -; \
    mkdir -p /out; \
    tar -xzf /tmp/zellij.tar.gz -C /out zellij; \
    echo "${bin_sha}  /out/zellij" | sha256sum -c -; \
    chmod 0755 /out/zellij

# Stage 2: the server.
FROM ${DEBIAN_IMAGE}

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends openssh-server mosh ncurses-term less procps tini; \
    rm -rf /var/lib/apt/lists/*; \
    rm -f /etc/ssh/ssh_host_*; \
    ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key; \
    ssh-keygen -q -t ecdsa -b 256 -N '' -f /etc/ssh/ssh_host_ecdsa_key; \
    mkdir -p /run/sshd; \
    printf 'LANG=C.UTF-8\n' > /etc/default/locale; \
    useradd --create-home --shell /bin/bash review

COPY --from=zellij /out/zellij /usr/local/bin/zellij
COPY mosh-server /usr/local/bin/mosh-server
COPY start.sh /usr/local/sbin/start.sh
COPY welcome.txt /home/review/README.txt
COPY sshd_config /etc/ssh/sshd_config.d/10-moshammer-review.conf
RUN set -eux; \
    chmod 0755 /usr/local/bin/mosh-server /usr/local/sbin/start.sh; \
    chown review:review /home/review/README.txt; \
    echo 'cat ~/README.txt' >> /home/review/.bashrc; \
    /usr/sbin/sshd -t

EXPOSE 22/tcp 60001-60010/udp
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/sbin/start.sh"]
