#!/bin/bash
# Packs the converted cleanup model for the iPhone's download (#343): the files LocalCleanupModel.qwen25 lists, plus
# Qwen2.5's licence, as an Apple Archive the app extracts with the AppleArchive framework, then prints the size and
# SHA-256 the manifest (ios/Packages/V2TLocalCleanup/Sources/V2TLocalCleanup/LocalCleanupModel.swift) must carry.
#   ios/tools/local_cleanup/make_archive.sh <ANEMLL model folder> <output folder>
# The model folder is utils/phone_bench's conversion of Qwen2.5-0.5B-Instruct (ctx 768, batch 128, 2 chunks, LUT6;
# meta.yaml records the command). Only the entry type, path, mode and data are archived, so the archive does not
# depend on the files' owners, times or extended attributes, and the same folder always gives the same SHA-256.
set -euo pipefail
src=${1:?model folder}
out=${2:?output folder}
name=qwen25-0.5b-cleanup-ctx768
files=(qwen25_embeddings.mlmodelc qwen25_FFN_PF_lut6_chunk_01of02.mlmodelc qwen25_FFN_PF_lut6_chunk_02of02.mlmodelc
       qwen25_lm_head_lut6.mlmodelc tokenizer.json tokenizer_config.json config.json meta.yaml)
here=$(cd "$(dirname "$0")" && pwd)
stage=$(mktemp -d)
trap '/bin/rm -rf "$stage"' EXIT
mkdir -p "$stage/$name" "$out"
for f in "${files[@]}"; do cp -cR "$src/$f" "$stage/$name/"; done  # APFS clones: no extra space
cp "$here/LICENSE-Qwen2.5" "$stage/$name/LICENSE"
aa archive -d "$stage" -o "$out/$name.aar" -a lzfse -exclude-field uid,gid,flg,mtm,btm,ctm,xat,acl
cp "$here/LICENSE-Qwen2.5" "$out/LICENSE-Qwen2.5.txt"
echo "archive: $out/$name.aar"
echo "archiveBytes: $(stat -f %z "$out/$name.aar")"
echo "installedBytes: $(du -sk "$stage/$name" | cut -f1) KiB"
echo "sha256: $(shasum -a 256 "$out/$name.aar" | cut -d' ' -f1)"
