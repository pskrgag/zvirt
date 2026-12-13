#!/bin/bash

buildScript="initrd.sh"
buildDir=`pwd`/build
scriptDir=`dirname "$(realpath $0)"`
set -euo pipefail

mkdir -p ${scriptDir}/overlay

if [ $# -ne 0 ]; then
    cp $@ ${scriptDir}/overlay
fi

docker run \
    -it --rm \
    -v${buildDir}:/build \
    -v${scriptDir}/container/:/container:ro \
    -v${scriptDir}/overlay:/overlay:ro \
    alpine:latest \
    /container/${buildScript}

rm -r ${scriptDir}/overlay
