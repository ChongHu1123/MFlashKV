#!/usr/bin/env bash
# Prints a results file of build.sh or guest-target.sh as a Markdown table.
#
# usage: summary.sh TITLE RESULTS_FILE
set -euo pipefail

title=${1:?usage: summary.sh TITLE RESULTS_FILE}
file=${2:?}
echo "### $title"
echo
if [ ! -s "$file" ]; then
    echo "No results were written."
    exit 0
fi
echo "| Step | Result | Detail |"
echo "| --- | --- | --- |"
awk -F '\t' '{ printf "| %s | %s | %s |\n", $1, $2, $3 }' "$file"
