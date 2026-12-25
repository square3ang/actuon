#!/bin/sh
# Rebuilds what gpu.c embeds from the WGSL beside it. Needs naga and spirv-cross.
set -e
cd "$(dirname "$0")"
for f in *.wgsl; do
    name=${f%.wgsl}
    naga --keep-coordinate-space "$f" "$name.spv"
    spirv-cross "$name.spv" --hlsl --shader-model 50 --output "$name.hlsl"
    spirv-cross "$name.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$name.msl"
done
