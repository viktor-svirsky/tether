# Tests for check_privacy_manifest.py and the manifests themselves (#429). Run with
# `python3 scripts/test_check_privacy_manifest.py`, CI runs them too.
import io
import os
import plistlib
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


def manifest(*categories, tracking=False):
    m = {"NSPrivacyTracking": tracking}
    # With no categories the key is left out: TN3181 calls an empty list invalid.
    if categories:
        m["NSPrivacyAccessedAPITypes"] = [
            {"NSPrivacyAccessedAPIType": c, "NSPrivacyAccessedAPITypeReasons": [sorted(check.REASONS[c])[0]]}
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

    def test_getattrlist_needs_its_categories_said(self):
        # Which category a call is in depends on the attributes it asks for, which the symbol doesn't
        # show, so a bundle that links one fails until GETATTRLIST_CATEGORIES says which, from reading
        # the calls, and then has to declare just those.
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        for symbol in ["_getattrlist", "_fgetattrlist", "_getattrlistat"]:
            plain = symbol[1:]
            unsaid = (f"links {plain}, which reads file dates or disk space by the attributes it asks for, "
                      "but GETATTRLIST_CATEGORIES doesn't say which")
            with self.subTest(symbol=symbol):
                self.assertEqual(check.needed([symbol]), {disk: [plain], timestamp: [plain]})
                self.assertEqual(check.needed([symbol], [timestamp]), {timestamp: [plain]})
                # Unsaid, declaring both isn't enough, and declaring one is short of the other too.
                self.assertEqual(check.problems([symbol], manifest(timestamp, disk)), [unsaid])
                self.assertEqual(check.problems([symbol], manifest(timestamp), attributes=set()),
                                 [unsaid, f"links {plain} but doesn't declare {disk}"])
                # Said, it needs just those.
                self.assertEqual(check.problems([symbol], manifest(timestamp), attributes={timestamp}), [])
                self.assertEqual(check.problems([symbol], manifest(disk), attributes={disk}), [])
                self.assertEqual(check.problems([symbol], manifest(disk), attributes={timestamp}),
                                 [f"links {plain} but doesn't declare {timestamp}"])
                self.assertEqual(check.problems([symbol], manifest(timestamp, disk), attributes={timestamp, disk}), [])
                self.assertEqual(check.problems([symbol], manifest(timestamp), attributes={timestamp, disk}),
                                 [f"links {plain} but doesn't declare {disk}"])
        # A category that isn't one of getattrlist's is a mistake in the entry, and both are needed then.
        self.assertEqual(check.problems(["_getattrlist"], manifest(timestamp), attributes={"NSPrivacyAccessedAPICategoryUserDefaults"}),
                         ["has a getattrlist category GETATTRLIST_CATEGORIES doesn't know: "
                          "['NSPrivacyAccessedAPICategoryUserDefaults']", f"links getattrlist but doesn't declare {disk}"])
        # A bundle that doesn't link one owes nothing, whatever the entry says.
        self.assertEqual(check.problems(["_stat"], manifest(timestamp)), [])
        self.assertEqual(check.problems(["_stat"], manifest(timestamp), attributes={"x"}), [])
        self.assertEqual(check.GETATTRLIST_CATEGORIES, {}, "neither bundle links getattrlist today")

    def test_getattrlist_categories_come_from_reading_every_call(self):
        # GETATTRLIST_CATEGORIES says which categories a bundle's getattrlist calls fall in, and the
        # link alone can't show that a new call, or an old one asking for other attributes, reads
        # something else. So each entry is tied to the code it was read from: the files project.yml
        # compiles into the bundle, and the app's Go. Each file that names getattrlist is listed in
        # GETATTRLIST_CALLS with how many times it does and the attributes it names, and the entry
        # has to be just the categories those attributes fall in. A new mention, a new attribute or
        # one the test can't place fails here until someone reads it. None does today.
        bundles = {"Tether.app": ("Tether", True), "TetherWidgets.appex": ("TetherWidgets", False)}
        self.assertLessEqual(set(check.GETATTRLIST_CATEGORIES), set(bundles))
        self.assertLessEqual(set(GETATTRLIST_CALLS), set(bundles))
        for bundle, (target, links_go) in bundles.items():
            with self.subTest(bundle=bundle):
                files = target_swift_files(target) + (go_files() if links_go else [])
                self.assertTrue(files)
                listed = GETATTRLIST_CALLS.get(bundle, {})
                self.assertEqual(getattrlist_calls(files), listed, "read each getattrlist call and update GETATTRLIST_CALLS")
                self.assertEqual(set(check.GETATTRLIST_CATEGORIES.get(bundle, ())),
                                 set().union(*(attribute_categories(a) for _, a in listed.values())))
        self.assertEqual(GETATTRLIST_CALLS, {}, "no code of Tether's names getattrlist today")

    def test_each_getattrlist_attribute_has_its_category(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        self.assertEqual(attribute_categories({"ATTR_CMN_MODTIME"}), {timestamp})
        self.assertEqual(attribute_categories({"ATTR_VOL_SPACEAVAIL", "ATTR_CMN_NAME"}), {disk})
        self.assertEqual(attribute_categories({"ATTR_CMN_CRTIME", "ATTR_VOL_SPACEFREE"}), {timestamp, disk})
        self.assertEqual(attribute_categories({"ATTR_CMN_NAME"}), set())
        with self.assertRaises(AssertionError):
            attribute_categories({"ATTR_FILE_ALLOCSIZE"})
        self.assertEqual(set(ATTRIBUTE_CATEGORIES.values()) - {None}, set(check.SHARED_CATEGORIES))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "x.swift").write_text("var list = attrlist()\nlist.volattr = attrgroup_t(ATTR_VOL_SPACEAVAIL)\n"
                                          "getattrlist(path, &list, &buf, size, 0)\n")
            (root / "y.swift").write_text("let size = getattrlist(path, &list, &buf, n, 0) // attributes made elsewhere\n")
            (root / "z.swift").write_text("let a = ATTR_CMN_MODTIME\n")
            self.assertEqual(getattrlist_calls([root / "x.swift", root / "z.swift"], root),
                             {"x.swift": (1, {"ATTR_VOL_SPACEAVAIL"})})
            with self.assertRaises(AssertionError):
                getattrlist_calls([root / "y.swift"], root)
            for name, text in [("a.swift", "// ATTR_VOL_SPACEFREE\nlet s = \"ATTR_CMN_CRTIME\"\n"
                                            "list.commonattr = attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_NAME)\n"),
                               ("a.go", "// ATTR_VOL_SPACEFREE\ns := `ATTR_CMN_CRTIME`\n"
                                        "list.Commonattr = unix.ATTR_CMN_MODTIME | unix.ATTR_CMN_NAME\n")]:
                with self.subTest(name=name):
                    path = Path(tmp) / name
                    path.write_text(text)
                    self.assertEqual(getattrlist_attributes(path), {"ATTR_CMN_MODTIME", "ATTR_CMN_NAME"})

    def test_the_getattrlist_scan_counts_every_mention_in_code(self):
        swift = ('// getattrlist( in a note\n/* fgetattrlist */ let s = "getattrlist("\n'
                 "let a = getattrlist(path, &list, &buf, size, 0)\n"
                 "let b = Darwin.fgetattrlist(fd,\n  &list, &buf, size, 0)\n"
                 "let f = getattrlistat\nlet c = getattrlistbulk(fd, &list, &buf, size, 0)\n"
                 "let d = mygetattrlist(x)\n")
        go = ("// unix.Getattrlist( in a note\n/* Fgetattrlist */\n"
              's := "getattrlist(" + `Getattrlist(`\nr := \'"\'\n'
              "err := unix.Getattrlist(path, &list, buf, 0)\n"
              "err = syscall.Fgetattrlist(fd,\n list, buf, 0)\nf := unix.Getattrlistat\n"
              "n, _ := unix.Getattrlistbulk(fd, list, buf, 0)\n")
        with tempfile.TemporaryDirectory() as tmp:
            for name, text, expected in [("a.swift", swift, ["getattrlist", "fgetattrlist", "getattrlistat"]),
                                         ("a.go", go, ["Getattrlist", "Fgetattrlist", "Getattrlistat"])]:
                with self.subTest(name=name):
                    path = Path(tmp) / name
                    path.write_text(text)
                    self.assertEqual(getattrlist_names(path), expected)

    def test_the_go_scan_reads_the_apps_own_go_and_not_its_tests(self):
        files = go_files()
        self.assertIn(ROOT / "WireGuard" / "server.go", files)
        self.assertFalse([f for f in files if f.name.endswith("_test.go") or "build" in f.parts])

    def test_stats_declaration_doesnt_cover_getattrlist_reading_disk_space(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        self.assertEqual(check.problems(["_stat", "_getattrlist"], manifest(timestamp), attributes={timestamp, disk}),
                         [f"links getattrlist but doesn't declare {disk}"])
        self.assertEqual(check.problems(["_stat", "_getattrlist"], manifest(timestamp), attributes={timestamp}), [])

    def test_check_reads_a_bundles_defaults_stores(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        linked = subprocess.CompletedProcess([], 0, stdout="_OBJC_CLASS_$_NSUserDefaults\n", stderr="")
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.appex"
            bundle.mkdir()
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
            (bundle / "Probe").write_bytes(macho({}))
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps({"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": defaults, "NSPrivacyAccessedAPITypeReasons": ["1C8F.1"]}]}))
            with mock.patch.object(check.subprocess, "run", return_value=linked), mock.patch("sys.stdout", new_callable=io.StringIO):
                self.assertEqual(check.check(bundle, app_group=True),
                                 ["Probe.appex links UserDefaults but DEFAULTS_STORES doesn't say which stores it uses"])
                with mock.patch.dict(check.DEFAULTS_STORES, {"Probe.appex": {"app group"}}):
                    self.assertEqual(check.check(bundle, app_group=True), [])
                    # The group's defaults need the bundle signed into the group.
                    self.assertEqual(check.check(bundle), ["Probe.appex lists the app group's defaults in "
                                                           "DEFAULTS_STORES but isn't signed into an app group"])
                with mock.patch.dict(check.DEFAULTS_STORES, {"Probe.appex": {"own", "app group"}}):
                    self.assertEqual(check.check(bundle, app_group=True),
                                     [f"Probe.appex uses its own defaults but doesn't give CA92.1 for {defaults}"])

    def test_both_bundles_list_the_app_groups_defaults(self):
        self.assertEqual(check.DEFAULTS_STORES, {"Tether.app": {"own", "app group"}, "TetherWidgets.appex": {"app group"}})
        # Both compile the file that keeps the widgets' state in the group's suite.
        state = ROOT / "Sources" / "WidgetState.swift"
        self.assertIn("static let defaults = UserDefaults(suiteName: id)", swift_code(state))
        self.assertIn('"TetherAppGroup"', swift_code(state))
        for target in ["Tether", "TetherWidgets"]:
            self.assertIn(state, target_swift_files(target))

    def test_check_reads_a_bundles_getattrlist_entry(self):
        timestamp = "NSPrivacyAccessedAPICategoryFileTimestamp"
        linked = subprocess.CompletedProcess([], 0, stdout="_getattrlist\n", stderr="")
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.app"
            bundle.mkdir()
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
            (bundle / "Probe").write_bytes(macho({}))
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest(timestamp)))
            with mock.patch.object(check.subprocess, "run", return_value=linked), \
                    mock.patch("sys.stdout", new_callable=io.StringIO) as out:
                self.assertEqual(len(check.check(bundle)), 2)
                with mock.patch.dict(check.GETATTRLIST_CATEGORIES, {"Probe.app": {timestamp}}):
                    self.assertEqual(check.check(bundle), [])
            self.assertIn(f"Probe.app: links {timestamp} (1)", out.getvalue())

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
        self.assertEqual(check.problems([app_storage], {"NSPrivacyTracking": False}, stores={"own"}),
                         ["links SwiftUI.AppStorage but doesn't declare NSPrivacyAccessedAPICategoryUserDefaults"])
        # Only a Swift symbol: the same letters in a C name aren't SwiftUI's type.
        self.assertEqual(check.needed(["_x7SwiftUI10AppStorageV"]), {})

    def test_each_defaults_store_needs_its_reason(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        def with_reasons(*reasons):
            return {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": defaults, "NSPrivacyAccessedAPITypeReasons": list(reasons)}]}
        own = f"uses its own defaults but doesn't give CA92.1 for {defaults}"
        group = f"uses the app group's defaults but doesn't give 1C8F.1 for {defaults}"
        unsaid = "links UserDefaults but DEFAULTS_STORES doesn't say which stores it uses"
        # A suite's selector is the same for the bundle's own and the group's, and AppStorage shows no
        # store, so whichever way a bundle reaches UserDefaults, it has to list its stores.
        for links in [["_OBJC_CLASS_$_NSUserDefaults"], ["@selector(initWithSuiteName:)"], ["_$s7SwiftUI10AppStorageVMa"]]:
            with self.subTest(links=links):
                self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1")), [unsaid])
                self.assertEqual(check.problems(links, with_reasons("CA92.1"), stores=set()), [unsaid])
                self.assertEqual(check.problems(links, with_reasons("1C8F.1"), stores={"app group"}), [])
                self.assertEqual(check.problems(links, with_reasons("CA92.1"), stores={"own"}), [])
                self.assertEqual(check.problems(links, with_reasons("1C8F.1"), stores={"own"}), [own])
                self.assertEqual(check.problems(links, with_reasons("CA92.1"), stores={"app group"}), [group])
                # A widget with a private suite beside the group's gives both reasons.
                self.assertEqual(check.problems(links, with_reasons("1C8F.1"), stores={"own", "app group"}), [own])
                self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), stores={"own", "app group"}), [])
        links = ["_OBJC_CLASS_$_NSUserDefaults"]
        self.assertEqual(check.problems(links, with_reasons("CA92.1"), stores={"standard"}),
                         ["has a defaults store DEFAULTS_STORES doesn't know: ['standard']"])
        # The managed configuration's reason can't stand in: the check can't see which keys it reads.
        self.assertEqual(check.problems(links, with_reasons("AC6B.1"), stores={"own"}), [own])
        # Undeclared, the missing category is the problem, and the stores still have to be listed.
        self.assertEqual(check.problems(links, {"NSPrivacyTracking": False}, stores={"own"}),
                         [f"links OBJC_CLASS_$_NSUserDefaults but doesn't declare {defaults}"])
        self.assertEqual(check.problems(links, {"NSPrivacyTracking": False}),
                         [f"links OBJC_CLASS_$_NSUserDefaults but doesn't declare {defaults}", unsaid])
        # A bundle that doesn't link UserDefaults has no stores to list.
        self.assertEqual(check.problems(["_write"], {"NSPrivacyTracking": False}), [])
        self.assertEqual(check.problems(["_write"], {"NSPrivacyTracking": False}, stores={"x"}), [])

    def test_a_bundle_that_sends_standard_user_defaults_lists_its_own(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        def with_reasons(*reasons):
            return {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": defaults, "NSPrivacyAccessedAPITypeReasons": list(reasons)}]}
        links = ["_OBJC_CLASS_$_NSUserDefaults", "@selector(standardUserDefaults)", "@selector(initWithSuiteName:)"]
        # The selector shows the bundle's own defaults, so the list can't leave them out.
        self.assertEqual(check.problems(links, with_reasons("1C8F.1"), stores={"app group"}),
                         ["sends standardUserDefaults, its own defaults, but DEFAULTS_STORES doesn't list own"])
        self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), stores={"own", "app group"}), [])
        self.assertEqual(check.problems(links[2:], with_reasons("1C8F.1"), stores={"app group"}), [])
        # The app lists both, and gives both reasons.
        app = check.DEFAULTS_STORES["Tether.app"]
        self.assertEqual(check.problems(links, with_reasons("1C8F.1"), stores=app),
                         [f"uses its own defaults but doesn't give CA92.1 for {defaults}"])
        self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), stores=app,
                                        reasons=check.BUNDLE_REASONS["Tether.app"]), [])
        # Without UserDefaults declared, the missing category is the problem.
        self.assertEqual(check.problems(links[1:2], {"NSPrivacyTracking": False}, stores={"own"}),
                         [f"links @selector(standardUserDefaults) but doesn't declare {defaults}"])

    def test_a_selector_counts_whichever_class_it_was_sent_to(self):
        # The executable keeps no receiver types: NSUbiquitousKeyValueStore's boolForKey: counts as
        # UserDefaults', and the methods every dictionary has don't count at all. See the top.
        self.assertEqual(check.needed(["_OBJC_CLASS_$_NSUbiquitousKeyValueStore", "@selector(boolForKey:)"]),
                         {"NSPrivacyAccessedAPICategoryUserDefaults": ["@selector(boolForKey:)"]})
        for generic in ["objectForKey:", "setObject:forKey:", "removeObjectForKey:"]:
            with self.subTest(selector=generic):
                self.assertNotIn(generic, check.SELECTORS)
                self.assertEqual(check.needed([f"@selector({generic})"]), {})

    def test_each_bundle_lists_the_defaults_stores_its_code_uses(self):
        # DEFAULTS_STORES comes from reading the code: the files project.yml compiles into each
        # bundle, shared ones included. A suite is the group's only when it's SharedGroup's, made in
        # WidgetState.swift from the group's id, and the bundle's own only when it's the demo's
        # TetherDemo, made in DemoMode.swift; any other suite, or one of those names made in another
        # file, has to be read and added here. UserDefaults.standard is the bundle's own, and so is each AppStorage,
        # by the store it's given: none is UserDefaults.standard, and the settings store is the app's
        # own (see below). A store this doesn't know has to be read and added.
        suites = {("Sources/WidgetState.swift", "id"): "app group", ("Sources/DemoMode.swift", "Self.settingsSuite"): "own"}
        self.assertEqual(re.search(r'settingsSuite = "([^"]+)"', swift_code(ROOT / "Sources" / "DemoMode.swift")).group(1),
                         "TetherDemo")
        for target, bundle in [("Tether", "Tether.app"), ("TetherWidgets", "TetherWidgets.appex")]:
            used = set()
            for path in target_swift_files(target):
                code = swift_code(path)
                for args in calls(code, "UserDefaults"):
                    suite = re.fullmatch(r"suiteName: (.+)", args)
                    with self.subTest(bundle=bundle, file=path.name, args=args):
                        self.assertIsNotNone(suite)
                        made = (path.relative_to(ROOT).as_posix(), suite.group(1))
                        self.assertIn(made, suites)
                        used.add(suites.get(made))
                for args in calls(code, "AppStorage"):
                    with self.subTest(bundle=bundle, file=path.name, args=args):
                        used.add(app_storage_store(path, args))
                if re.search(r"\bUserDefaults\.standard\b", masked(code)):
                    used.add("own")
            with self.subTest(bundle=bundle):
                self.assertEqual(check.DEFAULTS_STORES.get(bundle, set()), used)
        for stores in check.DEFAULTS_STORES.values():
            self.assertTrue(stores)
            self.assertLessEqual(stores, set(check.STORE_REASONS))

    def test_the_apps_app_storage_uses_its_own_settings_store(self):
        # Every @AppStorage in the app is made with store: model.settingsDefaults, but NoticeSwitch's,
        # whose store is its init's parameter, which its one caller passes model.settingsDefaults. So
        # none falls back to a store the code doesn't name. settingsDefaults is UserDefaults.standard,
        # or the demo's suite of the app's own, never the app group's.
        files = target_swift_files("Tether")
        made = [(path.name, args) for path in files for args in calls(swift_code(path), "AppStorage")]
        self.assertTrue(made)
        stores = [(file, re.search(r"(?:^|, )store: (.+)$", args)) for file, args in made]
        self.assertTrue(all(store for _, store in stores), made)
        other = [(file, store.group(1)) for file, store in stores if store.group(1) != "model.settingsDefaults"]
        self.assertEqual(other, [("NotificationsView.swift", "store")])
        notices = swift_code(ROOT / "Sources" / "NotificationsView.swift")
        switch = notices[notices.index("struct NoticeSwitch"):]
        self.assertIn("init(kind: NoticeKind, store: UserDefaults) {", switch)
        self.assertNotRegex(masked(notices), r"\b(let|var)\s+store\b|\bstore\s*=[^=]")
        passed = [args for path in files for args in calls(swift_code(path), "NoticeSwitch")]
        self.assertEqual(passed, ["kind: kind, store: model.settingsDefaults"])
        model = (ROOT / "Sources" / "Model.swift").read_text()
        self.assertEqual(sorted(set(l.strip() for l in model.splitlines() if l.strip().startswith("settingsDefaults ="))),
                         ["settingsDefaults = .standard", "settingsDefaults = demo?.settingsDefaults() ?? .standard"])
        demo = (ROOT / "Sources" / "DemoMode.swift").read_text()
        self.assertNotIn("group.", demo.split("settingsSuite", 1)[1].split("\n", 1)[0])

    def test_the_source_scan_reads_calls_however_theyre_written(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "S.swift"
            path.write_text('@AppStorage("k") var a = 1 // AppStorage(note)\n/* AppStorage(old) */\n'
                            '_b = AppStorage(\n    wrappedValue: f(1), // first\n    "k",\n    store: store\n)\n'
                            'let c = MyAppStorage(x); d.AppStorage(y); e.SwiftUI.AppStorage(z)\n'
                            '_f = SwiftUI.AppStorage(wrappedValue: 0, "g", store: SharedGroup.defaults)\n'
                            '@SwiftUI.AppStorage("h") var h = 0; _i = SwiftUI\n    .AppStorage (wrappedValue: 0, "i")\n'
                            'let j = Foundation.UserDefaults(suiteName: "j"); let k = Foundation.AppStorage(x)\n')
            self.assertEqual(calls(swift_code(path), "AppStorage"),
                             ['"k"', 'wrappedValue: f(1), "k", store: store',
                              'wrappedValue: 0, "g", store: SharedGroup.defaults', '"h"', 'wrappedValue: 0, "i"', 'x'])
            self.assertEqual(calls(swift_code(path), "UserDefaults"), ['suiteName: "j"'])
            # A // or a parenthesis inside a string is the string's, and so is a quote inside an
            # interpolation; a raw string and a nested comment end where Swift ends them.
            path.write_text('_a = AppStorage(wrappedValue: URL(string: "https://example.com")!, "u", store: model.settingsDefaults)\n'
                            '_b = AppStorage(wrappedValue: false, "flag)", store: model.settingsDefaults)\n'
                            '_c = AppStorage(wrappedValue: "\\(f("x)"))", #"r"(\\"#, store: s) /* a /* AppStorage(n) */ b */\n'
                            'let note = "AppStorage(not a call)"\n')
            self.assertEqual(calls(swift_code(path), "AppStorage"), [
                'wrappedValue: URL(string: "https://example.com")!, "u", store: model.settingsDefaults',
                'wrappedValue: false, "flag)", store: model.settingsDefaults',
                'wrappedValue: "\\(f("x)"))", #"r"(\\"#, store: s'])
            self.assertNotIn("AppStorage", masked(swift_code(path)).split("\n")[3])
        # The UI tests list their sources inline.
        self.assertIn(ROOT / "Sources" / "Copy.swift", target_swift_files("TetherUITests"))

    def test_each_app_storage_counts_by_its_store(self):
        here = Path("Widgets/W.swift")
        self.assertEqual(app_storage_store(here, '"k"'), "own")
        self.assertEqual(app_storage_store(here, 'wrappedValue: 0, "k", store: SharedGroup.defaults'), "app group")
        self.assertEqual(app_storage_store(here, 'wrappedValue: 0, "k", store: .standard'), "own")
        self.assertEqual(app_storage_store(Path("Sources/SettingsView.swift"), 'wrappedValue: 0, "k", store: model.settingsDefaults'), "own")
        self.assertEqual(app_storage_store(Path("Sources/NotificationsView.swift"), 'wrappedValue: true, kind.key, store: store'), "own")
        for path, args in [(here, 'wrappedValue: 0, "k", store: store'), (here, 'wrappedValue: 0, "k", store: other')]:
            with self.subTest(args=args), self.assertRaises(AssertionError):
                app_storage_store(path, args)

    def test_the_source_scan_leaves_out_what_a_target_excludes(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            for f in ["W/A.swift", "W/Samples/B.swift", "W/C.swift", "W/D.swift", "W/Deep/E.swift",
                      "W/Deep/More/F.swift", "W/.G.swift", "S/E.swift"]:
                (root / f).parent.mkdir(parents=True, exist_ok=True)
                (root / f).write_text("")
            (root / "project.yml").write_text(
                "name: P\ntargets:\n  App:\n    sources: [S] # the app\n  W:\n    type: app-extension\n"
                "# a note at the left edge\n    sources:\n"
                "      - path: \"W\" # the widgets\n        excludes: [Samples, \"C.swift\"] # not these\n\n"
                "  # a note between sources\n      - S/E.swift # shared\n    settings: {}\n")
            files = lambda target: [f.relative_to(root).as_posix() for f in target_swift_files(target, root)]
            self.assertEqual(files("W"), ["W/.G.swift", "W/A.swift", "W/D.swift", "W/Deep/E.swift",
                                          "W/Deep/More/F.swift", "S/E.swift"])
            self.assertEqual(files("App"), ["S/E.swift"])
            # * stays within its folder and skips a leading dot, as Bash's does, and ** crosses folders.
            for patterns, left in [(["*.swift"], ["W/.G.swift", "W/Deep/E.swift", "W/Deep/More/F.swift", "W/Samples/B.swift"]),
                                   (["**/*.swift"], ["W/.G.swift"]),
                                   (["Deep/**"], ["W/.G.swift", "W/A.swift", "W/C.swift", "W/D.swift", "W/Samples/B.swift"]),
                                   (["?.swift", "Deep/*"], ["W/.G.swift", "W/Samples/B.swift"]),
                                   (["[AB].swift", "[!A-C]*"], ["W/.G.swift", "W/C.swift"]),
                                   (["Deep/**/F.swift"], ["W/.G.swift", "W/A.swift", "W/C.swift", "W/D.swift", "W/Deep/E.swift",
                                                         "W/Samples/B.swift"])]:
                with self.subTest(patterns=patterns):
                    (root / "project.yml").write_text(
                        "targets:\n  W:\n    sources:\n      - path: W\n        excludes:\n"
                        + "".join(f"          - \"{p}\" # one\n        # a note\n" for p in patterns) + "    settings: {}\n")
                    self.assertEqual(files("W"), left)
            # What the scan can't read the way XcodeGen does fails rather than leaving files out.
            for sources in ["      - path: W\n        includes: [A.swift]\n", "      - path: Gone\n",
                            "      - path: W\n        excludes: [\"{A,B}.swift\"]\n", "      - path: W\n        optional: true\n"]:
                with self.subTest(sources=sources):
                    (root / "project.yml").write_text("targets:\n  W:\n    sources:\n" + sources)
                    with self.assertRaises(AssertionError):
                        target_swift_files("W", root)

    def test_tethers_code_gets_its_defaults_in_ways_the_check_sees(self):
        # The check can't see a UserDefaults read only through objectForKey: after it's passed in, so
        # every one Tether's code makes comes from .standard or a suite, which it sees where it's made.
        other = [f"{path.relative_to(ROOT)}:{number}"
                 for folder in ["Sources", "Widgets"] for path in sorted((ROOT / folder).rglob("*.swift"))
                 for number, line in enumerate(path.read_text().splitlines(), 1)
                 if any(made in line.split("//", 1)[0] for made in ["UserDefaults()", "UserDefaults.init", "NSUserDefaults"])]
        self.assertEqual(other, [])
        self.assertTrue(list((ROOT / "Sources").rglob("*.swift")))

    def test_a_bundle_gives_the_reasons_its_calls_need(self):
        app = check.BUNDLE_REASONS["Tether.app"]
        # UserDefaults' reasons come from DEFAULTS_STORES, not here.
        self.assertNotIn("NSPrivacyAccessedAPICategoryUserDefaults", app)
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
                                 [f"links {category} but doesn't give {right}, its reasons in BUNDLE_REASONS"])
                m["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = [right]
                self.assertEqual(check.problems([symbol], m, reasons=app), [])

    def test_reasons_cover_a_category_reached_through_getattrlist(self):
        timestamps = "NSPrivacyAccessedAPICategoryFileTimestamp"
        m = manifest(timestamps, "NSPrivacyAccessedAPICategoryDiskSpace")
        m["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = ["DDA9.1"]
        needs = {timestamps: {"C617.1"}}
        self.assertEqual(check.problems(["_getattrlist"], m, reasons=needs, attributes={timestamps}),
                         [f"links {timestamps} but doesn't give C617.1, its reasons in BUNDLE_REASONS"])
        m["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = ["C617.1"]
        self.assertEqual(check.problems(["_getattrlist"], m, reasons=needs, attributes={timestamps}), [])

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
            result = subprocess.run([sys.executable, str(Path(check.__file__)), *map(str, bundles)], capture_output=True, text=True)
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
        return subprocess.run([sys.executable, str(Path(check.__file__)), str(bundle)], capture_output=True, text=True)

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
        self.assertIn("Probe.app: links NSPrivacyAccessedAPICategoryFileTimestamp (1), NSPrivacyAccessedAPICategorySystemBootTime (1)", result.stdout)

    def test_it_finds_user_defaults_in_a_swift_executable(self):
        bundle = self.swift_bundle()
        self.assertEqual(check.needed(check.undefined_symbols(bundle / "Defaults")),
                         {"NSPrivacyAccessedAPICategoryUserDefaults": ["OBJC_CLASS_$_NSUserDefaults"]})
        result = self.run_check(bundle=bundle)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertRegex(result.stderr, r"Defaults\.appex links @selector\(boolForKey:\).*, OBJC_CLASS_\$_NSUserDefaults "
                                        r"but doesn't declare NSPrivacyAccessedAPICategoryUserDefaults")
        # Declared, it still has to list its stores, and then it passes.
        result = self.run_check("NSPrivacyAccessedAPICategoryUserDefaults", bundle=bundle)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Defaults.appex links UserDefaults but DEFAULTS_STORES doesn't say which stores it uses", result.stderr)
        self.assertEqual(self.check_in_group(bundle, {"app group"}), [])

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
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn("Probe.app links UserDefaults but DEFAULTS_STORES doesn't say which stores it uses", result.stderr)
                self.assertEqual(self.check_in_group(self.bundle, {"app group"}), [])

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

    def test_app_storage_needs_its_store_listed_and_that_stores_reason(self):
        source = self.APP_STORAGE.replace('@AppStorage("k")', '@AppStorage("k", store: UserDefaults(suiteName: "group.probe"))')
        self.assertIn('store: UserDefaults(suiteName: "group.probe")', source)
        bundle = self.swift_bundle(source, "Shared")
        self.write_reasons(bundle, "1C8F.1")
        # The binary can't show the store, so a bundle DEFAULTS_STORES doesn't list fails.
        result = subprocess.run([sys.executable, str(Path(check.__file__)), "--app-group", str(bundle)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Shared.appex links UserDefaults but DEFAULTS_STORES doesn't say which stores it uses", result.stderr)
        self.assertEqual(self.check_in_group(bundle, {"app group"}), [])
        self.assertEqual(self.check_in_group(bundle, {"own"}),
                         ["Shared.appex uses its own defaults but doesn't give CA92.1 for NSPrivacyAccessedAPICategoryUserDefaults"])

    def write_reasons(self, bundle, *reasons):
        (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps({"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults", "NSPrivacyAccessedAPITypeReasons": list(reasons)}]}))

    def check_in_group(self, bundle, stores):
        """check() as build-ipa.sh runs it, for a bundle DEFAULTS_STORES lists with these stores."""
        with mock.patch.dict(check.DEFAULTS_STORES, {bundle.name: stores}), mock.patch("sys.stdout", new_callable=io.StringIO):
            return check.check(bundle, app_group=True)

    def test_own_defaults_need_ca92_beside_the_app_groups_in_a_swift_executable(self):
        # A widget that reads its own defaults as well as the app group's.
        source = ('import Foundation\nlet own = UserDefaults.standard.bool(forKey: "k")\n'
                  'let shared = UserDefaults(suiteName: CommandLine.arguments.last)?.bool(forKey: "k") ?? false\n'
                  'print(own, shared)\n')
        bundle = self.swift_bundle(source, "Both")
        self.assertIn("@selector(standardUserDefaults)", check.selectors(bundle / "Both"))
        self.write_reasons(bundle, "1C8F.1")
        self.assertEqual(self.check_in_group(bundle, {"own", "app group"}),
                         ["Both.appex uses its own defaults but doesn't give CA92.1 for NSPrivacyAccessedAPICategoryUserDefaults"])
        self.write_reasons(bundle, "CA92.1", "1C8F.1")
        self.assertEqual(self.check_in_group(bundle, {"own", "app group"}), [])
        # The selector shows its own defaults, so a list without them is wrong.
        self.assertEqual(self.check_in_group(bundle, {"app group"}),
                         ["Both.appex sends standardUserDefaults, its own defaults, but DEFAULTS_STORES doesn't list own"])

    def test_app_group_needs_its_reason_in_a_swift_executable(self):
        bundle = self.swift_bundle()
        self.write_reasons(bundle, "CA92.1")
        self.assertEqual(self.check_in_group(bundle, {"app group"}),
                         ["Defaults.appex uses the app group's defaults but doesn't give 1C8F.1 "
                          "for NSPrivacyAccessedAPICategoryUserDefaults"])
        # A suite of its own needs only its own reason.
        self.assertEqual(self.check_in_group(bundle, {"own"}), [])
        self.write_reasons(bundle, "CA92.1", "1C8F.1")
        self.assertEqual(self.check_in_group(bundle, {"app group"}), [])
        result = subprocess.run([sys.executable, str(Path(check.__file__)), "--app-group", str(bundle)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Defaults.appex links UserDefaults but DEFAULTS_STORES doesn't say which stores it uses", result.stderr)

def app_storage_store(path, args):
    """Which defaults store an AppStorage call uses, by the store it's given: the bundle's own or the
    app group's. NoticeSwitch's store is its init's parameter, which its caller gives the settings
    store, so store: store counts as the app's own only there. Fails on a store it doesn't know."""
    store = re.search(r"(?:^|, )store: (.+)$", args)
    if store is None:
        return "own"  # UserDefaults.standard
    given = store.group(1)
    known = {"SharedGroup.defaults": "app group", "model.settingsDefaults": "own", ".standard": "own",
             "UserDefaults.standard": "own"}
    if given == "store" and path.name == "NotificationsView.swift":
        return "own"
    if given not in known:
        raise AssertionError(f"{path.name}: AppStorage with store: {given}, which the test doesn't know")
    return known[given]


def swift_segments(text):
    """Swift text split into ("code", s), ("string", s) and ("comment", s) parts, in order. Strings
    keep their delimiters and any \\(...) inside them, so a // or ( in a string, a quote inside an
    interpolation, a raw string's #"..."# and a nested /* */ comment all end where Swift ends them."""
    n = len(text)

    def comment_end(i):
        depth = 0
        while i < n:
            if text.startswith("/*", i):
                depth, i = depth + 1, i + 2
            elif text.startswith("*/", i):
                depth, i = depth - 1, i + 2
                if not depth:
                    return i
            else:
                i += 1
        return n

    def string_end(i):
        hashes = 0
        while text.startswith("#", i):
            hashes, i = hashes + 1, i + 1
        close = '"""' if text.startswith('"""', i) else '"'
        i += len(close)
        close, escape = close + "#" * hashes, "\\" + "#" * hashes
        while i < n:
            if text.startswith(escape, i):
                i += len(escape)
                i = code_end(i + 1) if text.startswith("(", i) else i + 1
            elif text.startswith(close, i):
                return i + len(close)
            else:
                i += 1
        return n

    def starts_string(i):
        return re.match(r'#*"', text[i:i + 64]) is not None

    def code_end(i):
        """From inside an interpolation's (, to just past its matching )."""
        depth = 1
        while i < n:
            if text.startswith("//", i):
                i = text.find("\n", i)
                i = n if i < 0 else i
            elif text.startswith("/*", i):
                i = comment_end(i)
            elif starts_string(i):
                i = string_end(i)
            else:
                depth += {"(": 1, ")": -1}.get(text[i], 0)
                i += 1
                if not depth:
                    return i
        return n

    out, i, start = [], 0, 0
    while i < n:
        if text.startswith("//", i) or text.startswith("/*", i):
            end = (text.find("\n", i) if "\n" in text[i:] else n) if text.startswith("//", i) else comment_end(i)
            kind = "comment"
        elif starts_string(i):
            end, kind = string_end(i), "string"
        else:
            # Nothing starts here: skip to the next place a comment or a string could.
            found = re.compile(r'//|/\*|#*"').search(text, i + 1)
            i = found.start() if found else n
            continue
        out += [("code", text[start:i]), (kind, text[i:end])]
        i = start = end
    out.append(("code", text[start:]))
    return [(kind, s) for kind, s in out if s]


def swift_code(path):
    """A Swift file's text without its comments, so a note that names an API doesn't count as a use."""
    return "".join(" " if kind == "comment" else s for kind, s in swift_segments(path.read_text()))


def masked(code):
    """The code with each string's text blanked to x's, the same length, so a name or a parenthesis
    inside a string isn't read as code."""
    return "".join("x" * len(s) if kind == "string" else s for kind, s in swift_segments(code))


def calls(code, callee):
    """The arguments of each call to callee, whitespace collapsed, however the call is wrapped, and
    whether or not it names its module: AppStorage(, SwiftUI.AppStorage( and Foundation.UserDefaults(,
    but not d.AppStorage(. Parentheses inside a string don't count."""
    out, mask = [], masked(code)
    for match in re.finditer(rf"(?<![\w.])(?:(?:SwiftUI|Foundation)\s*\.\s*)?{re.escape(callee)}\s*\(", mask):
        depth, at = 1, match.end()
        while depth and at < len(mask):
            depth += {"(": 1, ")": -1}.get(mask[at], 0)
            at += 1
        out.append(" ".join(code[match.end():at - 1].split()))
    return out


# The getattrlist calls in each bundle's code, read for the attributes they ask for: bundle:
# {repo-relative file: (how many times the file names one, {the attributes it names})}. A call made
# by a Go module the app uses isn't in the repo, so a bundle that links getattrlist from one fails
# the check until someone reads that call and extends this test to it. None does today.
GETATTRLIST_CALLS = {}

# The category each attribute a getattrlist call can ask for falls in, or None for neither: file
# dates are file timestamps, and a volume's space is disk space. One not here fails until it's read.
ATTRIBUTE_CATEGORIES = {
    **{f"ATTR_CMN_{t}TIME": "NSPrivacyAccessedAPICategoryFileTimestamp"
       for t in ["CR", "MOD", "CHG", "ACC", "BKUP", "ADDED"]},
    **{f"ATTR_VOL_{s}": "NSPrivacyAccessedAPICategoryDiskSpace"
       for s in ["SPACETOTAL", "SPACEFREE", "SPACEAVAIL", "SPACEUSED", "MINALLOCATION", "ALLOCATIONCLUMP"]},
    **{a: None for a in ["ATTR_CMN_NAME", "ATTR_CMN_OBJTYPE", "ATTR_CMN_RETURNED_ATTRS", "ATTR_BIT_MAP_COUNT"]},
}


def attribute_categories(attributes):
    """The categories a call asking for these attributes falls in."""
    unknown = sorted(set(attributes) - set(ATTRIBUTE_CATEGORIES))
    if unknown:
        raise AssertionError(f"read what these getattrlist attributes return and add them: {unknown}")
    return {ATTRIBUTE_CATEGORIES[a] for a in attributes} - {None}


def getattrlist_calls(files, root=ROOT):
    """Each file that names getattrlist: {path from root: (how many times, {the attributes it names})}.
    A call whose attributes are made in another file can't be read with it, so that fails."""
    found = {}
    for f in files:
        names, attributes = getattrlist_names(f), getattrlist_attributes(f)
        if names:
            if not attributes:
                raise AssertionError(f"{f.name} names getattrlist but none of the attributes it asks for")
            found[f.relative_to(root).as_posix()] = (len(names), attributes)
    return found


def getattrlist_attributes(path):
    """The getattrlist attributes the file's code names, with or without a module: ATTR_CMN_MODTIME,
    unix.ATTR_CMN_MODTIME. Notes and strings don't count."""
    text = path.read_text()
    code = go_code(text) if path.suffix == ".go" else masked(swift_code(path))
    return set(re.findall(r"(?<!\w)ATTR_[A-Z_]+(?!\w)", code))

GETATTRLIST = re.compile(r"(?<!\w)(f?getattrlist(?:at)?)(?!\w)", re.IGNORECASE)
GO_TOKENS = re.compile(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"|`[^`]*`|\'(?:\\.|[^\'\\\n])*\'', re.DOTALL)


def go_code(text):
    """Go code with comments blanked and each string's or rune's text turned to x's."""
    def blank(match):
        token = match.group()
        if token.startswith(("//", "/*")):
            return " " * len(token)
        return token[0] + "x" * (len(token) - 2) + token[-1]
    return GO_TOKENS.sub(blank, text)


def getattrlist_names(path):
    """Each getattrlist, fgetattrlist or getattrlistat the file's code names, called or not, and
    however its module is written: Darwin.getattrlist, unix.Getattrlist. Notes and strings don't
    count, and getattrlistbulk, a file timestamp API alone, is another name."""
    text = path.read_text()
    code = go_code(text) if path.suffix == ".go" else masked(swift_code(path))
    return GETATTRLIST.findall(code)


def go_files(root=ROOT):
    """The Go the app links: the WireGuard server's files, less its tests and what it builds."""
    return sorted(f for f in (root / "WireGuard").rglob("*.go")
                  if not f.name.endswith("_test.go") and "build" not in f.relative_to(root / "WireGuard").parts)


def yaml_value(text):
    """A YAML scalar as XcodeGen reads it: a comment after it left off, and its quotes."""
    out, quote = [], None
    for i, c in enumerate(text):
        if quote:
            quote = None if c == quote else quote
        elif c in "\"'":
            quote = c
        elif c == "#" and (i == 0 or text[i - 1].isspace()):
            break
        out.append(c)
    return "".join(out).strip().strip("\"'")


def is_comment(line):
    return not line.strip() or line.strip().startswith("#")


def yaml_list(lines, at, key):
    """The items of key's list, inline ([a, b]) or one per line (- a), starting at lines[at]."""
    inline = yaml_value(lines[at].split(f"{key}:", 1)[1])
    if inline:
        return [yaml_value(e) for e in inline.strip("[]").split(",") if yaml_value(e)]
    indent = len(lines[at]) - len(lines[at].lstrip())
    items = []
    for line in lines[at + 1:]:
        if is_comment(line):
            continue
        if len(line) - len(line.lstrip()) <= indent:
            break
        if line.strip().startswith("- "):
            items.append(yaml_value(line.strip()[2:]))
    return items


def glob_regex(pattern):
    """A regex for an excludes pattern as XcodeGen reads it, with Bash 4's globbing: * and ? stay
    within a folder and don't match a leading dot, [...] is a set, and a ** folder is any number of
    folders. Anything else is a mistake in the scan, so it fails."""
    parts = []
    for segment in pattern.strip("/").split("/"):
        if segment == "**":
            parts.append(None)
            continue
        if "**" in segment or "{" in segment:
            raise AssertionError(f"the scan doesn't read the pattern {pattern!r}")
        out, i = "(?!\\.)" if segment[0] in "*?[" else "", 0
        while i < len(segment):
            c = segment[i]
            if c == "*":
                out += "[^/]*"
            elif c == "?":
                out += "[^/]"
            elif c == "[":
                close = segment.index("]", i + 2)
                body = segment[i + 1:close]
                out += "[" + ("^" + body[1:] if body[0] in "!^" else body).replace("\\", "\\\\") + "]"
                i = close
            else:
                out += re.escape(c)
            i += 1
        parts.append(out)
    regex = ""
    for n, part in enumerate(parts):
        last = n == len(parts) - 1
        if part is None:
            regex += ".*" if last else "(?:[^/]+/)*"
        else:
            regex += part + ("" if last else "/")
    return re.compile(regex)


def excluded(relative, patterns):
    """Whether a file at relative, under its source's path, is one of patterns or in a folder that is."""
    paths = [relative.as_posix(), *(p.as_posix() for p in relative.parents if p.as_posix() != ".")]
    return any(glob_regex(pattern).fullmatch(path) for pattern in patterns for path in paths)


def target_swift_files(target, root=ROOT):
    """The Swift files project.yml compiles into a target: each folder's, less what it excludes, and
    each file it names. A source it can't read the way XcodeGen does, or that isn't there, fails, so
    a file XcodeGen compiles is never left out of the scan."""
    lines = (root / "project.yml").read_text().splitlines()
    start = lines.index("targets:")
    body = lines[lines.index(f"  {target}:", start) + 1:]
    body = body[:next((i for i, l in enumerate(body) if not is_comment(l) and not l.startswith("    ")), len(body))]
    at = next(i for i, l in enumerate(body) if l.strip().startswith("sources:"))
    entries = []  # (path, excludes)
    if yaml_value(body[at].split("sources:", 1)[1]):
        entries = [(e, []) for e in yaml_list(body, at, "sources")]
    else:
        item_indent = None
        for i, line in enumerate(body[at + 1:], at + 1):
            if is_comment(line):
                continue  # XcodeGen reads on past a blank line or a note, so the scan does too
            if not line.startswith("      "):
                break
            indent, item = len(line) - len(line.lstrip()), line.strip()
            if item.startswith("- ") and indent == (item_indent or indent):
                item_indent = indent
                entries.append((yaml_value(item[2:].removeprefix("path:")), []))
            elif item.startswith("excludes:") and entries:
                entries[-1][1].extend(yaml_list(body, i, "excludes"))
            elif item.startswith(("includes:", "optional:", "type:")):
                raise AssertionError(f"the scan doesn't read {item!r} in {target}'s sources")
    files = []
    for entry, excludes in entries:
        path = root / entry
        if not path.exists():
            raise AssertionError(f"{target}'s source {entry!r} isn't there")
        if path.is_dir():
            files += [f for f in sorted(path.rglob("*.swift")) if not excluded(f.relative_to(path), excludes)]
        elif path.suffix == ".swift":
            files.append(path)
    return files


class ManifestTests(unittest.TestCase):
    """The files in the repo: valid, no tracking, nothing collected, and the reasons Apple lists."""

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
        self.assertEqual(m["NSPrivacyCollectedDataTypes"], [])
        types = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"]) for e in m["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(types, self.REASONS)
        self.assertEqual(check.problems([], m), [])
        self.assertEqual(check.problems(["_OBJC_CLASS_$_NSUserDefaults", "_stat", "_mach_absolute_time"], m, stores=check.DEFAULTS_STORES["Tether.app"],
                                        reasons=check.BUNDLE_REASONS["Tether.app"]), [])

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
        self.assertEqual(check.problems(["_OBJC_CLASS_$_NSUserDefaults"], m, stores=check.DEFAULTS_STORES["TetherWidgets.appex"]), [])
        types = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"]) for e in m["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(types, {"NSPrivacyAccessedAPICategoryUserDefaults": {"1C8F.1"}})


if __name__ == "__main__":
    unittest.main()
