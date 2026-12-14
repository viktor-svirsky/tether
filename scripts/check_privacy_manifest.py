#!/usr/bin/env python3
"""Checks that each bundle's PrivacyInfo.xcprivacy declares the required-reason API categories its
executable links (#429).

    python3 scripts/check_privacy_manifest.py [--app-group] path/to/Tether.app path/to/TetherWidgets.appex

build-ipa.sh runs it on the built app and widget extension, with --app-group once it has read the
group back from both signatures. Being in the group doesn't mean a bundle reads the group's defaults,
so each one that links UserDefaults has to say whether it does, in GROUP_DEFAULTS, and one that does
has to give 1C8F.1, Apple's reason for defaults shared within an app group. Both of Tether's do: the
widgets read the app's state from there.

It reads the executable's undefined symbols (`nm -u`), which cover the C functions the Go server and
Swift call directly, the Objective-C classes Swift uses, like NSUserDefaults, and SwiftUI's
AppStorage, which reaches UserDefaults inside SwiftUI. Foundation's keys, like URLResourceKey.contentModificationDateKey, are
exported constants, so they have symbols. An API that's an Objective-C method, like
ProcessInfo.systemUptime, has none, so for those it reads the executable's selector names (SELECTORS).
That covers UserDefaults reached through an instance some other code passed in, too, which needs no
class symbol: its own selectors, like boolForKey:, count.

A category counts as declared only when its reasons are a nonempty list of Apple's codes for that
category that an app like Tether can use.

The check has no exceptions, so what it reads can't go stale. Where a symbol can't say which
category a call falls in, the check either counts it anyway or has the bundle say, from reading its
code, and fails a bundle that doesn't:
- getattrlist and its variants are in two categories, file timestamp and disk space, and which one a
  call falls in depends on the attributes it asks for, which the symbol doesn't show. So a bundle that
  links one has to say which, from reading those calls, in GETATTRLIST_CATEGORIES, and declare just
  those, since Apple wants the declared reasons to match the use. One that doesn't say fails, however
  much it declares, so a new call is read before it ships. Neither bundle links one today.
- A selector doesn't say whose method it is, so it counts as a call to Apple's. A class of Tether's
  that has a method by one of those names can give it another Objective-C name with @objc(...).
  Another of Apple's classes can share one too: boolForKey: is NSUbiquitousKeyValueStore's as well
  as UserDefaults', so a bundle that used only iCloud's key-value store would still have to declare
  UserDefaults. Tether doesn't use it.

What it can't see: the check reads the built executable, which keeps selector names but not the
types they were sent to. So it leaves out the UserDefaults methods every dictionary has, like
objectForKey:, setObject:forKey: and removeObjectForKey:, or it would count every NSDictionary and
NSCache. A UserDefaults that other code passed in, read and written only through those, goes unseen.
Tether's code gets every UserDefaults from UserDefaults.standard or UserDefaults(suiteName:), which
the check sees in the code that makes them, wherever they're passed afterwards.

A bundle that sends standardUserDefaults uses its own defaults, not just the app group's, so it has
to give CA92.1, Apple's reason for those, whatever else it gives. The check can't see which keys it
reads, so AC6B.1, for the managed configuration keys alone, doesn't stand in for it. SwiftUI's
AppStorage puts a bundle in the UserDefaults category too, but its symbol doesn't show which store
it uses, its own defaults or the app group's. So a bundle that links it has to say which, from
reading its code, in APP_STORAGE_STORES, and give that store's reason: CA92.1 for its own, 1C8F.1
for the app group's. One that doesn't say fails, so a new @AppStorage can't pass on a guess.

The API lists are Apple's, from "Describing use of required reason API"
(developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api).
"""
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
        # UIDocument's fileModificationDate, read or written.
        "@selector(fileModificationDate)", "@selector(setFileModificationDate:)",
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
        # NSUserDefaults' class method for the bundle's own defaults, and its instance methods, for
        # an instance some other code passed in, leaving out the ones every dictionary has: see the top.
        "@selector(standardUserDefaults)",
        "@selector(boolForKey:)", "@selector(integerForKey:)", "@selector(floatForKey:)",
        "@selector(doubleForKey:)", "@selector(stringForKey:)", "@selector(arrayForKey:)",
        "@selector(dictionaryForKey:)", "@selector(dataForKey:)", "@selector(stringArrayForKey:)",
        "@selector(URLForKey:)", "@selector(setBool:forKey:)", "@selector(setInteger:forKey:)",
        "@selector(setFloat:forKey:)", "@selector(setDouble:forKey:)", "@selector(setURL:forKey:)",
        "@selector(registerDefaults:)", "@selector(initWithSuiteName:)", "@selector(addSuiteNamed:)",
        "@selector(removeSuiteNamed:)", "@selector(persistentDomainForName:)",
        "@selector(setPersistentDomain:forName:)", "@selector(removePersistentDomainForName:)",
        "@selector(volatileDomainForName:)", "@selector(setVolatileDomain:forName:)",
        "@selector(removeVolatileDomainForName:)", "@selector(volatileDomainNames)",
        "@selector(objectIsForcedForKey:)", "@selector(objectIsForcedForKey:inDomain:)",
        "@selector(dictionaryRepresentation)",
    },
}

# Apple's APIs that are Objective-C methods, like ProcessInfo.systemUptime, UIDocument's
# fileModificationDate, UITextInputMode.activeInputModes and UserDefaults' own: the @selector(...)
# entries above. They have no symbol, but a call keeps its selector's name in the executable's
# __TEXT,__objc_methname section, so the check reads that and counts it as a symbol. A selector
# doesn't say whose method it is. Apple's class isn't a sign either way: a call on an object the
# caller passed in needs no class symbol, and Tether's own class could have a method by the same
# name. So a selector counts: see the top.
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
# Bundle: which of SHARED_CATEGORIES its getattrlist calls fall in, from the attributes they ask for.
# Neither bundle links getattrlist today, so there's no entry, and one that starts to fails until
# someone reads the calls and adds it.
GETATTRLIST_CATEGORIES = {}

# Apple's reason for UserDefaults shared within an app group: the widgets read what the app writes.
APP_GROUP_REASON = "1C8F.1"
# Bundle: whether it reads or writes the app group's defaults, from reading its code. Both compile
# WidgetState.swift, whose WidgetState.save() and load() keep the widgets' state in SharedGroup.defaults,
# the group's suite: the app writes it and the widgets read it.
GROUP_DEFAULTS = {
    "Tether.app": True,
    "TetherWidgets.appex": True,
}
# Apple's reason for defaults "only accessible to the app itself", which UserDefaults.standard are.
OWN_DEFAULTS_REASON = "CA92.1"
OWN_DEFAULTS = "@selector(standardUserDefaults)"

# Where a bundle's SwiftUI AppStorage keeps its values, which its symbol can't show, and the reason
# Apple gives for each store: "own" is the bundle's own defaults, UserDefaults.standard or a suite of
# its own, and "app group" is the group's suite the widgets share.
STORE_REASONS = {"own": OWN_DEFAULTS_REASON, "app group": APP_GROUP_REASON}
# Bundle: the stores its @AppStorage uses, from reading its code. The app's settings (SettingsView,
# NotificationsView) all pass model.settingsDefaults: UserDefaults.standard, or in demo mode a suite of
# the app's own, never the group's. The widgets don't use AppStorage.
APP_STORAGE_STORES = {
    "Tether.app": {"own"},
}

# Bundle: for a category it links, the reasons its manifest has to give, from reading its calls, when
# the symbol alone can't tell which reason applies. In Apple's words, for the app:
# - CA92.1, defaults "only accessible to the app itself": its own settings in UserDefaults.standard
#   (CopiedToast, Model, SettingsView).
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


def needed(symbols, shared=SHARED_CATEGORIES):
    """Each category the symbols put an executable in, with the symbols that did. A shared symbol
    puts it in the categories shared says, both unless the bundle has said which."""
    names = {name(s) for s in symbols}
    found = {category: sorted(names & apis) for category, apis in CATEGORIES.items() if names & apis}
    for symbol in sorted(names & SHARED):
        for category in shared:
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


def problems(symbols, manifest, app_group=False, reasons=None, stores=None, attributes=None):
    """What's wrong, as lines to print. Empty when the manifest covers what the executable links.
    app_group says the bundle reads the app group's defaults, its entry in GROUP_DEFAULTS, so its
    UserDefaults, if it links them, need the app group reason too. reasons is the bundle's entry in BUNDLE_REASONS, and stores its
    entry in APP_STORAGE_STORES, and attributes its entry in GETATTRLIST_CATEGORIES."""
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
    shared = sorted({name(s) for s in symbols} & SHARED)
    if shared and not attributes:
        out.append(f"links {', '.join(shared)}, which reads file dates or disk space by the attributes it asks for, "
                   "but GETATTRLIST_CATEGORIES doesn't say which")
    elif shared and not set(attributes) <= set(SHARED_CATEGORIES):
        out.append(f"has a getattrlist category GETATTRLIST_CATEGORIES doesn't know: {sorted(attributes)!r}")
        attributes = None
    linked = needed(symbols, attributes or SHARED_CATEGORIES)
    for category, used in sorted(linked.items()):
        if category not in have:
            out.append(f"links {', '.join(used)} but doesn't declare {category}")
    defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
    if app_group and defaults in linked and defaults in have and APP_GROUP_REASON not in reasons_for(manifest, defaults):
        out.append(f"reads the app group's UserDefaults but doesn't give {APP_GROUP_REASON} for {defaults}")
    if (OWN_DEFAULTS in {name(s) for s in symbols} and defaults in have
            and OWN_DEFAULTS_REASON not in reasons_for(manifest, defaults)):
        out.append(f"sends standardUserDefaults, its own defaults, but doesn't give {OWN_DEFAULTS_REASON} for {defaults}")
    if "SwiftUI.AppStorage" in linked.get(defaults, []):
        if not stores:
            out.append("links SwiftUI.AppStorage but APP_STORAGE_STORES doesn't say which store it uses")
        elif defaults in have:
            for store in sorted(stores):
                reason = STORE_REASONS.get(store)
                if reason is None:
                    out.append(f"has an AppStorage store APP_STORAGE_STORES doesn't know: {store!r}")
                elif reason not in reasons_for(manifest, defaults):
                    out.append(f"uses AppStorage with the {store} store but doesn't give {reason} for {defaults}")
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
    if len(data) < 32:
        raise ValueError(f"{label} has a slice whose header is cut short")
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
            if cmdsize < 72:
                raise ValueError(f"{label} has a segment command shorter than a segment_command_64")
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
    """app_group says the bundle is signed into an app group, as --app-group does."""
    bundle = Path(bundle)
    manifest_path = bundle / "PrivacyInfo.xcprivacy"
    if not manifest_path.is_file():
        return [f"{bundle.name} has no PrivacyInfo.xcprivacy"]
    manifest = read_plist(manifest_path)
    executable = bundle_executable(bundle, read_plist(bundle / "Info.plist")["CFBundleExecutable"])
    symbols = undefined_symbols(executable)
    if not symbols:
        # Every executable imports something, if only from libSystem: an empty list means nm's
        # output changed or it read the wrong file, and the check would pass without looking.
        return [f"{bundle.name}: nm found no imported symbols in {executable.name}"]
    symbols = symbols + selectors(executable)
    attributes = GETATTRLIST_CATEGORIES.get(bundle.name)
    found = needed(symbols, attributes or SHARED_CATEGORIES)
    linked = [f"{c} ({len(s)})" for c, s in sorted(found.items())]
    print(f"{bundle.name}: links {', '.join(linked) or 'no required-reason API by symbol'}")
    shares = GROUP_DEFAULTS.get(bundle.name)
    out = []
    if app_group and shares is None and "NSPrivacyAccessedAPICategoryUserDefaults" in found:
        out.append("is in an app group and links UserDefaults but GROUP_DEFAULTS doesn't say whether it reads the group's")
    out += problems(symbols, manifest, bool(shares), BUNDLE_REASONS.get(bundle.name),
                    APP_STORAGE_STORES.get(bundle.name), attributes)
    return [f"{bundle.name} {p}" for p in out]


def main(args):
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
        except (OSError, ValueError, KeyError, TypeError, AttributeError, struct.error, subprocess.CalledProcessError) as e:
            errors.append(f"{Path(b).name} can't be checked: {e!r}")
    for e in errors:
        print(f"error: {e}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
