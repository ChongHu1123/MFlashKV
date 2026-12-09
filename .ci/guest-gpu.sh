#!/usr/bin/env bash
# GPU I/O tests of the HIP backend in a guest of qemu-tool's storage fleet,
# whose client has an emulated gfx1250 GPU, an emulated RDMA NIC and one QEMU
# NVMe controller.
#
# usage: guest-gpu.sh MODE SOURCE_DIR
#   nvme         client: build the HIP backend and the TRANSPORT=none target,
#                give the target the client's QEMU NVMe, and have GPU kernels
#                write a block, read it back and run a short benchmark.
#   rdma-client  client: build the HIP backend, for rdma-test.sh.
#   rdma-server  server: build the TRANSPORT=verbs target and load it on a
#                spare QEMU NVMe and the RDMA NIC, for rdma-test.sh.
# The rdma modes leave $HOME/out/env.sh, which says where things are.
#
# Runs as a user with passwordless sudo. Environment:
#   ROCM_XIO_REF    rocm-xio commit to build against
#   QT_RDMA_DEVICE  the guest's RDMA device (set by qemu-tool-action)
#   BENCH_LINKS     links the benchmark opens (default 1, see .ci/README.md)
# Writes one line per step to $CI_RESULTS (default ./results.tsv).
set -uo pipefail

mode=${1:?usage: guest-gpu.sh nvme|rdma-client|rdma-server SOURCE_DIR}
src=$(realpath "${2:?usage: guest-gpu.sh MODE SOURCE_DIR}")
here=$(dirname "$(realpath "$0")")
work=${CI_WORK:-$PWD/ci-work}
results=${CI_RESULTS:-$PWD/results.tsv}
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$here/lib.sh"

# The emulated GPU is gfx1250 at an early stepping. Code built for
# gfx1250-strict runs on it with the runtime's translation hook left on.
arch=gfx1250-strict
krel=$(uname -r)
hca=${QT_RDMA_DEVICE:-$(ls /sys/class/infiniband 2>/dev/null | head -n 1)}
qemu_vendor=0x1b36
export PATH=/opt/rocm/bin:$PATH
envfile=$HOME/out/env.sh
mkdir -p "$(dirname "$envfile")"

# ── The HIP backend ──────────────────────────────────────────────────────
xio_fetch() {
    rm -rf "$work/rocm-xio" && git init -q "$work/rocm-xio" &&
        git -C "$work/rocm-xio" fetch -q --depth 1 https://github.com/ROCm/rocm-xio.git "$xio_ref" &&
        git -C "$work/rocm-xio" checkout -q FETCH_HEAD &&
        git -C "$work/rocm-xio" apply "$here/patches/rocm-xio-gfx1250.patch"
}
# The emulated NIC is an ionic RDMA device with version 1 firmware. The bnxt
# provider is left out: rocm-xio tries it first, on any device.
xio_build() {
    cmake -S "$work/rocm-xio" -B "$work/xio" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_HIP_ARCHITECTURES="$arch" -DGDA_IONIC=ON -DIONIC_FW_VERSION=1 -DGDA_BNXT=OFF \
        -DBUILD_CLIENTS=OFF -DBUILD_TESTING=OFF &&
        cmake --build "$work/xio" --target rocm-xio -j "$(nproc)"
}
hip_make() {
    rm -rf "$work/hip" && cp -r "$src" "$work/hip" &&
        make -C "$work/hip" -j "$(nproc)" hip XIO="$work/rocm-xio" XIO_BUILD="$work/xio" \
            ARCH="$arch" BUILD="$work/hip-bin" &&
        test -x "$work/hip-bin/$1"
}
# hip_build EXAMPLE: the library and examples, EXAMPLE among them.
hip_build() {
    local hip_version
    xio_ref=${ROCM_XIO_REF:?ROCM_XIO_REF is not set}
    hip_version=$(hipconfig --version 2>/dev/null || echo unknown)
    step "rocm-xio fetch" "ROCm/rocm-xio ${xio_ref:0:7} and patches/rocm-xio-gfx1250.patch" xio_fetch || return 1
    step "rocm-xio $arch" "library only, ionic provider, HIP $hip_version" xio_build || return 1
    step "hip $arch" "library and examples, HIP $hip_version" hip_make "$1"
}
# rocm-xio's own rdma-core, whose ionic provider has the direct-verbs entry
# points the guest's does not. Installed inside rocm-xio's build tree.
rdma_core=$work/xio/_deps/rdma-core/install/lib
rdma_core_build() {
    cmake --build "$work/xio" --target install-rdma-core &&
        ls -l "$rdma_core"/libionic.so "$rdma_core"/libibverbs.so
}
# The libraries a GPU example runs with: that rdma-core where it was built,
# then ROCm's.
gpu_ldpath() {
    [ -d "$rdma_core" ] && printf '%s:' "$rdma_core"
    printf '/opt/rocm/lib'
}
gpu() {
    sudo env LD_LIBRARY_PATH="$(gpu_ldpath)" HSA_DISABLE_GFX12_STRICT=0 "$@"
}
gpu_present() {
    ls /dev/dri/renderD* > /dev/null 2>&1 && lsmod | grep -q '^amdgpu'
}

# ── The SSD target ───────────────────────────────────────────────────────
target_build() {
    rm -rf "$work/target-$1" && cp -r "$src" "$work/target-$1" &&
        make -C "$work/target-$1/target" TRANSPORT="$1" OFED= &&
        test -f "$work/target-$1/target/mflashkv_target.ko"
}
# The last QEMU NVMe controller with nothing mounted: sets bdf and serial.
pick_ssd() {
    local ctrl
    bdf=
    for ctrl in $(ls -d /sys/class/nvme/nvme* | sort -V -r); do
        [ "$(cat "$ctrl/device/vendor")" = "$qemu_vendor" ] || continue
        lsblk -n -o MOUNTPOINTS "/dev/$(basename "$ctrl")n1" 2>/dev/null | grep -q . && continue
        bdf=$(basename "$(readlink -f "$ctrl/device")")
        serial=$(tr -d ' ' < "$ctrl/serial")
        break
    done
    if [ -z "$bdf" ]; then
        record "ssd" fail "no unmounted QEMU NVMe controller in the guest"
        return 1
    fi
    # A GPU store to the controller's doorbell is a DMA from the GPU's side,
    # which QEMU allows only with Bus Master Enable set on the controller.
    record "ssd" pass "$bdf serial $serial, PCI command $(sudo setpci -s "$bdf" COMMAND 2>/dev/null || echo unknown)"
}
restore() {
    # The module stays in use for a moment after the last example has gone.
    sudo "$work/target-none/target/target_ctl" stop 0 > /dev/null 2>&1
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        sudo rmmod mflashkv_target 2>/dev/null && break
        lsmod | grep -q '^mflashkv_target' || break
        sleep 1
    done
    [ -e "/sys/bus/pci/devices/$bdf/driver" ] ||
        echo "$bdf" | sudo tee /sys/bus/pci/drivers/nvme/bind > /dev/null
}

# ── nvme: GPU kernels drive the SSD's queues directly ────────────────────
nvme_load() {
    echo "$bdf" | sudo tee /sys/bus/pci/drivers/nvme/unbind > /dev/null &&
        sudo insmod "$work/target-none/target/mflashkv_target.ko" bdfs="$bdf" serials="$serial" \
            vendors="$qemu_vendor" queue_count=4 queue_depth=256 &&
        test -c /dev/mflashkv_target
}
nvme_write() { gpu timeout 300 "$work/hip-bin/direct_write" 0 /dev/mflashkv_target 901 "$work/block.bin"; }
nvme_read() {
    sudo rm -f "$work/readback.bin"
    gpu timeout 300 "$work/hip-bin/direct_read" 0 /dev/mflashkv_target 901 "$work/readback.bin"
}
nvme_compare() { sudo cmp "$work/block.bin" "$work/readback.bin"; }
nvme_bench() {
    local log=$work/bench.out
    gpu timeout 600 "$work/hip-bin/direct_bench" 0 /dev/mflashkv_target 64 20 256 "$links" > "$log" 2>&1
    local rc=$?
    cat "$log"
    [ "$rc" = 0 ] && [ "$(grep -c 'fault 0' "$log")" = "$links" ]
}
handed_back() {
    restore
    for _ in $(seq 20); do
        [ -d "/sys/bus/pci/devices/$bdf/nvme" ] && return 0
        sleep 0.5
    done
    lsmod | grep '^mflashkv_target'
    sudo dmesg | tail -n 20
    return 1
}
run_nvme() {
    links=${BENCH_LINKS:-1}
    if [ ! -f "$src/examples/hip/direct_write.cc" ] || [ ! -f "$src/target/transport_none.h" ]; then
        record "gpu nvme" skip "the tree has no direct NVMe examples or no TRANSPORT=none target"
        return 0
    fi
    if ! gpu_present; then
        record "gpu" fail "amdgpu is not bound to the emulated GPU"
        return 1
    fi
    hip_build direct_write || return 1
    step "target none" "TRANSPORT=none, kernel $krel" target_build none || return 1
    pick_ssd || return 1
    trap restore EXIT
    head -c 4096 /dev/urandom > "$work/block.bin"
    step "target load" "TRANSPORT=none on $bdf, 4 queues of 256" nvme_load || { sudo dmesg | tail -n 30; return 1; }
    step "direct write" "a GPU kernel writes block 901" nvme_write || { sudo dmesg | tail -n 30; return 1; }
    step "direct read" "a GPU kernel reads block 901" nvme_read || return 1
    step "direct read-back" "what was read is what was written" nvme_compare
    step "direct bench" "$links link(s), batch 64, 20 rounds, depth 256, no faults" nvme_bench
    trap - EXIT
    step "native driver" "the target unloads and nvme gets $bdf back" handed_back
}

# ── rdma: the two halves rdma-test.sh joins ──────────────────────────────
run_rdma_client() {
    if ! gpu_present; then
        record "gpu" fail "amdgpu is not bound to the emulated GPU"
        return 1
    fi
    if [ -z "$hca" ]; then
        record "rdma device" fail "the guest has no RDMA device"
        return 1
    fi
    hip_build write || return 1
    step "rdma-core" "rocm-xio's build of it, for the ionic provider" rdma_core_build || return 1
    {
        echo "HIP_BIN=$work/hip-bin"
        echo "GPU_LDPATH=$(gpu_ldpath)"
        echo "HCA=$hca"
    } > "$envfile"
    record "client ready" pass "RDMA device $hca"
}
verbs_load() {
    echo "$bdf" | sudo tee /sys/bus/pci/drivers/nvme/unbind > /dev/null &&
        sudo insmod "$work/target-verbs/target/mflashkv_target.ko" bdfs="$bdf" serials="$serial" \
            vendors="$qemu_vendor" hca="$hca" gid_index="$gid_index" queue_count=4 queue_depth=256 &&
        test -c /dev/mflashkv_target
}
run_rdma_server() {
    local path
    if [ -z "$hca" ]; then
        record "rdma device" fail "the guest has no RDMA device"
        return 1
    fi
    step "target verbs" "TRANSPORT=verbs OFED=, kernel $krel" target_build verbs || return 1
    pick_ssd || return 1
    # The first RoCEv2 GID that carries an IPv4 address.
    gid_index=0
    for path in "/sys/class/infiniband/$hca/ports/1/gids"/*; do
        case $(cat "$path" 2>/dev/null) in
            0000:0000:0000:0000:0000:ffff:*) gid_index=$(basename "$path"); break ;;
        esac
    done
    step "target load" "TRANSPORT=verbs on $bdf, $hca gid $gid_index, 4 queues of 256" verbs_load ||
        { sudo dmesg | tail -n 30; restore; return 1; }
    echo "TARGET_CTL=$work/target-verbs/target/target_ctl" > "$envfile"
    record "server ready" pass "target loaded and left running"
}

case $mode in
    nvme) run_nvme || failed=1 ;;
    rdma-client)
        if [ ! -f "$src/examples/hip/write.cc" ]; then
            record "gpu rdma" skip "the tree has no HIP examples"
        else
            run_rdma_client || failed=1
        fi
        ;;
    rdma-server)
        if ! grep -qs 'module_param_array(vendors' "$src/target/mflashkv_target.c"; then
            record "gpu rdma" skip "the tree's target has no vendors parameter, so it cannot take over QEMU's NVMe"
        else
            run_rdma_server || failed=1
        fi
        ;;
    *)
        echo "guest-gpu.sh: unknown mode '$mode'" >&2
        exit 2
        ;;
esac
exit "$failed"
