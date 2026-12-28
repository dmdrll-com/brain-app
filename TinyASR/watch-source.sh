#!/bin/bash
set -eu
# Apply only to a disposable copy of the pinned upstream tree.
root="$(cd "$(dirname "$0")" && pwd)"
src="$root/.tinyasr/src"
dest="$root/.tinyasr/watch"
mkdir -p "$dest"
cp -R "$src/src" "$dest/"
cp "$src"/{Cargo.toml,LICENSE} "$dest/"
cp "$root/WatchWeights.rs" "$dest/src/watch_weights.rs"
echo "#[allow(unsafe_code)] mod watch_weights;" >> "$dest/src/lib.rs"
sed -i '' -e 's/^    w: Vec<u8>,/    w: crate::watch_weights::Panel,/' \
    -e 's/Quant { n, k, group, int4, lay, w, s }/Quant { n, k, group, int4, lay, w: w.into(), s }/' "$dest/src/kernels.rs"
sed -i '' -e 's/Values kept at most (12 MiB)/Values kept at most (1 MiB on watchOS)/' \
    -e 's/const CAP: usize = 3 << 20;/const CAP: usize = 1 << 18;/' "$dest/src/pool.rs"
grep -q 'w: w.into()' "$dest/src/kernels.rs"
# Attention matrices are user-dependent and always stay in RAM.
sed -i '' 's/int4: false, lay, w, s }/int4: false, lay, w: crate::watch_weights::Panel::Heap(w), s }/' "$dest/src/kernels.rs"
