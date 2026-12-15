FROM alpine:3.24

RUN apk add --no-cache \
    apk-tools-static \
    bash \
    binutils \
    coreutils \
    curl \
    dosfstools \
    e2fsprogs \
    e2fsprogs-extra \
    file \
    findutils \
    git \
    go \
    gptfdisk \
    sgdisk \
    gzip \
    kmod \
    make \
    python3 \
    rsync \
    sfdisk \
    squashfs-tools \
    tar \
    unzip \
    util-linux \
    xz \
    zstd
