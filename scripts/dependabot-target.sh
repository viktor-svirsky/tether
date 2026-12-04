#!/usr/bin/env bash
# Fails unless dependabot.yml sends Go bumps to the newest release-X.Y branch on <remote>. A Go bump
# goes to the next release (#147), and Dependabot reads only main's copy, so a release branch started
# without repointing it sends bumps to a branch that never ships again.
#   dependabot-target.sh [file] [remote]   (defaults: .github/dependabot.yml, origin)
set -euo pipefail

file=${1:-.github/dependabot.yml}
remote=${2:-origin}
targets=$(awk '$1 == "target-branch:" { print $2 }' "$file")
[[ -n $targets ]] || { echo "want one target-branch in $file, found none" >&2; exit 1; }
[[ $targets != *$'\n'* ]] || { echo "want one target-branch in $file, found ${targets//$'\n'/, }" >&2; exit 1; }
heads=$(git ls-remote --heads "$remote" 'release-*')
newest=$(awk '$2 ~ /^refs\/heads\/release-[0-9]+\.[0-9]+$/ { sub("^refs/heads/", "", $2); print $2 }' <<< "$heads" \
    | sort -V | tail -1)
[[ -n $newest ]] || { echo "no release branch on $remote" >&2; exit 1; }
[[ $targets == "$newest" ]] || { echo "$file sends Go bumps to $targets, but the newest release branch is $newest" >&2; exit 1; }
