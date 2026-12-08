#!/usr/bin/env bash
# Resolves a ref list to the matrix the CI workflow runs: one JSON object per
# branch, with the commit it is at now.
#
# usage: refs.sh LIST_FILE UPSTREAM_REPOSITORY FORK_REPOSITORY
# Repositories are owner/name. Prints {"include":[{repository,ref,sha,slug}...]}.
set -euo pipefail

list=${1:?usage: refs.sh LIST_FILE UPSTREAM_REPOSITORY FORK_REPOSITORY}
upstream=${2:?}
fork=${3:?}
max=${CI_MAX_REFS:-12}

entries=()
while read -r where pattern _; do
    case $where in
        '' | '#'*) continue ;;
        upstream) repository=$upstream ;;
        fork) repository=$fork ;;
        *) echo "::error file=$list::unknown repository '$where'; use upstream or fork" >&2; exit 1 ;;
    esac
    found=$(git ls-remote "https://github.com/$repository.git" "refs/heads/$pattern")
    if [ -z "$found" ]; then
        echo "::warning::$repository has no branch matching $pattern" >&2
        continue
    fi
    while read -r sha name; do
        ref=${name#refs/heads/}
        slug=$(printf '%s-%s' "$where" "$ref" | tr -c 'A-Za-z0-9._\n' '-')
        entries+=("{\"repository\":\"$repository\",\"ref\":\"$ref\",\"sha\":\"$sha\",\"slug\":\"$slug\"}")
    done <<< "$found"
done < "$list"

if [ "${#entries[@]}" -eq 0 ]; then
    echo "::error::$list names no branch that exists" >&2
    exit 1
fi
if [ "${#entries[@]}" -gt "$max" ]; then
    echo "::error::$list names ${#entries[@]} branches; at most $max are run" >&2
    exit 1
fi
(IFS=,; printf '{"include":[%s]}\n' "${entries[*]}")
