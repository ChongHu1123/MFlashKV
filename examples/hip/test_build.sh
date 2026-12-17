#!/usr/bin/env bash
# Linux / GNU make. Record compiler actions without a HIP installation or SSD.
set -euo pipefail
cd "$(dirname "$0")/../../src/hip"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export ACTIONS="$tmp/actions"
for v in a b; do
    mkdir -p "$tmp/$v"/{build,src/include}
    touch "$tmp/$v"/{build/librocm-xio.a,src/include/xio.h}
done
cat > "$tmp/hipcc" <<'EOF'
#!/usr/bin/env bash
set -eu
for arg; do
    case "$arg" in
        -I*/src/include) header="${arg#-I}/xio.h" ;;
        */librocm-xio.a) libs=$((${libs:-0} + 1)) ;;
        *.o|--hip-link) ;;
        */.link-config) exit 2 ;;
    esac
done
out=${!#}
if [[ $out == *.o ]]; then
    printf '%s: %s\n%s:\n' "$out" "$header" "$header" > "${out%.o}.d"
    echo compile >> "$ACTIONS"
else
    test "$libs" = 1
    echo link >> "$ACTIONS"
fi
touch "$out"
EOF
chmod +x "$tmp/hipcc"
run() {
    local version=$1 compiles=$2 links=$3
    shift 3
    : > "$ACTIONS"
    make -s -j2 HIPCC="$tmp/hipcc" BUILD="$tmp/bin" XIO="$tmp/$version" "$@" \
        "$tmp/bin/direct_latency_bench" "$tmp/bin/rdma_latency_bench"
    test "$(grep -c '^compile$' "$ACTIONS")" = "$compiles"
    test "$(grep -c '^link$' "$ACTIONS")" = "$links"
}
run a 6 2
run a 0 0
run b 6 2
run a 6 2
run a 0 2 -W "$tmp/a/build/librocm-xio.a"
run a 6 2 -W "$tmp/a/src/include/xio.h"
run a 0 0 -W "$tmp/b/src/include/xio.h"
echo update >> "$tmp/a/build/librocm-xio.a"
touch -t 202001010000 "$tmp/a/build/librocm-xio.a"
run a 0 2
run a 6 2 XIO_DEFS=-DGDA_MLX5
run a 0 2 XIO_DEFS=-DGDA_MLX5 LDFLAGS=-Wl,--as-needed
echo "HIP build dependency tests passed"
