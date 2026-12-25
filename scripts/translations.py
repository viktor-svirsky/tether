#!/usr/bin/env python3
"""The catalogs' translations: hands out the English, takes a language back, and says what's missing.

A translation is {key: form}, where form is a string, {"plural": {category: string}},
{"value": string, "substitutions": {name: {category: string}}} or {"set": [phrase, ...]}.

Usage: translations.py export <catalog>
       translations.py merge <catalog> <language> <translation.json>
       translations.py check
"""
import json
import re
import sys
from pathlib import Path

CATALOGS = ["Sources/Localizable.xcstrings", "Sources/InfoPlist.xcstrings", "Sources/AppShortcuts.xcstrings"]
LANGUAGES = ["zh-Hans", "zh-Hant", "es", "hi", "ar", "bn", "pt-BR", "ru", "ja", "de", "fr", "ko", "id", "tr", "vi", "it", "pl", "uk"]
# CLDR's cardinal categories for whole numbers. es, fr, it and pt also have "many" (from a million),
# which falls back to "other" here.
PLURALS = {
    **{language: ["other"] for language in ["zh-Hans", "zh-Hant", "ja", "ko", "id", "vi"]},
    **{language: ["one", "other"] for language in ["es", "hi", "bn", "pt-BR", "de", "fr", "tr", "it"]},
    **{language: ["one", "few", "many", "other"] for language in ["ru", "pl", "uk"]},
    "ar": ["zero", "one", "two", "few", "many", "other"],
}
# The forms that stand for one exact number, so the text can say it in words. Russian's and Ukrainian's
# "one" also covers 21, and French's, Hindi's, Bengali's and Portuguese's also 0.
EXACT = {"ar": ["zero", "one", "two"], **{language: ["one"] for language in ["de", "es", "it", "tr", "pl"]}}
CATEGORIES = ["zero", "one", "two", "few", "many", "other"]
# Every printf conversion, so an added one is caught. No space flag: "50 % de" is words.
SPECIFIER = re.compile(r"%#@(\w+)@|%(?:(\d+)\$)?(arg|[-+#0']*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j|L)?[diouxXeEfFgGaAcCsSpn@%])|\$\{(\w+)\}")


def _unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def _plural_values(node):
    return {category: form["stringUnit"]["value"] for category, form in node["variations"]["plural"].items()}


def export(catalog):
    exported = {}
    for key, entry in catalog["strings"].items():
        if entry.get("shouldTranslate") is False:
            continue
        english = entry.get("localizations", {}).get("en")
        if english is None:
            exported[key] = key
        elif "substitutions" in english:
            exported[key] = {"value": english["stringUnit"]["value"],
                             "substitutions": {name: _plural_values(sub) for name, sub in english["substitutions"].items()}}
        elif "variations" in english:
            exported[key] = {"plural": _plural_values(english)}
        elif "stringSet" in english:
            exported[key] = {"set": english["stringSet"]["values"]}
        else:
            exported[key] = english["stringUnit"]["value"]
    return exported


def _specifiers(text):
    """The placeholders, each with its position: a translation may move them, not change them."""
    found, position = [], 0
    for match in SPECIFIER.finditer(text):
        substitution, number, kind, variable = match.groups()
        if match.group(0) in ("%%",):
            continue
        if kind is None:
            found.append(("", substitution or "${" + variable + "}"))
        elif kind == "arg":
            found.append(("", "arg"))
        else:
            position += 1
            found.append((number or str(position), kind))
    return sorted(found)


def _unnumbered(text):
    """True when two or more placeholders of a text don't say which argument each one is."""
    plain = [m for m in SPECIFIER.finditer(text) if m.group(3) not in (None, "%", "arg") and m.group(2) is None]
    return len(plain) > 1


def _same(key, english, translated, may_drop_number=False):
    if not isinstance(translated, str) or not translated.strip():
        return [f"{key}: empty"]
    wanted, got = _specifiers(english), _specifiers(translated)
    if wanted == got and not (_unnumbered(translated) and translated != english):
        return []
    if may_drop_number:
        left = list(wanted)
        for item in got:
            if item not in left:
                break
            left.remove(item)
        else:
            if all(kind in ("lld", "llu", "ld", "lu", "d", "u", "arg") for _, kind in left):
                return []
    return [f"{key}: placeholders of {translated!r} don't match {english!r} (number them, as %1$@)"]


def _plural(key, english, translated, language):
    missing = [c for c in PLURALS[language] if c not in translated]
    extra = [c for c in translated if c not in CATEGORIES]
    if missing or extra:
        return [f"{key}: plural forms missing {missing}, unknown {extra}"]
    wanted = english["other"]
    return [p for category, value in translated.items()
            for p in _same(key, wanted, value, may_drop_number=category in EXACT.get(language, []))]


def check_form(key, english, translated, language):
    if isinstance(english, str):
        return _same(key, english, translated)
    if not isinstance(translated, dict) or set(translated) != set(english):
        return [f"{key}: must have the shape of {english!r}"]
    if "plural" in english:
        return _plural(key, english["plural"], translated["plural"], language)
    if "set" in english:
        bad = [p for p in translated["set"] if p.count("${applicationName}") != 1]
        return [f"{key}: each phrase names ${{applicationName}} once: {bad}"] if bad or not translated["set"] else []
    if set(translated["substitutions"]) != set(english["substitutions"]):
        return [f"{key}: substitutions must be {sorted(english['substitutions'])}"]
    found = _same(key, english["value"], translated["value"])
    for name, forms in english["substitutions"].items():
        found += _plural(f"{key} ({name})", forms, translated["substitutions"][name], language)
    return found


def problems(catalog, language, translation):
    exported = export(catalog)
    found = [f"{key}: missing" for key in exported if key not in translation]
    found += [f"{key}: not a text of this catalog" for key in translation if key not in exported]
    for key, english in exported.items():
        if key in translation:
            found += check_form(key, english, translation[key], language)
    return found


def _localization(source, translated):
    if isinstance(translated, str):
        return _unit(translated)
    if "set" in translated:
        return {"stringSet": {"state": "translated", "values": translated["set"]}}
    if "plural" in translated:
        return {"variations": {"plural": {c: _unit(v) for c, v in translated["plural"].items()}}}
    substitutions = {
        name: {"argNum": sub["argNum"], "formatSpecifier": sub["formatSpecifier"],
               "variations": {"plural": {c: _unit(v) for c, v in translated["substitutions"][name].items()}}}
        for name, sub in source["substitutions"].items()}
    return dict(_unit(translated["value"]), substitutions=substitutions)


def merge(catalog, language, translation):
    """Adds the translation; a text that already has one in this language keeps it."""
    for key, translated in translation.items():
        localizations = catalog["strings"][key].setdefault("localizations", {})
        if language not in localizations:
            localizations[language] = _localization(localizations.get("en"), translated)


def missing(catalog, languages):
    return [f"{language}: {key}" for language in languages for key, entry in catalog["strings"].items()
            if entry.get("shouldTranslate") is not False and language not in entry.get("localizations", {})]


def write(path, catalog):
    path.write_text(json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True, separators=(",", " : ")) + "\n")


def main(argv):
    root = Path(__file__).resolve().parent.parent
    if argv[:1] == ["export"] and len(argv) == 2:
        json.dump(export(json.loads(Path(argv[1]).read_text())), sys.stdout, ensure_ascii=False, indent=1)
        return 0
    if argv[:1] == ["merge"] and len(argv) == 4:
        path, language = Path(argv[1]), argv[2]
        catalog, translation = json.loads(path.read_text()), json.loads(Path(argv[3]).read_text())
        found = problems(catalog, language, translation)
        if found:
            print("\n".join(found))
            return 1
        merge(catalog, language, translation)
        write(path, catalog)
        return 0
    if argv == ["check"]:
        found = []
        for name in CATALOGS:
            catalog = json.loads((root / name).read_text())
            found += missing(catalog, LANGUAGES)
            english = export(catalog)
            for language in LANGUAGES:
                for key, form in english.items():
                    entry = catalog["strings"][key].get("localizations", {}).get(language)
                    if entry is not None:
                        translated = export({"strings": {key: {"localizations": {"en": entry}}}})[key]
                        found += [f"{language}: {p}" for p in check_form(key, form, translated, language)]
        print("\n".join(found[:40]) + (f"\n... {len(found)} problems" if len(found) > 40 else ""))
        return 1 if found else 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
