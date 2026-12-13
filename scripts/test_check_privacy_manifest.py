# Tests for check_privacy_manifest.py and the manifests themselves (#429). Run with
# `python3 scripts/test_check_privacy_manifest.py`, CI runs them too.
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import check_privacy_manifest as check

ROOT = Path(__file__).resolve().parent.parent


def manifest(*categories, tracking=False):
    return {
        "NSPrivacyTracking": tracking,
        "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": c, "NSPrivacyAccessedAPITypeReasons": [sorted(check.REASONS[c])[0]]}
            for c in categories
        ],
    }


class CheckTests(unittest.TestCase):
    def test_symbols_put_an_executable_in_their_categories(self):
        found = check.needed(["_mach_absolute_time", "_stat$INODE64", "_fstat", "_write", "_OBJC_CLASS_$_NSUserDefaults"])
        self.assertEqual(found, {
            "NSPrivacyAccessedAPICategorySystemBootTime": ["mach_absolute_time"],
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["fstat", "stat"],
            "NSPrivacyAccessedAPICategoryUserDefaults": ["OBJC_CLASS_$_NSUserDefaults"],
        })

    def test_getattrlist_needs_a_reviewed_category(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        for symbol in ["_getattrlist", "_fgetattrlist", "_getattrlistat"]:
            plain = symbol[1:]
            with self.subTest(symbol=symbol):
                self.assertEqual(check.needed([symbol]), {}, "it doesn't settle a category by itself")
                unreviewed = [f"links {plain}, which can be {disk} or {timestamp}: read its calls and say which in REVIEWED"]
                self.assertEqual(check.problems([symbol], manifest(timestamp, disk)), unreviewed,
                                 "declaring both doesn't stand in for reading the call")
                self.assertEqual(check.problems([symbol], manifest(timestamp), {}), unreviewed)
                self.assertEqual(check.problems([symbol], manifest(timestamp), {plain: [timestamp]}), [])
                self.assertEqual(check.problems([symbol], manifest(disk), {plain: [disk]}), [])
                self.assertEqual(check.problems([symbol], manifest(timestamp, disk), {plain: [timestamp, disk]}), [])

    def test_an_unrelated_declaration_doesnt_cover_a_reviewed_getattrlist(self):
        timestamp, disk = "NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"
        # stat's file timestamp declaration is there, but the call reads volume capacity.
        self.assertEqual(check.problems(["_stat", "_getattrlist"], manifest(timestamp), {"getattrlist": [disk]}),
                         [f"links getattrlist for {disk} but doesn't declare it"])
        self.assertEqual(check.problems(["_getattrlist"], manifest(timestamp, disk), {"getattrlist": [timestamp, disk]}), [])

    def test_a_reviewed_category_must_be_one_of_the_symbols(self):
        boot = "NSPrivacyAccessedAPICategorySystemBootTime"
        self.assertEqual(check.problems(["_getattrlist"], manifest(boot), {"getattrlist": [boot]}),
                         [f"has {boot} for getattrlist in REVIEWED, which isn't one of its categories"])

    def test_each_bundle_has_a_reviewed_entry(self):
        self.assertEqual(set(check.REVIEWED), {"Tether.app", "TetherWidgets.appex"})
        for bundle, symbols in check.REVIEWED.items():
            for symbol, categories in symbols.items():
                with self.subTest(bundle=bundle, symbol=symbol):
                    self.assertIn(symbol, check.SHARED)
                    self.assertTrue(set(categories) <= set(check.SHARED[symbol]))

    def test_getattrlistbulk_is_only_a_file_timestamp_api(self):
        self.assertEqual(check.needed(["_getattrlistbulk"]), {"NSPrivacyAccessedAPICategoryFileTimestamp": ["getattrlistbulk"]})

    def test_codes_only_for_third_party_sdks_or_health_research_apps_dont_count(self):
        for category, code in [("NSPrivacyAccessedAPICategoryFileTimestamp", "0A2A.1"),
                               ("NSPrivacyAccessedAPICategoryUserDefaults", "C56D.1"),
                               ("NSPrivacyAccessedAPICategoryDiskSpace", "B728.1")]:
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

    def test_api_types_must_be_a_list(self):
        for types in [None, {}, True, "NSPrivacyAccessedAPICategoryDiskSpace"]:
            m = {"NSPrivacyTracking": False}
            if types is not None:
                m["NSPrivacyAccessedAPITypes"] = types
            with self.subTest(types=types):
                self.assertEqual(check.problems([], m), ["NSPrivacyAccessedAPITypes isn't a list"])
                self.assertEqual(check.problems(["_statfs"], m), [
                    "NSPrivacyAccessedAPITypes isn't a list",
                    "links statfs but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace",
                ])
        self.assertEqual(check.problems([], {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": []}), [])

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


@unittest.skipUnless(shutil.which("xcrun") or os.environ.get("CI"), "needs Xcode's command line tools")
class BinaryTests(unittest.TestCase):
    """The command on a bundle with a real executable, so a change in what nm prints can't make the
    check pass without finding anything. On a Mac, and always in CI, which runs these on macOS."""

    SOURCE = """
    #include <stdint.h>
    #include <sys/stat.h>
    uint64_t mach_absolute_time(void);
    int main(int argc, char **argv) {
        struct stat st;
        return stat(argv[0], &st) + (int)(mach_absolute_time() & 1);
    }
    """

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        self.bundle = self.dir / "Probe.app"
        self.bundle.mkdir()
        (self.dir / "probe.c").write_text(self.SOURCE)
        subprocess.run(["xcrun", "clang", "-o", str(self.bundle / "Probe"), str(self.dir / "probe.c")], check=True)
        (self.bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))

    def run_check(self, *categories):
        (self.bundle / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(manifest(*categories)))
        return subprocess.run([sys.executable, str(Path(check.__file__)), str(self.bundle)], capture_output=True, text=True)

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

    def test_the_widgets_declare_the_app_groups_user_defaults(self):
        m = self.load("Widgets/PrivacyInfo.xcprivacy")
        self.assertIs(m["NSPrivacyTracking"], False)
        self.assertNotIn("NSPrivacyTrackingDomains", m, "only for tracking, which is off")
        self.assertEqual(m["NSPrivacyCollectedDataTypes"], [])
        self.assertEqual(check.problems([], m), [])
        types = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"]) for e in m["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(types, {"NSPrivacyAccessedAPICategoryUserDefaults": {"1C8F.1"}})


if __name__ == "__main__":
    unittest.main()
