#!/usr/bin/env bash
# Tests dependabot-target.sh against a throwaway bare repo standing in for GitHub. It keeps Go bumps
# going to the newest release branch, so a wrong pass sends them to a branch that never ships again.
set -euo pipefail

script=$(cd "$(dirname "$0")" && pwd)/dependabot-target.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git init -q --bare "$tmp/remote.git"
git init -q -b main "$tmp/repo"
cd "$tmp/repo"
git -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
git remote add origin "$tmp/remote.git"
git push -q origin main
branch() { git push -q origin "main:refs/heads/$1"; }

# config <target-branch>...: writes a dependabot.yml with one gomod entry for each target.
config() {
    {
        echo "version: 2"
        echo "updates:"
        echo "  - package-ecosystem: github-actions"
        echo "    directory: /"
        for target in "$@"; do
            echo "  - package-ecosystem: gomod"
            echo "    directory: /WireGuard"
            echo "    target-branch: $target"
        done
    } > "$tmp/dependabot.yml"
}
fail() { echo "dependabot-target.sh $*" >&2; exit 1; }
run() {
    status=0
    err=$("$script" "$tmp/dependabot.yml" "${1:-origin}" 2>&1 > /dev/null) || status=$?
}
passes() {
    run
    [[ $status == 0 && -z $err ]] || fail "$*: want a pass, got exit $status and '$err'"
}
# refused <stderr> [remote]: fails and says <stderr>.
refused() {
    run "${2:-origin}"
    [[ $status != 0 && $err == "$1" ]] || fail "want a failure saying '$1', got exit $status and '$err'"
}

config release-1.9
refused "no release branch on origin"
branch release-1.9
passes "the only release branch"
branch release-1.10
refused "$tmp/dependabot.yml sends Go bumps to release-1.9, but the newest release branch is release-1.10"
config release-1.10
passes "1.10 is after 1.9, not before it"
branch release-1.8 # a branch for an older version, cut later
passes "an older version cut later"
branch release-notes
branch dependabot/go_modules/WireGuard/release-1.11/go-x
branch release-1.11.1
passes "branches that only start with release-"
config release-1.9
refused "$tmp/dependabot.yml sends Go bumps to release-1.9, but the newest release branch is release-1.10"
config
refused "want one target-branch in $tmp/dependabot.yml, found none"
config release-1.10 release-1.10
refused "want one target-branch in $tmp/dependabot.yml, found release-1.10, release-1.10"
# With no arguments, the way the workflow runs it: .github/dependabot.yml and origin.
config release-1.10
mkdir .github
cp "$tmp/dependabot.yml" .github/dependabot.yml
status=0
"$script" 2> "$tmp/err" || status=$?
[[ $status == 0 && ! -s $tmp/err ]] || fail "with no arguments: want a pass, got exit $status and '$(< "$tmp/err")'"
run "$tmp/nowhere.git"
[[ $status != 0 ]] || fail "with a remote it can't reach: want a failure"
echo "dependabot-target.sh: all passed"
