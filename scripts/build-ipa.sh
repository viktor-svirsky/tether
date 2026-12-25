#!/usr/bin/env bash
# Builds a Tether.ipa with no signing identity for people who sign it themselves (SideStore, AltStore, Feather, a paid
# certificate). The release workflow runs it, and it works the same on any Mac with Xcode:
#   scripts/build-ipa.sh 1.2.0 out/
# Writes out/Tether.ipa and out/LICENSES.txt, the licenses of the code inside it (also in the app),
# out/Tether-dSYMs.zip, the symbols the stats' crash stacks are read with (#431), and out/xcodebuild.log.
# The build number is the commit count (see project.yml), so it needs the full git history.
set -euo pipefail

(( $# == 2 )) || { echo "usage: build-ipa.sh <version> <output dir>" >&2; exit 2; }
version=$1
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "the version is X.Y.Z, not '$version'" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cd "$root"
# A shallow clone cuts HEAD's history short and gives too low a build number. Only a cut in HEAD's own
# history counts: a reused checkout can list commits from elsewhere as shallow.
shallow=$(git rev-parse --git-path shallow)
if [[ -f $shallow ]] && grep -qxFf "$shallow" <(git rev-list HEAD); then
    echo "a shallow clone gives the wrong build number, fetch the full history" >&2
    exit 1
fi

xcodegen generate --quiet
# Where anonymous stats go (#431), from release.yml. Without both, the app sends nothing. Only
# whether they're set is printed: the key is public by nature, but the log needn't carry it.
if [[ -n ${TETHER_STATS_URL:-} && -n ${TETHER_STATS_KEY:-} ]]; then echo "stats: on"; else echo "stats: nowhere to send"; fi
# The whole log goes to out/xcodebuild.log, and a failed build prints its errors and its end (#146).
log=$out/xcodebuild.log
if ! xcodebuild archive -project Tether.xcodeproj -scheme Tether -configuration Release \
    -destination generic/platform=iOS -archivePath "$work/Tether.xcarchive" -derivedDataPath "$work/dd" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= MARKETING_VERSION="$version" \
    TETHER_STATS_URL="${TETHER_STATS_URL:-}" TETHER_STATS_KEY="${TETHER_STATS_KEY:-}" \
    LD_GENERATE_MAP_FILE=YES \
    > "$log" 2>&1; then
    awk '/(^| )error: / && n++ < 20' "$log" >&2
    tail -20 "$log" >&2
    echo "xcodebuild failed, the whole log is $log" >&2
    exit 1
fi
tail -3 "$log"

app=$work/Tether.xcarchive/Products/Applications/Tether.app
[[ $(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Info.plist") == "$version" ]] \
    || { echo "the app's version isn't $version" >&2; exit 1; }
build=$(git rev-list --count HEAD)
[[ $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$app/Info.plist") == "$build" ]] \
    || { echo "the app's build number isn't $build, the commit count" >&2; exit 1; }
[[ $(lipo -archs "$app/Tether") == arm64 ]] || { echo "the app isn't arm64 only" >&2; exit 1; }
# Signing tools re-sign whatever they get, but an ad-hoc or development signature from a build machine
# has no business in a release.
if codesign -d "$app" 2>/dev/null; then
    echo "the app is signed, it should be unsigned" >&2
    exit 1
fi

# The app contains the Go modules' code, and their licenses ask for their text to go with it. The list
# comes from what the iOS build links, so a new module brings its license along.
licenses=$out/LICENSES.txt
{
    echo "Tether"
    echo
    cat LICENSE
    GOOS=ios GOARCH=arm64 CGO_ENABLED=1 go -C WireGuard list -deps \
        -f '{{with .Module}}{{if not .Main}}{{.Path}} {{.Version}} {{.Dir}}{{end}}{{end}}' . | sort -u |
        while read -r module modversion dir; do
            files=$(find "$dir" -maxdepth 1 -type f \( -iname 'licen[cs]e*' -o -iname 'copying*' -o -iname 'notice*' \))
            [[ -n $files ]] || { echo "$module has no license file" >&2; exit 1; }
            for file in $files; do
                printf '\n\n%s %s, %s\n\n' "$module" "$modversion" "$(basename "$file")"
                cat "$file"
            done
        done
} > "$licenses"
cp "$licenses" "$app/"

# The build itself stays unsigned, as checked above. This ad-hoc signature has no identity and is
# there only so the entitlements travel: SideStore, AltStore and other signers read the app group from
# it and keep it when they sign, and without it the widgets have no way to Tether's state. The
# extension first, since the app's signature covers it.
appex=$app/PlugIns/TetherWidgets.appex
[[ $(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$appex/Info.plist") == "$build" ]] \
    || { echo "the widget extension's build number isn't $build, the app's" >&2; exit 1; }
# The entitlements files name the group by $(APP_BUNDLE_ID), which Xcode fills in only when it signs.
group=$(/usr/libexec/PlistBuddy -c "Print :TetherAppGroup" "$app/Info.plist")
[[ $group =~ ^group\.[A-Za-z0-9.-]+$ ]] || { echo "the app's group is '$group', not group.<bundle ID>" >&2; exit 1; }
# The widgets open the group their own Info.plist names (SharedGroup in WidgetState.swift), and
# their privacy manifest gives only its reason, so it has to be the one they're signed into.
[[ $(/usr/libexec/PlistBuddy -c "Print :TetherAppGroup" "$appex/Info.plist") == "$group" ]] \
    || { echo "the widget extension's TetherAppGroup isn't $group, the app's" >&2; exit 1; }
# SharedGroup takes a signer's ALTAppGroups over TetherAppGroup, so neither plist may ship one: a
# signer adds it when it signs, for the group it signs both bundles into.
for plist in "$app/Info.plist" "$appex/Info.plist"; do
    if /usr/libexec/PlistBuddy -c "Print :ALTAppGroups" "$plist" >/dev/null 2>&1; then
        echo "$plist has ALTAppGroups, which only a signer adds" >&2; exit 1
    fi
done
for file in Widgets/TetherWidgets.entitlements Sources/Tether.entitlements; do
    sed 's/group\.\$(APP_BUNDLE_ID)/'"$group"'/' "$file" > "$work/$(basename "$file")"
    # A file that no longer names the group that way would be signed in with the placeholder.
    grep -qF "<string>$group</string>" "$work/$(basename "$file")" || { echo "$file doesn't name the group as group.\$(APP_BUNDLE_ID)" >&2; exit 1; }
done
codesign -f -s - --entitlements "$work/TetherWidgets.entitlements" "$appex"
codesign -f -s - --entitlements "$work/Tether.entitlements" "$app"
# A signature that dropped the group ships widgets that can only say No data, so read it back.
for bin in "$appex" "$app"; do
    # Under set -e a failing codesign would end the script here with no word: read as nothing, the
    # check below says what's wrong.
    signed=$(codesign -d --entitlements - --xml "$bin" 2>/dev/null) || signed=""
    [[ $signed == *"<string>$group</string>"* ]] || { echo "$bin is signed without the app group $group" >&2; exit 1; }
done

# The archive's own symbols, kept with the release: a crash stack names each binary by its UUID, and
# only this build's dSYMs have those UUIDs, so a rebuild of the same version can't stand in for them.
dsyms=$work/Tether.xcarchive/dSYMs
[[ -d $dsyms/Tether.app.dSYM ]] || { echo "the archive has no Tether.app.dSYM" >&2; exit 1; }
# Apple's, through xcrun: Homebrew's dwarfdump, ahead of it on PATH, has no --uuid.
uuid=$(xcrun dwarfdump --uuid "$app/Tether" | awk '{print $2}')
xcrun dwarfdump --uuid "$dsyms/Tether.app.dSYM" | grep -qF "$uuid" || { echo "Tether.app.dSYM isn't the app's ($uuid)" >&2; exit 1; }
rm -f "$out/Tether-dSYMs.zip"
(cd "$dsyms" && zip -qry "$out/Tether-dSYMs.zip" .)
# Each bundle carries a privacy manifest that declares what its executable links (#429). plutil
# -lint first, as TN3181 says, to check each is a valid plist the way Apple's tools read it: Python's
# plistlib skips XML elements it doesn't know, so the check below is no proof of that on its own.
# macOS's plutil by its path, since a Swift toolchain on PATH can bring another one.
/usr/bin/plutil -lint "$app/PrivacyInfo.xcprivacy" "$appex/PrivacyInfo.xcprivacy"
# Both are signed into the app group, read back above, so each one's defaults need its reason. While
# the widgets are GROUP_ONLY they give only the group's: their executable can't show which suite they
# open, so first read their source for it (WidgetSourceTests). TETHER_GENERATED_PROJECT=1 has it take
# the files the widgets compile from the project generated above, and they're checked against what
# the build used: the Swift files Xcode handed the compiler, generated ones included, and the objects
# LD_GENERATE_MAP_FILE had the linker list, which may hold nothing else but Xcode's own. Widgets that
# give their own store's reason too need none of it.
one() { # The one file under the build named $1.
    local found
    found=$(find "$work/dd" -name "$1")
    [[ -n $found && $found != *$'\n'* ]] || { echo "the build has no one $1: '$found'" >&2; exit 1; }
    echo "$found"
}
# It prints yes or no. Anything else, or a failed run, is the check failing, which mustn't read as
# "skip it".
grouponly=$(python3 "$root/scripts/check_privacy_manifest.py" --group-only TetherWidgets.appex) || grouponly=failed
[[ $grouponly == yes || $grouponly == no ]] || { echo "can't tell whether the widgets are GROUP_ONLY: '$grouponly'" >&2; exit 1; }
if [[ $grouponly == yes ]]; then
    swiftfiles=$(one TetherWidgets.SwiftFileList)
    linkmap=$(one 'TetherWidgets-LinkMap-*-arm64.txt')
    developer=$(xcode-select -p)
    [[ -d $developer/Platforms/iPhoneOS.platform ]] || { echo "'$developer' isn't Xcode's developer folder" >&2; exit 1; }
    TETHER_GENERATED_PROJECT=1 TETHER_WIDGET_SWIFT_FILES=$swiftfiles TETHER_WIDGET_LINK_MAP=$linkmap \
        TETHER_DEVELOPER_DIR=$developer python3 "$root/scripts/test_check_privacy_manifest.py" WidgetSourceTests
fi
python3 "$root/scripts/check_privacy_manifest.py" --app-group "$app" "$appex"

mkdir "$work/Payload"
cp -R "$app" "$work/Payload/"
rm -f "$out/Tether.ipa"
(cd "$work" && zip -qry "$out/Tether.ipa" Payload)
echo "$out/Tether.ipa"
