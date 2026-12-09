# shellcheck shell=bash
# shellcheck disable=SC2034,SC2154
# Sourced by the scripts in this directory. Each step's result is one line in
# $results: step<TAB>pass|fail|skip<TAB>detail. The caller sets $work, where
# the logs go, and $results before sourcing.
failed=0
mkdir -p "$work"
: > "$results"

record() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$results"; echo "== $1: $2 ($3)"; }

# step NAME DETAIL COMMAND...: the command's output goes to a log, and the end
# of the log is printed.
step() {
    local name=$1 detail=$2 log
    shift 2
    log="$work/${name//[^A-Za-z0-9._-]/_}.log"
    echo "::group::$name"
    if "$@" > "$log" 2>&1; then
        tail -n 5 "$log"
        echo "::endgroup::"
        record "$name" pass "$detail"
    else
        tail -n 60 "$log"
        echo "::endgroup::"
        record "$name" fail "$detail; see $(basename "$log")"
        failed=1
        return 1
    fi
}
