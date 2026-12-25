#!/bin/bash

set -euo pipefail

buildScript="initrd.sh"
buildDir=`pwd`/build
scriptDir=`dirname "$(realpath $0)"`
moduleDir=${scriptDir}/build/zgpu_driver
appsDir=${scriptDir}/apps

mkdir -p "${scriptDir}/build"
overlayDir=$(mktemp -d "${scriptDir}/build/overlay.XXXXXXXX")
trap 'rm -r -- "$overlayDir"' EXIT

if [ $# -ne 0 ]; then
    cp $@ ${overlayDir}
fi

for file in ${appsDir}/*; do
    zig build-exe ${file} -fsingle-threaded -femit-bin=${overlayDir}/`basename $file .zig` -O ReleaseFast
done

if [[ ${BUILD_ZGPU_DRIVER:-1} != 0 ]]; then
    mkdir -p "${moduleDir}"
    make -C "${scriptDir}/../zgpu_driver" MO="${moduleDir}" -j10
    cp "${moduleDir}/zgpu.ko" "${overlayDir}/"
fi

docker run \
    --rm \
    -v${buildDir}:/build \
    -v${scriptDir}/container/:/container:ro \
    -v"${overlayDir}:/overlay:ro" \
    alpine:latest \
    /container/${buildScript}
