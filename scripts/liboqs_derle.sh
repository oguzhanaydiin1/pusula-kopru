#!/usr/bin/env bash
# Kuantuma dayanıklı şifreleme kütüphanesi liboqs'u (Open Quantum Safe) derler.
# Yalnız Pusula Köprü'nün kullandığı algoritmalar açılır:
#   ML-KEM-1024, HQC-5 (oturum anahtarı) · ML-DSA-65, SLH-DSA-SHAKE-256s (güncelleme imzası)
#
# Kullanım: bash scripts/liboqs_derle.sh windows|android|linux <çıktı-klasörü>
#   windows → <çıktı>/oqs.dll
#   android → <çıktı>/<abi>/liboqs.so  (arm64-v8a, armeabi-v7a, x86_64)
#   linux   → <çıktı>/liboqs.so        (imzalama ve testler için)
set -euo pipefail

LIBOQS_VERSION="0.16.0"
LIBOQS_COMMIT="5a1a854b0dc9f2141bdc771c555ee60c37950183"   # 0.16.0 etiketi; etiket değişse de aynı kod
ALGS="KEM_ml_kem_1024;KEM_hqc_5;SIG_ml_dsa_65;SIG_slh_dsa_pure_shake_256s"

target="${1:?hedef: windows|android|linux}"
out="$(mkdir -p "${2:?çıktı klasörü}" && cd "$2" && pwd)"
work="${RUNNER_TEMP:-/tmp}/liboqs-src"

if [ ! -d "$work/.git" ]; then
  git clone --quiet --depth 1 --branch "$LIBOQS_VERSION" https://github.com/open-quantum-safe/liboqs.git "$work"
fi
got="$(git -C "$work" rev-parse HEAD)"
if [ "$got" != "$LIBOQS_COMMIT" ]; then
  echo "::error title=liboqs::Beklenen commit $LIBOQS_COMMIT, gelen $got"
  exit 1
fi

common=(
  -DBUILD_SHARED_LIBS=ON
  -DOQS_BUILD_ONLY_LIB=ON
  -DOQS_USE_OPENSSL=OFF
  -DOQS_DIST_BUILD=ON
  -DCMAKE_BUILD_TYPE=Release
  "-DOQS_MINIMAL_BUILD=$ALGS"
)

case "$target" in
  linux)
    cmake -S "$work" -B "$work/b-linux" "${common[@]}" >/dev/null
    cmake --build "$work/b-linux" --parallel >/dev/null
    cp -L "$work/b-linux/lib/liboqs.so" "$out/liboqs.so"
    ;;
  windows)
    # MSVC __BYTE_ORDER__ makrolarını tanımlamaz. liboqs 0.16.0'daki SLH-DSA kodu (slh_dsa_c/plat_local.h)
    # "#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__" ile bakıyor; tanımsız ikisi de 0 sayılınca Windows'u
    # big-endian sanıp standart dışı imza üretiyor/doğruluyor. Doğru değerleri biz veriyoruz.
    # (test/pq_test.dart'taki platformlar arası testler bunu denetler.)
    export CFLAGS="-D__ORDER_LITTLE_ENDIAN__=1234 -D__ORDER_BIG_ENDIAN__=4321 -D__BYTE_ORDER__=1234"
    cmake -S "$work" -B "$work/b-win" -A x64 "${common[@]}" >/dev/null
    cmake --build "$work/b-win" --config Release --parallel >/dev/null
    dll="$(find "$work/b-win" -iname 'oqs.dll' | head -n 1)"
    if [ -z "$dll" ]; then echo "::error title=liboqs::oqs.dll üretilmedi"; exit 1; fi
    cp "$dll" "$out/oqs.dll"
    ;;
  android)
    ndk="${ANDROID_NDK_HOME:-${ANDROID_NDK_LATEST_HOME:-}}"
    if [ -z "$ndk" ]; then echo "::error title=liboqs::Android NDK bulunamadı"; exit 1; fi
    for abi in arm64-v8a armeabi-v7a x86_64; do
      cmake -S "$work" -B "$work/b-$abi" "${common[@]}" \
        -DCMAKE_TOOLCHAIN_FILE="$ndk/build/cmake/android.toolchain.cmake" \
        -DANDROID_ABI="$abi" -DANDROID_PLATFORM=android-24 \
        -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-z,max-page-size=16384" >/dev/null
      cmake --build "$work/b-$abi" --parallel >/dev/null
      mkdir -p "$out/$abi"
      cp -L "$work/b-$abi/lib/liboqs.so" "$out/$abi/liboqs.so"
      "$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" --strip-unneeded "$out/$abi/liboqs.so"
    done
    ;;
  *)
    echo "Bilinmeyen hedef: $target"; exit 2 ;;
esac

ls -la "$out"
