#!/usr/bin/env python3
"""Checks that each bundle's PrivacyInfo.xcprivacy declares the required-reason API categories its
executable links (#429).

    python3 scripts/check_privacy_manifest.py [--app-group] path/to/Tether.app path/to/TetherWidgets.appex

build-ipa.sh runs it on the built app and widget extension, with --app-group once it has read the
group back from both signatures. Then a bundle that links UserDefaults has to give 1C8F.1, Apple's
reason for defaults shared within an app group, which is how the widgets read the app's state.

It reads the executable's undefined symbols (`nm -u`), which cover the C functions the Go server and
Swift call directly, the Objective-C classes Swift uses, like NSUserDefaults, and SwiftUI's
AppStorage, which reaches UserDefaults inside SwiftUI. Foundation's keys, like URLResourceKey.contentModificationDateKey, are
exported constants, so they have symbols. An API that's an Objective-C method, like
ProcessInfo.systemUptime, has none, so for those it reads the executable's selector names (SELECTORS).
That covers UserDefaults reached through an instance some other code passed in, too, which needs no
class symbol: its own selectors, like boolForKey:, count.

A category counts as declared only when its reasons are a nonempty list of Apple's codes for that
category that an app like Tether can use.

getattrlist and its variants are in two categories, file timestamp and disk space, and which one a
call falls in depends on the attributes it asks for, which the symbol doesn't show. So a bundle that
links one has to declare both, unless REVIEWED has an approval from someone who read the calls. An
approval names the categories the calls fall in and pins, by SHA-256, every input the bundle is
built from (BUNDLE_INPUTS): its source folders whole, so a new file counts, the Go server with its
go.sum, and the build settings. It names the toolchain the bundle was built with too: the Xcode and
SDK builds Xcode writes into the bundle's Info.plist, and the Go that builds the Go server. When any
of them changes, the approval no longer holds and the check fails until someone reads the calls
again. `--digest PATH...` prints the hashes for a new approval, and `--toolchain BUNDLE` its toolchain.
Neither bundle links one today.

A selector doesn't say whose method it is either, so it counts as a call to Apple's, unless REVIEWED
has an approval, pinned the same way, from someone who read the calls and found only the bundle's
own method by that name: an approval with no categories.

The API lists are Apple's, from "Describing use of required reason API"
(developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api).
"""
import hashlib
import json
import os
import plistlib
import struct
import subprocess
import sys
from pathlib import Path

# Mach-O's header magic numbers and the segment load command, from <mach-o/loader.h> and
# <mach-o/fat.h>.
MH_MAGIC_64_LE = b"\xcf\xfa\xed\xfe"
FAT_MAGIC, FAT_MAGIC_64 = 0xCAFEBABE, 0xCAFEBABF
LC_SEGMENT_64 = 0x19

# Category: the symbols that put an executable in it.
CATEGORIES = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": {
        "stat", "fstat", "fstatat", "lstat", "getattrlistbulk",
        # FileAttributeKey.creationDate and .modificationDate, URLResourceKey.creationDateKey and
        # .contentModificationDateKey
        "NSFileCreationDate", "NSFileModificationDate", "NSURLCreationDateKey", "NSURLContentModificationDateKey",
        "@selector(fileModificationDate)",
    },
    "NSPrivacyAccessedAPICategorySystemBootTime": {"mach_absolute_time", "@selector(systemUptime)"},
    "NSPrivacyAccessedAPICategoryActiveKeyboards": {"@selector(activeInputModes)"},
    "NSPrivacyAccessedAPICategoryDiskSpace": {
        "statfs", "statvfs", "fstatfs", "fstatvfs",
        # URLResourceKey's volume capacity keys, FileAttributeKey.systemFreeSize and .systemSize
        "NSURLVolumeAvailableCapacityKey", "NSURLVolumeAvailableCapacityForImportantUsageKey",
        "NSURLVolumeAvailableCapacityForOpportunisticUsageKey", "NSURLVolumeTotalCapacityKey",
        "NSFileSystemFreeSize", "NSFileSystemSize",
    },
    "NSPrivacyAccessedAPICategoryUserDefaults": {
        "OBJC_CLASS_$_NSUserDefaults",
        # NSUserDefaults' own instance methods, for an instance some other code passed in. Its
        # objectForKey:, setObject:forKey: and removeObjectForKey: are NSDictionary's and NSCache's
        # too, so they'd count any dictionary: a bundle that only reaches defaults through those
        # still has its class, or one of these, to give it away.
        "@selector(boolForKey:)", "@selector(integerForKey:)", "@selector(floatForKey:)",
        "@selector(doubleForKey:)", "@selector(stringForKey:)", "@selector(arrayForKey:)",
        "@selector(dictionaryForKey:)", "@selector(dataForKey:)", "@selector(stringArrayForKey:)",
        "@selector(URLForKey:)", "@selector(setBool:forKey:)", "@selector(setInteger:forKey:)",
        "@selector(setFloat:forKey:)", "@selector(setDouble:forKey:)", "@selector(setURL:forKey:)",
        "@selector(registerDefaults:)", "@selector(initWithSuiteName:)", "@selector(addSuiteNamed:)",
        "@selector(removeSuiteNamed:)", "@selector(persistentDomainForName:)",
        "@selector(setPersistentDomain:forName:)", "@selector(removePersistentDomainForName:)",
        "@selector(volatileDomainForName:)", "@selector(objectIsForcedForKey:)",
    },
}

# Apple's APIs that are Objective-C methods, like ProcessInfo.systemUptime, UIDocument's
# fileModificationDate, UITextInputMode.activeInputModes and UserDefaults' own: the @selector(...)
# entries above. They have no symbol, but a call keeps its selector's name in the executable's
# __TEXT,__objc_methname section, so the check reads that and counts it as a symbol. A selector
# doesn't say whose method it is. Apple's class isn't a sign either way: a call on an object the
# caller passed in needs no class symbol, and Tether's own class could have a method by the same
# name. So a selector counts, unless REVIEWED says it's the bundle's own: see the top.
SELECTORS = sorted(api[len("@selector("):-1] for apis in CATEGORIES.values() for api in apis if api.startswith("@selector("))

# Swift's mangled symbols name their types inside one long string, so these are found by a part of
# it: SwiftUI's AppStorage reads and writes UserDefaults inside SwiftUI, and a bundle that uses only
# that links no NSUserDefaults of its own. Category: {part of the mangled name: what to print}.
MANGLED = {
    "NSPrivacyAccessedAPICategoryUserDefaults": {"7SwiftUI10AppStorageV": "SwiftUI.AppStorage"},
}

# The symbols in two categories, and their categories: see the top.
SHARED = {"getattrlist", "fgetattrlist", "getattrlistat"}
SHARED_CATEGORIES = ("NSPrivacyAccessedAPICategoryDiskSpace", "NSPrivacyAccessedAPICategoryFileTimestamp")

# The symbols an approval in REVIEWED can be for: the shared ones and the selectors.
REVIEWABLE = SHARED | {f"@selector({s})" for s in SELECTORS}

# Bundle: {symbol in REVIEWABLE: an approval}. An approval is {"categories": [the ones its calls fall
# in], "sources": {path from the repo root: digest(path)}}, covering each of the bundle's BUNDLE_INPUTS.
# A shared symbol's calls fall in one or both of its categories. A selector's are Apple's method, in
# its category, or the bundle's own, in none. An approval also has "toolchain": what toolchain()
# reads from the bundle it covers. Neither bundle needs an approval today.
REVIEWED = {
    "Tether.app": {},
    "TetherWidgets.appex": {},
}

# Bundle: what its executable is built from: project.yml's sources for its target and the build
# settings themselves (project.yml, the script that builds the IPA, and the action that pins the
# Xcode, Go and XcodeGen versions), so a change to how it's built, like a new framework, flag or
# Xcode, voids an approval too. For the app also the Go server it links
# (WireGuard/, with go.mod and go.sum for its dependencies) and the script that builds it.
BUILD = ("project.yml", "scripts/build-ipa.sh", ".github/actions/build-tools/action.yml")
BUNDLE_INPUTS = {
    "Tether.app": ("Sources", "WireGuard", "scripts/build-wireguard.sh", *BUILD),
    "TetherWidgets.appex": ("Widgets", "Sources/TetherShared.swift", "Sources/WidgetState.swift", "Sources/Copy.swift", *BUILD),
}

# Left out of a folder's digest, as paths from the repo root: the Go server's build output, which
# build-wireguard.sh makes from the rest of WireGuard/ and git ignores. Everything else counts, a
# folder named build inside Sources/ included, because XcodeGen compiles what's there. Finder's
# .DS_Store files are left out wherever they are, being neither code nor in git.
SKIPPED = {"WireGuard/build"}
SKIPPED_NAMES = {".DS_Store"}

ROOT = Path(__file__).resolve().parent.parent

# Apple's reason for UserDefaults shared within an app group: the widgets read what the app writes.
APP_GROUP_REASON = "1C8F.1"

# Bundle: for a category it links, the reasons its manifest has to give, from reading its calls, when
# the symbol alone can't tell which reason applies. In Apple's words, for the app:
# - CA92.1, defaults "only accessible to the app itself": its own settings in UserDefaults.standard
#   and @AppStorage (CopiedToast, Model, SettingsView).
# - C617.1, metadata "of files inside the app container": the log's size, in Caches (DebugLog).
# - 35F9.1, boot time "to measure the amount of time that has elapsed between events that occurred
#   within the app or to perform calculations to enable timers": the Go runtime's clock.
# The widgets read only the app group's defaults, which --app-group covers.
BUNDLE_REASONS = {
    "Tether.app": {
        "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1"},
        "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1"},
        "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1"},
    },
}

# Category: the reason codes Apple approves for it, from the NSPrivacyAccessedAPITypeReasons
# reference, leaving out the ones that can't fit Tether: 0A2A.1 and C56D.1 are only for third-party
# SDKs, B728.1 only for health research apps, and 3EC4.1 only for custom keyboard apps.
REASONS = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": {"DDA9.1", "C617.1", "3B52.1"},
    "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1", "8FFB.1", "3D61.1"},
    "NSPrivacyAccessedAPICategoryDiskSpace": {"85F4.1", "E174.1", "7D9E.1"},
    "NSPrivacyAccessedAPICategoryActiveKeyboards": {"54BD.1"},
    "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1", "1C8F.1", "AC6B.1"},
}


def name(symbol):
    """`_stat$INODE64` and `_stat` are both stat; an Objective-C class keeps its `$_`."""
    symbol = symbol.strip()
    if symbol.startswith("_"):
        symbol = symbol[1:]
    if symbol.startswith("OBJC_CLASS_$_"):
        return symbol
    return symbol.split("$", 1)[0]


def digest(path, root=ROOT):
    """A file's SHA-256, or a folder's: the SHA-256 of each file under it, by its path inside, so a
    file added, removed, renamed or changed anywhere in it changes the digest. SKIPPED is left out."""
    if path.is_file():
        return hashlib.sha256(path.read_bytes()).hexdigest()
    top = root.resolve()
    lines = []
    for file in sorted(path.rglob("*")):
        inside = file.relative_to(path)
        from_root = file.resolve().relative_to(top).as_posix() if top in file.resolve().parents else ""
        if (file.name in SKIPPED_NAMES or not file.is_file()
                or any(from_root == s or from_root.startswith(s + "/") for s in SKIPPED)):
            continue
        lines.append(f"{inside.as_posix()}\0{hashlib.sha256(file.read_bytes()).hexdigest()}\n")
    return hashlib.sha256("".join(lines).encode()).hexdigest()


def reviewable(symbol):
    """The categories an approval for symbol can name, and whether it can name none."""
    if symbol in SHARED:
        return SHARED_CATEGORIES, False
    return tuple(c for c, apis in CATEGORIES.items() if symbol in REVIEWABLE and symbol in apis), True


def approval(review, symbol, root=ROOT, inputs=()):
    """The categories that review, a bundle's entry in REVIEWED, approves for symbol, and why it
    doesn't hold when it doesn't: (categories, None), (None, why), or (None, None) for no approval.
    inputs is the bundle's entry in BUNDLE_INPUTS, which the approval has to pin, each of them."""
    entry = (review or {}).get(symbol)
    if entry is None:
        return None, None
    if isinstance(entry, Unheld):
        return None, entry.why
    if not isinstance(entry, dict):
        return None, f"REVIEWED's approval for {symbol} isn't a dictionary"
    if symbol not in REVIEWABLE:
        return None, f"REVIEWED can't approve {symbol}: only {', '.join(sorted(REVIEWABLE))}"
    categories, sources = entry.get("categories"), entry.get("sources")
    allowed, none = reviewable(symbol)
    if (not isinstance(categories, list) or (not categories and not none)
            or not all(isinstance(c, str) and c in allowed for c in categories)
            or len(set(categories)) < len(categories)):
        what = f"one or both of {' and '.join(allowed)}" if not none else f"{allowed[0]} or none"
        return None, f"REVIEWED's categories for {symbol} aren't {what}"
    if not isinstance(sources, dict) or not sources:
        return None, f"REVIEWED's approval for {symbol} pins no files"
    unpinned = [i for i in inputs if i not in sources]
    if unpinned:
        return None, f"REVIEWED's approval for {symbol} doesn't pin {', '.join(unpinned)}, which the bundle is built from"
    top = root.resolve()
    for path, pin in sorted(sources.items(), key=lambda item: str(item[0])):
        if not isinstance(path, str) or not path or Path(path).is_absolute() or top not in (top / path).resolve().parents:
            return None, f"REVIEWED's approval for {symbol} pins {path!r}, which isn't a path in the repo"
        pinned = (top / path).resolve()
        if not pinned.exists():
            return None, f"REVIEWED's approval for {symbol} pins {path}, which isn't there"
        if digest(pinned, top) != pin:
            return None, f"{path} changed since REVIEWED approved {symbol}: read its calls again"
    return set(categories), None


# What toolchain() reads, and where: the Xcode and SDK builds from the bundle's Info.plist, which
# Xcode writes when it builds the bundle, and the Go that builds the Go server.
TOOLCHAIN = ("go", "sdk", "xcode")


def go_version():
    """The Go that build-wireguard.sh builds the Go server with, as go.mod's toolchain rules pick it
    in WireGuard/, with no go.work: build-wireguard.sh turns workspaces off. None when there's no Go."""
    try:
        run = subprocess.run(["go", "-C", str(ROOT / "WireGuard"), "env", "GOVERSION"], capture_output=True, text=True,
                             env={**os.environ, "GOWORK": "off"})
    except OSError:
        return None
    return (run.stdout.strip() or None) if run.returncode == 0 else None


def toolchain(info):
    """What built a bundle, from its Info.plist and the Go here, with None for what can't be read."""
    built = {"xcode": info.get("DTXcodeBuild"), "sdk": info.get("DTSDKBuild"), "go": go_version()}
    return {k: v if isinstance(v, str) and v else None for k, v in built.items()}


class Unheld:
    """An approval that doesn't hold for this build: approval() gives its reason."""

    def __init__(self, why):
        self.why = why


def for_build(review, built):
    """review, with each approval whose toolchain isn't built, what toolchain() read from the bundle,
    swapped for an Unheld that says why. A file that changed is approval()'s to find."""
    out = {}
    for symbol, entry in (review or {}).items():
        named = entry.get("toolchain") if isinstance(entry, dict) else None
        if not isinstance(named, dict) or sorted(named) != sorted(TOOLCHAIN) or not all(isinstance(v, str) and v for v in named.values()):
            out[symbol] = Unheld(f"REVIEWED's approval for {symbol} doesn't name its toolchain ({', '.join(TOOLCHAIN)}): see --toolchain")
        elif None in built.values():
            unread = [k for k in TOOLCHAIN if built[k] is None]
            out[symbol] = Unheld(f"the bundle's {', '.join(unread)} can't be read, so REVIEWED's approval for {symbol} can't be checked")
        elif named != built:
            changed = [f"{k} {named[k]} to {built[k]}" for k in TOOLCHAIN if named[k] != built[k]]
            out[symbol] = Unheld(f"the toolchain changed since REVIEWED approved {symbol} ({', '.join(changed)}): read its calls again")
        else:
            out[symbol] = entry
    return out


def needed(symbols, review=None, root=ROOT, inputs=()):
    """Each category the symbols put an executable in, with the symbols that did. A shared symbol
    puts it in both its categories, and a selector in its own, or each in the ones review approves while
    the approval holds."""
    names = {name(s) for s in symbols}
    plain = names - REVIEWABLE
    found = {category: sorted(plain & apis) for category, apis in CATEGORIES.items() if plain & apis}
    for symbol in sorted(names & REVIEWABLE):
        categories, _ = approval(review, symbol, root, inputs)
        for category in sorted(reviewable(symbol)[0] if categories is None else categories):
            found[category] = sorted(set(found.get(category, [])) | {symbol})
    for category, parts in MANGLED.items():
        for part, label in parts.items():
            if any(s.startswith(("_$s", "$s")) and part in s for s in symbols):
                found.setdefault(category, []).append(label)
    return found


KEYS = {"NSPrivacyAccessedAPIType", "NSPrivacyAccessedAPITypeReasons"}


def bad_reasons(entry):
    """Why an entry isn't valid, or None when it is: exactly the two keys Apple's TN3183 lists, a
    category that's one of Apple's, and a nonempty list of Apple's codes for it."""
    category = entry.get("NSPrivacyAccessedAPIType")
    reasons = entry.get("NSPrivacyAccessedAPITypeReasons")
    if not isinstance(category, str):
        return f"{category!r} isn't a required-reason API category"
    if category not in REASONS:
        return f"{category} isn't a required-reason API category"
    extra = sorted(map(str, set(entry) - KEYS))
    if extra:
        return f"{category} has keys besides the type and its reasons: {', '.join(extra)}"
    if not isinstance(reasons, list) or not reasons:
        return f"{category} has no list of reasons"
    wrong = [r for r in reasons if not isinstance(r, str) or r not in REASONS[category]]
    if wrong:
        return f"{category} has reasons that aren't Apple's for it: {', '.join(map(str, wrong))}"
    if len(set(reasons)) < len(reasons):
        return f"{category} lists a reason more than once"
    return None


TOP_LEVEL = {"NSPrivacyTracking", "NSPrivacyTrackingDomains", "NSPrivacyCollectedDataTypes", "NSPrivacyAccessedAPITypes"}

# A collected data type's keys and their types, from Apple's NSPrivacyCollectedDataTypes reference.
COLLECTED = {
    "NSPrivacyCollectedDataType": str,
    "NSPrivacyCollectedDataTypeLinked": bool,
    "NSPrivacyCollectedDataTypeTracking": bool,
    "NSPrivacyCollectedDataTypePurposes": list,
}

# Apple's identifiers for a collected data type and for its purposes, from the
# NSPrivacyCollectedDataType and NSPrivacyCollectedDataTypePurposes references. Xcode builds the
# privacy report from these, so a misspelled one would leave it out.
DATA_TYPES = {f"NSPrivacyCollectedDataType{t}" for t in (
    "Name", "EmailAddress", "PhoneNumber", "PhysicalAddress", "OtherUserContactInfo",
    "Health", "Fitness", "PaymentInfo", "CreditInfo", "OtherFinancialInfo",
    "PreciseLocation", "CoarseLocation", "SensitiveInfo", "Contacts",
    "EmailsOrTextMessages", "PhotosorVideos", "AudioData", "GameplayContent", "CustomerSupport",
    "OtherUserContent", "BrowsingHistory", "SearchHistory", "UserID", "DeviceID", "PurchaseHistory",
    "ProductInteraction", "AdvertisingData", "OtherUsageData", "CrashData", "PerformanceData",
    "OtherDiagnosticData", "EnvironmentScanning", "Hands", "Head", "OtherDataTypes",
)}
PURPOSES = {f"NSPrivacyCollectedDataTypePurpose{p}" for p in (
    "ThirdPartyAdvertising", "DeveloperAdvertising", "Analytics", "ProductPersonalization",
    "AppFunctionality", "Other",
)}


def bad_collected(entry, tracking):
    """Why a collected data type isn't valid, or None when it is: Apple's four keys, each of its
    type, one of Apple's data types, at least one purpose, each one of Apple's and none listed
    twice, and not used for tracking when the bundle says it doesn't track."""
    if not isinstance(entry, dict):
        return "NSPrivacyCollectedDataTypes has an entry that isn't a dictionary"
    name = entry.get("NSPrivacyCollectedDataType", "a collected data type")
    if set(entry) != set(COLLECTED) or any(not isinstance(entry[k], t) for k, t in COLLECTED.items()):
        return f"{name} doesn't have exactly {', '.join(COLLECTED)}, each of its type"
    if name not in DATA_TYPES:
        return f"{name} isn't one of Apple's collected data types"
    purposes = entry["NSPrivacyCollectedDataTypePurposes"]
    if not purposes:
        return f"{name} has no list of purposes"
    wrong = [str(p) for p in purposes if not (isinstance(p, str) and p in PURPOSES)]
    if wrong:
        return f"{name} has purposes that aren't Apple's: {', '.join(wrong)}"
    if len(set(purposes)) < len(purposes):
        return f"{name} lists a purpose more than once"
    if entry["NSPrivacyCollectedDataTypeTracking"] and tracking is False:
        return f"{name} is used for tracking while NSPrivacyTracking is false"
    return None


def entries(manifest):
    """The manifest's NSPrivacyAccessedAPITypes, or [] when it isn't a list."""
    types = manifest.get("NSPrivacyAccessedAPITypes") if isinstance(manifest, dict) else None
    return types if isinstance(types, list) else []


def declared(manifest):
    """The categories a manifest declares with valid reasons."""
    return {
        entry.get("NSPrivacyAccessedAPIType")
        for entry in entries(manifest)
        if isinstance(entry, dict) and bad_reasons(entry) is None
    }


def reasons_for(manifest, category):
    """The reasons a manifest gives for a category, from its valid entries."""
    return {
        r
        for entry in entries(manifest)
        if isinstance(entry, dict) and bad_reasons(entry) is None and entry["NSPrivacyAccessedAPIType"] == category
        for r in entry["NSPrivacyAccessedAPITypeReasons"]
    }


def problems(symbols, manifest, app_group=False, reasons=None, review=None, root=ROOT, inputs=()):
    """What's wrong, as lines to print. Empty when the manifest covers what the executable links.
    app_group says the bundle is signed into an app group, so its UserDefaults, if it links them,
    needs the app group reason too. reasons, review and inputs are the bundle's entries in
    BUNDLE_REASONS, REVIEWED and BUNDLE_INPUTS."""
    reasons = reasons or {}
    if not isinstance(manifest, dict):
        return ["the manifest isn't a dictionary"]
    out = []
    # Apple's App Privacy Configuration has these four keys and no others.
    unknown = sorted(map(str, set(manifest) - TOP_LEVEL))
    if unknown:
        out.append(f"the manifest has keys that aren't Apple's: {', '.join(unknown)}")
    # Apple's default is false too, but Tether says it outright: it doesn't track.
    if manifest.get("NSPrivacyTracking") is not False:
        out.append("NSPrivacyTracking isn't false")
    # Tracking domains go with tracking. For a bundle that doesn't track, TN3181's fix is to remove
    # the key, so with tracking off it's left out, and here it's a problem even when its list is empty.
    domains = manifest.get("NSPrivacyTrackingDomains", [])
    if not isinstance(domains, list) or not all(isinstance(d, str) for d in domains):
        out.append("NSPrivacyTrackingDomains isn't a list of domains")
    elif "NSPrivacyTrackingDomains" in manifest and manifest.get("NSPrivacyTracking") is False:
        out.append("NSPrivacyTrackingDomains is there while NSPrivacyTracking is false: leave it out")
    # The other two keys can be left out, which declares nothing. An empty collected list declares
    # nothing too, but an empty NSPrivacyAccessedAPITypes is invalid: TN3181 says to remove it.
    # What data a bundle collects is checked by the tests of the manifests themselves, not here.
    collected = manifest.get("NSPrivacyCollectedDataTypes", [])
    if not isinstance(collected, list):
        out.append("NSPrivacyCollectedDataTypes isn't a list")
    else:
        out += filter(None, (bad_collected(c, manifest.get("NSPrivacyTracking")) for c in collected))
    if not isinstance(manifest.get("NSPrivacyAccessedAPITypes", []), list):
        out.append("NSPrivacyAccessedAPITypes isn't a list")
    elif manifest.get("NSPrivacyAccessedAPITypes") == []:
        out.append("NSPrivacyAccessedAPITypes is empty: leave it out")
    seen = set()
    for entry in entries(manifest):
        why = bad_reasons(entry) if isinstance(entry, dict) else "an entry that isn't a dictionary"
        if why:
            out.append(why)
            continue
        category = entry["NSPrivacyAccessedAPIType"]
        if category in seen:
            out.append(f"{category} is declared more than once")
        seen.add(category)
    have = declared(manifest)
    linked = needed(symbols, review, root, inputs)
    for symbol in sorted({name(s) for s in symbols} & REVIEWABLE):
        _, why = approval(review, symbol, root, inputs)
        if why:
            out.append(f"links {symbol}, but {why}")
    for category, used in sorted(linked.items()):
        if category not in have:
            out.append(f"links {', '.join(used)} but doesn't declare {category}")
    defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
    if app_group and defaults in linked and defaults in have and APP_GROUP_REASON not in reasons_for(manifest, defaults):
        out.append(f"is in an app group and links UserDefaults but doesn't give {APP_GROUP_REASON} for {defaults}")
    for category, wanted in sorted(reasons.items()):
        missing = sorted(set(wanted) - reasons_for(manifest, category))
        if category in linked and category in have and missing:
            out.append(f"links {category} but doesn't give {', '.join(missing)}, its reasons in BUNDLE_REASONS")
    return out


def read_plist(path):
    """A plist file's contents. Whatever plistlib raises for a broken one, ExpatError for XML with
    mismatched tags included, comes out as ValueError naming the file."""
    data = path.read_bytes()
    try:
        return plistlib.loads(data)
    except Exception as e:
        raise ValueError(f"{path.name} isn't a readable plist ({type(e).__name__}: {e})") from e


def undefined_symbols(executable):
    """The executable's undefined symbols, from every slice of a universal one: without -arch all,
    nm reads only the slice for the Mac it runs on. When nm fails, what it said on stderr, like a file
    it couldn't open or a format it couldn't read, comes out in a ValueError naming the file."""
    run = subprocess.run(["xcrun", "nm", "-u", "-j", "-arch", "all", str(executable)], capture_output=True, text=True)
    if run.returncode != 0:
        said = run.stderr.strip() or "nothing on stderr"
        raise ValueError(f"nm failed on {executable.name} with status {run.returncode}: {said}")
    # A universal file's slices each start with a line naming the file and the slice's architecture.
    lines = [line.strip() for line in run.stdout.splitlines()]
    return [line for line in lines if line and not (" (for architecture " in line and line.endswith("):"))]


def bundle_executable(bundle, name):
    """The bundle's own executable. CFBundleExecutable is a file name at the bundle's top level, so a
    path, like ../Other or /usr/bin/true, would have nm read some other binary and pass this bundle
    without looking at it."""
    if not isinstance(name, str) or not name or name in (".", "..") or "/" in name or "\0" in name:
        raise ValueError(f"CFBundleExecutable {name!r} isn't a file name in the bundle")
    executable = bundle / name
    # A symlink could lead out of the bundle too.
    if executable.is_symlink() or not executable.is_file():
        raise ValueError(f"CFBundleExecutable {name!r} isn't a file in the bundle")
    return executable


def method_names(executable):
    """The selector names in each slice of a Mach-O executable: the C strings in its __TEXT,
    __objc_methname section, which holds the names of the selectors its code sends. A string that
    only appears in the code, like a log message, is in another section, so it isn't one of them."""
    data = executable.read_bytes()
    if len(data) < 8:
        raise ValueError(f"{executable.name} isn't a Mach-O executable")
    magic = struct.unpack(">I", data[:4])[0]
    if magic in (FAT_MAGIC, FAT_MAGIC_64):
        # A fat header and its arch list are big-endian, whatever the slices are.
        count = struct.unpack(">I", data[4:8])[0]
        size = 32 if magic == FAT_MAGIC_64 else 20
        slices = []
        for i in range(count):
            entry = data[8 + i * size:8 + (i + 1) * size]
            if len(entry) < size:
                raise ValueError(f"{executable.name}'s fat header is cut short")
            if magic == FAT_MAGIC_64:
                offset, length = struct.unpack(">QQ", entry[8:24])
            else:
                offset, length = struct.unpack(">II", entry[8:16])
            slices.append(data[offset:offset + length])
    else:
        slices = [data]
    names = set()
    for piece in slices:
        names |= slice_method_names(piece, executable.name)
    return names


def slice_method_names(data, label):
    """method_names() for one 64-bit little-endian slice, which is what an iOS executable has."""
    if data[:4] != MH_MAGIC_64_LE:
        raise ValueError(f"{label} has a slice that isn't a 64-bit Mach-O")
    ncmds = struct.unpack("<I", data[16:20])[0]
    at = 32  # mach_header_64
    names = set()
    for _ in range(ncmds):
        if at + 8 > len(data):
            raise ValueError(f"{label}'s load commands are cut short")
        cmd, cmdsize = struct.unpack("<II", data[at:at + 8])
        if cmdsize < 8 or at + cmdsize > len(data):
            raise ValueError(f"{label} has a load command of the wrong size")
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack("<I", data[at + 64:at + 68])[0]
            if 72 + nsects * 80 > cmdsize:
                raise ValueError(f"{label} has a segment with more sections than fit")
            for i in range(nsects):
                section = data[at + 72 + i * 80:at + 72 + (i + 1) * 80]
                sectname = section[:16].rstrip(b"\0")
                segname = section[16:32].rstrip(b"\0")
                if (segname, sectname) != (b"__TEXT", b"__objc_methname"):
                    continue
                size = struct.unpack("<Q", section[40:48])[0]
                offset = struct.unpack("<I", section[48:52])[0]
                if offset + size > len(data):
                    raise ValueError(f"{label}'s __objc_methname runs past the end of the file")
                names |= {n.decode("utf-8", "replace") for n in data[offset:offset + size].split(b"\0") if n}
        at += cmdsize
    return names


def selectors(executable):
    """The selectors in SELECTORS that the executable sends, as @selector(name)."""
    return [f"@selector({s})" for s in sorted(set(SELECTORS) & method_names(executable))]


def check(bundle, app_group=False):
    bundle = Path(bundle)
    manifest_path = bundle / "PrivacyInfo.xcprivacy"
    if not manifest_path.is_file():
        return [f"{bundle.name} has no PrivacyInfo.xcprivacy"]
    manifest = read_plist(manifest_path)
    info = read_plist(bundle / "Info.plist")
    executable = bundle_executable(bundle, info["CFBundleExecutable"])
    symbols = undefined_symbols(executable)
    if not symbols:
        # Every executable imports something, if only from libSystem: an empty list means nm's
        # output changed or it read the wrong file, and the check would pass without looking.
        return [f"{bundle.name}: nm found no imported symbols in {executable.name}"]
    symbols = symbols + selectors(executable)
    review, inputs = REVIEWED.get(bundle.name), BUNDLE_INPUTS.get(bundle.name, ())
    if review:
        review = for_build(review, toolchain(info))
    found = needed(symbols, review, inputs=inputs)
    linked = [f"{c} ({len(s)})" for c, s in sorted(found.items())]
    print(f"{bundle.name}: links {', '.join(linked) or 'no required-reason API by symbol'}")
    return [f"{bundle.name} {p}" for p in problems(symbols, manifest, app_group, BUNDLE_REASONS.get(bundle.name), review, inputs=inputs)]


def main(args):
    if args[:1] == ["--digest"]:
        # For a new approval in REVIEWED: each path from the repo root, with its digest.
        for path in args[1:]:
            print(f'"{path}": "{digest(ROOT / path)}",')
        return 0 if args[1:] else 2
    if args[:1] == ["--toolchain"]:
        # For a new approval in REVIEWED: what built the bundle.
        if len(args) != 2:
            return 2
        built = toolchain(read_plist(Path(args[1]) / "Info.plist"))
        print(f'"toolchain": {json.dumps(dict(sorted(built.items())))},')
        return 0 if None not in built.values() else 1
    app_group = "--app-group" in args
    bundles = [a for a in args if a != "--app-group"]
    if not bundles:
        print("usage: check_privacy_manifest.py [--app-group] <bundle>...", file=sys.stderr)
        return 2
    errors = []
    for b in bundles:
        try:
            errors += check(b, app_group)
        # Any malformed plist, like an Info.plist that's an array or a CFBundleExecutable that isn't
        # a string, is this bundle's problem, and the others still get checked.
        except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.CalledProcessError) as e:
            errors.append(f"{Path(b).name} can't be checked: {e!r}")
    for e in errors:
        print(f"error: {e}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
