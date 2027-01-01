# Tests for check_strings.py, and the check itself on this repo. Run with
# `python3 scripts/test_check_strings.py`, CI runs them too.
import json
import tempfile
import unittest
from pathlib import Path

import check_strings as check

ROOT = Path(__file__).resolve().parent.parent


def catalog(*keys):
    return json.dumps({"sourceLanguage": "en", "strings": {key: {} for key in keys}, "version": "1.0"})


class CheckStrings(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        for name in ("Sources", "Widgets", "scripts"):
            (self.root / name).mkdir()
        self.write(check.PHRASES, catalog("Start ${applicationName}"))

    def write(self, path, text):
        (self.root / path).write_text(text)

    def found(self, source, *keys, allow=""):
        self.write(check.CATALOG, catalog(*keys))
        self.write(check.ALLOW, allow)
        self.write("Sources/View.swift", source)
        return check.check(self.root)

    def test_words_nobody_looks_up_fail(self):
        for source in ['let title = "Data limit"', 'return "\\(count) connected"', 'row(title: "Turn it on")']:
            self.assertEqual(len(self.found(source)), 1, source)

    def test_a_pages_markup_is_left_alone_but_not_its_lookups(self):
        page = next(iter(check.PAGES))
        self.write(check.CATALOG, catalog("Data limit"))
        self.write(check.ALLOW, "")
        self.write("Sources/" + page, 'let a = "<p class=\\"note\\">Turn it on</p>"\nlet b = String(localized: "Data limit", bundle: words)')
        self.assertEqual(check.check(self.root), [])
        self.write("Sources/" + page, 'let b = String(localized: "Turn it on", bundle: words)\nlet c = String(localized: "Data limit")')
        found = check.check(self.root)
        self.assertEqual(len(found), 2, found)
        self.assertIn("isn't in the catalog", found[0])
        self.assertIn("without bundle:", found[1])

    def test_words_looked_up_in_the_catalog_pass(self):
        source = 'let title = String(localized: "\\(name) is paused", bundle: Copy.bundle)\nText("Data limit")\nText("Port \\(port) taken")'
        self.assertEqual(self.found(source, "%@ is paused", "Data limit", "Port %lld taken"), [])

    def test_a_lookup_needs_its_key_and_the_bundle(self):
        self.assertIn("isn't in the catalog", self.found('String(localized: "Data limit", bundle: Copy.bundle)')[0])
        self.assertIn("without bundle:", self.found('String(localized: "Data limit")', "Data limit")[0])

    def test_a_string_branch_beside_a_key_is_caught(self):
        found = self.found('Text(on ? "Turn it off" : name)')
        self.assertIn("looks localized but isn't in the catalog", found[0])

    def test_a_catalog_entry_doesnt_translate_a_string_expression(self):
        for source in ['Text(on ? "Turn it off" : name)', 'Text(on ? name : "Turn it off")', 'Text(on ? "Turn it off"\n    : name)',
                       'Text(on ? row.name() : "Turn it off")', 'Text(name ?? "Turn it off")', '.accessibilityLabel(on ? "Turn it off" : name)']:
            found = self.found(source, "Turn it off")
            self.assertEqual(len(found), 1, source)
            self.assertIn("String beside it", found[0])
        for source in ['Text(on ? "Turn it off" : "Turn it on")', 'Toggle(on ? "Turn it off" : "Turn it on", isOn: $on)',
                       'Text(!on ? "Turn it off" : a == nil ? "Turn it on" : "Turn it off")',
                       'let cases: [Kind: DisplayRepresentation] = [.off: "Turn it off", .on: "Turn it on"]']:
            self.assertEqual(self.found(source, "Turn it off", "Turn it on"), [], source)

    def test_logs_and_identifiers_are_left_alone(self):
        source = 'Self.append("The server stopped")\nimage.accessibilityIdentifier("Main screen")\nUserDefaults.standard.set(1, forKey: "Data limit")'
        self.assertEqual(self.found(source), [])

    def test_the_allow_list_is_per_file_and_may_not_go_stale(self):
        allow = 'Sources/View.swift\t"Control D"\ta product name\n'
        self.assertEqual(self.found('let name = "Control D"', allow=allow), [])
        self.assertIn("any more", self.found("let name = id", allow=allow)[0])
        self.assertEqual(len(self.found('let name = "Control D"', allow=allow.replace("View", "Other"))), 2)

    def test_every_spoken_phrase_is_in_its_catalog(self):
        source = 'AppShortcut(intent: A(), phrases: ["Start \\(.applicationName)", "Share with \\(.applicationName)"])'
        found = self.found(source)
        self.assertEqual(len(found), 1, found)
        self.assertIn('"Share with {}" isn\'t in ' + check.PHRASES, found[0])

    def test_a_build_shows_missing_and_unused_keys(self):
        self.write(check.CATALOG, catalog("Kept", "Unused"))
        (self.root / "dd").mkdir()
        self.write("dd/A.stringsdata", json.dumps({"tables": {
            "Localizable": [{"key": "Kept"}, {"key": "New"}], "AppShortcuts": [{"key": "Start ${applicationName}"}]}}))
        self.assertEqual(check.stale_or_missing(self.root, self.root / "dd"), [
            'Sources/Localizable.xcstrings: misses "New"', 'Sources/Localizable.xcstrings: nothing uses "Unused"'])

    def test_a_build_without_extracted_strings_is_not_a_pass(self):
        (self.root / "dd").mkdir()
        self.assertIn("no extracted strings", check.stale_or_missing(self.root, self.root / "dd")[0])

    def test_the_permission_question_matches_the_project(self):
        self.write("Sources/InfoPlist.xcstrings", json.dumps({"strings": {
            "NSLocalNetworkUsageDescription": {"localizations": {"en": {"stringUnit": {"value": "Devices connect."}}}}}}))
        self.write("project.yml", "  INFOPLIST_KEY_NSLocalNetworkUsageDescription: Devices connect.\n")
        self.assertEqual(check.info_plist_drift(self.root), [])
        self.write("project.yml", "  INFOPLIST_KEY_NSLocalNetworkUsageDescription: Devices join.\n")
        self.assertEqual(len(check.info_plist_drift(self.root)), 1)

    def test_this_repo(self):
        self.assertEqual(check.check(ROOT), [])


if __name__ == "__main__":
    unittest.main()
