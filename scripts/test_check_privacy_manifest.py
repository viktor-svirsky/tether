# Tests for check_privacy_manifest.py and the manifests themselves (#429). Run with
# `python3 scripts/test_check_privacy_manifest.py`, CI runs them too.
import plistlib
import unittest
from pathlib import Path

import check_privacy_manifest as check

ROOT = Path(__file__).resolve().parent.parent


def manifest(*categories, tracking=False):
    return {
        "NSPrivacyTracking": tracking,
        "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": c, "NSPrivacyAccessedAPITypeReasons": ["X.1"]} for c in categories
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

    def test_getattrlist_is_in_two_categories(self):
        self.assertEqual(set(check.needed(["_getattrlist"])),
                         {"NSPrivacyAccessedAPICategoryFileTimestamp", "NSPrivacyAccessedAPICategoryDiskSpace"})

    def test_a_category_linked_but_not_declared_is_a_problem(self):
        self.assertEqual(check.problems(["_statfs"], manifest()),
                         ["links statfs but doesn't declare NSPrivacyAccessedAPICategoryDiskSpace"])
        self.assertEqual(check.problems(["_statfs"], manifest("NSPrivacyAccessedAPICategoryDiskSpace")), [])

    def test_a_category_without_a_reason_doesnt_count(self):
        m = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategorySystemBootTime", "NSPrivacyAccessedAPITypeReasons": []}]}
        self.assertEqual(len(check.problems(["_mach_absolute_time"], m)), 1)

    def test_tracking_must_be_false(self):
        self.assertEqual(check.problems([], manifest(tracking=True)), ["NSPrivacyTracking isn't false"])

    def test_other_symbols_need_nothing(self):
        self.assertEqual(check.needed(["_write", "_socket", "_OBJC_CLASS_$_NSFileManager"]), {})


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
        self.assertEqual(m["NSPrivacyTrackingDomains"], [])
        self.assertEqual(m["NSPrivacyCollectedDataTypes"], [])
        types = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"]) for e in m["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(types, self.REASONS)

    def test_the_widgets_declare_the_app_groups_user_defaults(self):
        m = self.load("Widgets/PrivacyInfo.xcprivacy")
        self.assertIs(m["NSPrivacyTracking"], False)
        self.assertEqual(m["NSPrivacyCollectedDataTypes"], [])
        types = {e["NSPrivacyAccessedAPIType"]: set(e["NSPrivacyAccessedAPITypeReasons"]) for e in m["NSPrivacyAccessedAPITypes"]}
        self.assertEqual(types, {"NSPrivacyAccessedAPICategoryUserDefaults": {"1C8F.1"}})


if __name__ == "__main__":
    unittest.main()
