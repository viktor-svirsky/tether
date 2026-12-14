#!/usr/bin/env python3
"""Checks that each bundle's PrivacyInfo.xcprivacy declares the required-reason API categories its
executable links (#429).

    python3 scripts/check_privacy_manifest.py [--app-group] path/to/Tether.app path/to/TetherWidgets.appex

build-ipa.sh runs it on the built app and widget extension, with --app-group once it has read the
group back from both signatures. Each bundle has to link the categories LINKS says it does, so a
check that stops seeing a call in the iOS executables fails rather than passing on nothing.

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
category a call falls in, the check counts it in each it could be:
- getattrlist and its variants are in two categories, file timestamp and disk space, and which one a
  call falls in depends on the attributes it asks for, which the symbol doesn't show. A call can
  start asking for others without the link changing, in Tether's code or in a Go module or runtime
  it builds with, so no reading of today's calls stays true. A bundle that links one counts as in
  both and declares both. Neither bundle links one today.
- A selector doesn't say whose method it is, so it counts as a call to Apple's. A class of Tether's
  that has a method by one of those names can give it another Objective-C name with @objc(...).
  Another of Apple's classes can share one too: boolForKey: is NSUbiquitousKeyValueStore's as well
  as UserDefaults', so a bundle that used only iCloud's key-value store would still have to declare
  UserDefaults. Tether doesn't use it.

What it can't see: the check reads the built executable, which keeps selector names but not the
types they were sent to. So it leaves out the UserDefaults methods every dictionary has, like
objectForKey:, setObject:forKey: and removeObjectForKey:, or it would count every NSDictionary and
NSCache. A UserDefaults that other code passed in, read and written only through those, goes unseen.
Tether's code gets every UserDefaults from UserDefaults.standard or UserDefaults(suiteName:), and
those it sees, wherever they're passed afterwards.

UserDefaults has a reason for each store: CA92.1 for a bundle's own defaults, UserDefaults.standard
or a suite only it uses, and 1C8F.1 for a suite its app group shares. The executable can't always say
which a bundle uses: a suite's initWithSuiteName: is the same for both kinds, and SwiftUI's AppStorage
doesn't show its store at all. So a bundle that links UserDefaults gives CA92.1, since it could be
reading its own. Being signed into an app group doesn't mean it reads the group's: 1C8F.1 is for
access to the shared defaults, not for belonging to the group. So which reasons a bundle in an app
group gives comes from reading its code: its UserDefaults reasons in BUNDLE_REASONS, or GROUP_ONLY
below. A bundle in an app group that links UserDefaults and has neither fails, until someone reads
its code and says which store it uses. One that isn't in an app group can't use a group's defaults,
so it doesn't give 1C8F.1. The check can't see which keys a bundle reads, so AC6B.1, for the managed
configuration keys alone, doesn't stand in for CA92.1.

The one exception is a bundle in GROUP_ONLY, whose code was read to reach UserDefaults only through
its app group's suite: it gives 1C8F.1 and no other reason. That holds only while its executable
shows nothing else, so it has to be signed into an app group, and every UserDefaults symbol it links
has to be in GROUP_ONLY_SYMBOLS: the class, initWithSuiteName: and the key getters and setters.
Anything that can reach another store, like standardUserDefaults, AppStorage, addSuiteNamed: or a
domain method, fails the build. What the executable can't show, the name a suite is opened with,
WidgetSourceTests in test_check_privacy_manifest.py reads from the source the widget target
compiles, and build-ipa.sh runs it before this check.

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

# Apple's reasons for UserDefaults, by store: see the top. CA92.1 is "only accessible to the app
# itself", and 1C8F.1 is shared within the app group, as the widgets' state is.
OWN_DEFAULTS_REASON = "CA92.1"
APP_GROUP_REASON = "1C8F.1"

# Bundles whose code reaches UserDefaults only through their app group's suite: the widgets read and
# write their state in SharedGroup.defaults (Sources/WidgetState.swift) and nowhere else. See the top.
GROUP_ONLY = {"TetherWidgets.appex"}

# The UserDefaults symbols a GROUP_ONLY bundle may link: the class, opening a suite by name, and a
# key's value read or written. Each of the others reaches a store besides the one it opened.
GROUP_ONLY_SYMBOLS = {
    "OBJC_CLASS_$_NSUserDefaults", "@selector(initWithSuiteName:)",
    "@selector(boolForKey:)", "@selector(integerForKey:)", "@selector(floatForKey:)",
    "@selector(doubleForKey:)", "@selector(stringForKey:)", "@selector(arrayForKey:)",
    "@selector(dictionaryForKey:)", "@selector(dataForKey:)", "@selector(stringArrayForKey:)",
    "@selector(URLForKey:)", "@selector(setBool:forKey:)", "@selector(setInteger:forKey:)",
    "@selector(setFloat:forKey:)", "@selector(setDouble:forKey:)", "@selector(setURL:forKey:)",
}

# Bundle: the categories its executable links today. Each is one its manifest declares, so one that
# goes missing means either the code stopped using it, and the manifest should drop it, or the check
# stopped seeing it in the iOS executable. Either way the build stops until someone looks.
LINKS = {
    "Tether.app": {"NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategorySystemBootTime",
                   "NSPrivacyAccessedAPICategoryUserDefaults"},
    "TetherWidgets.appex": {"NSPrivacyAccessedAPICategoryUserDefaults"},
}

# Bundle: selectors its executable sends today, read from __objc_methname. The class import alone
# puts a bundle in UserDefaults, so if reading selectors stopped working on an iOS build, LINKS would
# still pass and a selector outside GROUP_ONLY_SYMBOLS would go unseen. Both open the app group's
# suite by name (SharedGroup.defaults), so both have to show it.
SENDS = {
    "Tether.app": {"@selector(initWithSuiteName:)"},
    "TetherWidgets.appex": {"@selector(initWithSuiteName:)"},
}

# Bundle: for a category it links, the reasons its manifest has to give, from reading its calls, when
# the symbol alone can't tell which reason applies. In Apple's words, for the app:
# - C617.1, metadata "of files inside the app container": the log's size, in Caches (DebugLog).
# - 35F9.1, boot time "to measure the amount of time that has elapsed between events that occurred
#   within the app or to perform calculations to enable timers": the Go runtime's clock.
# - CA92.1 and 1C8F.1 for UserDefaults: the Settings and Notifications screens keep their choices in
#   the app's own defaults (@AppStorage), and the app writes the widgets' state to the app group's
#   (WidgetState.save and markAlive, through SharedGroup.defaults). See the top.
BUNDLE_REASONS = {
    "Tether.app": {
        "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1", "1C8F.1"},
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


def needed(symbols):
    """Each category the symbols put an executable in, with the symbols that did. A shared symbol
    puts it in both of its categories."""
    names = {name(s) for s in symbols}
    found = {category: sorted(names & apis) for category, apis in CATEGORIES.items() if names & apis}
    for symbol in sorted(names & SHARED):
        for category in SHARED_CATEGORIES:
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


def problems(symbols, manifest, reasons=None, app_group=False, group_only=False):
    """What's wrong, as lines to print. Empty when the manifest covers what the executable links.
    reasons is the bundle's entry in BUNDLE_REASONS, app_group says it's signed into one, and
    group_only that it's in GROUP_ONLY."""
    reviewed = reasons is not None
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
    linked = needed(symbols)
    for category, used in sorted(linked.items()):
        if category not in have:
            why = ""
            if category in SHARED_CATEGORIES and set(used) <= SHARED:
                # Not a guess about the call: the link can't show which attributes it asks for.
                why = (" (which attributes it reads can't be seen from the link, so a bundle that links "
                       "it declares both file timestamps and disk space)")
            out.append(f"links {', '.join(used)} but doesn't declare {category}{why}")
    defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
    given = reasons_for(manifest, defaults)
    if group_only and defaults in linked:
        if not app_group:
            out.append("reaches UserDefaults only through its app group's suite but isn't signed into an app group")
        other = sorted(set(linked[defaults]) - GROUP_ONLY_SYMBOLS)
        if other:
            out.append(f"links {', '.join(other)}, which can reach UserDefaults besides its app group's suite: "
                       f"take it out of GROUP_ONLY and give {OWN_DEFAULTS_REASON} for {defaults}")
    if defaults in linked and defaults in have:
        if not group_only and OWN_DEFAULTS_REASON not in given:
            out.append(f"links UserDefaults but doesn't give {OWN_DEFAULTS_REASON}, its own defaults' reason, for {defaults}")
        if group_only and app_group and APP_GROUP_REASON not in given:
            out.append(f"is signed into an app group but doesn't give {APP_GROUP_REASON}, "
                       f"the group's defaults' reason, for {defaults}")
        # In an app group, the group's reason comes from reading the code, not from the signature.
        if app_group and not group_only and defaults not in reasons:
            out.append(f"is signed into an app group and links UserDefaults, but nothing says whether it reads the "
                       f"group's defaults: give its reasons for {defaults} in BUNDLE_REASONS, or put it in GROUP_ONLY")
    # 1C8F.1 alone: any other reason would say it reads another store, or keys it doesn't.
    if group_only and given - {APP_GROUP_REASON}:
        out.append(f"gives {', '.join(sorted(given - {APP_GROUP_REASON}))} for {defaults} but reaches UserDefaults "
                   "only through its app group's suite")
    if not app_group and APP_GROUP_REASON in given:
        out.append(f"gives {APP_GROUP_REASON} for {defaults} but isn't signed into an app group")
    # Read to use only its own defaults, being in the group doesn't make the group's reason true.
    elif defaults in reasons and APP_GROUP_REASON in given and APP_GROUP_REASON not in reasons[defaults]:
        out.append(f"gives {APP_GROUP_REASON} for {defaults}, but its reasons in BUNDLE_REASONS say it reads "
                   "only its own defaults")
    for category, wanted in sorted(reasons.items()):
        missing = set(wanted) - reasons_for(manifest, category)
        if category == defaults and not group_only:
            missing.discard(OWN_DEFAULTS_REASON)  # Asked for above already.
        missing = sorted(missing)
        if category in linked and category in have and missing:
            out.append(f"links {category} but doesn't give {', '.join(missing)}, its reasons in BUNDLE_REASONS")
    # The reasons read from the code are the whole set: a reason or a category the manifest adds
    # beyond them is one nobody checked against the code, linked or not.
    if reviewed:
        for category in sorted(have):
            if category not in reasons:
                out.append(f"declares {category}, which its reasons in BUNDLE_REASONS don't cover")
                continue
            extra = reasons_for(manifest, category) - set(reasons[category])
            if category == defaults:
                extra.discard(APP_GROUP_REASON)  # Said above already.
            if extra:
                out.append(f"gives {', '.join(sorted(extra))} for {category}, beyond its reasons in BUNDLE_REASONS")
    if group_only:
        for category in sorted(have - {defaults}):
            out.append(f"declares {category}, but GROUP_ONLY covers only {defaults}")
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
    found = needed(symbols)
    # Each category with what put the bundle in it, so a reader can check the reasons against them.
    linked = [f"{c} ({', '.join(s)})" for c, s in sorted(found.items())]
    print(f"{bundle.name}: links {', '.join(linked) or 'no required-reason API by symbol'}")
    out = [f"doesn't link {category}, which LINKS says it does" for category in sorted(LINKS.get(bundle.name, set()) - set(found))]
    out += [f"doesn't send {s}, which SENDS says it does" for s in sorted(SENDS.get(bundle.name, set()) - set(symbols))]
    out += problems(symbols, manifest, BUNDLE_REASONS.get(bundle.name), app_group, bundle.name in GROUP_ONLY)
    return [f"{bundle.name} {p}" for p in out]


def reviewed(name):
    """Whether a reading of the bundle's code backs its reasons: its entry in BUNDLE_REASONS, or the
    source audit behind GROUP_ONLY."""
    return name in BUNDLE_REASONS or name in GROUP_ONLY


def main(args):
    if args[:1] == ["--group-only"]:
        # Whether a bundle is in GROUP_ONLY, for build-ipa.sh: only then does its manifest rest on
        # the source audit (WidgetSourceTests), so only then does the build run it. The answer is
        # printed, yes or no, with status 0: a status alone can't tell "no" from Python failing.
        if len(args) != 2:
            print("usage: check_privacy_manifest.py --group-only <bundle name>", file=sys.stderr)
            return 2
        print("yes" if args[1] in GROUP_ONLY else "no")
        return 0
    app_group = "--app-group" in args
    bundles = [a for a in args if a != "--app-group"]
    if not bundles:
        print("usage: check_privacy_manifest.py [--app-group] <bundle>... | --group-only <bundle name>", file=sys.stderr)
        return 2
    errors = []
    for b in bundles:
        # A bundle with no reading of its code has nothing behind its manifest's reasons.
        name = Path(b).name
        if not reviewed(name):
            errors.append(f"{name} is in neither BUNDLE_REASONS nor GROUP_ONLY, so no reading of its code backs its reasons")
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
