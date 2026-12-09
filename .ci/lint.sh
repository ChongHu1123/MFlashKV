#!/usr/bin/env bash
# Lints what a branch adds to upstream: the lines and the commits between
# upstream's main and the branch. What upstream already holds is not checked,
# so a branch is not failed for a typo it did not write.
#
# usage: lint.sh SOURCE_DIR UPSTREAM_REPOSITORY
# SOURCE_DIR is a full clone (not a shallow one) with the branch checked out;
# UPSTREAM_REPOSITORY is owner/name. Needs codespell and git-clang-format.
# Writes one line per check to $CI_RESULTS (default ./results.tsv).
set -uo pipefail

src=$(realpath "${1:?usage: lint.sh SOURCE_DIR UPSTREAM_REPOSITORY}")
upstream=${2:?usage: lint.sh SOURCE_DIR UPSTREAM_REPOSITORY}
work=${CI_WORK:-$PWD/ci-work}
results=${CI_RESULTS:-$PWD/results.tsv}
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
subject_max=${LINT_SUBJECT_MAX:-72}
cd "$src" || exit 1

if ! git fetch -q "https://github.com/$upstream.git" main; then
    record "base" fail "could not fetch $upstream main"
    exit 1
fi
base=$(git merge-base FETCH_HEAD HEAD) || { record "base" fail "no commit in common with $upstream main"; exit 1; }
commits=$(git rev-list --count "$base..HEAD")
if [ "$commits" = 0 ]; then
    record "lint" skip "nothing on top of $upstream main"
    exit 0
fi
record "base" pass "$commits commit(s) on $upstream main at ${base:0:7}"

# The lines the branch adds, each file's under its name.
spelling() {
    local file hits bad=0
    while IFS= read -r file; do
        hits=$(git diff -U0 "$base" HEAD -- "$file" | grep '^+' | grep -v '^+++' | cut -c2- | codespell - 2>&1) || true
        [ -z "$hits" ] && continue
        echo "$file:"
        echo "$hits"
        bad=1
    done < <(git diff --name-only --diff-filter=AM "$base" HEAD)
    [ "$bad" = 0 ]
}
commit_spelling() {
    git log --format='%s%n%n%b' "$base..HEAD" | codespell -
}
whitespace() { git diff --check "$base" HEAD; }
signed_off() {
    local sha bad=0
    for sha in $(git rev-list "$base..HEAD"); do
        git log -1 --format=%B "$sha" | grep -q '^Signed-off-by: ' && continue
        echo "no Signed-off-by: $(git log -1 --format='%h %s' "$sha")"
        bad=1
    done
    [ "$bad" = 0 ]
}
subjects() {
    local bad=0 line
    while IFS= read -r line; do
        [ "${#line}" -le $((subject_max + 8)) ] && continue
        echo "subject over $subject_max characters: $line"
        bad=1
    done < <(git log --format='%h %s' "$base..HEAD")
    [ "$bad" = 0 ]
}

step "spelling" "codespell on the added lines" spelling
step "commit spelling" "codespell on the commit messages" commit_spelling
step "whitespace" "git diff --check" whitespace
step "signed-off" "every commit has a Signed-off-by" signed_off
step "subjects" "no subject over $subject_max characters" subjects

# Not a failure: upstream's own files do not follow its .clang-format, and the
# result moves with the clang-format version.
if [ -f .clang-format ]; then
    git clang-format --diff "$base" HEAD -- > "$work/clang-format.diff" 2>&1 || true
    hunks=$(grep -c '^@@' "$work/clang-format.diff")
    if [ "$hunks" = 0 ]; then
        record "clang-format" pass "the changed lines follow .clang-format"
    else
        record "clang-format" warn "$hunks hunk(s) of the changed lines differ from .clang-format; see clang-format.diff ($(clang-format --version | grep -o 'version [0-9.]*'))"
    fi
fi
exit "$failed"
