# Tests for check_privacy_manifest.py and the manifests themselves (#429). Run with
# `python3 scripts/test_check_privacy_manifest.py`, CI runs them too.
import copy
import io
import json
import os
import plistlib
import posixpath
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

import check_privacy_manifest as check

ROOT = Path(__file__).resolve().parent.parent


# The UserDefaults problems, as problems() words them.
OWN = ("links UserDefaults but doesn't give CA92.1, its own defaults' reason, "
       "for NSPrivacyAccessedAPICategoryUserDefaults")
GROUP = ("is signed into an app group but doesn't give 1C8F.1, the group's defaults' reason, "
         "for NSPrivacyAccessedAPICategoryUserDefaults")
OUTSIDE = "gives 1C8F.1 for NSPrivacyAccessedAPICategoryUserDefaults but isn't signed into an app group"
NOT_OWN = ("gives CA92.1 for NSPrivacyAccessedAPICategoryUserDefaults but reaches UserDefaults only through "
           "its app group's suite")
UNGROUPED = "reaches UserDefaults only through its app group's suite but isn't signed into an app group"
UNREAD = ("is signed into an app group and links UserDefaults, but nothing says whether it reads the group's defaults: "
          "give its reasons for NSPrivacyAccessedAPICategoryUserDefaults in BUNDLE_REASONS, or put it in GROUP_ONLY")
NEEDS_GROUP = "links NSPrivacyAccessedAPICategoryUserDefaults but doesn't give 1C8F.1, its reasons in BUNDLE_REASONS"
# Why a bundle that links getattrlist declares both its categories, as the check says it.
BOTH = (" (which attributes it reads can't be seen from the link, so a bundle that links it declares both "
        "file timestamps and disk space)")
NOT_READ = ("gives 1C8F.1 for NSPrivacyAccessedAPICategoryUserDefaults, but its reasons in BUNDLE_REASONS say it "
            "reads only its own defaults")

# BUNDLE_REASONS entries for a bundle whose code was read: one that uses only its own defaults, and
# one that uses the app group's as well.
READ_OWN = {"NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1"}}
READ_BOTH = {"NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1", "1C8F.1"}}


def other_store(*symbols):
    """The problem for a GROUP_ONLY bundle that links a way to another store."""
    return (f"links {', '.join(symbols)}, which can reach UserDefaults besides its app group's suite: "
            "take it out of GROUP_ONLY and give CA92.1 for NSPrivacyAccessedAPICategoryUserDefaults")


def with_reasons(*reasons):
    """A manifest that declares UserDefaults with these reasons."""
    return {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
        {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults", "NSPrivacyAccessedAPITypeReasons": list(reasons)}]}


# A bundle that links UserDefaults gives CA92.1 whether or not it's in an app group: see the top.
FIRST_REASON = {"NSPrivacyAccessedAPICategoryUserDefaults": "CA92.1"}


# The command, run as build-ipa.sh runs it but taking every bundle as reviewed: the probes the
# tests build aren't Tether's bundles, and the tests that check them are what reads their code.
PROBE_COMMAND = ("import sys; sys.path.insert(0, sys.argv.pop(1)); import check_privacy_manifest as c; "
                 "c.reviewed = lambda name: True; sys.exit(c.main(sys.argv[1:]))")


def command(*args):
    return [sys.executable, "-I", "-c", PROBE_COMMAND, str(Path(check.__file__).resolve().parent), *map(str, args)]


def manifest(*categories, tracking=False):
    m = {"NSPrivacyTracking": tracking}
    # With no categories the key is left out: TN3181 calls an empty list invalid.
    if categories:
        m["NSPrivacyAccessedAPITypes"] = [
            {"NSPrivacyAccessedAPIType": c, "NSPrivacyAccessedAPITypeReasons": [FIRST_REASON.get(c, sorted(check.REASONS[c])[0])]}
            for c in categories
        ]
    return m


def macho(sections, segname=b"__TEXT", before=b""):
    """A 64-bit little-endian Mach-O with one segment, __TEXT unless segname says, holding the sections
    given, by name: just enough of <mach-o/loader.h> for check.method_names(). before is another load
    command, whole, to put ahead of the segment."""
    header, segment, section = 32, 72, 80
    offset = header + len(before) + segment + section * len(sections)
    body, table = b"", b""
    for name, data in sections.items():
        table += struct.pack("<16s16sQQIIIIIIII", name.encode(), segname, 0, len(data), offset + len(body),
                             0, 0, 0, 0, 0, 0, 0)
        body += data
    cmdsize = segment + len(table)
    command = struct.pack("<II16sQQQQiiII", check.LC_SEGMENT_64, cmdsize, segname, 0, 0, 0, 0, 5, 5, len(sections), 0)
    count = 2 if before else 1
    head = check.MH_MAGIC_64_LE + struct.pack("<IIIIIII", 0x0100000C, 0, 2, count, len(before) + cmdsize, 0, 0)
    return head + before + command + table + body




def fat(magic, *slices):
    """A fat file holding the slices, with 32- or 64-bit arch entries as the magic says."""
    entry = 32 if magic == check.FAT_MAGIC_64 else 20
    at = 8 + entry * len(slices)
    head, body = struct.pack(">II", magic, len(slices)), b""
    for piece in slices:
        if magic == check.FAT_MAGIC_64:
            head += struct.pack(">iiQQII", 0x0100000C, 0, at + len(body), len(piece), 0, 0)
        else:
            head += struct.pack(">iiIII", 0x0100000C, 0, at + len(body), len(piece), 0)
        body += piece
    return head + body


class CheckTests(unittest.TestCase):
    def test_symbols_put_an_executable_in_their_categories(self):
        found = check.needed(["_mach_absolute_time", "_stat$INODE64", "_fstat", "_write", "_OBJC_CLASS_$_NSUserDefaults"])
        self.assertEqual(found, {
            "NSPrivacyAccessedAPICategorySystemBootTime": ["mach_absolute_time"],
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["fstat", "stat"],
            "NSPrivacyAccessedAPICategoryUserDefaults": ["OBJC_CLASS_$_NSUserDefaults"],
        })

    def test_getattrlist_counts_in_both_its_categories(self):
        # Which category a call is in depends on the attributes it asks for, which the symbol doesn't
        # show and which can change without the link changing, so a bundle that links one declares
        # both. There's no entry to say otherwise, so nothing to go stale. See the top.
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        for symbol in ["_getattrlist", "_fgetattrlist", "_getattrlistat"]:
            plain = symbol[1:]
            with self.subTest(symbol=symbol):
                self.assertEqual(check.needed([symbol]), {disk: [plain], timestamp: [plain]})
                self.assertEqual(check.problems([symbol], manifest(timestamp, disk)), [])
                self.assertEqual(check.problems([symbol], manifest(timestamp)), [f"links {plain} but doesn't declare {disk}{BOTH}"])
                self.assertEqual(check.problems([symbol], manifest(disk)), [f"links {plain} but doesn't declare {timestamp}{BOTH}"])
        self.assertFalse(hasattr(check, "GETATTRLIST_CATEGORIES"))
        # A bundle that doesn't link one owes nothing.
        self.assertEqual(check.problems(["_stat"], manifest(timestamp)), [])

    def test_stats_declaration_doesnt_cover_getattrlist_reading_disk_space(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        self.assertEqual(check.problems(["_stat", "_getattrlist"], manifest(timestamp)),
                         [f"links getattrlist but doesn't declare {disk}{BOTH}"])
        self.assertEqual(check.problems(["_stat", "_getattrlist"], manifest(timestamp, disk)), [])

    def probe(self, d, symbols, m, name="Probe.appex"):
        """check() on a bundle whose executable nm says imports symbols, with manifest m."""
        bundle = Path(d) / name
        bundle.mkdir(exist_ok=True)
        (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
        (bundle / "Probe").write_bytes(macho({}))
        (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(m))
        linked = subprocess.CompletedProcess([], 0, stdout="".join(f"{s}\n" for s in symbols), stderr="")
        with mock.patch.object(check.subprocess, "run", return_value=linked), mock.patch("sys.stdout", new_callable=io.StringIO):
            return check.check(bundle, app_group=False), check.check(bundle, app_group=True)

    def test_check_asks_which_defaults_an_app_group_member_reads(self):
        links = ["_OBJC_CLASS_$_NSUserDefaults"]
        with tempfile.TemporaryDirectory() as d:
            alone, grouped = self.probe(d, links, with_reasons("CA92.1"))
            self.assertEqual(alone, [])
            # Signed into an app group, nothing about the bundle says whether it reads the group's defaults.
            self.assertEqual(grouped, [f"Probe.appex {UNREAD}"])
            with mock.patch.dict(check.BUNDLE_REASONS, {"Probe.appex": READ_OWN}):
                # Read to use only its own defaults, it gives CA92.1 alone, in the group too.
                self.assertEqual(self.probe(d, links, with_reasons("CA92.1")), ([], []))
                alone, grouped = self.probe(d, links, with_reasons("CA92.1", "1C8F.1"))
                self.assertEqual((alone, grouped), ([f"Probe.appex {OUTSIDE}"], [f"Probe.appex {NOT_READ}"]))
            with mock.patch.dict(check.BUNDLE_REASONS, {"Probe.appex": READ_BOTH}):
                _, grouped = self.probe(d, links, with_reasons("CA92.1"))
                self.assertEqual(grouped, [f"Probe.appex {NEEDS_GROUP}"])
                alone, grouped = self.probe(d, links, with_reasons("CA92.1", "1C8F.1"))
                self.assertEqual(alone, [f"Probe.appex {OUTSIDE}"])
                self.assertEqual(grouped, [])

    def test_check_fails_a_bundle_that_stops_linking_what_links_says(self):
        # The iOS executables are where a change in how the check reads them would show, so a
        # category LINKS says a bundle links has to be in what check() finds there.
        defaults, boot = "NSPrivacyAccessedAPICategoryUserDefaults", "NSPrivacyAccessedAPICategorySystemBootTime"
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(check.LINKS, {"Probe.appex": {boot, defaults}}):
            alone, _ = self.probe(d, ["_write"], {"NSPrivacyTracking": False})
            self.assertEqual(alone, [f"Probe.appex doesn't link {boot}, which LINKS says it does",
                                     f"Probe.appex doesn't link {defaults}, which LINKS says it does"])
            alone, _ = self.probe(d, ["_mach_absolute_time", "_OBJC_CLASS_$_NSUserDefaults"], manifest(boot, defaults))
            self.assertEqual(alone, [])
        # Each of Tether's bundles has its entry, and it's what its manifest declares.
        for name, path in [("Tether.app", "Sources"), ("TetherWidgets.appex", "Widgets")]:
            with self.subTest(bundle=name):
                m = plistlib.loads((ROOT / path / "PrivacyInfo.xcprivacy").read_bytes())
                self.assertEqual(check.LINKS[name], check.declared(m))

    def test_it_says_which_bundles_rest_on_the_source_audit(self):
        # build-ipa.sh runs WidgetSourceTests only for a GROUP_ONLY bundle: one that gives CA92.1 too
        # declares its own store and needs no proof it has none.
        def answer(*args):
            with mock.patch("sys.stdout", new_callable=io.StringIO) as out, \
                    mock.patch("sys.stderr", new_callable=io.StringIO):
                return check.main(["--group-only", *args]), out.getvalue()
        self.assertEqual(answer("TetherWidgets.appex"), (0, "yes\n"))
        self.assertEqual(answer("Tether.app"), (0, "no\n"))
        with mock.patch.object(check, "GROUP_ONLY", set()):
            self.assertEqual(answer("TetherWidgets.appex"), (0, "no\n"))
        self.assertEqual(answer(), (2, ""))
        self.assertEqual(answer("a", "b"), (2, ""))
        run = subprocess.run([sys.executable, str(Path(check.__file__)), "--group-only", "TetherWidgets.appex"],
                             capture_output=True, text=True)
        self.assertEqual((run.returncode, run.stdout), (0, "yes\n"))

    def test_the_build_runs_the_source_audit_unless_the_answer_is_no(self):
        # build-ipa.sh's lines that ask, run as they are, with python3 answering each way: only a
        # plain no skips the audit, and a crash, a usage error or odd output stops the build.
        script = (ROOT / "scripts" / "build-ipa.sh").read_text()
        start = script.index("grouponly=$(")
        decide = script[start:script.index("if [[ $grouponly == yes ]]; then", start)]
        self.assertLess(start, script.index("WidgetSourceTests\n"))
        if not shutil.which("bash"):
            self.skipTest("needs bash")
        cases = {
            "echo yes": (0, "audit"), "echo no": (0, "skip"),
            "exit 1": (1, ""), "echo no; exit 1": (1, ""), "exit 2": (1, ""), "echo maybe": (1, ""),
            "echo; echo no": (1, ""), "true": (1, ""),
        }
        for python, (status, said) in cases.items():
            with self.subTest(python=python):
                run = subprocess.run(["bash", "-c", f"python3() {{ {python}; }}\nroot=.\n{decide}"
                                      "if [[ $grouponly == yes ]]; then echo audit; else echo skip; fi"],
                                     capture_output=True, text=True)
                self.assertEqual((run.returncode, run.stdout.strip()), (status, said), run.stderr)

    def test_check_fails_a_bundle_whose_selectors_it_stops_reading(self):
        # The class import alone links UserDefaults, so LINKS can't catch selectors going unread in an
        # iOS executable: SENDS names one each bundle sends, which has to be read from __objc_methname.
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        suite = "@selector(initWithSuiteName:)"
        links = ["_OBJC_CLASS_$_NSUserDefaults"]
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(check.SENDS, {"Probe.appex": {suite}}), \
                mock.patch.dict(check.LINKS, {"Probe.appex": {defaults}}), \
                mock.patch.dict(check.BUNDLE_REASONS, {"Probe.appex": READ_OWN}):
            alone, _ = self.probe(d, links, with_reasons("CA92.1"))
            self.assertEqual(alone, [f"Probe.appex doesn't send {suite}, which SENDS says it does"])
            bundle = Path(d) / "Probe.appex"
            (bundle / "Probe").write_bytes(macho({"__objc_methname": b"initWithSuiteName:\0dataForKey:\0"}))
            linked = subprocess.CompletedProcess([], 0, stdout="".join(f"{s}\n" for s in links), stderr="")
            with mock.patch.object(check.subprocess, "run", return_value=linked), mock.patch("sys.stdout", new_callable=io.StringIO):
                self.assertEqual(check.check(bundle), [])
        # Both of Tether's bundles open the app group's suite by name.
        self.assertEqual(set(check.SENDS), {"Tether.app", "TetherWidgets.appex"})
        for name, sent in check.SENDS.items():
            self.assertEqual(sent, {suite}, name)

    def test_check_counts_getattrlist_in_both_categories(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        linked = subprocess.CompletedProcess([], 0, stdout="_getattrlist\n", stderr="")
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.app"
            bundle.mkdir()
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
            (bundle / "Probe").write_bytes(macho({}))
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest(timestamp)))
            with mock.patch.object(check.subprocess, "run", return_value=linked), \
                    mock.patch("sys.stdout", new_callable=io.StringIO) as out:
                self.assertEqual(check.check(bundle), [f"Probe.app links getattrlist but doesn't declare {disk}{BOTH}"])
                (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest(timestamp, disk)))
                self.assertEqual(check.check(bundle), [])
            self.assertIn(f"Probe.app: links {disk} (getattrlist), {timestamp} (getattrlist)", out.getvalue())

    def test_user_defaults_count_by_their_own_selectors(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        for selector in ["@selector(boolForKey:)", "@selector(setInteger:forKey:)", "@selector(initWithSuiteName:)",
                         "@selector(setVolatileDomain:forName:)", "@selector(removeVolatileDomainForName:)"]:
            with self.subTest(selector=selector):
                self.assertEqual(check.needed([selector]), {defaults: [selector]})
                self.assertIn(selector[len("@selector("):-1], check.SELECTORS)
        # NSDictionary's and NSCache's methods by UserDefaults' names don't count.
        for generic in ["objectForKey:", "setObject:forKey:", "removeObjectForKey:"]:
            self.assertNotIn(generic, check.SELECTORS)
        with tempfile.TemporaryDirectory() as d:
            exe = Path(d) / "Probe"
            exe.write_bytes(macho({"__objc_methname": b"objectForKey:\0boolForKey:\0init\0"}))
            self.assertEqual(check.selectors(exe), ["@selector(boolForKey:)"])

    def test_getattrlistbulk_is_only_a_file_timestamp_api(self):
        self.assertEqual(check.needed(["_getattrlistbulk"]), {"NSPrivacyAccessedAPICategoryFileTimestamp": ["getattrlistbulk"]})

    def test_codes_only_for_sdks_health_research_or_keyboard_apps_dont_count(self):
        for category, code in [("NSPrivacyAccessedAPICategoryFileTimestamp", "0A2A.1"),
                               ("NSPrivacyAccessedAPICategoryUserDefaults", "C56D.1"),
                               ("NSPrivacyAccessedAPICategoryDiskSpace", "B728.1"),
                               ("NSPrivacyAccessedAPICategoryActiveKeyboards", "3EC4.1")]:
            m = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": category, "NSPrivacyAccessedAPITypeReasons": [code]}]}
            with self.subTest(code=code):
                self.assertNotIn(category, check.declared(m))
                self.assertEqual(check.problems([], m), [f"{category} has reasons that aren't Apple's for it: {code}"])

    def test_a_manifest_that_isnt_a_dictionary_is_a_problem(self):
        for m in [[], True, "x", None]:
            with self.subTest(manifest=m):
                self.assertEqual(check.problems(["_statfs"], m), ["the manifest isn't a dictionary"])
                self.assertEqual(check.declared(m), set())

    def test_api_types_must_be_a_list_when_its_there(self):
        for types in [{}, True, "NSPrivacyAccessedAPICategoryDiskSpace"]:
            m = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": types}
            with self.subTest(types=types):
                self.assertEqual(check.problems([], m), ["NSPrivacyAccessedAPITypes isn't a list"])
                self.assertEqual(check.problems(["_statfs"], m), [
                    "NSPrivacyAccessedAPITypes isn't a list",
                    "links statfs but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace",
                ])

    def test_a_selector_puts_an_executable_in_its_category(self):
        self.assertEqual(check.needed(["@selector(systemUptime)"]),
                         {"NSPrivacyAccessedAPICategorySystemBootTime": ["@selector(systemUptime)"]})
        self.assertEqual(check.needed(["@selector(fileModificationDate)"]),
                         {"NSPrivacyAccessedAPICategoryFileTimestamp": ["@selector(fileModificationDate)"]})
        self.assertEqual(check.problems(["@selector(activeInputModes)"], {"NSPrivacyTracking": False}),
                         ["links @selector(activeInputModes) but doesn't declare NSPrivacyAccessedAPICategoryActiveKeyboards"])

    def test_it_reads_selectors_from_the_selector_section(self):
        with tempfile.TemporaryDirectory() as d:
            exe = Path(d) / "X"
            for sections, found in [
                # The section's first name has no NUL before it, and still counts.
                ({"__objc_methname": b"systemUptime\0"}, ["@selector(systemUptime)"]),
                ({"__objc_methname": b"activeInputModes\0fileModificationDate\0"},
                 ["@selector(activeInputModes)", "@selector(fileModificationDate)"]),
                ({"__objc_methname": b"init\0systemUptimeLater\0mysystemUptime\0"}, []),
                # A log message or any other string with the same letters isn't a selector.
                ({"__cstring": b"\0systemUptime\0", "__objc_methname": b"init\0"}, []),
                ({"__cstring": b"\0systemUptime\0"}, []),
            ]:
                exe.write_bytes(macho(sections))
                with self.subTest(sections=sections):
                    self.assertEqual(check.selectors(exe), found)
            # Only __TEXT's section counts, and other load commands, like LC_UUID, are skipped.
            for data, found in [
                (macho({"__objc_methname": b"systemUptime\0"}, segname=b"__DATA"), []),
                (macho({"__objc_methname": b"systemUptime\0"}, before=struct.pack("<II16s", 0x1B, 24, b"")),
                 ["@selector(systemUptime)"]),
            ]:
                exe.write_bytes(data)
                with self.subTest(sections=sections):
                    self.assertEqual(check.selectors(exe), found)

    def test_it_reads_every_slice_of_a_fat_executable(self):
        with tempfile.TemporaryDirectory() as d:
            exe = Path(d) / "X"
            for magic in [check.FAT_MAGIC, check.FAT_MAGIC_64]:
                exe.write_bytes(fat(magic, macho({"__objc_methname": b"init\0"}),
                                    macho({"__objc_methname": b"systemUptime\0"})))
                with self.subTest(magic=hex(magic)):
                    self.assertEqual(check.selectors(exe), ["@selector(systemUptime)"])

    def test_a_file_that_isnt_a_64_bit_mach_o_cant_be_read(self):
        good = macho({"__objc_methname": b"systemUptime\0"})
        cases = {
            "not Mach-O": b"not a Mach-O file",
            "too short": b"\xcf\xfa",
            "header cut short": good[:18],
            "32-bit": b"\xce\xfa\xed\xfe" + good[4:],
            "load commands cut short": good[:32],
            "load command cut short": good[:40],
            "section past the end": good[:-4],
            "load command smaller than its header": good[:36] + struct.pack("<I", 4) + good[40:],
            "segment command shorter than its fixed part": good[:36] + struct.pack("<I", 16) + good[40:],
            "load command past the end": good[:36] + struct.pack("<I", 4096) + good[40:],
            "more sections than the segment holds": good[:96] + struct.pack("<I", 9) + good[100:],
            "fat header cut short": struct.pack(">II", check.FAT_MAGIC, 2) + bytes(20),
            "fat slice that isn't Mach-O": fat(check.FAT_MAGIC, b"not a Mach-O slice"),
        }
        with tempfile.TemporaryDirectory() as d:
            exe = Path(d) / "X"
            for case, data in cases.items():
                exe.write_bytes(data)
                with self.subTest(case=case), self.assertRaises(ValueError):
                    check.selectors(exe)

    def test_writing_a_documents_date_is_a_file_timestamp_api(self):
        self.assertEqual(check.needed(["@selector(setFileModificationDate:)"]),
                         {"NSPrivacyAccessedAPICategoryFileTimestamp": ["@selector(setFileModificationDate:)"]})

    def test_a_selector_counts_without_apples_class(self):
        # A call on an object passed in needs no class symbol, so the selector alone counts.
        self.assertEqual(check.needed(["@selector(fileModificationDate)", "_write"]),
                         {"NSPrivacyAccessedAPICategoryFileTimestamp": ["@selector(fileModificationDate)"]})
        self.assertEqual(check.problems(["@selector(systemUptime)", "_write"], manifest()),
                         ["links @selector(systemUptime) but doesn't declare NSPrivacyAccessedAPICategorySystemBootTime"])

    def test_a_bundle_that_calls_system_uptime_declares_boot_time(self):
        linked = subprocess.CompletedProcess([], 0, stdout="_write\n_OBJC_CLASS_$_NSProcessInfo\n", stderr="")
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.app"
            bundle.mkdir()
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest()))
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
            (bundle / "Probe").write_bytes(macho({"__objc_methname": b"systemUptime\0"}))
            with mock.patch.object(check.subprocess, "run", return_value=linked), mock.patch("sys.stdout", new_callable=io.StringIO):
                self.assertEqual(check.check(bundle), [
                    "Probe.app links @selector(systemUptime) but doesn't declare NSPrivacyAccessedAPICategorySystemBootTime"])
                (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest("NSPrivacyAccessedAPICategorySystemBootTime")))
                self.assertEqual(check.check(bundle), [])
            # Without ProcessInfo it still counts: the call can be on an object passed in.
            linked.stdout = "_write\n"
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest()))
            with mock.patch.object(check.subprocess, "run", return_value=linked), mock.patch("sys.stdout", new_callable=io.StringIO):
                self.assertEqual(check.check(bundle), [
                    "Probe.app links @selector(systemUptime) but doesn't declare NSPrivacyAccessedAPICategorySystemBootTime"])

    def test_swiftuis_app_storage_is_user_defaults(self):
        # A bundle that reaches UserDefaults only through @AppStorage links SwiftUI's type, not NSUserDefaults.
        app_storage = "_$s7SwiftUI10AppStorageVMa"
        self.assertEqual(check.needed([app_storage]), {"NSPrivacyAccessedAPICategoryUserDefaults": ["SwiftUI.AppStorage"]})
        self.assertEqual(check.needed([app_storage, "_OBJC_CLASS_$_NSUserDefaults"]),
                         {"NSPrivacyAccessedAPICategoryUserDefaults": ["OBJC_CLASS_$_NSUserDefaults", "SwiftUI.AppStorage"]})
        self.assertEqual(check.problems([app_storage], {"NSPrivacyTracking": False}),
                         ["links SwiftUI.AppStorage but doesn't declare NSPrivacyAccessedAPICategoryUserDefaults"])
        # Only a Swift symbol: the same letters in a C name aren't SwiftUI's type.
        self.assertEqual(check.needed(["_x7SwiftUI10AppStorageV"]), {})

    def test_user_defaults_reasons_follow_the_store_the_code_reads(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        own = f"links UserDefaults but doesn't give CA92.1, its own defaults' reason, for {defaults}"
        outside = f"gives 1C8F.1 for {defaults} but isn't signed into an app group"
        # A suite's selector is the same for the bundle's own and the group's, AppStorage shows no
        # store, and standardUserDefaults is its own, so however a bundle reaches UserDefaults, it
        # gives its own defaults' reason. Whether it gives the group's comes from reading its code:
        # being signed into the group doesn't mean it reads the group's defaults.
        for links in [["_OBJC_CLASS_$_NSUserDefaults"], ["@selector(initWithSuiteName:)"], ["_$s7SwiftUI10AppStorageVMa"],
                      ["@selector(standardUserDefaults)"]]:
            with self.subTest(links=links):
                # Outside an app group, every store is the bundle's own.
                self.assertEqual(check.problems(links, with_reasons("CA92.1")), [])
                self.assertEqual(check.problems(links, with_reasons("1C8F.1")), [own, outside])
                self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1")), [outside])
                # In one, with nothing read, it fails whatever it gives.
                self.assertEqual(check.problems(links, with_reasons("CA92.1"), app_group=True), [UNREAD])
                self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), app_group=True), [UNREAD])
                # Read to use only its own defaults, CA92.1 alone, as for a member that only uses .standard.
                self.assertEqual(check.problems(links, with_reasons("CA92.1"), READ_OWN, app_group=True), [])
                # And not the group's as well: being in the group doesn't make it read the group's defaults.
                self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), READ_OWN, app_group=True),
                                 [NOT_READ])
                # Read to use the group's as well, both.
                self.assertEqual(check.problems(links, with_reasons("CA92.1"), READ_BOTH, app_group=True), [NEEDS_GROUP])
                self.assertEqual(check.problems(links, with_reasons("1C8F.1"), READ_BOTH, app_group=True), [own])
                self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), READ_BOTH, app_group=True), [])
        links = ["_OBJC_CLASS_$_NSUserDefaults"]
        # The managed configuration's reason can't stand in: the check can't see which keys it reads.
        self.assertEqual(check.problems(links, with_reasons("AC6B.1")), [own])
        # Undeclared, the missing category is the problem.
        self.assertEqual(check.problems(links, {"NSPrivacyTracking": False}, app_group=True),
                         [f"links OBJC_CLASS_$_NSUserDefaults but doesn't declare {defaults}"])
        # A bundle that doesn't link UserDefaults owes no reason, and still can't claim the group's.
        self.assertEqual(check.problems(["_write"], {"NSPrivacyTracking": False}), [])
        self.assertEqual(check.problems(["_write"], with_reasons("1C8F.1"), app_group=True), [])
        self.assertEqual(check.problems(["_write"], with_reasons("1C8F.1")), [outside])
        # The app gives both, with its other reasons.
        self.assertEqual(check.problems(links + ["_stat", "_mach_absolute_time"], plistlib.loads(
            (ROOT / "Sources" / "PrivacyInfo.xcprivacy").read_bytes()), check.BUNDLE_REASONS["Tether.app"], app_group=True), [])

    def test_a_group_only_bundle_gives_the_groups_reason_alone(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        # What the widgets link: the class, a suite opened by name, and a key's data.
        links = ["_OBJC_CLASS_$_NSUserDefaults", "@selector(initWithSuiteName:)", "@selector(dataForKey:)"]
        self.assertEqual(check.problems(links, with_reasons("1C8F.1"), app_group=True, group_only=True), [])
        # Its own defaults' reason would say it has some.
        self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), app_group=True, group_only=True), [NOT_OWN])
        self.assertEqual(check.problems(links, with_reasons("CA92.1"), app_group=True, group_only=True), [GROUP, NOT_OWN])
        # Nor any other reason: the managed configuration's says it reads keys it doesn't.
        self.assertEqual(check.problems(links, with_reasons("1C8F.1", "AC6B.1"), app_group=True, group_only=True),
                         [NOT_OWN.replace("CA92.1", "AC6B.1")])
        self.assertEqual(check.problems(links, with_reasons("AC6B.1", "CA92.1", "1C8F.1"), app_group=True, group_only=True),
                         [NOT_OWN.replace("CA92.1", "AC6B.1, CA92.1")])
        # Outside an app group a suite is the bundle's own, so it can't be group-only there.
        self.assertEqual(check.problems(links, with_reasons("1C8F.1"), group_only=True), [UNGROUPED, OUTSIDE])
        # Undeclared, the missing category is the problem, as for any bundle.
        self.assertEqual(check.problems(links, {"NSPrivacyTracking": False}, app_group=True, group_only=True),
                         [f"links @selector(dataForKey:), @selector(initWithSuiteName:), OBJC_CLASS_$_NSUserDefaults "
                          f"but doesn't declare {defaults}"])
        # Every key getter and setter is fine, and each of them is one the check counts.
        allowed = check.GROUP_ONLY_SYMBOLS
        self.assertLess(allowed, check.CATEGORIES[defaults])
        self.assertEqual(check.problems(sorted(allowed), with_reasons("1C8F.1"), app_group=True, group_only=True), [])
        # A group-only bundle that doesn't link UserDefaults owes nothing.
        self.assertEqual(check.problems(["_write"], {"NSPrivacyTracking": False}, app_group=True, group_only=True), [])

    def test_a_group_only_bundle_fails_on_anything_that_reaches_another_store(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        others = sorted(check.CATEGORIES[defaults] - check.GROUP_ONLY_SYMBOLS)
        # Each of these reaches a store besides the suite it opened: the bundle's own, another
        # domain, or one it can't show, like AppStorage's.
        for symbol in ["@selector(standardUserDefaults)", "@selector(addSuiteNamed:)", "@selector(registerDefaults:)",
                       "@selector(persistentDomainForName:)", "@selector(volatileDomainNames)",
                       "@selector(dictionaryRepresentation)", "@selector(objectIsForcedForKey:)"]:
            self.assertIn(symbol, others)
        for symbol in others + ["_$s7SwiftUI10AppStorageVMa"]:
            label = check.needed([symbol])[defaults][0]
            with self.subTest(symbol=label):
                self.assertEqual(check.problems(["_OBJC_CLASS_$_NSUserDefaults", symbol], with_reasons("1C8F.1"),
                                                app_group=True, group_only=True), [other_store(label)])
                # Out of GROUP_ONLY, it's the usual rule: its own defaults' reason too, and its code
                # read for whether it uses the group's.
                self.assertEqual(check.problems(["_OBJC_CLASS_$_NSUserDefaults", symbol], with_reasons("1C8F.1"),
                                                app_group=True), [OWN, UNREAD])
        # All of them at once are named together.
        self.assertEqual(check.problems(["@selector(standardUserDefaults)", "_$s7SwiftUI10AppStorageVMa"], with_reasons("1C8F.1"),
                                        app_group=True, group_only=True),
                         [other_store("@selector(standardUserDefaults)", "SwiftUI.AppStorage")])

    def test_check_holds_the_widgets_to_their_app_group(self):
        self.assertEqual(check.GROUP_ONLY, {"TetherWidgets.appex"})
        links = ["_OBJC_CLASS_$_NSUserDefaults", "@selector(initWithSuiteName:)"]
        with tempfile.TemporaryDirectory() as d, mock.patch.object(check, "GROUP_ONLY", {"Probe.appex"}):
            alone, grouped = self.probe(d, links, with_reasons("1C8F.1"))
            self.assertEqual(alone, [f"Probe.appex {UNGROUPED}", f"Probe.appex {OUTSIDE}"])
            self.assertEqual(grouped, [])
            _, grouped = self.probe(d, links + ["@selector(standardUserDefaults)"], with_reasons("1C8F.1"))
            self.assertEqual(grouped, [f"Probe.appex {other_store('@selector(standardUserDefaults)')}"])
        # Any other bundle still owes its own defaults' reason, and its code read for the group's.
        with tempfile.TemporaryDirectory() as d:
            _, grouped = self.probe(d, links, with_reasons("1C8F.1"))
            self.assertEqual(grouped, [f"Probe.appex {OWN}", f"Probe.appex {UNREAD}"])

    def test_a_selector_counts_whichever_class_it_was_sent_to(self):
        # The executable keeps no receiver types: NSUbiquitousKeyValueStore's boolForKey: counts as
        # UserDefaults', and the methods every dictionary has don't count at all. See the top.
        self.assertEqual(check.needed(["_OBJC_CLASS_$_NSUbiquitousKeyValueStore", "@selector(boolForKey:)"]),
                         {"NSPrivacyAccessedAPICategoryUserDefaults": ["@selector(boolForKey:)"]})
        for generic in ["objectForKey:", "setObject:forKey:", "removeObjectForKey:"]:
            with self.subTest(selector=generic):
                self.assertNotIn(generic, check.SELECTORS)
                self.assertEqual(check.needed([f"@selector({generic})"]), {})

    def test_a_bundle_gives_the_reasons_its_calls_need(self):
        app = check.BUNDLE_REASONS["Tether.app"]
        # Read from its code: its own defaults (@AppStorage) and the app group's (WidgetState).
        self.assertEqual(app["NSPrivacyAccessedAPICategoryUserDefaults"], {"CA92.1", "1C8F.1"})
        # A bundle that doesn't link a category owes no reason for it.
        self.assertEqual(check.problems(["_write"], {"NSPrivacyTracking": False}, reasons=app), [])
        self.assertNotIn("TetherWidgets.appex", check.BUNDLE_REASONS)

    def test_the_app_gives_its_log_and_timer_reasons(self):
        # The log's size is a file in the app's container (C617.1), not a timestamp shown to the
        # person (DDA9.1), and the Go runtime's clock times things inside the app (35F9.1), not
        # absolute timestamps (8FFB.1).
        app = check.BUNDLE_REASONS["Tether.app"]
        cases = {
            "NSPrivacyAccessedAPICategoryFileTimestamp": ("_stat", "DDA9.1", "C617.1"),
            "NSPrivacyAccessedAPICategorySystemBootTime": ("_mach_absolute_time", "8FFB.1", "35F9.1"),
        }
        for category, (symbol, wrong, right) in cases.items():
            with self.subTest(category=category):
                m = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                    {"NSPrivacyAccessedAPIType": category, "NSPrivacyAccessedAPITypeReasons": [wrong]}]}
                self.assertEqual(check.problems([symbol], m, reasons=app),
                                 [f"links {category} but doesn't give {right}, its reasons in BUNDLE_REASONS",
                                  f"gives {wrong} for {category}, beyond its reasons in BUNDLE_REASONS"])
                m["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = [right]
                self.assertEqual(check.problems([symbol], m, reasons=app), [])

    def test_a_reviewed_bundle_gives_only_its_reviewed_reasons(self):
        # BUNDLE_REASONS is the whole set read from the code: a packaged manifest that adds a reason,
        # or a category, fails even when that reason is Apple's and nothing links the category.
        app = check.BUNDLE_REASONS["Tether.app"]
        packaged = plistlib.loads((ROOT / "Sources" / "PrivacyInfo.xcprivacy").read_bytes())
        links = ["_OBJC_CLASS_$_NSUserDefaults", "_stat", "_mach_absolute_time"]
        self.assertEqual(check.problems(links, packaged, app, app_group=True), [])
        for category, extra in [("NSPrivacyAccessedAPICategoryUserDefaults", "AC6B.1"),
                                ("NSPrivacyAccessedAPICategoryFileTimestamp", "3B52.1"),
                                ("NSPrivacyAccessedAPICategorySystemBootTime", "8FFB.1")]:
            for linked in (links, ["_write"]):
                with self.subTest(category=category, linked=linked):
                    m = copy.deepcopy(packaged)
                    entry = next(e for e in m["NSPrivacyAccessedAPITypes"] if e["NSPrivacyAccessedAPIType"] == category)
                    entry["NSPrivacyAccessedAPITypeReasons"].append(extra)
                    self.assertEqual(check.problems(linked, m, app, app_group=True),
                                     [f"gives {extra} for {category}, beyond its reasons in BUNDLE_REASONS"])
        disk = "NSPrivacyAccessedAPICategoryDiskSpace"
        m = copy.deepcopy(packaged)
        m["NSPrivacyAccessedAPITypes"].append({"NSPrivacyAccessedAPIType": disk, "NSPrivacyAccessedAPITypeReasons": ["E174.1"]})
        self.assertEqual(check.problems(links, m, app, app_group=True),
                         [f"declares {disk}, which its reasons in BUNDLE_REASONS don't cover"])
        # An empty entry in BUNDLE_REASONS reviews nothing, so every category is outside it.
        self.assertEqual(check.problems([], with_reasons("CA92.1"), {}),
                         ["declares NSPrivacyAccessedAPICategoryUserDefaults, which its reasons in BUNDLE_REASONS don't cover"])
        # With no entry, the bundle's reasons are checked against Apple's alone, as for a probe.
        self.assertEqual(check.problems([], with_reasons("CA92.1")), [])

    def test_a_group_only_bundle_declares_only_user_defaults(self):
        packaged = plistlib.loads((ROOT / "Widgets" / "PrivacyInfo.xcprivacy").read_bytes())
        links = ["_OBJC_CLASS_$_NSUserDefaults", "@selector(initWithSuiteName:)", "@selector(dataForKey:)"]
        self.assertEqual(check.problems(links, packaged, app_group=True, group_only=True), [])
        boot = "NSPrivacyAccessedAPICategorySystemBootTime"
        m = copy.deepcopy(packaged)
        m["NSPrivacyAccessedAPITypes"].append({"NSPrivacyAccessedAPIType": boot, "NSPrivacyAccessedAPITypeReasons": ["35F9.1"]})
        problem = f"declares {boot}, but GROUP_ONLY covers only NSPrivacyAccessedAPICategoryUserDefaults"
        self.assertEqual(check.problems(links, m, app_group=True, group_only=True), [problem])
        self.assertEqual(check.problems(links + ["_mach_absolute_time"], m, app_group=True, group_only=True), [problem])

    def test_the_command_checks_only_reviewed_bundles(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(check, "check", return_value=[]) as checked, \
                mock.patch("sys.stderr", new_callable=io.StringIO) as err:
            names = [str(Path(d) / n) for n in ("Tether.app", "TetherWidgets.appex")]
            self.assertEqual(check.main(["--app-group", *names]), 0)
            self.assertEqual(checked.call_count, 2)
            self.assertEqual(check.main(["--app-group", *names, str(Path(d) / "Other.appex")]), 1)
        self.assertEqual(err.getvalue(), "error: Other.appex is in neither BUNDLE_REASONS nor GROUP_ONLY, "
                                         "so no reading of its code backs its reasons\n")

    def test_only_the_probe_command_takes_a_probe_as_reviewed(self):
        self.assertTrue(check.reviewed("Tether.app"))
        self.assertTrue(check.reviewed("TetherWidgets.appex"))
        self.assertFalse(check.reviewed("Probe.app"))
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.app"
            bundle.mkdir()
            unreviewed = "error: Probe.app is in neither BUNDLE_REASONS nor GROUP_ONLY, so no reading of its code backs its reasons"
            real = subprocess.run([sys.executable, str(Path(check.__file__)), str(bundle)], capture_output=True, text=True)
            probe = subprocess.run(command(bundle), capture_output=True, text=True)
        self.assertEqual(real.returncode, 1)
        self.assertEqual(real.stderr.splitlines(), [unreviewed, "error: Probe.app has no PrivacyInfo.xcprivacy"])
        self.assertEqual(probe.returncode, 1)
        self.assertEqual(probe.stderr.splitlines(), ["error: Probe.app has no PrivacyInfo.xcprivacy"])

    def test_reasons_cover_a_category_reached_through_getattrlist(self):
        timestamps = "NSPrivacyAccessedAPICategoryFileTimestamp"
        m = manifest(timestamps, "NSPrivacyAccessedAPICategoryDiskSpace")
        m["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = ["DDA9.1"]
        disk = "NSPrivacyAccessedAPICategoryDiskSpace"
        needs = {timestamps: {"C617.1"}, disk: set(m["NSPrivacyAccessedAPITypes"][1]["NSPrivacyAccessedAPITypeReasons"])}
        self.assertEqual(check.problems(["_getattrlist"], m, reasons=needs),
                         [f"links {timestamps} but doesn't give C617.1, its reasons in BUNDLE_REASONS",
                          f"gives DDA9.1 for {timestamps}, beyond its reasons in BUNDLE_REASONS"])
        m["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = ["C617.1"]
        self.assertEqual(check.problems(["_getattrlist"], m, reasons=needs), [])

    def test_app_group_alone_is_no_bundle(self):
        with mock.patch("sys.stderr", new_callable=io.StringIO) as err:
            self.assertEqual(check.main(["--app-group"]), 2)
        self.assertIn("usage", err.getvalue())

    def test_keys_that_arent_apples_are_a_problem(self):
        m = manifest()
        m["NSPrivacyTrackingDomain"] = []
        m["Notes"] = "x"
        self.assertEqual(check.problems([], m), ["the manifest has keys that aren't Apple's: NSPrivacyTrackingDomain, Notes"])

    def test_an_empty_collected_list_declares_nothing(self):
        m = {"NSPrivacyTracking": False, "NSPrivacyCollectedDataTypes": []}
        self.assertEqual(check.problems([], m), [])
        self.assertEqual(check.problems(["_mach_absolute_time"], m),
                         ["links mach_absolute_time but doesn't declare NSPrivacyAccessedAPICategorySystemBootTime"])

    def test_an_empty_api_types_list_is_left_out(self):
        # TN3181 calls an empty NSPrivacyAccessedAPITypes invalid: a bundle with nothing to list removes it.
        m = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": []}
        self.assertEqual(check.problems([], m), ["NSPrivacyAccessedAPITypes is empty: leave it out"])

    def test_omitted_keys_declare_nothing(self):
        # Only NSPrivacyTracking is required, by Tether: Apple's keys can all be left out.
        self.assertEqual(check.problems([], {"NSPrivacyTracking": False}), [])
        self.assertEqual(check.problems(["_statfs"], {"NSPrivacyTracking": False}),
                         ["links statfs but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace"])
        self.assertEqual(check.problems([], {}), ["NSPrivacyTracking isn't false"])

    def test_tracking_domains_only_with_tracking(self):
        # The key belongs only to a manifest that tracks, so with tracking off it's left out, even empty.
        m = manifest()
        for domains in [[], ["ads.example.com"]]:
            m["NSPrivacyTrackingDomains"] = domains
            with self.subTest(domains=domains):
                self.assertEqual(check.problems([], m),
                                 ["NSPrivacyTrackingDomains is there while NSPrivacyTracking is false: leave it out"])
        for domains in ["ads.example.com", {"a": 1}, [1]]:
            m["NSPrivacyTrackingDomains"] = domains
            with self.subTest(domains=domains):
                self.assertEqual(check.problems([], m), ["NSPrivacyTrackingDomains isn't a list of domains"])

    def test_collected_data_types_must_be_a_list(self):
        m = manifest()
        m["NSPrivacyCollectedDataTypes"] = []
        self.assertEqual(check.problems([], m), [])
        for collected in [{}, "x"]:
            m["NSPrivacyCollectedDataTypes"] = collected
            with self.subTest(collected=collected):
                self.assertEqual(check.problems([], m), ["NSPrivacyCollectedDataTypes isn't a list"])

    def test_a_collected_data_type_has_apples_four_keys(self):
        good = {
            "NSPrivacyCollectedDataType": "NSPrivacyCollectedDataTypeCrashData",
            "NSPrivacyCollectedDataTypeLinked": False,
            "NSPrivacyCollectedDataTypeTracking": False,
            "NSPrivacyCollectedDataTypePurposes": ["NSPrivacyCollectedDataTypePurposeAppFunctionality"],
        }
        m = manifest()
        m["NSPrivacyCollectedDataTypes"] = [good]
        self.assertEqual(check.problems([], m), [])
        shape = ("NSPrivacyCollectedDataTypeCrashData doesn't have exactly NSPrivacyCollectedDataType, "
                 "NSPrivacyCollectedDataTypeLinked, NSPrivacyCollectedDataTypeTracking, "
                 "NSPrivacyCollectedDataTypePurposes, each of its type")
        cases = {
            "not a dictionary": ([1], "NSPrivacyCollectedDataTypes has an entry that isn't a dictionary"),
            "a key missing": ({k: v for k, v in good.items() if k != "NSPrivacyCollectedDataTypeLinked"}, shape),
            "an extra key": ({**good, "Note": "x"}, shape),
            "a string for a bool": ({**good, "NSPrivacyCollectedDataTypeLinked": "no"}, shape),
            "no purposes": ({**good, "NSPrivacyCollectedDataTypePurposes": []}, "NSPrivacyCollectedDataTypeCrashData has no list of purposes"),
            "a data type that isn't Apple's": ({**good, "NSPrivacyCollectedDataType": "NSPrivacyCollectedDataTypeCrashDatta"},
                                               "NSPrivacyCollectedDataTypeCrashDatta isn't one of Apple's collected data types"),
            "a purpose that isn't Apple's": ({**good, "NSPrivacyCollectedDataTypePurposes": [
                "NSPrivacyCollectedDataTypePurposeAppFunctionality", "NSPrivacyCollectedDataTypePurposeAppFunctionalty"]},
                "NSPrivacyCollectedDataTypeCrashData has purposes that aren't Apple's: NSPrivacyCollectedDataTypePurposeAppFunctionalty"),
            "a purpose that isn't a string": ({**good, "NSPrivacyCollectedDataTypePurposes": [7]},
                                              "NSPrivacyCollectedDataTypeCrashData has purposes that aren't Apple's: 7"),
            "a purpose twice": ({**good, "NSPrivacyCollectedDataTypePurposes": [
                "NSPrivacyCollectedDataTypePurposeAnalytics", "NSPrivacyCollectedDataTypePurposeAnalytics"]},
                "NSPrivacyCollectedDataTypeCrashData lists a purpose more than once"),
            "tracking": ({**good, "NSPrivacyCollectedDataTypeTracking": True},
                         "NSPrivacyCollectedDataTypeCrashData is used for tracking while NSPrivacyTracking is false"),
        }
        for case, (entry, problem) in cases.items():
            m["NSPrivacyCollectedDataTypes"] = entry if isinstance(entry, list) else [entry]
            with self.subTest(case=case):
                self.assertEqual(check.problems([], m), [problem])

    def test_a_category_or_reason_listed_twice_is_a_problem(self):
        disk = "NSPrivacyAccessedAPICategoryDiskSpace"
        twice = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": disk, "NSPrivacyAccessedAPITypeReasons": ["85F4.1"]},
            {"NSPrivacyAccessedAPIType": disk, "NSPrivacyAccessedAPITypeReasons": ["E174.1"]}]}
        self.assertEqual(check.problems([], twice), [f"{disk} is declared more than once"])
        repeated = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": disk, "NSPrivacyAccessedAPITypeReasons": ["85F4.1", "85F4.1"]}]}
        self.assertEqual(check.problems(["_statfs"], repeated), [
            f"{disk} lists a reason more than once",
            f"links statfs but doesn't declare {disk}",
        ])

    def test_a_category_linked_but_not_declared_is_a_problem(self):
        self.assertEqual(check.problems(["_statfs"], manifest()),
                         ["links statfs but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace"])
        self.assertEqual(check.problems(["_statfs"], manifest("NSPrivacyAccessedAPICategoryDiskSpace")), [])

    def test_a_category_without_a_reason_doesnt_count(self):
        m = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategorySystemBootTime", "NSPrivacyAccessedAPITypeReasons": []}]}
        self.assertEqual(check.problems(["_mach_absolute_time"], m), [
            "NSPrivacyAccessedAPICategorySystemBootTime has no list of reasons",
            "links mach_absolute_time but doesn't declare NSPrivacyAccessedAPICategorySystemBootTime",
        ])

    def test_reasons_must_be_a_list_of_the_categorys_own_codes(self):
        disk = "NSPrivacyAccessedAPICategoryDiskSpace"
        for reasons in [{"85F4.1": True}, "85F4.1", ["CA92.1"], ["85F4.2"], []]:
            m = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": disk, "NSPrivacyAccessedAPITypeReasons": reasons}]}
            with self.subTest(reasons=reasons):
                self.assertNotIn(disk, check.declared(m))
                self.assertEqual(len(check.problems(["_statfs"], m)), 2, "the bad reasons, and the undeclared category")
        self.assertEqual(check.problems(["_statfs"], manifest(disk)), [])

    def test_an_unknown_category_is_a_problem(self):
        m = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryDisk", "NSPrivacyAccessedAPITypeReasons": ["85F4.1"]}]}
        self.assertEqual(check.problems([], m), ["NSPrivacyAccessedAPICategoryDisk isn't a required-reason API category"])

    def test_foundation_keys_put_an_executable_in_their_categories(self):
        found = check.needed(["_NSURLContentModificationDateKey", "_NSFileModificationDate", "_NSURLVolumeAvailableCapacityKey", "_NSFileSystemFreeSize"])
        self.assertEqual(found, {
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["NSFileModificationDate", "NSURLContentModificationDateKey"],
            "NSPrivacyAccessedAPICategoryDiskSpace": ["NSFileSystemFreeSize", "NSURLVolumeAvailableCapacityKey"],
        })

    def test_tracking_must_be_false(self):
        self.assertEqual(check.problems([], manifest(tracking=True)), ["NSPrivacyTracking isn't false"])

    def test_other_symbols_need_nothing(self):
        self.assertEqual(check.needed(["_write", "_socket", "_OBJC_CLASS_$_NSFileManager"]), {})


# A plist plistlib starts to read as XML and fails on with ExpatError, not ValueError.
BROKEN_XML = b'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>a</string></dict></plist>'


class EntryShapeTests(unittest.TestCase):
    DISK = "NSPrivacyAccessedAPICategoryDiskSpace"

    def problems(self, entry, symbols=("_statfs",)):
        return check.problems(list(symbols), {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [entry]})

    def test_a_category_that_isnt_a_string_is_reported_not_raised(self):
        for category in [["NSPrivacyAccessedAPICategoryDiskSpace"], {"x": 1}, 7, None]:
            with self.subTest(category=category):
                self.assertEqual(self.problems({"NSPrivacyAccessedAPIType": category, "NSPrivacyAccessedAPITypeReasons": ["85F4.1"]}), [
                    f"{category!r} isn't a required-reason API category",
                    f"links statfs but doesn't declare {self.DISK}",
                ])

    def test_a_reason_that_isnt_a_string_is_reported_not_raised(self):
        for reason in [["85F4.1"], {"85F4.1": True}, 1]:
            with self.subTest(reason=reason):
                self.assertEqual(self.problems({"NSPrivacyAccessedAPIType": self.DISK, "NSPrivacyAccessedAPITypeReasons": ["85F4.1", reason]}), [
                    f"{self.DISK} has reasons that aren't Apple's for it: {reason}",
                    f"links statfs but doesn't declare {self.DISK}",
                ])

    def test_an_entry_has_exactly_the_two_keys(self):
        entry = {"NSPrivacyAccessedAPIType": self.DISK, "NSPrivacyAccessedAPITypeReasons": ["85F4.1"], "Note": "x"}
        self.assertEqual(self.problems(entry), [
            f"{self.DISK} has keys besides the type and its reasons: Note",
            f"links statfs but doesn't declare {self.DISK}",
        ])
        del entry["Note"]
        self.assertEqual(self.problems(entry), [])

    def test_a_bundle_that_cant_be_read_doesnt_stop_the_others(self):
        good = manifest()
        cases = {
            "manifest that isn't a plist": (b"not a plist", {"CFBundleExecutable": "X"}),
            "manifest with mismatched XML tags": (BROKEN_XML, {"CFBundleExecutable": "X"}),
            "Info.plist with mismatched XML tags": (plistlib.dumps(good), BROKEN_XML),
            "Info.plist that's an array": (plistlib.dumps(good), ["CFBundleExecutable"]),
            "Info.plist without the executable": (plistlib.dumps(good), {}),
            "executable name that isn't a string": (plistlib.dumps(good), {"CFBundleExecutable": 7}),
            "executable outside the bundle": (plistlib.dumps(good), {"CFBundleExecutable": "../X"}),
            "executable by absolute path": (plistlib.dumps(good), {"CFBundleExecutable": sys.executable}),
            "executable that's the bundle itself": (plistlib.dumps(good), {"CFBundleExecutable": "."}),
            "empty executable name": (plistlib.dumps(good), {"CFBundleExecutable": ""}),
        }
        with tempfile.TemporaryDirectory() as d:
            bundles = []
            for i, (privacy, info) in enumerate(cases.values()):
                bundle = Path(d) / f"B{i}.app"
                bundle.mkdir()
                (bundle / "PrivacyInfo.xcprivacy").write_bytes(privacy)
                (bundle / "Info.plist").write_bytes(info if isinstance(info, bytes) else plistlib.dumps(info))
                bundles.append(bundle)
            result = subprocess.run(command(*bundles), capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("Traceback", result.stderr)
        for i, case in enumerate(cases):
            with self.subTest(case=case):
                self.assertIn(f"B{i}.app can't be checked", result.stderr)
        self.assertIn("isn't a readable plist (ExpatError", result.stderr)
        self.assertIn("CFBundleExecutable '../X' isn't a file name in the bundle", result.stderr)

    def test_the_executable_is_a_file_in_the_bundle(self):
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "B.app"
            bundle.mkdir()
            (Path(d) / "X").write_bytes(b"")
            (bundle / "Real").write_bytes(b"")
            self.assertEqual(check.bundle_executable(bundle, "Real"), bundle / "Real")
            (bundle / "Link").symlink_to(Path(d) / "X")
            (bundle / "Dir").mkdir()
            for name in ["Link", "Dir", "Missing"]:
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, "isn't a file in the bundle"):
                    check.bundle_executable(bundle, name)
            for name in ["../X", str(Path(d) / "X"), "Dir/Real", ".", "..", "", None]:
                with self.subTest(name=name), self.assertRaisesRegex(ValueError, "isn't a file name in the bundle"):
                    check.bundle_executable(bundle, name)

    def test_a_bundle_without_a_manifest_or_imports_is_a_problem(self):
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.app"
            bundle.mkdir()
            self.assertEqual(check.check(bundle), ["Probe.app has no PrivacyInfo.xcprivacy"])
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest()))
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
            (bundle / "Probe").write_bytes(macho({"__objc_methname": b"systemUptime\0"}))
            nothing = subprocess.CompletedProcess([], 0, stdout="\n", stderr="")
            with mock.patch.object(check.subprocess, "run", return_value=nothing):
                self.assertEqual(check.check(bundle), ["Probe.app: nm found no imported symbols in Probe"])

    def test_it_reads_every_slice_of_a_universal_executable(self):
        # nm prints each slice under a line naming it, and only the host's slice without -arch all.
        said = ("\n/tmp/Probe.app/Probe (for architecture x86_64):\n_statfs\n_write\n"
                "\n/tmp/Probe.app/Probe (for architecture arm64):\n_write\n_mach_absolute_time\n")
        run = subprocess.CompletedProcess([], 0, stdout=said, stderr="")
        with mock.patch.object(check.subprocess, "run", return_value=run) as nm:
            symbols = check.undefined_symbols(Path("/tmp/Probe.app/Probe"))
        self.assertEqual(nm.call_args.args[0], ["xcrun", "nm", "-u", "-j", "-arch", "all", "/tmp/Probe.app/Probe"])
        self.assertEqual(symbols, ["_statfs", "_write", "_write", "_mach_absolute_time"])
        self.assertEqual(set(check.needed(symbols)), {"NSPrivacyAccessedAPICategoryDiskSpace", "NSPrivacyAccessedAPICategorySystemBootTime"})
        # A thin executable's output has no such lines.
        run.stdout = "_stat\n_write\n"
        with mock.patch.object(check.subprocess, "run", return_value=run):
            self.assertEqual(check.undefined_symbols(Path("Probe")), ["_stat", "_write"])

    def test_when_nm_fails_its_stderr_names_the_bundle(self):
        failed = subprocess.CompletedProcess([], 1, stdout="", stderr="nm: error: Probe: truncated or malformed object\n")
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.app"
            bundle.mkdir()
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest()))
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
            (bundle / "Probe").write_bytes(b"not a Mach-O file")
            with mock.patch.object(check.subprocess, "run", return_value=failed), \
                    mock.patch("sys.stderr", new_callable=io.StringIO) as err:
                self.assertEqual(check.main([str(bundle)]), 1)
        self.assertIn("Probe.app can't be checked", err.getvalue())
        self.assertIn("nm failed on Probe with status 1: nm: error: Probe: truncated or malformed object", err.getvalue())
        failed.stderr = ""
        with self.assertRaisesRegex(ValueError, "nm failed on Probe with status 1: nothing on stderr"), \
                mock.patch.object(check.subprocess, "run", return_value=failed):
            check.undefined_symbols(Path("Probe"))


# On macOS only, where CI runs these. There a missing xcrun is an error, not a skip.
@unittest.skipUnless(sys.platform == "darwin", "needs macOS and Xcode's command line tools")
class BinaryTests(unittest.TestCase):
    """The command on a bundle with a real executable, so a change in what nm prints can't make the
    check pass without finding anything. On macOS, which is where CI runs them."""

    C = """
    #include <stdint.h>
    #include <sys/stat.h>
    uint64_t mach_absolute_time(void);
    int main(int argc, char **argv) {
        struct stat st;
        return stat(argv[0], &st) + (int)(mach_absolute_time() & 1);
    }
    """

    # UserDefaults is the widgets' only category, and it comes from Swift, as an Objective-C class.
    SWIFT = """
    import Foundation
    print(UserDefaults(suiteName: CommandLine.arguments.last)?.bool(forKey: "k") ?? false)
    """

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        self.bundle = self.dir / "Probe.app"
        self.bundle.mkdir()
        (self.dir / "probe.c").write_text(self.C)
        subprocess.run(["xcrun", "clang", "-o", str(self.bundle / "Probe"), str(self.dir / "probe.c")], check=True)
        (self.bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))

    # @AppStorage reaches UserDefaults inside SwiftUI, so the executable links SwiftUI's type instead.
    APP_STORAGE = """
    import SwiftUI
    struct Flag: View {
        @AppStorage("k") var on = false
        var body: some View { Text(on ? "on" : "off") }
    }
    print(Flag().on)
    """

    def swift_bundle(self, source=None, name="Defaults"):
        bundle = self.dir / f"{name}.appex"
        bundle.mkdir()
        (self.dir / f"{name}.swift").write_text(source or self.SWIFT)
        subprocess.run(["xcrun", "swiftc", "-o", str(bundle / name), str(self.dir / f"{name}.swift")], check=True)
        (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": name}))
        return bundle

    def run_check(self, *categories, bundle=None):
        bundle = bundle or self.bundle
        (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest(*categories)))
        return subprocess.run(command(str(bundle)), capture_output=True, text=True)

    def test_it_finds_what_a_real_executable_links(self):
        self.assertEqual(check.needed(check.undefined_symbols(self.bundle / "Probe")), {
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["stat"],
            "NSPrivacyAccessedAPICategorySystemBootTime": ["mach_absolute_time"],
        })

    def test_it_fails_a_bundle_that_doesnt_declare_what_it_links(self):
        result = self.run_check("NSPrivacyAccessedAPICategorySystemBootTime")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Probe.app links stat but doesn't declare NSPrivacyAccessedAPICategoryFileTimestamp", result.stderr)

    def test_it_passes_a_bundle_that_does(self):
        result = self.run_check("NSPrivacyAccessedAPICategorySystemBootTime", "NSPrivacyAccessedAPICategoryFileTimestamp")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Probe.app: links NSPrivacyAccessedAPICategoryFileTimestamp (stat), NSPrivacyAccessedAPICategorySystemBootTime (mach_absolute_time)", result.stdout)

    def test_it_finds_user_defaults_in_a_swift_executable(self):
        bundle = self.swift_bundle()
        self.assertEqual(check.needed(check.undefined_symbols(bundle / "Defaults")),
                         {"NSPrivacyAccessedAPICategoryUserDefaults": ["OBJC_CLASS_$_NSUserDefaults"]})
        result = self.run_check(bundle=bundle)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertRegex(result.stderr, r"Defaults\.appex links @selector\(boolForKey:\).*, OBJC_CLASS_\$_NSUserDefaults "
                                        r"but doesn't declare NSPrivacyAccessedAPICategoryUserDefaults")
        # Declared with its own defaults' reason, it passes, and in an app group its code has to say
        # whether it reads the group's too.
        result = self.run_check("NSPrivacyAccessedAPICategoryUserDefaults", bundle=bundle)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.check_in_group(bundle), [f"Defaults.appex {UNREAD}"])

    def test_it_finds_user_defaults_on_an_instance_passed_in(self):
        # Messaging an NSUserDefaults that a caller passed in needs the selector, not the class.
        calls = {
            "boolForKey:": 'return [defaults boolForKey:@"k"];',
            "setVolatileDomain:forName:": '[defaults setVolatileDomain:@{} forName:@"d"]; return YES;',
            "removeVolatileDomainForName:": '[defaults removeVolatileDomainForName:@"d"]; return YES;',
        }
        for selector, call in calls.items():
            with self.subTest(selector=selector):
                (self.dir / "param.m").write_text(
                    "#import <Foundation/Foundation.h>\n"
                    f"BOOL use(NSUserDefaults *defaults) {{ {call} }}\n"
                    "int main(void) { return 0; }\n")
                subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation", "-o", str(self.bundle / "Probe"),
                                str(self.dir / "param.m")], check=True)
                self.assertNotIn("OBJC_CLASS_$_NSUserDefaults", map(check.name, check.undefined_symbols(self.bundle / "Probe")))
                self.assertEqual(check.selectors(self.bundle / "Probe"), [f"@selector({selector})"])
                result = self.run_check()
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn(f"Probe.app links @selector({selector}) but doesn't declare NSPrivacyAccessedAPICategoryUserDefaults",
                              result.stderr)
                result = self.run_check("NSPrivacyAccessedAPICategoryUserDefaults")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                # In an app group its code has to say which defaults it reads, and then give their reasons.
                self.assertEqual(self.check_in_group(self.bundle), [f"Probe.app {UNREAD}"])
                with mock.patch.dict(check.BUNDLE_REASONS, {"Probe.app": READ_BOTH}):
                    self.assertEqual(self.check_in_group(self.bundle), [f"Probe.app {NEEDS_GROUP}"])

    def test_it_finds_system_uptime_in_a_swift_executable(self):
        # ProcessInfo.systemUptime is an Objective-C property: no symbol, only its selector's name.
        source = 'import Foundation\nprint(ProcessInfo.processInfo.systemUptime)\n'
        bundle = self.swift_bundle(source, "Uptime")
        self.assertIn("@selector(systemUptime)", check.selectors(bundle / "Uptime"))
        self.assertIn("OBJC_CLASS_$_NSProcessInfo", map(check.name, check.undefined_symbols(bundle / "Uptime")))
        result = self.run_check(bundle=bundle)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Uptime.appex links @selector(systemUptime) but doesn't declare NSPrivacyAccessedAPICategorySystemBootTime",
                      result.stderr)

    def test_an_own_method_by_an_apple_selectors_name_counts_until_its_renamed(self):
        # The class is Tether's, not UIDocument, but the selector alone can't show that, so it counts.
        # @objc(...) gives the method another Objective-C name, and then nothing counts.
        source = ("import Foundation\nfinal class Note: NSObject {\n    @objc dynamic var fileModificationDate = Date()\n}\n"
                  "print(Note().fileModificationDate)\n")
        bundle = self.swift_bundle(source, "Note")
        self.assertIn("@selector(fileModificationDate)", check.selectors(bundle / "Note"))
        result = self.run_check(bundle=bundle)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        # The property's setter is UIDocument's too.
        self.assertIn("Note.appex links @selector(fileModificationDate), @selector(setFileModificationDate:) "
                      "but doesn't declare NSPrivacyAccessedAPICategoryFileTimestamp", result.stderr)
        renamed = ("import Foundation\nfinal class Note: NSObject {\n"
                   "    @objc(noteModificationDate) func fileModificationDate() -> Date { Date() }\n}\n"
                   "print(Note().fileModificationDate())\n")
        bundle = self.swift_bundle(renamed, "Renamed")
        self.assertEqual(check.selectors(bundle / "Renamed"), [])
        result = self.run_check(bundle=bundle)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_a_string_with_a_selectors_name_isnt_a_call(self):
        # The same letters as a log message land in __cstring, not __objc_methname.
        (self.dir / "say.c").write_text('#include <stdio.h>\nint main(void) { return puts("systemUptime"); }\n')
        subprocess.run(["xcrun", "clang", "-o", str(self.bundle / "Probe"), str(self.dir / "say.c")], check=True)
        self.assertIn(b"systemUptime\0", (self.bundle / "Probe").read_bytes())
        self.assertEqual(check.selectors(self.bundle / "Probe"), [])
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_it_finds_what_only_another_slice_of_a_universal_executable_links(self):
        # statfs only in the Intel slice: the runner is an Apple silicon Mac, so nm's own slice lacks it.
        source = ("#include <sys/mount.h>\nint main(void) {\n#if defined(__x86_64__)\n"
                  "    struct statfs s; return statfs(\"/\", &s);\n#else\n    return 0;\n#endif\n}\n")
        (self.dir / "universal.c").write_text(source)
        subprocess.run(["xcrun", "clang", "-arch", "arm64", "-arch", "x86_64", "-o", str(self.bundle / "Probe"),
                        str(self.dir / "universal.c")], check=True)
        found = check.needed(check.undefined_symbols(self.bundle / "Probe"))
        self.assertEqual(found.get("NSPrivacyAccessedAPICategoryDiskSpace"), ["statfs"], found)
        result = self.run_check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Probe.app links statfs but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace", result.stderr)

    def test_it_finds_app_storage_in_a_swift_executable(self):
        bundle = self.swift_bundle(self.APP_STORAGE, "Storage")
        found = check.needed(check.undefined_symbols(bundle / "Storage"))
        self.assertIn("SwiftUI.AppStorage", found.get("NSPrivacyAccessedAPICategoryUserDefaults", []), found)
        result = self.run_check(bundle=bundle)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("doesn't declare NSPrivacyAccessedAPICategoryUserDefaults", result.stderr)

    def test_app_storage_with_a_group_suite_needs_both_reasons(self):
        source = self.APP_STORAGE.replace('@AppStorage("k")', '@AppStorage("k", store: UserDefaults(suiteName: "group.probe"))')
        self.assertIn('store: UserDefaults(suiteName: "group.probe")', source)
        bundle = self.swift_bundle(source, "Shared")
        # Its code read to use the group's suite, but the binary can't show the store, so the group's
        # reason alone isn't enough.
        with mock.patch.dict(check.BUNDLE_REASONS, {"Shared.appex": READ_BOTH}):
            self.write_reasons(bundle, "1C8F.1")
            self.assertEqual(self.check_in_group(bundle), [f"Shared.appex {OWN}"])
            self.write_reasons(bundle, "CA92.1", "1C8F.1")
            self.assertEqual(self.check_in_group(bundle), [])
        # The command has no reading of it, so in an app group it asks for one.
        result = subprocess.run(command("--app-group", str(bundle)), capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"Shared.appex {UNREAD}", result.stderr)

    def write_reasons(self, bundle, *reasons):
        (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(with_reasons(*reasons)))

    def check_in_group(self, bundle):
        """check() as build-ipa.sh runs it, signed into an app group."""
        with mock.patch("sys.stdout", new_callable=io.StringIO):
            return check.check(bundle, app_group=True)

    def test_own_defaults_need_ca92_beside_the_app_groups_in_a_swift_executable(self):
        # A widget that reads its own defaults as well as the app group's.
        source = ('import Foundation\nlet own = UserDefaults.standard.bool(forKey: "k")\n'
                  'let shared = UserDefaults(suiteName: CommandLine.arguments.last)?.bool(forKey: "k") ?? false\n'
                  'print(own, shared)\n')
        bundle = self.swift_bundle(source, "Both")
        self.assertIn("@selector(standardUserDefaults)", check.selectors(bundle / "Both"))
        with mock.patch.dict(check.BUNDLE_REASONS, {"Both.appex": READ_BOTH}):
            self.write_reasons(bundle, "1C8F.1")
            self.assertEqual(self.check_in_group(bundle), [f"Both.appex {OWN}"])
            self.write_reasons(bundle, "CA92.1", "1C8F.1")
            self.assertEqual(self.check_in_group(bundle), [])

    def test_app_group_needs_its_reason_in_a_swift_executable(self):
        bundle = self.swift_bundle()
        self.write_reasons(bundle, "CA92.1", "1C8F.1")
        # Signed into an app group, nothing says whether its code reads the group's defaults.
        self.assertEqual(self.check_in_group(bundle), [f"Defaults.appex {UNREAD}"])
        result = subprocess.run(command("--app-group", str(bundle)), capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"Defaults.appex {UNREAD}", result.stderr)
        # Read to use the group's defaults, it gives the group's reason.
        with mock.patch.dict(check.BUNDLE_REASONS, {"Defaults.appex": READ_BOTH}):
            self.assertEqual(self.check_in_group(bundle), [])
            self.write_reasons(bundle, "CA92.1")
            self.assertEqual(self.check_in_group(bundle), [f"Defaults.appex {NEEDS_GROUP}"])
        self.write_reasons(bundle, "CA92.1", "1C8F.1")
        # Outside an app group, the group's reason is a mistake.
        result = subprocess.run(command(str(bundle)), capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"Defaults.appex {OUTSIDE}", result.stderr)


    def test_the_widgets_group_suite_alone_needs_only_the_groups_reason(self):
        # Named as the widgets are, so the command holds it to GROUP_ONLY.
        bundle = self.swift_bundle(name="TetherWidgets")
        self.write_reasons(bundle, "1C8F.1")
        self.assertEqual(self.check_in_group(bundle), [])
        result = subprocess.run(command("--app-group", str(bundle)), capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # Its own defaults' reason would say it has some.
        self.write_reasons(bundle, "CA92.1", "1C8F.1")
        self.assertEqual(self.check_in_group(bundle), [f"TetherWidgets.appex {NOT_OWN}"])

    def test_the_widgets_fail_once_they_reach_their_own_defaults(self):
        source = ('import Foundation\nlet own = UserDefaults.standard.bool(forKey: "k")\n'
                  'let shared = UserDefaults(suiteName: CommandLine.arguments.last)?.bool(forKey: "k") ?? false\n'
                  'print(own, shared)\n')
        bundle = self.swift_bundle(source, "TetherWidgets")
        self.write_reasons(bundle, "1C8F.1")
        self.assertEqual(self.check_in_group(bundle), [f"TetherWidgets.appex {other_store('@selector(standardUserDefaults)')}"])
        result = subprocess.run(command("--app-group", str(bundle)), capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)

class ManifestTests(unittest.TestCase):
    """The files in the repo: valid, no tracking, only the app's anonymous stats collected, and the reasons Apple lists."""

    REASONS = {
        "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1", "1C8F.1"},
        "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1"},
        "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1"},
    }

    def load(self, path):
        return plistlib.loads((ROOT / path).read_bytes())

    def test_the_app_declares_user_defaults_file_timestamps_and_boot_time(self):
        m = self.load("Sources/PrivacyInfo.xcprivacy")
        self.assertIs(m["NSPrivacyTracking"], False)
        self.assertNotIn("NSPrivacyTrackingDomains", m, "only for tracking, which is off")
        # The anonymous stats (#430, #431): crash reports, exit counts, sharing summaries and the daily
        # row, not linked to the user, not for tracking. All for analytics, and the diagnostic ones for
        # the app's working too: they're there to cut crashes and failures. Anything else collected would
        # be new data leaving the iPhone.
        collected = {e["NSPrivacyCollectedDataType"]: (e["NSPrivacyCollectedDataTypeLinked"], e["NSPrivacyCollectedDataTypeTracking"],
                                                       e["NSPrivacyCollectedDataTypePurposes"]) for e in m["NSPrivacyCollectedDataTypes"]}
        analytics = (False, False, ["NSPrivacyCollectedDataTypePurposeAnalytics"])
        diagnostic = (False, False, ["NSPrivacyCollectedDataTypePurposeAnalytics",
                                     "NSPrivacyCollectedDataTypePurposeAppFunctionality"])
        self.assertEqual(collected, {"NSPrivacyCollectedDataTypeCrashData": diagnostic,
                                     "NSPrivacyCollectedDataTypePerformanceData": diagnostic,
                                     "NSPrivacyCollectedDataTypeOtherDiagnosticData": diagnostic,
                                     "NSPrivacyCollectedDataTypeProductInteraction": analytics})
        self.assertEqual(len(m["NSPrivacyCollectedDataTypes"]), 4)
        types = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"]) for e in m["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(types, self.REASONS)
        self.assertEqual(check.problems([], m, app_group=True), [])
        self.assertEqual(check.problems(["_OBJC_CLASS_$_NSUserDefaults", "_stat", "_mach_absolute_time"], m,
                                        reasons=check.BUNDLE_REASONS["Tether.app"], app_group=True), [])

    # Apple's plutil, which is macOS's own. Swift's toolchain ships another plutil for Linux, with
    # other arguments, so finding one on PATH isn't enough.
    @unittest.skipUnless(sys.platform == "darwin" and os.access("/usr/bin/plutil", os.X_OK), "needs macOS's plutil")
    def test_plutil_reads_both_manifests(self):
        # plistlib skips XML elements it doesn't know, so the loads above don't prove Apple's tools
        # accept the files. TN3181 checks them with plutil -lint, as build-ipa.sh does.
        for path in ["Sources/PrivacyInfo.xcprivacy", "Widgets/PrivacyInfo.xcprivacy"]:
            with self.subTest(path=path):
                run = subprocess.run(["/usr/bin/plutil", "-lint", str(ROOT / path)], capture_output=True, text=True)
                self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_the_widgets_declare_the_app_groups_user_defaults(self):
        m = self.load("Widgets/PrivacyInfo.xcprivacy")
        self.assertIs(m["NSPrivacyTracking"], False)
        self.assertNotIn("NSPrivacyTrackingDomains", m, "only for tracking, which is off")
        self.assertEqual(m["NSPrivacyCollectedDataTypes"], [])
        types = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"]) for e in m["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(types, {"NSPrivacyAccessedAPICategoryUserDefaults": {"1C8F.1"}})
        links = ["_OBJC_CLASS_$_NSUserDefaults", "@selector(initWithSuiteName:)", "@selector(dataForKey:)"]
        self.assertEqual(check.problems(links, m, app_group=True, group_only=True), [])
        self.assertEqual(check.problems(links + ["@selector(standardUserDefaults)"], m, app_group=True, group_only=True),
                         [other_store("@selector(standardUserDefaults)")])


class WidgetSourceTests(unittest.TestCase):
    """What the widgets' executable can't show: the name each suite is opened with. GROUP_ONLY says
    the widgets reach UserDefaults only through SharedGroup.defaults, their app group's suite, so
    these pin every line of their source that could reach defaults. A change to one of them, or a
    new one, fails here until someone reads it: one that opens another store takes the widgets out
    of GROUP_ONLY, and their manifest gives CA92.1 too. A line that's only a comment opens nothing,
    so those aren't pinned, and editing one can't fail a build.

    Which files the widgets compile comes from the project xcodegen generated: the widget target's
    Sources build phase, Xcode's own list, so nothing here reads project.yml or its patterns again.
    build-ipa.sh runs these just after xcodegen generate, with TETHER_GENERATED_PROJECT=1, and the
    tests that need that list are skipped elsewhere."""

    # Words that every way of reaching defaults has in it, in any case: UserDefaults, NSUserDefaults,
    # @AppStorage and its store, a suite or domain, CFPreferences, .standard.
    WORDS = ("defaults", "appstorage", "suite", "domain", "preferences", "standard")

    # Every line of code in the widgets' source with one of WORDS, strings and trailing comments
    # included.
    PINNED = [
        ("Sources/WidgetState.swift", "let defaults = SharedGroup.defaults"),
        ("Sources/WidgetState.swift", "let saved = defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(WidgetState.self, from: $0) } ?? WidgetState()"),
        ("Sources/WidgetState.swift", "return saved.fresh(alive: defaults?.object(forKey: aliveKey) as? Date, now: now)"),
        ("Sources/WidgetState.swift", "SharedGroup.defaults?.set(now, forKey: aliveKey)"),
        ("Sources/WidgetState.swift", "SharedGroup.defaults?.set(try? JSONEncoder().encode(self), forKey: Self.key)"),
        ("Sources/WidgetState.swift", "nonisolated(unsafe) static let defaults = available ? UserDefaults(suiteName: id) : nil"),
    ]

    # Words after which Swift reads a / as a regex literal's start rather than division.
    VALUE_WORDS = {"return", "case", "in", "where", "if", "guard", "while", "else", "try", "await", "throw",
                   "yield", "is", "as", "repeat", "switch"}

    @classmethod
    def comment_lines(cls, text):
        """The numbers, from 0, of text's lines whose first thing is a // comment, read the way Swift
        reads them: a // inside a string or a regex literal, a multiline one's lines included, isn't a
        comment, and code in a string's interpolation is read as code, its own strings and
        parentheses too. A /* */ comment's lines count as code, which only ever pins more. text's
        lines break at \\n alone: lines() makes them so."""
        out, line, i, n = set(), 0, 0, len(text)
        start = True  # Nothing but spaces yet on this line, outside a string.
        # What's open: ("code", parentheses open in an interpolation) or ("string", #s, multiline).
        stack = [("code", 0)]
        last = ""  # The last thing in code that wasn't a space, to tell a regex's / from division.

        def run(j, c):
            """How many c in a row from j."""
            k = j
            while k < n and text[k] == c:
                k += 1
            return k - j

        def skip_regex(j, hashes):
            """Where a regex literal opened at j, by hashes #s and a /, ends; None if it doesn't
            close, as a bare one must, on its line. An extended one, with #s, can span lines."""
            k, end = j + hashes + 1, "/" + "#" * hashes
            while k < n:
                if text.startswith(end, k):
                    return k + len(end)
                if text[k] == "\n" and not hashes:
                    return None
                k += 2 if text[k] == "\\" else 1
            return None

        while i < n:
            c, top = text[i], stack[-1]
            if c == "\n":
                line, start, i = line + 1, top[0] == "code", i + 1
                if top[0] == "string" and not top[2]:
                    stack.pop()  # A one-line string can't go on, so a broken one ends here.
                    start = True
                continue
            if top[0] == "code":
                if text.startswith("//", i):
                    if start:
                        out.add(line)
                    i = text.find("\n", i)
                    i = n if i < 0 else i
                    continue
                if text.startswith("/*", i):
                    depth, i, start = 1, i + 2, False
                    while i < n and depth:
                        if text.startswith("/*", i):
                            depth, i = depth + 1, i + 2
                        elif text.startswith("*/", i):
                            depth, i = depth - 1, i + 2
                        else:
                            line, i = line + (text[i] == "\n"), i + 1
                    continue
                if c.isspace():
                    i += 1
                    continue
                start = False
                hashes = run(i, "#")
                after = text[i + hashes] if i + hashes < n else ""
                if after == '"':
                    multiline = text.startswith('"""', i + hashes)
                    stack.append(("string", hashes, multiline))
                    i += hashes + (3 if multiline else 1)
                    last = '"'
                    continue
                # A regex literal: #/.../# anywhere, or a bare /.../ where a value can start, not
                # opening with a space, as Swift reads one. Its own quotes are text.
                bare = (not hashes and c == "/" and (not last or last in "([{,:=;!&|?^~+-*%<>")
                        and i + 1 < n and text[i + 1] not in " \t\n")
                if (hashes and after == "/") or bare:
                    end = skip_regex(i, hashes)
                    if end is not None:
                        line += text.count("\n", i, end)
                        i, last = end, "/"
                        continue
                if c.isalnum() or c == "_":
                    j = i
                    while j < n and (text[j].isalnum() or text[j] == "_"):
                        j += 1
                    # After a word like return, a value starts; after a name, a / divides.
                    last = "(" if text[i:j] in cls.VALUE_WORDS else "a"
                    i = j
                    continue
                if c == "(" and len(stack) > 1:
                    stack[-1] = ("code", top[1] + 1)
                elif c == ")" and len(stack) > 1:
                    if top[1] == 0:
                        stack.pop()  # The interpolation ends, back in its string.
                        last = '"'
                        i += 1
                        continue
                    stack[-1] = ("code", top[1] - 1)
                last = c
                i += max(hashes, 1)
                continue
            _, hashes, multiline = top
            escape = "\\" + "#" * hashes
            if text.startswith(escape + "(", i):
                stack.append(("code", 0))
                last = "("
                i += len(escape) + 1
            elif text.startswith(escape, i):
                # An escaped character is skipped, but an escaped line break is left for the line count.
                i += len(escape) + (not text.startswith("\n", i + len(escape)))
            elif text.startswith(('"""' if multiline else '"') + "#" * hashes, i):
                stack.pop()
                last = '"'
                i += (3 if multiline else 1) + hashes
            else:
                i += 1
        return out

    # The widget target's one script phase as the generated project has it: project.yml's version
    # script (&version), which sets the built Info.plist's version and build number from git.
    VERSION_SCRIPT = {
        "shellPath": "/bin/sh",
        "inputPaths": ["$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)"],
        "shellScript": (
            'count=$(git -C "$SRCROOT" rev-list --count HEAD) || exit 1\n'
            'case $count in\n'
            '  \'\'|*[!0-9]*) echo "error: the build number from git is \'$count\', not a commit count" >&2; exit 1 ;;\n'
            'esac\n'
            'version=$MARKETING_VERSION\n'
            'if [ -z "$version" ]; then\n'
            '  tag=$(git -C "$SRCROOT" describe --tags --abbrev=0 --match \'v[0-9]*\' --exclude \'v*[!0-9.]*\' 2>/dev/null) || tag=v0.0\n'
            '  version=${tag#v}\n'
            'fi\n'
            '/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $count" "$TARGET_BUILD_DIR/$INFOPLIST_PATH"\n'
            '# An empty MARKETING_VERSION leaves the key out, and replace adds it.\n'
            'plutil -replace CFBundleShortVersionString -string "$version" "$TARGET_BUILD_DIR/$INFOPLIST_PATH"\n'
        ),
    }

    @staticmethod
    def lines(text):
        """text's lines as Swift breaks them, at \\n, \\r\\n or \\r and nowhere else, so a character
        splitlines() would also break at, like U+2028, stays inside its line."""
        out = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
        return out[:-1] if out[-1] == "" else out

    @classmethod
    def code(cls, text):
        """text's lines less those that are only a // comment, which hide nothing a build runs."""
        lines = cls.lines(text)
        comments = cls.comment_lines("\n".join(lines))
        return [line for number, line in enumerate(lines) if number not in comments]

    def files(self):
        """The files the generated project compiles for the widget target, as paths in the checkout."""
        if os.environ.get("TETHER_GENERATED_PROJECT") != "1":
            self.skipTest("needs the project xcodegen generates: build-ipa.sh runs this with TETHER_GENERATED_PROJECT=1")
        pbxproj = ROOT / "Tether.xcodeproj" / "project.pbxproj"
        self.assertTrue(pbxproj.exists(), "run xcodegen generate first")
        run = subprocess.run(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(pbxproj)],
                             capture_output=True, text=True, check=True)
        out = [ROOT / path for path in self.compiled_from(json.loads(run.stdout)["objects"])]
        for path in out:
            self.assertTrue(path.is_file(), f"{path.relative_to(ROOT)}: compiled, but not a file this can read")
        return out

    def compiled_from(self, objects, target="TetherWidgets"):
        """The files a generated project's objects say Xcode compiles for target, from the project's
        folder: its Sources build phase, each file's path put together through the groups above it.
        A file placed some way this can't follow fails, so none is left out."""
        parent = {child: oid for oid, o in objects.items() if o.get("isa") in ("PBXGroup", "PBXVariantGroup")
                  for child in o.get("children", [])}

        def path(oid):
            o = objects[oid]
            own = o.get("path", "")
            if o.get("sourceTree") == "SOURCE_ROOT":
                return posixpath.normpath(own)
            self.assertEqual(o.get("sourceTree"), "<group>", f"{o.get('name') or own}: a place this can't follow")
            base = path(parent[oid]) if oid in parent else ""
            return posixpath.normpath(posixpath.join(base, own)) if own else base

        targets = [o for o in objects.values() if o.get("isa") == "PBXNativeTarget" and o.get("name") == target]
        self.assertEqual(len(targets), 1, target)
        # A synchronized folder's files are compiled without a build file each, so this couldn't list them.
        self.assertFalse(targets[0].get("fileSystemSynchronizedGroups"),
                         f"{target} compiles a synchronized folder, whose files this can't list")
        # Only the target's own Swift reaches defaults: no package, other target, linked library,
        # header or bridging header brings in code this doesn't read.
        self.assertFalse(targets[0].get("packageProductDependencies"), f"{target} links a package")
        self.assertFalse(targets[0].get("dependencies"), f"{target} builds another target")
        self.assertFalse(targets[0].get("buildRules"), f"{target} has its own build rules")
        for b in targets[0]["buildPhases"]:
            phase = objects[b]
            self.assertIn(phase.get("isa"), ("PBXSourcesBuildPhase", "PBXResourcesBuildPhase", "PBXFrameworksBuildPhase",
                                              "PBXShellScriptBuildPhase"), f"{target} has a {phase.get('isa')}")
            if phase["isa"] == "PBXFrameworksBuildPhase":
                self.assertFalse(phase.get("files"), f"{target} links frameworks or libraries")
            if phase["isa"] == "PBXShellScriptBuildPhase":
                # The one script is project.yml's version script, as reviewed: it sets the built
                # Info.plist's version and build number, and nothing else.
                self.assertEqual({k: phase.get(k) for k in ("shellPath", "shellScript", "inputPaths")}, self.VERSION_SCRIPT,
                                 f"{target}'s script {phase.get('name')} isn't the reviewed version script")
                self.assertFalse(phase.get("outputPaths") or phase.get("outputFileListPaths") or phase.get("inputFileListPaths"),
                                 f"{target}'s script {phase.get('name')} declares files of its own")
        # The target's settings and the project's, which it inherits.
        lists = [targets[0]["buildConfigurationList"]] + [
            o["buildConfigurationList"] for o in objects.values() if o.get("isa") == "PBXProject"]
        configurations = [c for oid in lists for c in objects[oid]["buildConfigurations"]]
        linking = {"SWIFT_OBJC_BRIDGING_HEADER", "OTHER_LDFLAGS", "OTHER_SWIFT_FLAGS", "HEADER_SEARCH_PATHS",
                   "USER_HEADER_SEARCH_PATHS", "SWIFT_INCLUDE_PATHS", "LIBRARY_SEARCH_PATHS", "FRAMEWORK_SEARCH_PATHS"}
        for c in configurations:
            # An .xcconfig file's settings aren't in the project, so one could link anything unseen.
            self.assertNotIn("baseConfigurationReference", objects[c], f"{target}'s settings come from a file")
            for key, value in objects[c].get("buildSettings", {}).items():
                # A conditional setting, like OTHER_LDFLAGS[sdk=iphoneos*], counts by its own name.
                if key.split("[", 1)[0] in linking:
                    self.assertFalse(value, f"{target} sets {key}")
        phases = [objects[b] for b in targets[0]["buildPhases"] if objects[b].get("isa") == "PBXSourcesBuildPhase"]
        self.assertEqual(len(phases), 1, f"{target}'s Sources build phase")
        out = []
        for b in phases[0].get("files", []):
            self.assertIn("fileRef", objects[b], objects[b])
            out.append(path(objects[b]["fileRef"]))
            self.assertTrue(out[-1].endswith(".swift"), f"{out[-1]}: compiled, but not Swift this can read")
        return sorted(out)

    OBJECTS = "/TetherWidgets.build/Objects-normal/arm64/"

    @staticmethod
    def linked(text):
        """What a link map lists under # Object files:, each as written: a path, an archive's member
        as path(member.o), or linker synthesized. A line there that isn't one numbered input, or a
        map without the list, fails: an input this can't read would be an input nothing checked."""
        out, reading, found = [], False, False
        for line in text.splitlines():
            if line.startswith("# Object files:"):
                if found:
                    raise AssertionError("the link map lists its object files twice")
                reading = found = True
            elif reading and line.startswith("#"):
                reading = False
            elif reading and line.strip():
                m = re.fullmatch(r"\[\s*(\d+)\] (\S.*)", line)
                if not m or int(m.group(1)) != len(out):
                    raise AssertionError(f"a line in the link map's object files that isn't the next input: {line!r}")
                out.append(m.group(2))
        if not found:
            raise AssertionError("the link map has no # Object files: list")
        return out

    def unread(self, inputs, sources, developer):
        """The inputs a link map lists that are neither Xcode's own, from its SDKs and toolchain, nor
        an object compiled from one of sources, the files this read."""
        # An empty or root folder would pass anything as Xcode's.
        self.assertTrue(posixpath.isabs(developer) and developer.strip("/"), f"'{developer}' isn't Xcode's folder")
        stems = [posixpath.splitext(posixpath.basename(str(s)))[0] for s in sources]
        # Xcode names each Swift file's object after it, so two files with one name would share one.
        self.assertEqual(len(stems), len(set(stems)), "two compiled files share a name")
        out = []
        for i in inputs:
            # The developer folder may be a link to the one the linker names, or the other way round.
            if i == "linker synthesized" or any(i.startswith(d.rstrip("/") + "/") for d in (developer, os.path.realpath(developer))):
                continue
            # A system library the SDK re-exports is listed by the name iOS loads it from, which
            # only the system has: a library a bundle brought would be under @rpath or the bundle.
            if i.startswith(("/usr/lib/", "/System/Library/")) and not i.endswith((".a", ".o", ")")):
                continue
            head, name = posixpath.split(i)
            if (head + "/").endswith(self.OBJECTS) and name.endswith(".o") and name[:-2] in stems:
                continue
            out.append(i)
        return out

    def test_it_reads_a_link_map(self):
        dev = "/Applications/Xcode.app/Contents/Developer"
        objects = "/tmp/dd/Build/Intermediates.noindex/ArchiveIntermediates/Tether/IntermediateBuildFilesPath/Tether.build/Release-iphoneos" + self.OBJECTS
        text = (f"# Path: /tmp/TetherWidgets\n# Arch: arm64\n# Object files:\n[  0] linker synthesized\n"
                f"[  1] {objects}WidgetState.o\n[  2] {objects}TetherWidgets.o\n"
                f"[  3] {dev}/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk/System/Library/Frameworks/WidgetKit.framework/WidgetKit.tbd\n"
                f"[  4] {dev}/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos/libswiftCompatibility56.a(Task.o)\n"
                f"[  5] /usr/lib/system/libsystem_c.dylib\n[  6] /System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore\n"
                f"# Sections:\n# Address\tSize\tSegment\tSection\n[  7] not an input\n")
        inputs = self.linked(text)
        self.assertEqual(len(inputs), 7)
        sources = [ROOT / "Sources" / "WidgetState.swift", ROOT / "Widgets" / "TetherWidgets.swift"]
        self.assertEqual(self.unread(inputs, sources, dev), [])
        # An object from a file this didn't read, an object from elsewhere that has a read file's
        # name, and a library from outside Xcode are each code this never saw.
        for extra in [f"{objects}GeneratedCode.o", "/tmp/other/Objects-normal/arm64/WidgetState.o",
                      "/usr/local/lib/libsuite.a(suite.o)", f"{objects}WidgetState.swift",
                      "@rpath/Suite.framework/Suite", "/usr/lib/libsuite.a", "/usr/lib/libsuite.a(suite.o)"]:
            with self.subTest(extra=extra):
                self.assertEqual(self.unread(inputs + [extra], sources, dev), [extra])
        with self.assertRaisesRegex(AssertionError, "share a name"):
            self.unread(inputs, sources + [ROOT / "Widgets" / "WidgetState.swift"], dev)
        # Every line of the list is an input this read, in order, or the map fails.
        files = text.index("# Sections:")
        for bad in ["[  7]libsuite.a", "  [  7] /usr/local/lib/libsuite.a", "[  9] /usr/local/lib/libsuite.a",
                    "[  x] /usr/local/lib/libsuite.a", "/usr/local/lib/libsuite.a", "[  7] "]:
            with self.subTest(line=bad), self.assertRaisesRegex(AssertionError, "isn't the next input"):
                self.linked(text[:files] + bad + "\n" + text[files:])
        with self.assertRaisesRegex(AssertionError, "no # Object files"):
            self.linked(text.replace("# Object files:", "# Objects:"))
        with self.assertRaisesRegex(AssertionError, "twice"):
            self.linked(text + "# Object files:\n[  0] /usr/local/lib/libsuite.a\n")
        for bad in ["", "/", "Developer"]:
            with self.subTest(developer=bad), self.assertRaisesRegex(AssertionError, "Xcode's folder"):
                self.unread(inputs, sources, bad)

    @staticmethod
    def swift_inputs(text):
        """The files a SwiftFileList, the list Xcode hands swiftc, names: one a line, a space in one
        written with a backslash before it."""
        return [line.replace("\\ ", " ") for line in text.splitlines() if line.strip()]

    def test_it_reads_a_swift_file_list(self):
        self.assertEqual(self.swift_inputs("/a/Sources/WidgetState.swift\n/a/My\\ Widgets/W.swift\n\n"),
                         ["/a/Sources/WidgetState.swift", "/a/My Widgets/W.swift"])

    def test_the_widget_compiles_only_what_this_read(self):
        """The list of Swift files Xcode gave the compiler for the widgets, which build-ipa.sh finds in
        the build: generated Swift, like asset symbols, is on it too, so it has to be the very files
        the tests above read."""
        path = os.environ.get("TETHER_WIDGET_SWIFT_FILES")
        if not path:
            self.assertNotEqual(os.environ.get("TETHER_GENERATED_PROJECT"), "1", "build-ipa.sh gives the widget's Swift file list")
            self.skipTest("needs the widget's Swift file list: build-ipa.sh runs this with TETHER_WIDGET_SWIFT_FILES")
        compiled = sorted(os.path.realpath(f) for f in self.swift_inputs(Path(path).read_text()))
        self.assertEqual(compiled, sorted(os.path.realpath(f) for f in self.files()),
                         "the widget compiles Swift that no test here read, or less than they read")

    def test_the_widget_links_only_what_this_read(self):
        """The widget's own link map, which build-ipa.sh has Xcode write: everything in the executable
        it ships comes from Xcode or from a file the tests above read."""
        path = os.environ.get("TETHER_WIDGET_LINK_MAP")
        if not path:
            # build-ipa.sh sets both, so a build never skips this.
            self.assertNotEqual(os.environ.get("TETHER_GENERATED_PROJECT"), "1", "build-ipa.sh gives the widget's link map")
            self.skipTest("needs the widget's link map: build-ipa.sh runs this with TETHER_WIDGET_LINK_MAP")
        inputs = self.linked(Path(path).read_text(errors="replace"))
        self.assertTrue([i for i in inputs if self.OBJECTS in i], f"{path}: no objects of the widget's own")
        self.assertEqual(self.unread(inputs, self.files(), os.environ["TETHER_DEVELOPER_DIR"]), [],
                         "the widget links code that no test here read")

    def test_it_reads_what_a_generated_project_compiles(self):
        objects = {
            "main": {"isa": "PBXGroup", "children": ["widgets", "sources"], "sourceTree": "<group>"},
            "widgets": {"isa": "PBXGroup", "children": ["widget", "nested", "manifest"], "path": "Widgets", "sourceTree": "<group>"},
            "nested": {"isa": "PBXGroup", "children": ["flags"], "path": "Nested", "sourceTree": "<group>"},
            "widget": {"isa": "PBXFileReference", "path": "TetherWidgets.swift", "sourceTree": "<group>"},
            "flags": {"isa": "PBXFileReference", "path": "Flags.swift", "sourceTree": "<group>"},
            "manifest": {"isa": "PBXFileReference", "path": "PrivacyInfo.xcprivacy", "sourceTree": "<group>"},
            # A group with only a name adds nothing to its files' paths.
            "sources": {"isa": "PBXGroup", "children": ["state"], "name": "Sources", "sourceTree": "<group>"},
            "state": {"isa": "PBXFileReference", "path": "Sources/WidgetState.swift", "sourceTree": "<group>"},
            "copy": {"isa": "PBXFileReference", "path": "Sources/Copy.swift", "sourceTree": "SOURCE_ROOT"},
            "b1": {"isa": "PBXBuildFile", "fileRef": "widget"}, "b2": {"isa": "PBXBuildFile", "fileRef": "flags"},
            "b3": {"isa": "PBXBuildFile", "fileRef": "state"}, "b4": {"isa": "PBXBuildFile", "fileRef": "copy"},
            "b5": {"isa": "PBXBuildFile", "fileRef": "manifest"},
            "compile": {"isa": "PBXSourcesBuildPhase", "files": ["b1", "b2", "b3", "b4"]},
            "copied": {"isa": "PBXResourcesBuildPhase", "files": ["b5"]},
            "linked": {"isa": "PBXFrameworksBuildPhase", "files": []},
            "version": {"isa": "PBXShellScriptBuildPhase", "name": "Version", "outputPaths": [], "inputFileListPaths": [],
                        **self.VERSION_SCRIPT},
            "settings": {"isa": "XCConfigurationList", "buildConfigurations": ["debug"]},
            "debug": {"isa": "XCBuildConfiguration", "buildSettings": {"PRODUCT_BUNDLE_IDENTIFIER": "x"}},
            "project settings": {"isa": "XCConfigurationList", "buildConfigurations": ["project debug"]},
            "project debug": {"isa": "XCBuildConfiguration", "buildSettings": {"SWIFT_VERSION": "5.0"}},
            "project": {"isa": "PBXProject", "buildConfigurationList": "project settings", "mainGroup": "main"},
            "widgets target": {"isa": "PBXNativeTarget", "name": "TetherWidgets", "buildPhases": ["compile", "copied", "linked", "version"],
                               "buildConfigurationList": "settings", "dependencies": [], "packageProductDependencies": []},
            "app target": {"isa": "PBXNativeTarget", "name": "Tether", "buildPhases": []},
        }
        self.assertEqual(self.compiled_from(objects), ["Sources/Copy.swift", "Sources/WidgetState.swift",
                                                       "Widgets/Nested/Flags.swift", "Widgets/TetherWidgets.swift"])
        # A file placed relative to something else, like the build folder, fails rather than being skipped.
        objects["flags"]["sourceTree"] = "BUILT_PRODUCTS_DIR"
        with self.assertRaises(AssertionError):
            self.compiled_from(objects)
        objects["flags"]["sourceTree"] = "<group>"
        # So does anything that brings in code besides the target's own Swift.
        for key, value, isa in [("packageProductDependencies", ["p"], "widgets target"),
                                ("dependencies", ["d"], "widgets target"), ("files", ["b5"], "linked"),
                                ("buildSettings", {"SWIFT_OBJC_BRIDGING_HEADER": "Bridge.h"}, "debug"),
                                ("buildSettings", {"OTHER_LDFLAGS": ["-lz"]}, "project debug"),
                                ("buildSettings", {"OTHER_LDFLAGS[sdk=iphoneos*]": "-lz"}, "debug"),
                                ("baseConfigurationReference", "file", "debug"),
                                ("buildRules", ["rule"], "widgets target"),
                                ("outputPaths", ["$(DERIVED_FILE_DIR)/More.swift"], "version"),
                                ("shellScript", self.VERSION_SCRIPT["shellScript"] + "./helper.sh\n", "version"),
                                ("shellPath", "/usr/bin/python3", "version"),
                                ("inputPaths", ["$(SRCROOT)/More.swift"], "version"),
                                ("inputFileListPaths", ["More.xcfilelist"], "version"),
                                ("isa", "PBXCopyFilesBuildPhase", "linked")]:
            with self.subTest(key=key):
                saved = objects[isa].get(key)
                objects[isa][key] = value
                with self.assertRaises(AssertionError):
                    self.compiled_from(objects)
                objects[isa][key] = saved
                if saved is None:
                    del objects[isa][key]
        objects["flags"]["path"] = "Flags.m"
        with self.assertRaisesRegex(AssertionError, "not Swift"):
            self.compiled_from(objects)
        objects["flags"]["path"] = "Flags.swift"
        self.assertEqual(len(self.compiled_from(objects)), 4)
        # So does a target that also compiles a synchronized folder, whose files have no build file.
        objects["synced"] = {"isa": "PBXFileSystemSynchronizedRootGroup", "path": "Widgets/More", "sourceTree": "<group>"}
        objects["widgets target"]["fileSystemSynchronizedGroups"] = ["synced"]
        with self.assertRaisesRegex(AssertionError, "synchronized folder"):
            self.compiled_from(objects)

    def test_the_widgets_ask_for_the_group_they_are_signed_into(self):
        # build-ipa.sh signs both bundles into the app's TetherAppGroup and checks the widgets'
        # TetherAppGroup is the same; here, both Info.plists and their entitlements name the one group.
        group = "group.$(APP_BUNDLE_ID)"
        for info, entitlements in [("Widgets/Info.plist", "Widgets/TetherWidgets.entitlements"),
                                   ("Sources/Info.plist", "Sources/Tether.entitlements")]:
            with self.subTest(info=info):
                self.assertEqual(plistlib.loads((ROOT / info).read_bytes())["TetherAppGroup"], group)
                self.assertEqual(plistlib.loads((ROOT / entitlements).read_bytes())["com.apple.security.application-groups"], [group])

    def test_a_line_that_is_only_a_comment_is_left_out(self):
        self.assertEqual(self.code('let a = 1\n    /// UserDefaults.standard\n// x\n'
                                   'let b = UserDefaults.standard // y\n"//"; UserDefaults.standard\n'),
                         ["let a = 1", "let b = UserDefaults.standard // y", '"//"; UserDefaults.standard'])
        self.assertFalse([line for _, line in self.PINNED if line.startswith("//")])

    def test_a_line_in_a_string_is_kept(self):
        # In a multiline string, // is text, and an interpolation on that line runs.
        read = 'let s = """\n// \\(UserDefaults.standard.string(forKey: "k") ?? "")\n"""\n// gone\nlet t = 1\n'
        self.assertEqual(self.code(read), ['let s = """', '// \\(UserDefaults.standard.string(forKey: "k") ?? "")',
                                           '"""', "let t = 1"])
        # A raw string's too, and its interpolation's own string and parentheses don't end it early.
        raw = 'let r = #"""\n// \\#(f("x)")) \\(y) "\n"""#\n    // gone\n'
        self.assertEqual(self.code(raw), ['let r = #"""', '// \\#(f("x)")) \\(y) "', '"""#'])
        # A comment inside an interpolation spans to its line's end, and the string goes on after it.
        nested = 'let u = """\n\\(a // x\n)\n// in the string\n"""\n// gone\n'
        self.assertEqual(self.code(nested), ['let u = """', "\\(a // x", ")", "// in the string", '"""'])
        # A line break escaped at the end of a multiline string's line is still a line.
        joined = 'let w = """\na \\\nb\n"""\nlet x = 1\n// gone\n'
        self.assertEqual(self.code(joined), ['let w = """', "a \\", "b", '"""', "let x = 1"])
        # Swift breaks lines at \r too, and not at U+2028, which a comment or string can hold.
        self.assertEqual(self.code('// a\u2028b\r\nlet y = "\u2028"\r// gone\rlet z = 1'),
                         ['let y = "\u2028"', "let z = 1"])
        # Quotes in a regex literal are text: #/"""/# opens no string, so the comment after it is one,
        # and a bare /"/ neither.
        self.assertEqual(self.code('let p = #/"""/#\n// gone\nlet q = /"/\n// gone\nreturn /a"b/\n// gone\n'),
                         ['let p = #/"""/#', 'let q = /"/', 'return /a"b/'])
        # An extended one can span lines, and they are all its own, a // among them.
        self.assertEqual(self.code('let p = #/\n// "\n/#\n// gone\n'), ["let p = #/", '// "', "/#"])
        # Between values, a / divides, so the quote after it opens a string whose lines are kept.
        self.assertEqual(self.code('let d = a/b + c / 2 + f(x)/2; let s = """\n// \\(UserDefaults.standard)\n"""\n'),
                         ['let d = a/b + c / 2 + f(x)/2; let s = """', "// \\(UserDefaults.standard)", '"""'])
        # A one-line string ends with its line, so a comment on the next is still one.
        self.assertEqual(self.code('let v = "open\n// gone\n/* kept */\n'), ['let v = "open', "/* kept */"])

    def test_every_line_that_could_reach_defaults_is_pinned(self):
        found = [
            (path.relative_to(ROOT).as_posix(), line.strip())
            for path in self.files()
            for line in self.code(path.read_text())
            if any(word in line.lower() for word in self.WORDS)
        ]
        self.assertEqual(found, self.PINNED)

    @staticmethod
    def reads_the_group_check(line):
        """Whether a line reads an identifier named available, as SharedGroup.available is, or asks
        for a group's container. @available and #available are Swift's availability checks, not it."""
        return bool(re.search(r"(?<![@#\w])available\b", line)) or "containerurl" in line.lower()

    def test_it_tells_the_group_check_from_availability(self):
        for line in ["guard SharedGroup.available else { return }", "static let available = true",
                     "let ok = available && x", "FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: g)",
                     "let u = fm.containerURL(forSecurityApplicationGroupIdentifier: g)"]:
            with self.subTest(line=line):
                self.assertTrue(self.reads_the_group_check(line))
        for line in ["@available(iOS 17, *)", "if #available(iOS 17, *) { x() }", "guard #available(iOS 18, *) else { return }",
                     "let unavailable = 1", "availableSoon()"]:
            with self.subTest(line=line):
                self.assertFalse(self.reads_the_group_check(line))

    def test_nothing_else_decides_whether_the_group_is_there(self):
        # Nothing else in the widgets' code decides whether the group is there: available is read
        # where defaults is opened and where WidgetState.load gives up, and nowhere else.
        self.assertEqual([
            (path.relative_to(ROOT).as_posix(), line.strip())
            for path in self.files()
            for line in self.code(path.read_text())
            if self.reads_the_group_check(line)
        ], [
            ("Sources/WidgetState.swift", "guard SharedGroup.available else { return WidgetState(problem: .noGroup) }"),
            ("Sources/WidgetState.swift", "static let available = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) != nil"),
            ("Sources/WidgetState.swift", "nonisolated(unsafe) static let defaults = available ? UserDefaults(suiteName: id) : nil"),
        ])

    def test_the_one_suite_is_shared_groups(self):
        # The one suite they open is SharedGroup's, whose name WidgetStateTests checks is the group the
        # build asked for, or the one a signer renamed it to.
        state = "\n".join(self.code((ROOT / "Sources" / "WidgetState.swift").read_text()))
        group = state[state.index("enum SharedGroup {"):]
        # Only with the group's container: without it a suite name opens the process's own store.
        self.assertIn("static let defaults = available ? UserDefaults(suiteName: id) : nil", group)
        self.assertIn("static let available = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) != nil", group)
        self.assertEqual(group.count("static let available"), 1)
        # And SharedGroup.id is group(in:)'s answer as it is, for the bundle and then its app: the
        # whole of it, so nothing can change the name on the way.
        self.assertIn("""
    static let id: String = {
        let app = Bundle.main.bundleURL.pathExtension == "appex"
            ? Bundle(url: Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) : Bundle.main
        return group(in: [Bundle.main, app].compactMap { $0?.infoDictionary })
    }()
""", group)
        # The group comes from the plists alone: a signer's ALTAppGroups, which build-ipa.sh checks
        # neither ships, or else TetherAppGroup, which it checks both name as the signed group. The
        # name after ?? is reached only by a bundle without TetherAppGroup, which a build can't ship.
        self.assertIn("""
    static func requested(_ info: [String: Any]?) -> String {
        info?["TetherAppGroup"] as? String ?? "group.com.vsvirskyi.phoneshare"
    }
""", group)
        self.assertIn("""
    static func group(in infos: [[String: Any]]) -> String {
        for info in infos {
            if let groups = info["ALTAppGroups"] as? [String], let first = groups.first { return first }
        }
        return requested(infos.first)
    }
""", group)
        self.assertEqual(group.count("static let id"), 1)
        self.assertEqual(group.count("suiteName:"), 1, "the one suite")

if __name__ == "__main__":
    unittest.main()
