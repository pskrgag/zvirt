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

for file in "${appsDir}"/*.zig; do
    app=$(basename "$file" .zig)
    args=("$file")
    if [[ $app == gpu_queue ]]; then
        args=(--dep commands "-Mroot=$file" "-Mcommands=${scriptDir}/../src/vmm/device/zgpu/commands.zig")
    fi
    zig build-exe -fsingle-threaded "${args[@]}" -femit-bin="${overlayDir}/$app"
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
