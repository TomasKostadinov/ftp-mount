#!/bin/sh
set -eu
# Disposable fixtures inside the development container's tmpfs only.
fixture_root=/srv/sftp/data/stress
mkdir -p "$fixture_root/flat" "$fixture_root/wide" "$fixture_root/deep"
i=0
while [ "$i" -lt 10000 ]; do
    printf 'fixture-%s\n' "$i" > "$fixture_root/flat/file$i.txt"
    i=$((i + 1))
done
i=0
while [ "$i" -lt 1024 ]; do
    mkdir -p "$fixture_root/wide/branch$i/nested"
    printf 'nested-%s\n' "$i" > "$fixture_root/wide/branch$i/nested/file.txt"
    i=$((i + 1))
done
deep_path="$fixture_root/deep"
i=0
while [ "$i" -lt 128 ]; do
    deep_path="$deep_path/d"
    mkdir -p "$deep_path"
    i=$((i + 1))
done
printf 'deep payload\n' > "$deep_path/leaf.txt"
chown -R ftpuser:ftpuser "$fixture_root"

# Separate from the legacy full-tree fixture so selective provider browsing has its own corpus.
scale_root=/srv/sftp/data/provider-scale
mkdir -p "$scale_root/fanout"
truncate -s 5368709137 "$scale_root/over-5-gib.bin"
i=0
while [ "$i" -lt 4096 ]; do
    mkdir -p "$scale_root/fanout/branch$i"
    printf 'branch-%s\n' "$i" > "$scale_root/fanout/branch$i/leaf.txt"
    i=$((i + 1))
done
chown -R ftpuser:ftpuser "$scale_root"
