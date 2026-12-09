#!/usr/bin/env bash
# Smoke test of the SSD target in a qemu-tool guest that has an emulated RDMA
# NIC and QEMU NVMe controllers: build the module for the guest's kernel, give
# it one spare controller, export a queue endpoint, stop, unload and hand the
# controller back to the native driver. No initiator connects.
#
# usage: guest-target.sh SOURCE_DIR
# Runs as a user with passwordless sudo. Environment:
#   QT_RDMA_DEVICE  the guest's RDMA device (set by qemu-tool-action)
# Writes one line per step to $CI_RESULTS (default ./results.tsv).
set -uo pipefail

src=$(realpath "${1:?usage: guest-target.sh SOURCE_DIR}")
work=${CI_WORK:-$PWD/ci-work}
results=${CI_RESULTS:-$PWD/results.tsv}
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"

krel=$(uname -r)
hca=${QT_RDMA_DEVICE:-$(ls /sys/class/infiniband 2>/dev/null | head -n 1)}
qemu_vendor=0x1b36

# The module only takes over the vendors on its built-in list unless told of
# others, and QEMU's NVMe is not on it.
if ! grep -qs 'module_param_array(vendors' "$src/target/mflashkv_target.c"; then
    record "guest target" skip "the tree's target has no vendors parameter, so it cannot take over QEMU's NVMe"
    exit 0
fi
if [ -z "$hca" ]; then
    record "guest target" fail "the guest has no RDMA device"
    exit 1
fi

target_build() {
    rm -rf "$work/target-$1" && cp -r "$src" "$work/target-$1" &&
        make -C "$work/target-$1/target" TRANSPORT="$1" OFED= &&
        test -f "$work/target-$1/target/mflashkv_target.ko"
}
step "target verbs" "TRANSPORT=verbs OFED=, kernel $krel" target_build verbs || exit 1
step "target none" "TRANSPORT=none, kernel $krel" target_build none

# The last QEMU NVMe controller with nothing mounted.
bdf=
for ctrl in $(ls -d /sys/class/nvme/nvme* | sort -V -r); do
    [ "$(cat "$ctrl/device/vendor")" = "$qemu_vendor" ] || continue
    lsblk -n -o MOUNTPOINTS "/dev/$(basename "$ctrl")n1" 2>/dev/null | grep -q . && continue
    bdf=$(basename "$(readlink -f "$ctrl/device")")
    serial=$(tr -d ' ' < "$ctrl/serial")
    disk=/dev/$(basename "$ctrl")n1
    break
done
if [ -z "$bdf" ]; then
    record "ssd" fail "no unmounted QEMU NVMe controller in the guest"
    exit 1
fi
record "ssd" pass "$bdf serial $serial, RDMA device $hca"

# The first RoCEv2 GID that carries an IPv4 address.
gid_index=0
for path in "/sys/class/infiniband/$hca/ports/1/gids"/*; do
    case $(cat "$path" 2>/dev/null) in
        0000:0000:0000:0000:0000:ffff:*) gid_index=$(basename "$path"); break ;;
    esac
done

# What the target must leave alone.
sudo dd if=/dev/urandom of="$disk" bs=1M count=1 oflag=direct status=none
before=$(sudo dd if="$disk" bs=1M count=1 iflag=direct status=none | sha256sum)

restore() {
    sudo rmmod mflashkv_target 2>/dev/null
    [ -e "/sys/bus/pci/devices/$bdf/driver" ] ||
        echo "$bdf" | sudo tee /sys/bus/pci/drivers/nvme/bind > /dev/null
}
trap restore EXIT

echo "$bdf" | sudo tee /sys/bus/pci/drivers/nvme/unbind > /dev/null

ctl() { sudo "$work/target-verbs/target/target_ctl" "$@"; }
verbs_run() {
    local dir
    dir=$(mktemp -d) &&
        sudo insmod "$work/target-verbs/target/mflashkv_target.ko" bdfs="$bdf" serials="$serial" \
            vendors="$qemu_vendor" hca="$hca" gid_index="$gid_index" queue_count=4 queue_depth=256 &&
        test -c /dev/mflashkv_target &&
        ctl prepare 0 1 "$dir/target.bin" &&
        sudo test -s "$dir/target.bin" &&
        test "$(sudo stat -c %a "$dir/target.bin")" = 600 &&
        ctl stop 0 &&
        sudo rmmod mflashkv_target
}
none_run() {
    sudo insmod "$work/target-none/target/mflashkv_target.ko" bdfs="$bdf" serials="$serial" \
        vendors="$qemu_vendor" queue_count=4 queue_depth=256 &&
        test -c /dev/mflashkv_target &&
        sudo "$work/target-none/target/target_ctl" stop 0 &&
        sudo rmmod mflashkv_target
}
handed_back() {
    local after
    echo "$bdf" | sudo tee /sys/bus/pci/drivers/nvme/bind > /dev/null
    for _ in $(seq 20); do
        [ -b "$disk" ] && break
        sleep 0.5
    done
    after=$(sudo dd if="$disk" bs=1M count=1 iflag=direct status=none | sha256sum)
    echo "before $before"
    echo "after  $after"
    [ "$before" = "$after" ]
}

step "verbs load" "load on $hca gid $gid_index, prepare QID 1, stop, unload" verbs_run || sudo dmesg | tail -n 30
[ -f "$work/target-none/target/mflashkv_target.ko" ] &&
    { step "none load" "load, stop, unload" none_run || sudo dmesg | tail -n 30; }
step "native driver" "nvme rebinds and the first 1 MiB is unchanged" handed_back
exit "$failed"
