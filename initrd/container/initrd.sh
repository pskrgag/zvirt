#!/bin/sh

set -eu

ROOT=/tmp/rootfs

apk add --no-cache cpio gzip

apk --root "$ROOT" \
    --initdb \
    --keys-dir /etc/apk/keys \
    --repositories-file /etc/apk/repositories \
    --no-cache \
    add busybox musl pciutils strace socat

mkdir -p "$ROOT"/dev "$ROOT"/proc "$ROOT"/sys "$ROOT"/tmp

cp /container/init "$ROOT/init"
chmod +x "$ROOT/init"

cd "$ROOT"
cp -a /overlay/. "$ROOT/"
find . -print0 | cpio --null -o -H newc | gzip > /build/initrd.img
