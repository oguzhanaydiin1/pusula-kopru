#!/usr/bin/env bash
# Kuantuma dayanıklı şifreleme kütüphanesi liboqs'u (Open Quantum Safe) derler.
# Yalnız Pusula Köprü'nün kullandığı algoritmalar açılır:
#   ML-KEM-1024, FrodoKEM-1344-SHAKE, HQC-5 (her oturumda) · Classic McEliece 6688128 (eşleşmede bir kez)
#   ML-DSA-65, SLH-DSA-SHAKE-256s (güncelleme imzası)
# Yanında küçük bir yardımcı da derlenir (scripts/kopru_oqs): Classic McEliece'i büyük yığınlı bir iş
# parçacığında çalıştırır (taşınabilir uygulaması 1 MB'tan fazla yığın ister).
#
# Kullanım: bash scripts/liboqs_derle.sh windows|android|linux|macos <çıktı-klasörü>
#   windows → <çıktı>/oqs.dll, <çıktı>/kopru_oqs.dll
#   android → <çıktı>/<abi>/liboqs.so, <çıktı>/<abi>/libkopru_oqs.so  (arm64-v8a, armeabi-v7a, x86_64)
#   linux   → <çıktı>/liboqs.so, <çıktı>/libkopru_oqs.so
#   macos   → <çıktı>/liboqs.dylib, <çıktı>/libkopru_oqs.dylib  (arm64 + x86_64)
set -euo pipefail

LIBOQS_VERSION="0.16.0"
LIBOQS_COMMIT="5a1a854b0dc9f2141bdc771c555ee60c37950183"   # 0.16.0 etiketi; etiket değişse de aynı kod
ALGS="KEM_ml_kem_1024;KEM_frodokem_1344_shake;KEM_hqc_5;KEM_classic_mceliece_6688128;SIG_ml_dsa_65;SIG_slh_dsa_pure_shake_256s"

target="${1:?hedef: windows|android|linux}"
out="$(mkdir -p "${2:?çıktı klasörü}" && cd "$2" && pwd)"
work="${RUNNER_TEMP:-/tmp}/liboqs-src"
shim="$(cd "$(dirname "$0")/kopru_oqs" && pwd)"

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
    cmake -S "$shim" -B "$work/k-linux" -DCMAKE_BUILD_TYPE=Release >/dev/null
    cmake --build "$work/k-linux" >/dev/null
    cp -L "$work/k-linux/libkopru_oqs.so" "$out/libkopru_oqs.so"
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
    cmake -S "$shim" -B "$work/k-win" -A x64 >/dev/null
    cmake --build "$work/k-win" --config Release >/dev/null
    kdll="$(find "$work/k-win" -iname 'kopru_oqs.dll' | head -n 1)"
    if [ -z "$kdll" ]; then echo "::error title=liboqs::kopru_oqs.dll üretilmedi"; exit 1; fi
    cp "$kdll" "$out/kopru_oqs.dll"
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
      cmake -S "$shim" -B "$work/k-$abi" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_TOOLCHAIN_FILE="$ndk/build/cmake/android.toolchain.cmake" \
        -DANDROID_ABI="$abi" -DANDROID_PLATFORM=android-24 \
        -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-z,max-page-size=16384" >/dev/null
      cmake --build "$work/k-$abi" >/dev/null
      cp -L "$work/k-$abi/libkopru_oqs.so" "$out/$abi/libkopru_oqs.so"
      "$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" --strip-unneeded "$out/$abi/libkopru_oqs.so"
    done
    ;;
  macos)
    # Apple Silicon: yerel derleme (liboqs'un kendi ayarlarıyla). Intel: çapraz, taşınabilir C kodu;
    # derlenemezse yalnız Apple Silicon. İkisi varsa tek (universal) dosyada birleştirilir.
    cmake -S "$work" -B "$work/b-mac-arm64" "${common[@]}" -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0 >/dev/null
    cmake --build "$work/b-mac-arm64" --parallel >/dev/null
    cmake -S "$shim" -B "$work/k-mac-arm64" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0 >/dev/null
    cmake --build "$work/k-mac-arm64" >/dev/null
    lib="$work/b-mac-arm64/lib/liboqs.dylib"; klib="$work/k-mac-arm64/libkopru_oqs.dylib"
    x86=()
    for x in "${common[@]}"; do [ "$x" = "-DOQS_DIST_BUILD=ON" ] || x86+=("$x"); done
    if cmake -S "$work" -B "$work/b-mac-x86_64" "${x86[@]}" -DOQS_DIST_BUILD=OFF -DOQS_OPT_TARGET=generic \
         -DCMAKE_OSX_ARCHITECTURES=x86_64 -DCMAKE_SYSTEM_PROCESSOR=x86_64 -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0 >/dev/null 2>&1 \
       && cmake --build "$work/b-mac-x86_64" --parallel >/dev/null 2>&1 \
       && cmake -S "$shim" -B "$work/k-mac-x86_64" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=x86_64 >/dev/null 2>&1 \
       && cmake --build "$work/k-mac-x86_64" >/dev/null 2>&1; then
      lipo -create "$lib" "$work/b-mac-x86_64/lib/liboqs.dylib" -output "$out/liboqs.dylib"
      lipo -create "$klib" "$work/k-mac-x86_64/libkopru_oqs.dylib" -output "$out/libkopru_oqs.dylib"
    else
      echo "::warning title=liboqs::Intel Mac için derlenemedi; yalnız Apple Silicon"
      cp -L "$lib" "$out/liboqs.dylib"
      cp -L "$klib" "$out/libkopru_oqs.dylib"
    fi
    install_name_tool -id @rpath/liboqs.dylib "$out/liboqs.dylib"
    install_name_tool -id @rpath/libkopru_oqs.dylib "$out/libkopru_oqs.dylib"
    lipo -info "$out/liboqs.dylib"
    ;;
  *)
    echo "Bilinmeyen hedef: $target"; exit 2 ;;
esac

ls -la "$out"
