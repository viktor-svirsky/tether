# Tests for check_privacy_manifest.py and the manifests themselves (#429). Run with
# `python3 scripts/test_check_privacy_manifest.py`, CI runs them too.
import hashlib
import io
import os
import plistlib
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


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


# A toolchain, as toolchain() reads it, and the Info.plist keys Xcode writes it in.
BUILT = {"go": "go1.27.5", "sdk": "23A100", "xcode": "17A100"}
BUILT_INFO = {"DTXcodeBuild": BUILT["xcode"], "DTSDKBuild": BUILT["sdk"]}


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

    def test_getattrlist_needs_both_its_categories(self):
        # Which category a call is in depends on the attributes it asks for, which the symbol doesn't
        # show and a later call can change, so linking one needs both declared.
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        for symbol in ["_getattrlist", "_fgetattrlist", "_getattrlistat"]:
            plain = symbol[1:]
            with self.subTest(symbol=symbol):
                self.assertEqual(check.needed([symbol]), {disk: [plain], timestamp: [plain]})
                self.assertEqual(check.problems([symbol], manifest(timestamp)),
                                 [f"links {plain} but doesn't declare {disk}"])
                self.assertEqual(check.problems([symbol], manifest(disk)),
                                 [f"links {plain} but doesn't declare {timestamp}"])
                self.assertEqual(check.problems([symbol], manifest(timestamp, disk)), [])

    def test_stats_declaration_doesnt_cover_getattrlist_reading_disk_space(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        self.assertEqual(check.problems(["_stat", "_getattrlist"], manifest(timestamp)),
                         [f"links getattrlist but doesn't declare {disk}"])

    def test_a_review_that_holds_needs_only_its_categories(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "Sources").mkdir()
            (root / "Sources" / "Dates.swift").write_text("getattrlist(path, &attrs, ...)\n")
            (root / "go.sum").write_text("example.com/m v1.0.0 h1:x\n")
            pins = {"Sources/Dates.swift": sha(root / "Sources" / "Dates.swift"), "go.sum": sha(root / "go.sum")}
            for symbol in ["_getattrlist", "_fgetattrlist", "_getattrlistat"]:
                plain = symbol[1:]
                only_dates = {plain: {"categories": [timestamp], "sources": pins}}
                with self.subTest(symbol=symbol):
                    self.assertEqual(check.needed([symbol], only_dates, root), {timestamp: [plain]})
                    self.assertEqual(check.problems([symbol], manifest(timestamp), review=only_dates, root=root), [])
                    self.assertEqual(check.problems([symbol], manifest(disk), review=only_dates, root=root),
                                     [f"links {plain} but doesn't declare {timestamp}"])
                    both = {plain: {"categories": [disk, timestamp], "sources": pins}}
                    self.assertEqual(check.problems([symbol], manifest(timestamp), review=both, root=root),
                                     [f"links {plain} but doesn't declare {disk}"])
            # An approval for one symbol says nothing about another.
            self.assertEqual(check.problems(["_fgetattrlist"], manifest(timestamp), root=root,
                                            review={"getattrlist": {"categories": [timestamp], "sources": pins}}),
                             [f"links fgetattrlist but doesn't declare {disk}"])

    def test_a_review_stops_holding_when_a_file_it_read_changes(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "go.sum").write_text("example.com/m v1.0.0 h1:x\n")
            review = {"getattrlist": {"categories": [timestamp], "sources": {"go.sum": sha(root / "go.sum")}}}
            self.assertEqual(check.problems(["_getattrlist"], manifest(timestamp), review=review, root=root), [])
            # A dependency upgrade can add a call that reads volume capacity.
            (root / "go.sum").write_text("example.com/m v1.1.0 h1:y\n")
            self.assertEqual(check.needed(["_getattrlist"], review, root), {disk: ["getattrlist"], timestamp: ["getattrlist"]})
            self.assertEqual(check.problems(["_getattrlist"], manifest(timestamp, disk), review=review, root=root),
                             ["links getattrlist, but go.sum changed since REVIEWED approved getattrlist: read its calls again"])

    def test_a_review_of_a_folder_stops_holding_when_a_file_is_added_to_it(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "Sources").mkdir()
            (root / "Sources" / "Dates.swift").write_text("getattrlist(path, &dates, ...)\n")
            review = {"getattrlist": {"categories": [timestamp], "sources": {"Sources": check.digest(root / "Sources", root)}}}
            ok = check.problems(["_getattrlist"], manifest(timestamp), review=review, root=root, inputs=("Sources",))
            self.assertEqual(ok, [])
            # Finder's files aren't inputs, so they leave the approval alone.
            (root / "Sources" / ".DS_Store").write_bytes(b"x")
            self.assertEqual(check.approval(review, "getattrlist", root, ("Sources",)), ({timestamp}, None))
            stale = ["links getattrlist, but Sources changed since REVIEWED approved getattrlist: read its calls again"]
            for change in ["a new file", "a removed file", "a renamed file", "a new file in a new folder",
                           "a new file in a folder named build", "a new hidden file"]:
                with self.subTest(change=change):
                    (root / "Sources" / "Dates.swift").write_text("getattrlist(path, &dates, ...)\n")
                    for extra in ["Disk.swift", "Moved.swift", "Volumes/Disk.swift", "build/Disk.swift", ".Disk.swift"]:
                        (root / "Sources" / extra).unlink(missing_ok=True)
                    if change == "a new file":
                        (root / "Sources" / "Disk.swift").write_text("getattrlist(path, &volume, ...)\n")
                    elif change == "a removed file":
                        (root / "Sources" / "Dates.swift").unlink()
                    elif change == "a renamed file":
                        (root / "Sources" / "Dates.swift").rename(root / "Sources" / "Moved.swift")
                    elif change == "a new file in a folder named build":
                        # XcodeGen compiles it, so it counts: only WireGuard/build is left out.
                        (root / "Sources" / "build").mkdir(exist_ok=True)
                        (root / "Sources" / "build" / "Disk.swift").write_text("getattrlist(path, &volume, ...)\n")
                    elif change == "a new hidden file":
                        (root / "Sources" / ".Disk.swift").write_text("getattrlist(path, &volume, ...)\n")
                    else:
                        (root / "Sources" / "Volumes").mkdir(exist_ok=True)
                        (root / "Sources" / "Volumes" / "Disk.swift").write_text("getattrlist(path, &volume, ...)\n")
                    self.assertEqual(check.needed(["_getattrlist"], review, root, ("Sources",)),
                                     {disk: ["getattrlist"], timestamp: ["getattrlist"]})
                    self.assertEqual(check.problems(["_getattrlist"], manifest(timestamp, disk), review=review, root=root,
                                                    inputs=("Sources",)), stale)

    def test_the_go_servers_build_output_isnt_an_input(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "WireGuard" / "build").mkdir(parents=True)
            (root / "WireGuard" / "server.go").write_text("package main\n")
            before = check.digest(root / "WireGuard", root)
            (root / "WireGuard" / "build" / "TetherWG.a").write_bytes(b"built")
            self.assertEqual(check.digest(root / "WireGuard", root), before)
            (root / "WireGuard" / "dns.go").write_text("package main\n")
            self.assertNotEqual(check.digest(root / "WireGuard", root), before)

    def test_a_review_has_to_pin_everything_the_bundle_is_built_from(self):
        timestamp = "NSPrivacyAccessedAPICategoryFileTimestamp"
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            for folder in ["Sources", "WireGuard"]:
                (root / folder).mkdir()
                (root / folder / "x").write_text(folder)
            pins = {"Sources": check.digest(root / "Sources", root)}
            review = {"getattrlist": {"categories": [timestamp], "sources": pins}}
            self.assertEqual(check.approval(review, "getattrlist", root, ("Sources", "WireGuard")), (None,
                             "REVIEWED's approval for getattrlist doesn't pin WireGuard, which the bundle is built from"))
            pins["WireGuard"] = check.digest(root / "WireGuard", root)
            self.assertEqual(check.approval(review, "getattrlist", root, ("Sources", "WireGuard")), ({timestamp}, None))

    def test_bundle_inputs_are_what_project_yml_builds_each_bundle_from(self):
        targets = {"Tether": "Tether.app", "TetherWidgets": "TetherWidgets.appex"}
        built, target, in_sources = {}, None, False
        for line in (ROOT / "project.yml").read_text().splitlines():
            if line.startswith("  ") and not line.startswith("   ") and line.strip().endswith(":"):
                target, in_sources = line.strip()[:-1], False
            elif line.startswith("    ") and not line.startswith("     "):
                in_sources = line.strip() == "sources:"
            elif in_sources and line.startswith("      - "):
                item = line.strip()[2:]
                built.setdefault(target, set()).add(item[len("path: "):] if item.startswith("path: ") else item)
            # The app links the Go server, built from WireGuard/ into this framework.
            if "framework: WireGuard/" in line:
                built.setdefault(target, set()).add("WireGuard")
        for name, bundle in targets.items():
            inputs = check.BUNDLE_INPUTS[bundle]
            with self.subTest(bundle=bundle):
                self.assertTrue(built.get(name), f"no sources for {name} in project.yml")
                for path in sorted(built[name]):
                    self.assertTrue(any(path == i or path.startswith(i + "/") for i in inputs),
                                    f"{bundle} is built from {path}, which BUNDLE_INPUTS leaves out")
                for path in inputs:
                    self.assertTrue((ROOT / path).exists(), path)
                # How it's built counts as much as its code: a new framework or flag can reach an API.
                for path in ["project.yml", "scripts/build-ipa.sh", ".github/actions/build-tools/action.yml"]:
                    self.assertIn(path, inputs)
        self.assertIn("scripts/build-wireguard.sh", check.BUNDLE_INPUTS["Tether.app"])
        self.assertEqual(set(check.BUNDLE_INPUTS), set(check.REVIEWED))

    def test_digest_prints_what_an_approval_pins(self):
        with mock.patch("sys.stdout", new_callable=io.StringIO) as out:
            self.assertEqual(check.main(["--digest", "WireGuard/go.sum", "Widgets"]), 0)
        self.assertEqual(out.getvalue().splitlines(), [
            f'"WireGuard/go.sum": "{sha(ROOT / "WireGuard" / "go.sum")}",',
            f'"Widgets": "{check.digest(ROOT / "Widgets")}",',
        ])
        with mock.patch("sys.stdout", new_callable=io.StringIO):
            self.assertEqual(check.main(["--digest"]), 2)

    def test_a_review_holds_only_for_the_toolchain_it_names(self):
        entry = {"categories": [], "sources": {"a": "b"}, "toolchain": BUILT}
        self.assertEqual(check.for_build({"getattrlist": entry}, BUILT), {"getattrlist": entry})
        cases = [
            ("no toolchain", {"categories": []}, BUILT,
             "REVIEWED's approval for getattrlist doesn't name its toolchain (go, sdk, xcode): see --toolchain"),
            ("not a dictionary", ["getattrlist"], BUILT,
             "REVIEWED's approval for getattrlist doesn't name its toolchain (go, sdk, xcode): see --toolchain"),
            ("a key missing", {"toolchain": {"go": "go1.27.5", "xcode": "17A100"}}, BUILT,
             "REVIEWED's approval for getattrlist doesn't name its toolchain (go, sdk, xcode): see --toolchain"),
            ("an empty value", {"toolchain": {**BUILT, "sdk": ""}}, BUILT,
             "REVIEWED's approval for getattrlist doesn't name its toolchain (go, sdk, xcode): see --toolchain"),
            ("a bundle that doesn't say", entry, {**BUILT, "xcode": None, "go": None},
             "the bundle's go, xcode can't be read, so REVIEWED's approval for getattrlist can't be checked"),
            ("another SDK", entry, {**BUILT, "sdk": "23B5"},
             "the toolchain changed since REVIEWED approved getattrlist (sdk 23A100 to 23B5): read its calls again"),
        ]
        for case, approved, built, why in cases:
            with self.subTest(case=case):
                review = check.for_build({"getattrlist": approved}, built)
                self.assertEqual(check.approval(review, "getattrlist"), (None, why))
                # It doesn't hold, so getattrlist needs both its categories again.
                self.assertEqual(sorted(check.needed(["_getattrlist"], review)), sorted(check.SHARED_CATEGORIES))
        self.assertEqual(check.for_build(None, BUILT), {})

    def test_toolchain_reads_the_bundle_and_go(self):
        with mock.patch.object(check, "go_version", return_value="go1.27.5"):
            self.assertEqual(check.toolchain({**BUILT_INFO, "CFBundleExecutable": "Probe"}), BUILT)
            self.assertEqual(check.toolchain({"DTXcodeBuild": 17, "DTSDKBuild": ""}), {"go": "go1.27.5", "sdk": None, "xcode": None})
        ran = subprocess.CompletedProcess([], 0, stdout="go1.27.5\n", stderr="")
        with mock.patch.object(check.subprocess, "run", return_value=ran) as run:
            self.assertEqual(check.go_version(), "go1.27.5")
        command, options = run.call_args.args[0], run.call_args.kwargs
        self.assertEqual(command, ["go", "-C", str(ROOT / "WireGuard"), "env", "GOVERSION"])
        self.assertEqual(options["env"]["GOWORK"], "off", "a go.work could pick another Go")
        for result in [subprocess.CompletedProcess([], 1, stdout="", stderr="no"), subprocess.CompletedProcess([], 0, stdout="\n", stderr="")]:
            with mock.patch.object(check.subprocess, "run", return_value=result):
                self.assertIsNone(check.go_version())
        with mock.patch.object(check.subprocess, "run", side_effect=FileNotFoundError("go")):
            self.assertIsNone(check.go_version())

    def test_go_ignores_workspaces_in_the_build(self):
        for script in ["scripts/build-wireguard.sh", "scripts/build-ipa.sh"]:
            with self.subTest(script=script):
                self.assertIn("\nexport GOWORK=off\n", (ROOT / script).read_text())

    def test_toolchain_prints_what_an_approval_names(self):
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.app"
            bundle.mkdir()
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe", **BUILT_INFO}))
            with mock.patch("sys.stdout", new_callable=io.StringIO) as out, mock.patch.object(check, "go_version", return_value=BUILT["go"]):
                self.assertEqual(check.main(["--toolchain", str(bundle)]), 0)
            self.assertEqual(out.getvalue(), '"toolchain": {"go": "go1.27.5", "sdk": "23A100", "xcode": "17A100"},\n')
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
            with mock.patch("sys.stdout", new_callable=io.StringIO) as out, mock.patch.object(check, "go_version", return_value=None):
                self.assertEqual(check.main(["--toolchain", str(bundle)]), 1)
            self.assertEqual(out.getvalue(), '"toolchain": {"go": null, "sdk": null, "xcode": null},\n')
        self.assertEqual(check.main(["--toolchain"]), 2)

    def test_user_defaults_count_by_their_own_selectors(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        for selector in ["@selector(boolForKey:)", "@selector(setInteger:forKey:)", "@selector(initWithSuiteName:)"]:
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

    def test_a_review_that_isnt_well_formed_doesnt_hold(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        boot = "NSPrivacyAccessedAPICategorySystemBootTime"
        with tempfile.TemporaryDirectory() as d:
            root = Path(d) / "repo"
            root.mkdir()
            (root / "a.c").write_text("x")
            (Path(d) / "outside.c").write_text("x")
            good = {"a.c": sha(root / "a.c")}
            categories = f"REVIEWED's categories for getattrlist aren't one or both of {disk} and {timestamp}"
            cases = [
                ("not a dictionary", [timestamp], "REVIEWED's approval for getattrlist isn't a dictionary"),
                ("no categories", {"categories": [], "sources": good}, categories),
                ("categories not a list", {"categories": timestamp, "sources": good}, categories),
                ("another category", {"categories": [timestamp, boot], "sources": good}, categories),
                ("a category twice", {"categories": [timestamp, timestamp], "sources": good}, categories),
                ("a nested list", {"categories": [[timestamp]], "sources": good}, categories),
                ("a nested dictionary", {"categories": [{timestamp: 1}], "sources": good}, categories),
                ("no files", {"categories": [timestamp], "sources": {}}, "REVIEWED's approval for getattrlist pins no files"),
                ("files not a dictionary", {"categories": [timestamp], "sources": ["a.c"]},
                 "REVIEWED's approval for getattrlist pins no files"),
                ("missing file", {"categories": [timestamp], "sources": {"b.c": "0" * 64}},
                 "REVIEWED's approval for getattrlist pins b.c, which isn't there"),
                ("outside the repo", {"categories": [timestamp], "sources": {"../outside.c": sha(Path(d) / "outside.c")}},
                 "REVIEWED's approval for getattrlist pins '../outside.c', which isn't a path in the repo"),
                ("absolute path", {"categories": [timestamp], "sources": {str(root / "a.c"): good["a.c"]}},
                 f"REVIEWED's approval for getattrlist pins {str(root / 'a.c')!r}, which isn't a path in the repo"),
                ("the repo itself", {"categories": [timestamp], "sources": {".": good["a.c"]}},
                 "REVIEWED's approval for getattrlist pins '.', which isn't a path in the repo"),
            ]
            for case, entry, why in cases:
                with self.subTest(case=case):
                    review = {"getattrlist": entry}
                    self.assertEqual(check.approval(review, "getattrlist", root), (None, why))
                    # It falls back to both categories, and fails until someone fixes it.
                    self.assertEqual(check.problems(["_getattrlist"], manifest(timestamp, disk), review=review, root=root),
                                     [f"links getattrlist, but {why}"])

    def test_a_selectors_review_names_its_category_or_none(self):
        timestamp, boot = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategorySystemBootTime"
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "a.swift").write_text("x")
            good = {"a.swift": sha(root / "a.swift")}
            why = f"REVIEWED's categories for @selector(fileModificationDate) aren't {timestamp} or none"
            for case, categories in [("another category", [boot]), ("not a list", None), ("twice", [timestamp, timestamp])]:
                with self.subTest(case=case):
                    review = {"@selector(fileModificationDate)": {"categories": categories, "sources": good}}
                    self.assertEqual(check.approval(review, "@selector(fileModificationDate)", root), (None, why))
            for categories in ([], [timestamp]):
                review = {"@selector(fileModificationDate)": {"categories": categories, "sources": good}}
                self.assertEqual(check.approval(review, "@selector(fileModificationDate)", root), (set(categories), None))
            # Only a shared symbol or a selector can have an approval: stat's category is plain.
            review = {"stat": {"categories": [], "sources": good}}
            self.assertEqual(check.approval(review, "stat", root)[1],
                             "REVIEWED can't approve stat: only " + ", ".join(sorted(check.REVIEWABLE)))

    def test_each_bundle_has_a_reviewed_entry_and_every_approval_holds(self):
        self.assertEqual(set(check.REVIEWED), {"Tether.app", "TetherWidgets.appex"})
        for bundle, review in check.REVIEWED.items():
            for symbol in review:
                with self.subTest(bundle=bundle, symbol=symbol):
                    self.assertIn(symbol, check.REVIEWABLE)
                    self.assertEqual(sorted(review[symbol]["toolchain"]), sorted(check.TOOLCHAIN))
                    self.assertEqual(check.approval(review, symbol)[1], None)

    def test_check_uses_the_bundles_review(self):
        timestamp = "NSPrivacyAccessedAPICategoryFileTimestamp"
        linked = subprocess.CompletedProcess([], 0, stdout="_getattrlist\n", stderr="")
        script = "scripts/check_privacy_manifest.py"
        review = {"getattrlist": {"categories": [timestamp], "sources": {script: sha(ROOT / script)}, "toolchain": BUILT}}
        with tempfile.TemporaryDirectory() as d:
            bundle = Path(d) / "Probe.app"
            bundle.mkdir()
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest(timestamp)))
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe", **BUILT_INFO}))
            (bundle / "Probe").write_bytes(macho({"__objc_methname": b"init\0"}))
            with mock.patch.object(check.subprocess, "run", return_value=linked), mock.patch("sys.stdout", new_callable=io.StringIO), \
                    mock.patch.object(check, "go_version", return_value=BUILT["go"]):
                self.assertEqual(check.check(bundle), ["Probe.app links getattrlist but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace"])
                with mock.patch.dict(check.REVIEWED, {"Probe.app": review}):
                    self.assertEqual(check.check(bundle), [])
                    # The bundle's inputs count: one the approval doesn't pin voids it.
                    with mock.patch.dict(check.BUNDLE_INPUTS, {"Probe.app": ("Widgets",)}):
                        self.assertEqual(check.check(bundle), [
                            "Probe.app links getattrlist, but REVIEWED's approval for getattrlist doesn't pin Widgets, "
                            "which the bundle is built from",
                            "Probe.app links getattrlist but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace",
                        ])
                    # So does the toolchain: an Xcode or a Go the review didn't cover voids it.
                    with mock.patch.object(check, "go_version", return_value="go1.28.0"):
                        self.assertEqual(check.check(bundle), [
                            "Probe.app links getattrlist, but the toolchain changed since REVIEWED approved getattrlist "
                            "(go go1.27.5 to go1.28.0): read its calls again",
                            "Probe.app links getattrlist but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace",
                        ])
                    (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe", **BUILT_INFO,
                                                                        "DTXcodeBuild": "17B200"}))
                    self.assertEqual(check.check(bundle)[0], "Probe.app links getattrlist, but the toolchain changed since "
                                     "REVIEWED approved getattrlist (xcode 17A100 to 17B200): read its calls again")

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
            "32-bit": b"\xce\xfa\xed\xfe" + good[4:],
            "load commands cut short": good[:32],
            "load command cut short": good[:40],
            "section past the end": good[:-4],
            "load command smaller than its header": good[:36] + struct.pack("<I", 4) + good[40:],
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

    def test_a_selector_counts_unless_a_review_says_its_the_bundles_own(self):
        timestamp = "NSPrivacyAccessedAPICategoryFileTimestamp"
        selector = "@selector(fileModificationDate)"
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "Note.swift").write_text("@objc var fileModificationDate = Date()\n")
            pins = {"Note.swift": sha(root / "Note.swift")}
            # No class of Apple's is linked, as when the call is on an object passed in: it still counts.
            self.assertEqual(check.needed([selector, "_write"], root=root), {timestamp: [selector]})
            own = {selector: {"categories": [], "sources": pins}}
            self.assertEqual(check.needed([selector], own, root), {})
            self.assertEqual(check.problems([selector], manifest(), review=own, root=root), [])
            apples = {selector: {"categories": [timestamp], "sources": pins}}
            self.assertEqual(check.needed([selector], apples, root), {timestamp: [selector]})
            # An approval for one selector says nothing about another.
            self.assertEqual(check.problems([selector, "@selector(systemUptime)"], manifest(timestamp), review=own, root=root),
                             ["links @selector(systemUptime) but doesn't declare NSPrivacyAccessedAPICategorySystemBootTime"])
            # A change to what it read, like a new call to UIDocument's, voids it.
            (root / "Note.swift").write_text("document.fileModificationDate\n")
            self.assertEqual(check.needed([selector], own, root), {timestamp: [selector]})
            self.assertEqual(check.problems([selector], manifest(), review=own, root=root), [
                f"links {selector}, but Note.swift changed since REVIEWED approved {selector}: read its calls again",
                f"links {selector} but doesn't declare {timestamp}",
            ])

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
            # Without ProcessInfo it still counts: the call can be on an object passed in. Only the
            # bundle's review can say it's the bundle's own method.
            linked.stdout = "_write\n"
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest()))
            script = "scripts/check_privacy_manifest.py"
            own = {"@selector(systemUptime)": {"categories": [], "sources": {script: sha(ROOT / script)}, "toolchain": BUILT}}
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe", **BUILT_INFO}))
            with mock.patch.object(check.subprocess, "run", return_value=linked), mock.patch("sys.stdout", new_callable=io.StringIO), \
                    mock.patch.object(check, "go_version", return_value=BUILT["go"]):
                self.assertEqual(check.check(bundle), [
                    "Probe.app links @selector(systemUptime) but doesn't declare NSPrivacyAccessedAPICategorySystemBootTime"])
                with mock.patch.dict(check.REVIEWED, {"Probe.app": own}):
                    self.assertEqual(check.check(bundle), [])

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

    def test_a_bundle_in_an_app_group_gives_the_app_group_reason_for_defaults(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        def with_reasons(*reasons):
            return {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": defaults, "NSPrivacyAccessedAPITypeReasons": list(reasons)}]}
        links = ["_OBJC_CLASS_$_NSUserDefaults"]
        missing = f"is in an app group and links UserDefaults but doesn't give 1C8F.1 for {defaults}"
        self.assertEqual(check.problems(links, with_reasons("CA92.1"), app_group=True), [missing])
        self.assertEqual(check.problems(links, with_reasons("CA92.1"), app_group=False), [])
        self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), app_group=True), [])
        self.assertEqual(check.problems(links, with_reasons("1C8F.1"), app_group=True), [])
        # A bundle that doesn't link UserDefaults has no defaults to share.
        self.assertEqual(check.problems(["_write"], {"NSPrivacyTracking": False}, app_group=True), [])

    def test_a_bundle_gives_the_reasons_its_calls_need(self):
        defaults = "NSPrivacyAccessedAPICategoryUserDefaults"
        def with_reasons(*reasons):
            return {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": defaults, "NSPrivacyAccessedAPITypeReasons": list(reasons)}]}
        links = ["_OBJC_CLASS_$_NSUserDefaults"]
        app = check.BUNDLE_REASONS["Tether.app"]
        # The app's own settings, in UserDefaults.standard, need CA92.1 beside the app group's 1C8F.1.
        self.assertEqual(check.problems(links, with_reasons("1C8F.1"), app_group=True, reasons=app),
                         [f"links {defaults} but doesn't give CA92.1, its reasons in BUNDLE_REASONS"])
        self.assertEqual(check.problems(links, with_reasons("CA92.1", "1C8F.1"), app_group=True, reasons=app), [])
        # A bundle that doesn't link UserDefaults owes no reason for it.
        self.assertEqual(check.problems(["_write"], {"NSPrivacyTracking": False}, reasons=app), [])
        self.assertNotIn("TetherWidgets.appex", check.BUNDLE_REASONS, "the widgets use only the app group's defaults")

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
        self.assertEqual(check.problems(["_getattrlist"], m, reasons=needs),
                         [f"links {timestamps} but doesn't give C617.1, its reasons in BUNDLE_REASONS"])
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
        result = self.run_check("NSPrivacyAccessedAPICategoryUserDefaults", bundle=bundle)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_it_finds_user_defaults_on_an_instance_passed_in(self):
        # Messaging an NSUserDefaults that a caller passed in needs the selector, not the class.
        (self.dir / "param.m").write_text(
            "#import <Foundation/Foundation.h>\n"
            "BOOL flag(NSUserDefaults *defaults) { return [defaults boolForKey:@\"k\"]; }\n"
            "int main(void) { return 0; }\n")
        subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation", "-o", str(self.bundle / "Probe"),
                        str(self.dir / "param.m")], check=True)
        self.assertNotIn("OBJC_CLASS_$_NSUserDefaults", map(check.name, check.undefined_symbols(self.bundle / "Probe")))
        self.assertIn("@selector(boolForKey:)", check.selectors(self.bundle / "Probe"))
        result = self.run_check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Probe.app links @selector(boolForKey:) but doesn't declare NSPrivacyAccessedAPICategoryUserDefaults", result.stderr)
        result = self.run_check("NSPrivacyAccessedAPICategoryUserDefaults")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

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

    def test_an_own_method_with_an_apple_selectors_name_needs_a_review(self):
        # The selector is in __objc_methname and the class is Tether's, not UIDocument, but the
        # selector alone can't show that, so it counts until the bundle's review says so.
        source = ("import Foundation\nfinal class Note: NSObject {\n    @objc dynamic var fileModificationDate = Date()\n}\n"
                  "print(Note().fileModificationDate)\n")
        bundle = self.swift_bundle(source, "Note")
        self.assertIn("@selector(fileModificationDate)", check.selectors(bundle / "Note"))
        result = self.run_check(bundle=bundle)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("Note.appex links @selector(fileModificationDate) but doesn't declare NSPrivacyAccessedAPICategoryFileTimestamp",
                      result.stderr)
        script = "scripts/check_privacy_manifest.py"
        own = {"@selector(fileModificationDate)": {"categories": [], "sources": {script: sha(ROOT / script)}, "toolchain": BUILT}}
        (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Note", **BUILT_INFO}))
        with mock.patch.dict(check.REVIEWED, {"Note.appex": own}), mock.patch("sys.stdout", new_callable=io.StringIO), \
                mock.patch.object(check, "go_version", return_value=BUILT["go"]):
            self.assertEqual(check.check(bundle), [])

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

    def test_app_group_needs_its_reason_in_a_swift_executable(self):
        bundle = self.swift_bundle()
        for reasons, ok in [(["CA92.1"], False), (["CA92.1", "1C8F.1"], True)]:
            (bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps({"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
                {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults", "NSPrivacyAccessedAPITypeReasons": reasons}]}))
            result = subprocess.run([sys.executable, str(Path(check.__file__)), "--app-group", str(bundle)], capture_output=True, text=True)
            with self.subTest(reasons=reasons):
                self.assertEqual(result.returncode, 0 if ok else 1, result.stdout + result.stderr)
                if not ok:
                    self.assertIn("Defaults.appex is in an app group and links UserDefaults but doesn't give 1C8F.1", result.stderr)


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
        self.assertEqual(check.problems(["_OBJC_CLASS_$_NSUserDefaults", "_stat", "_mach_absolute_time"], m, app_group=True,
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
        self.assertEqual(check.problems(["_OBJC_CLASS_$_NSUserDefaults"], m, app_group=True), [])
        types = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"]) for e in m["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(types, {"NSPrivacyAccessedAPICategoryUserDefaults": {"1C8F.1"}})


if __name__ == "__main__":
    unittest.main()
