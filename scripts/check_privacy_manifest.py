#!/usr/bin/env python3
"""Checks that each bundle's PrivacyInfo.xcprivacy declares the required-reason API categories its
executable links (#429).

    python3 scripts/check_privacy_manifest.py path/to/Tether.app path/to/TetherWidgets.appex

build-ipa.sh runs it on the built app and widget extension. It reads the executable's undefined
symbols (`nm -u`), which cover the C functions the Go server and Swift call directly and the
Objective-C classes Swift uses, like NSUserDefaults. An API reached through an Objective-C method,
like ProcessInfo.systemUptime, has no symbol of its own, so those are declared by hand.

The API lists are Apple's, from "Describing use of required reason API"
(developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api).
"""
import plistlib
import subprocess
import sys
from pathlib import Path

# Category: the symbols that put an executable in it.
CATEGORIES = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": {
        "stat", "fstat", "fstatat", "lstat", "getattrlist", "getattrlistbulk", "fgetattrlist", "getattrlistat",
    },
    "NSPrivacyAccessedAPICategorySystemBootTime": {"mach_absolute_time"},
    "NSPrivacyAccessedAPICategoryDiskSpace": {
        "statfs", "statvfs", "fstatfs", "fstatvfs", "getattrlist", "fgetattrlist", "getattrlistat",
    },
    "NSPrivacyAccessedAPICategoryUserDefaults": {"OBJC_CLASS_$_NSUserDefaults"},
}


def name(symbol):
    """`_stat$INODE64` and `_stat` are both stat; an Objective-C class keeps its `$_`."""
    symbol = symbol.strip()
    if symbol.startswith("_"):
        symbol = symbol[1:]
    if symbol.startswith("OBJC_CLASS_$_"):
        return symbol
    return symbol.split("$", 1)[0]


def needed(symbols):
    """Each category the symbols put an executable in, with the symbols that did."""
    names = {name(s) for s in symbols}
    return {category: sorted(names & apis) for category, apis in CATEGORIES.items() if names & apis}


def declared(manifest):
    """The categories a manifest declares with at least one reason."""
    return {
        entry.get("NSPrivacyAccessedAPIType")
        for entry in manifest.get("NSPrivacyAccessedAPITypes", [])
        if entry.get("NSPrivacyAccessedAPITypeReasons")
    }


def problems(symbols, manifest):
    """What's wrong, as lines to print. Empty when the manifest covers what the executable links."""
    out = []
    if manifest.get("NSPrivacyTracking") is not False:
        out.append("NSPrivacyTracking isn't false")
    have = declared(manifest)
    for category, used in sorted(needed(symbols).items()):
        if category not in have:
            out.append(f"links {', '.join(used)} but doesn't declare {category}")
    return out


def undefined_symbols(executable):
    return subprocess.run(["xcrun", "nm", "-u", "-j", str(executable)], check=True, capture_output=True, text=True).stdout.split()


def check(bundle):
    bundle = Path(bundle)
    manifest_path = bundle / "PrivacyInfo.xcprivacy"
    if not manifest_path.is_file():
        return [f"{bundle.name} has no PrivacyInfo.xcprivacy"]
    manifest = plistlib.loads(manifest_path.read_bytes())
    executable = bundle / plistlib.loads((bundle / "Info.plist").read_bytes())["CFBundleExecutable"]
    symbols = undefined_symbols(executable)
    found = needed(symbols)
    print(f"{bundle.name}: links {', '.join(f'{c} ({len(s)})' for c, s in sorted(found.items())) or 'no required-reason API by symbol'}")
    return [f"{bundle.name} {p}" for p in problems(symbols, manifest)]


def main(bundles):
    if not bundles:
        print("usage: check_privacy_manifest.py <bundle>...", file=sys.stderr)
        return 2
    errors = [p for b in bundles for p in check(b)]
    for e in errors:
        print(f"error: {e}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
