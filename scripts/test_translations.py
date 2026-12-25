#!/usr/bin/env python3
"""Tests for translations.py."""
import unittest

import translations as t


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def plural(**forms):
    return {"variations": {"plural": {k: unit(v) for k, v in forms.items()}}}


CATALOG = {"sourceLanguage": "en", "version": "1.0", "strings": {
    "Stop": {},
    "Tether": {"shouldTranslate": False},
    "%@ at %@": {},
    "%lld pings": {"localizations": {"en": plural(one="%lld ping", other="%lld pings")}},
    "%@ lost %lld": {"localizations": {"en": dict(unit("%1$@ lost %#@pings@"), substitutions={
        "pings": {"argNum": 2, "formatSpecifier": "lld", "variations": plural(one="%arg ping", other="%arg pings")["variations"]}})}},
    "Stop ${applicationName}": {"localizations": {"en": {"stringSet": {"state": "new", "values": ["Stop ${applicationName}"]}}}},
}}

RUSSIAN = {
    "Stop": "Стоп",
    "%@ at %@": "%2$@: %1$@",
    "%lld pings": {"plural": {"one": "%lld пинг", "few": "%lld пинга", "many": "%lld пингов", "other": "%lld пинга"}},
    "%@ lost %lld": {"value": "%1$@: %#@pings@", "substitutions": {
        "pings": {"one": "%arg пинг", "few": "%arg пинга", "many": "%arg пингов", "other": "%arg пинга"}}},
    "Stop ${applicationName}": {"set": ["Останови ${applicationName}", "${applicationName}, стоп"]},
}


class Translations(unittest.TestCase):
    def problems(self, **changes):
        return t.problems(CATALOG, "ru", dict(RUSSIAN, **changes))

    def test_a_complete_translation_is_accepted(self):
        self.assertEqual(self.problems(), [])

    def test_export_lists_what_needs_translating(self):
        exported = t.export(CATALOG)
        self.assertNotIn("Tether", exported)
        self.assertEqual(exported["Stop"], "Stop")
        self.assertEqual(exported["%lld pings"], {"plural": {"one": "%lld ping", "other": "%lld pings"}})
        self.assertEqual(exported["Stop ${applicationName}"], {"set": ["Stop ${applicationName}"]})

    def test_a_missing_text_is_reported(self):
        russian = dict(RUSSIAN)
        del russian["Stop"]
        self.assertIn("missing", " ".join(t.problems(CATALOG, "ru", russian)))

    def test_a_missing_plural_form_is_reported(self):
        self.assertIn("few", " ".join(self.problems(**{"%lld pings": {"plural": {"one": "%lld", "many": "%lld", "other": "%lld"}}})))

    def test_an_added_conversion_of_any_kind_is_reported(self):
        for added in ["%2$s", "%f", "%.1f", "%i", "%x", "%c", "%5d", "%lf"]:
            self.assertTrue(self.problems(**{"%@ at %@": f"%1$@ {added} %2$@"}), added)

    def test_a_percent_sign_in_words_is_not_a_placeholder(self):
        self.assertEqual(self.problems(Stop="100% стоп, 50 % de, %50"), [])

    def test_a_lost_or_changed_placeholder_is_reported(self):
        for bad in ["%1$@", "%1$@ %2$lld", "%@ %@"]:
            self.assertTrue(self.problems(**{"%@ at %@": bad}), bad)

    def test_the_number_may_be_left_out_only_where_the_form_says_which(self):
        forms = {"zero": "لا", "one": "واحد", "two": "اثنان", "few": "%lld", "many": "%lld", "other": "%lld"}
        self.assertEqual(t.check_form("%lld pings", t.export(CATALOG)["%lld pings"], {"plural": forms}, "ar"), [])
        self.assertTrue(t.check_form("%lld pings", t.export(CATALOG)["%lld pings"], {"plural": dict(forms, other="x")}, "ar"))

    def test_russian_keeps_the_number_in_one_which_also_covers_21(self):
        forms = {"one": "пинг", "few": "%lld пинга", "many": "%lld пингов", "other": "%lld пинга"}
        self.assertTrue(self.problems(**{"%lld pings": {"plural": forms}}))

    def test_a_lost_app_name_or_substitution_is_reported(self):
        self.assertTrue(self.problems(**{"Stop ${applicationName}": {"set": ["Стоп"]}}))
        self.assertTrue(self.problems(**{"%@ lost %lld": {"value": "%1$@", "substitutions": RUSSIAN["%@ lost %lld"]["substitutions"]}}))

    def test_a_lost_shortcut_parameter_is_reported(self):
        english = "Pause ${device} for ${length}"
        self.assertEqual(t.check_form(english, english, "${length}: ${device}", "de"), [])
        self.assertTrue(t.check_form(english, english, "${device}", "de"))

    def test_merging_writes_the_catalog_form_and_keeps_what_is_there(self):
        catalog = {"strings": {"Stop": {"localizations": {"ru": unit("Хватит")}}, "%lld pings": CATALOG["strings"]["%lld pings"]}}
        t.merge(catalog, "ru", {k: RUSSIAN[k] for k in ("Stop", "%lld pings")})
        self.assertEqual(catalog["strings"]["Stop"]["localizations"]["ru"], unit("Хватит"))
        self.assertEqual(catalog["strings"]["%lld pings"]["localizations"]["ru"]["variations"]["plural"]["few"], unit("%lld пинга"))
        self.assertEqual(t.missing(catalog, ["ru", "de"]), ["de: Stop", "de: %lld pings"])


if __name__ == "__main__":
    unittest.main()
