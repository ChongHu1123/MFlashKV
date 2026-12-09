#!/usr/bin/env bash
# Lints the CI itself: the scripts in .ci/ and the files in .github/.
#
# usage: lint-ci.sh [REPOSITORY_ROOT]
# Needs shellcheck, actionlint, yamllint and codespell.
# Writes one line per check to $CI_RESULTS (default ./results.tsv).
set -uo pipefail

root=$(realpath "${1:-.}")
work=${CI_WORK:-$PWD/ci-work}
results=${CI_RESULTS:-$PWD/results.tsv}
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
cd "$root" || exit 1

yaml_rules='{extends: default, rules: {line-length: disable, document-start: disable,
    truthy: {check-keys: false}, comments: {min-spaces-from-content: 1}}}'
scripts() { shellcheck -x -S warning .ci/*.sh; }
syntax() {
    local f
    for f in .ci/*.sh; do bash -n "$f" || return 1; done
}
# actionlint also runs shellcheck on each workflow step's script.
workflows() { actionlint .github/workflows/*.yml; }
yaml() { yamllint -s -d "$yaml_rules" .github; }
spelling() { codespell .ci .github; }
patches() {
    local p
    for p in .ci/patches/*.patch; do
        [ -e "$p" ] || continue
        git apply --stat "$p" > /dev/null || { echo "$p is not a patch git can read"; return 1; }
    done
}

step "bash syntax" "bash -n on .ci/*.sh" syntax
step "shellcheck" "$(shellcheck --version | sed -n 's/^version: //p'), warnings and up" scripts
step "actionlint" "$(actionlint -version | head -n 1) on the workflows" workflows
step "yamllint" "$(yamllint --version | grep -o '[0-9.]*$') on .github" yaml
step "codespell" "$(codespell --version) on .ci and .github" spelling
step "patches" "git can read each of .ci/patches" patches
exit "$failed"
