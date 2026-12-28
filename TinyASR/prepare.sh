#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$PWD/.tinyasr"
mkdir -p "$root/models"
rev=39021c5372df3d311c9968583c60331e03ab097b
hf=7a22af6ecb5b28aab96afb92be6b528b079a4d7d
fetch() {
  local file="$root/models/$1"
  if [[ ! -f "$file.gz" ]];then
    curl -fsSL --retry 3 "https://huggingface.co/TelegramMessenger/TinyASR/resolve/$hf/models/$1.gz" -o "$file.part"
    mv "$file.part" "$file.gz"
  fi
  echo "$2  $file.gz" | shasum -a 256 -c -
  gzip -dc "$file.gz" > "$file.tmp"
  mv "$file.tmp" "$file"
}
fetch en-ru-uk.tzf 5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53
fetch silero_vad.onnx 4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13
fetch tinylid.bin 40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876
if [[ ! -d "$root/src/.git" ]];then
  git init -q "$root/src"
  git -C "$root/src" sparse-checkout set src include
fi
cd "$root/src"
if [[ "$(git rev-parse --verify HEAD 2>/dev/null || true)" != "$rev" ]];then
  git remote add origin https://github.com/dkaraush/tinyasr.git 2>/dev/null || true
  git fetch --depth=1 --filter=blob:none origin "$rev"
  git checkout --detach FETCH_HEAD
fi
test "$(git rev-parse HEAD)" = "$rev"
git diff --exit-code HEAD -- src include Cargo.toml
mkdir -p "$root/headers"
cp include/{tinyasr,tinylid}.h "$root/headers/"
echo 'module CTinyASR { header "tinyasr.h" header "tinylid.h" export * }' > "$root/headers/module.modulemap"
bash "$root/../watch-source.sh"
args=()
export WATCHOS_DEPLOYMENT_TARGET=11.0 IPHONEOS_DEPLOYMENT_TARGET=18.0 MACOSX_DEPLOYMENT_TARGET=15.0
for target in aarch64-apple-watchos-sim aarch64-apple-watchos aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim;do
  case "$target" in
    *-watchos*) cd "$root/watch" ;;
    *) cd "$root/src" ;;
  esac
  cargo build --target "$target" --release --features c-api -j 2
  archive="$PWD/target/$target/release/libtinyasr.a"
  if [[ "$target" == aarch64-apple-watchos ]]; then
    # rustup does not ship std for arm64_32. Build the matching standard library from rust-src.
    RUSTC_BOOTSTRAP=1 cargo build -Z build-std=std,panic_abort --target arm64_32-apple-watchos --release --features c-api -j 2
    xcrun lipo -create "$archive" "$PWD/target/arm64_32-apple-watchos/release/libtinyasr.a" -output "$root/libtinyasr.a"
    archive="$root/libtinyasr.a"
  fi
  args+=(-library "$archive" -headers "$root/headers")
done
rm -rf "$root/CTinyASR.xcframework"
xcodebuild -create-xcframework "${args[@]}" -output "$root/CTinyASR.xcframework"
