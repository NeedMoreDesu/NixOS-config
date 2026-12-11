{
  lib,
  stdenv,
  fetchurl,
  cmake,
  ninja,
  pkg-config,
  rocmPackages,
  ffmpeg,
  pdfium,
}:

# Radiance 2.8.0, the RDNA4 inference engine Qwen4-35B-A3B ships as .rad containers
# for. Built from the upstream commit pinned in plans/radiance-qwen4.md, with
# HIP kernels for gfx1201 only (the card in this host). The ROCm toolchain is
# nixpkgs' 7.2.4, which upstream lists as supported alongside 10.1. Host C++
# stays on the stdenv gcc: ROCm clang 22's mm_malloc.h does not declare
# posix_memalign noexcept and glibc 2.44 does, so C++ TUs that include
# <immintrin.h> fail under it. Only the HIP language uses ROCm clang.
#
# The build is memory-bound, not CPU-bound: hipcc takes 2-3 GB per device
# translation unit, and this host has 30 GiB. Jobs are capped at 8.

let
  # RAD_PDFIUM_DIR wants one prefix with include/fpdfview.h and
  # lib/libpdfium.so; nixpkgs' pdfium splits them across outputs: out carries
  # lib/libpdfium.so, dev carries the public headers under include/public/.
  # Flatten both into the prefix shape rad-pdf's CMake checks for. The public
  # headers include each other by bare name (#include "fpdfview.h"), so a flat
  # include/ of *.h is all rad_pdf.cpp needs (fpdfview, fpdf_text, fpdf_edit,
  # fpdf_formfill).
  pdfiumPrefix = stdenv.mkDerivation {
    pname = "pdfium-prefix";
    inherit (pdfium) version;

    dontUnpack = true;

    buildCommand = ''
      mkdir -p "$out/include" "$out/lib"
      for h in ${lib.getDev pdfium}/include/public/*.h; do
        ln -s "$h" "$out/include/"
      done
      ln -s ${pdfium}/lib/libpdfium.so "$out/lib/libpdfium.so"
    '';
  };
in

stdenv.mkDerivation (finalAttrs: {
  pname = "radiance";
  version = "2.8.0";

  # codeberg.org/StillDeadcode/radiance, commit ac71a053 (2026-12-09 19:03
  # +0100, the tree release 2.8.0 was tagged from).
  src = fetchurl {
    url = "https://codeberg.org/StillDeadcode/radiance/archive/ac71a0538be072024d22ee0847165c34c3335b47.tar.gz";
    hash = "sha256-N2q13Uq0iyS63IyjFC2usXSjvucAGnHLgiRmbChonVU=";
  };

  nativeBuildInputs = [
    cmake
    ninja
    pkg-config
  ];

  buildInputs = [
    rocmPackages.clr
    rocmPackages.rocm-runtime
    rocmPackages.rocm-device-libs
    rocmPackages.hipcc
    # The libav* dev files CMake's RAD_WITH_FFMPEG pkg-checks against; the
    # decoded-media path is host-side decode, so no device TU changes.
    ffmpeg
  ];

  # The ROCm binaries carry their own libstdc++/glibc expectations; keep the
  # store paths intact.
  dontStrip = true;

  # Upstream is built with clang; gcc 16 plus nix's -Werror=format-security
  # rejects a few well-formed rad_decl_kv_group(name) calls in arch plugins
  # that are not this deployment's business.
  hardeningDisable = [ "format" ];

  preConfigure = ''
    # CMake derives ROCM_ROOT from the directory hipcc was found in and then
    # insists on <ROCM_ROOT>/include/hip/hip_runtime.h. In nixpkgs hipcc is a
    # package of its own, so give it a ROCm prefix of the right shape.
    rocm="$PWD/rocm-prefix"
    mkdir -p "$rocm/bin"
    ln -s ${rocmPackages.clr}/include "$rocm/include"
    ln -s ${rocmPackages.clr}/lib "$rocm/lib"
    ln -s ${rocmPackages.clr}/llvm "$rocm/llvm"
    ln -s ${rocmPackages.hipcc}/bin/hipcc "$rocm/bin/hipcc"
    ln -s ${rocmPackages.hipcc}/bin/hipconfig "$rocm/bin/hipconfig"

    export ROCM_PATH="$rocm"
    export HIP_PATH="$rocm"
    export HIP_PLATFORM=amd
    export HIP_CLANG_PATH=${rocmPackages.llvm.rocm-toolchain}/bin
    export DEVICE_LIB_PATH=${rocmPackages.rocm-device-libs}/amdgcn/bitcode
    export PATH=${rocmPackages.llvm.rocm-toolchain}/bin:$PATH

    # The HIP compiler is a sysroot clang, not a cc-wrapper, so it does not see
    # NIX_CFLAGS_COMPILE; radiance gives it --rocm-path directly (configurePhase).
  '';

  # cmakeFlags is a shell string that the cmake hook word-splits, so a flag
  # with a space has to go in cmakeFlagsArray, which is passed as one argument
  # each. HIP needs --rocm-path: without it the driver does not add clang's
  # cuda_wrappers directory and __clang_cuda_complex_builtins.h fails on ::max.
  configurePhase = ''
    # --offload-compress: ROCm 7.2's clang compresses the HIP fat binary by
    # default; radiance's engine rejects a compressed bundle at dispatch (it
    # extracts code objects itself) and only asks for uncompressed device code
    # in rad_hipify, which covers plugins but not the core HIP sources in the
    # executable. Name it for every HIP compile and link.
    cmakeFlagsArray+=(
      "-DCMAKE_HIP_FLAGS=--rocm-path=${rocmPackages.clr} --rocm-device-lib-path=${rocmPackages.rocm-device-libs}/amdgcn/bitcode --no-offload-compress"
    )
    cmakeConfigurePhase
  '';

  cmakeFlags = [
    "-GNinja"
    "-DCMAKE_BUILD_TYPE=RelWithDebInfo"
    "-DCMAKE_HIP_COMPILER=${rocmPackages.llvm.rocm-toolchain}/bin/clang++"
    "-DRAD_WITH_HIP=ON"
    "-DRAD_GPU_TARGETS=gfx1201"
    # Explicit ON, not AUTO: AUTO would let a build silently lose the media
    # decode path (images/short-video/GIF frames), which is the failure this
    # deployment already hit once. ON without the libav libs is a hard CMake
    # error, so ffmpeg in buildInputs makes the flag fail loudly if dropped.
    "-DRAD_WITH_FFMPEG=ON"
    # Builds tools/rad-pdf, the process the server's `documents: true` model
    # key runs for PDF file parts; without it PDF parts are refused at the API.
    "-DRAD_PDFIUM_DIR=${pdfiumPrefix}"
    "-DRAD_BUILD_TESTS=OFF"
  ];

  # radiance and rad-convert first, then every kernel/architecture/quantiser
  # plugin: ninja -k 0 so one broken plugin does not hide the rest. Jobs are
  # capped because the device compiles are memory-hungry.
  buildPhase = ''
    runHook preBuild
    # With ROCM_PATH set the HIP driver takes the legacy path and does not pass
    # -include __clang_hip_runtime_wrapper.h, so clang's CUDA-compat headers
    # fail on ::max. The HIP flags above already name --rocm-path and the
    # device libraries; the environment only served hipcc detection.
    unset ROCM_PATH HIP_PATH HIP_CLANG_PATH HIP_PLATFORM DEVICE_LIB_PATH
    jobs=$(( NIX_BUILD_CORES > 8 ? 8 : NIX_BUILD_CORES ))
    cmake --build . --target radiance rad-convert -j "$jobs"
    ninja -k 0 -j "$jobs"
    runHook postBuild
  '';

  doCheck = false;

  meta = {
    description = "Modular inference engine for AMD accelerators and x86 CPUs";
    homepage = "https://codeberg.org/StillDeadcode/radiance";
    license = lib.licenses.asl20;
    platforms = [ "x86_64-linux" ];
    mainProgram = "radiance";
  };
})
