#!/usr/bin/env bash
# Builds what a MFlashKV tree has that needs neither a GPU nor a NIC: the SSD
# target module against the headers of an Ubuntu kernel, and, where the tree
# has the HIP backend, its library and examples against rocm-xio.
#
# usage: build.sh SOURCE_DIR
# Runs as root in a rocm/dev-ubuntu-24.04 container. Environment:
#   ROCM_XIO_REF   rocm-xio commit to build against
#   HIP_ARCHS      GPU architectures to build the HIP backend for
# Writes one line per step to $CI_RESULTS (default ./results.tsv):
#   step<TAB>pass|fail|skip<TAB>detail
set -uo pipefail

src=$(realpath "${1:?usage: build.sh SOURCE_DIR}")
work=${CI_WORK:-$PWD/ci-work}
results=${CI_RESULTS:-$PWD/results.tsv}
xio_ref=${ROCM_XIO_REF:?ROCM_XIO_REF is not set}
archs=${HIP_ARCHS:-gfx942 gfx950}
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"

packages() {
    apt-get update -q &&
        apt-get install -y -q --no-install-recommends build-essential git cmake ca-certificates \
            curl kmod libelf-dev libdrm-dev libibverbs-dev ibverbs-providers linux-headers-generic
}
export DEBIAN_FRONTEND=noninteractive
step packages "build tools and Ubuntu kernel headers" packages || exit 1

kdir=$(find /usr/src -maxdepth 1 -name 'linux-headers-*-generic' | sort -V | tail -n 1)
krel=${kdir#/usr/src/linux-headers-}

# ── The SSD target ───────────────────────────────────────────────────────
# OFED= builds against the kernel's own RDMA headers, which is all a
# container has.
target_build() {
    rm -rf "$work/target-$1" && cp -r "$src" "$work/target-$1" &&
        make -C "$work/target-$1/target" TRANSPORT="$1" OFED= KDIR="$kdir" &&
        test -f "$work/target-$1/target/mflashkv_target.ko"
}
step "target verbs" "TRANSPORT=verbs OFED=, kernel $krel" target_build verbs
if [ -f "$src/target/transport_none.h" ]; then
    step "target none" "TRANSPORT=none, kernel $krel" target_build none
else
    record "target none" skip "the tree has no TRANSPORT=none"
fi

# ── The HIP backend ──────────────────────────────────────────────────────
if [ ! -f "$src/src/hip/Makefile" ]; then
    record "hip" skip "the tree has no src/hip"
    exit "$failed"
fi
export PATH=/opt/rocm/bin:$PATH
hip_version=$(hipconfig --version 2>/dev/null || echo unknown)

xio_fetch() {
    rm -rf "$work/rocm-xio" && git init -q "$work/rocm-xio" &&
        git -C "$work/rocm-xio" fetch -q --depth 1 https://github.com/ROCm/rocm-xio.git "$xio_ref" &&
        git -C "$work/rocm-xio" checkout -q FETCH_HEAD
}
step "rocm-xio fetch" "ROCm/rocm-xio ${xio_ref:0:7}" xio_fetch || exit 1

# MFlashKV's HIP Makefile reads the provider defines from this build's
# CMakeCache.txt, so each architecture gets a build of its own.
xio_build() {
    cmake -S "$work/rocm-xio" -B "$work/xio-$1" -DROCM_PATH=/opt/rocm -DOFFLOAD_ARCH="$1" \
        -DGDA_MLX5=ON -DBUILD_CLIENTS=OFF -DBUILD_TESTING=OFF &&
        cmake --build "$work/xio-$1" --target rocm-xio -j "$(nproc)"
}
hip_build() {
    rm -rf "$work/hip-$1" && cp -r "$src" "$work/hip-$1" &&
        make -C "$work/hip-$1" -j "$(nproc)" hip XIO="$work/rocm-xio" XIO_BUILD="$work/xio-$1" ARCH="$1" &&
        ls -l "$work/hip-$1"/build/hip/*/*/libmflashkv_hip.a
}
for arch in $archs; do
    step "rocm-xio $arch" "library only, mlx5 provider, HIP $hip_version" xio_build "$arch" || continue
    step "hip $arch" "library and examples, HIP $hip_version" hip_build "$arch"
done
exit "$failed"
