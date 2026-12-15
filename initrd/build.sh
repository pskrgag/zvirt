#!/bin/bash

set -euo pipefail

buildScript="initrd.sh"
buildDir=`pwd`/build
scriptDir=`dirname "$(realpath $0)"`
overlayDir=${scriptDir}/overlay
appsDir=${scriptDir}/apps

mkdir -p ${overlayDir}

if [ $# -ne 0 ]; then
    cp $@ ${overlayDir}
fi

for file in ${appsDir}/*; do
    zig build-exe ${file} -fsingle-threaded -femit-bin=${overlayDir}/`basename $file .zig` -O ReleaseFast
done

docker run \
    -it --rm \
    -v${buildDir}:/build \
    -v${scriptDir}/container/:/container:ro \
    -v${scriptDir}/overlay:/overlay:ro \
    alpine:latest \
    /container/${buildScript}

# rm -r ${scriptDir}/overlay
