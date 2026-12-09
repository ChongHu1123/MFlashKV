#!/usr/bin/env bash
# RDMA I/O between the two guests of qemu-tool's storage fleet: a GPU kernel
# on the client writes a block to the SSD target on the server, another reads
# it back, and the two are compared. Runs on the host of the fleet, after
# guest-gpu.sh rdma-client and rdma-server have left $HOME/out/env.sh in the
# guests.
#
# usage: rdma-test.sh SSH_CONFIG CLIENT SERVER
# SSH_CONFIG names both guests (qemu-tool-action's ssh-config output).
# Writes one line per step to $CI_RESULTS (default ./results.tsv).
set -uo pipefail

cfg=${1:?usage: rdma-test.sh SSH_CONFIG CLIENT SERVER}
client=${2:?}
server=${3:?}
work=${CI_WORK:-$PWD/ci-work}
results=${CI_RESULTS:-$PWD/results.tsv}
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"

block=710
C() { ssh -F "$cfg" -o BatchMode=yes "$client" "$@"; }
S() { ssh -F "$cfg" -o BatchMode=yes "$server" "$@"; }

# rdma_op read|write QID [INPUT_FILE_ON_CLIENT]: one transfer on queue QID.
# The example prints its endpoint to peer.bin and waits for Enter, which is
# when the target has to be told of it; a FIFO held open stands in for the
# terminal.
rdma_op() {
    local op=$1 qid=$2 input=${3:-} run="run-$1-$2" t rc
    t=$(mktemp -d) || return 1

    S ". ~/out/env.sh; mkdir -p ~/run; sudo rm -f ~/run/target-$qid.bin ~/run/peer-$qid.bin
       sudo \$TARGET_CTL prepare 0 $qid \$HOME/run/target-$qid.bin >&2 && sudo cat ~/run/target-$qid.bin" > "$t/target.bin" || return 1
    [ -s "$t/target.bin" ] || { echo "the target exported no endpoint for QID $qid"; return 1; }

    C "sudo rm -rf ~/$run; mkdir -p ~/$run && cat > ~/$run/target.bin && mkfifo ~/$run/in" < "$t/target.bin" || return 1
    C ". ~/out/env.sh
       (setsid sh -c \"sleep 1800 > \$HOME/$run/in\" > /dev/null 2>&1 < /dev/null &)
       (setsid sh -c \"sudo env LD_LIBRARY_PATH=\$GPU_LDPATH HSA_DISABLE_GFX12_STRICT=0 timeout 900 \
           \$HIP_BIN/$op \$HOME/$run 0 \$HCA $block $input < \$HOME/$run/in > \$HOME/$run/log 2>&1
           echo \\\$? > \$HOME/$run/rc\" > /dev/null 2>&1 < /dev/null &)
       for i in \$(seq 600); do
           sudo test -s ~/$run/peer.bin && break
           [ -e ~/$run/rc ] && break
           sleep 1
       done
       sudo cat ~/$run/peer.bin 2> /dev/null" > "$t/peer.bin"
    if [ ! -s "$t/peer.bin" ]; then
        echo "the client never wrote its endpoint:"
        C "tail -n 20 ~/$run/log"
        return 1
    fi

    S ". ~/out/env.sh; cat > ~/run/peer-$qid.bin && sudo \$TARGET_CTL connect 0 $qid \$HOME/run/peer-$qid.bin" < "$t/peer.bin" || return 1

    C "echo > ~/$run/in
       for i in \$(seq 900); do [ -e ~/$run/rc ] && break; sleep 1; done
       pkill -f 'sleep 1800' 2> /dev/null
       grep -v '^rdma_ep' ~/$run/log | tail -n 12
       cat ~/$run/rc 2> /dev/null || echo 'no exit status: the example is still running'"
    rc=$(C "cat ~/$run/rc 2> /dev/null")
    S ". ~/out/env.sh; sudo \$TARGET_CTL query 0 $qid; sudo dmesg | grep -i mflashkv | tail -n 3"
    rm -rf "$t"
    [ "$rc" = 0 ]
}
compare() { C "sudo cmp ~/block.bin ~/run-read-2/block.bin"; }
if ! C "test -s ~/out/env.sh" || ! S "test -s ~/out/env.sh"; then
    record "gpu rdma" skip "a guest is not set up; see its own results"
    exit 0
fi
C "head -c 4096 /dev/urandom > ~/block.bin"
step "rdma write" "a GPU kernel on $client writes block $block to $server, QID 1" rdma_op write 1 '$HOME/block.bin'
step "rdma read" "a GPU kernel on $client reads block $block from $server, QID 2" rdma_op read 2 &&
    step "rdma read-back" "what was read is what was written" compare
exit "$failed"
