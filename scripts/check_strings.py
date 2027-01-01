#!/usr/bin/env python3
"""Fails on text in Sources/ and Widgets/ that a translation would never see.

A string literal that reads like words must be one of:
- looked up with String(localized:, bundle:) (the bundle is required: without it a test can't swap the
  translation, and `swift test` looks in the wrong bundle);
- where SwiftUI or App Intents take a key by themselves (Text, Button, alerts, intent titles, ...), and
  then in the catalog, which catches `Text(flag ? "Words" : name)`, taken as a plain String;
- where it's never shown: logs, identifiers, keys, image names;
- listed in check_strings_allow.txt with the reason.

It reads tokens, not types, so it can't tell a shown String from a stored one: the allow list is where
that's said. "Reads like words" is a guess too: a lone lowercase word ("today") gets past it, so a
review still has to look.

With --built, after a build of the app, it also compares what the compiler says is looked up with the
catalogs: a string they miss, or one they keep that nothing uses any more.

Usage: check_strings.py [--built <derived data>] [root]
"""
import json
import re
import sys
from pathlib import Path

CATALOG = "Sources/Localizable.xcstrings"
PHRASES = "Sources/AppShortcuts.xcstrings"
ALLOW = "scripts/check_strings_allow.txt"
# Not looked at: what a build for a test or a demo shows, and the config page, which has its own words.
SKIPPED = {"DemoMode.swift", "Fakes.swift", "ConfigPage.swift", "ConfigPageHandler.swift", "ConfigPageServer.swift"}
# Pages that are mostly markup and script: only their String(localized:) calls are looked at.
PAGES = {"ConnectionCheckPage.swift"}

# SwiftUI and App Intents calls whose first argument, a literal, is a key.
KEY_CALLS = {
    "Text", "Button", "Label", "alert", "confirmationDialog", "Toggle", "Picker", "Section", "LabeledContent", "NavigationLink", "Menu", "TextField",
    "SecureField", "ShareLink", "SharePreview", "DisclosureGroup", "ControlWidgetToggle", "Link", "ProgressView",
    ".alert", ".confirmationDialog", ".accessibilityLabel", ".accessibilityHint", ".accessibilityValue",
    ".navigationTitle", ".configurationDisplayName", ".description", ".displayName", ".accessibilityAction",
    "IntentDescription", "Summary", "LocalizedStringResource",
}
# Argument labels that take a key wherever they are.
KEY_LABELS = {"shortTitle", "named"}
# Calls and labels whose strings are never shown.
QUIET_CALLS = {
    "log", "append", "Self.append", "Model.append", "print", "fatalError", "precondition", "preconditionFailure",
    "assert", "assertionFailure", ".accessibilityIdentifier", "URL", "Image", "UserDefaults", "NSLog",
    ".value",  # a chart axis's name in code; its spoken title is given apart
    "Preview",
}
QUIET_LABELS = {"systemImage", "systemName", "forKey", "key", "id", "identifier", "suiteName", "forResource",
                "withExtension", "named_image", "kind", "label_id", "separator", "format", "verbatim", "subsystem",
                "category", "pattern", "options", "forHTTPHeaderField", "comment", "defaultValue"}

TOKEN = re.compile(r'''
    (?P<line>//[^\n]*)
  | (?P<block>/\*.*?\*/)
  | (?P<raw>\#+"(?:.|\n)*?"\#+)
  | (?P<regex>\#/.*?/\#)
  | (?P<string>""")
  | (?P<quote>")
  | (?P<word>[A-Za-z_]\w*)
  | (?P<other>\S)
''', re.VERBOSE | re.DOTALL)


def literals(source):
    """Yields (line, text, open_calls) for each string literal; interpolations show as {}.

    `open_calls` is the stack of brackets around it: [callee, label, argument number] each."""
    stack = []
    words = []  # the tokens since the last bracket or comma, for the callee and the label
    i, line = 0, 1

    def read_string(start, quote):
        """The literal's text from `start` to the closing quote, with its interpolations read as code."""
        text, j = [], start
        while j < len(source):
            if source.startswith(quote, j):
                return "".join(text), j + len(quote)
            if source[j] == "\\" and j + 1 < len(source):
                if source[j + 1] == "(":
                    depth, j = 1, j + 2
                    while j < len(source) and depth:
                        if source[j] == '"':
                            inner, end = read_string(j + 1, '"')
                            found.append((source.count("\n", 0, j) + 1, inner, [list(f) for f in stack]))
                            j = end
                            continue
                        depth += {"(": 1, ")": -1}.get(source[j], 0)
                        j += 1
                    text.append("{}")
                    continue
                text.append(source[j:j + 2])
                j += 2
                continue
            text.append(source[j])
            j += 1
        return "".join(text), j

    found = []
    while i < len(source):
        match = TOKEN.search(source, i)
        if not match:
            break
        line += source.count("\n", i, match.start())
        kind, token = match.lastgroup, match.group()
        end = match.end()
        if kind in ("string", "quote"):
            text, end = read_string(match.end(), token)
            typed = words[-1:] == ["="] and words[-2:-1] in (["LocalizedStringResource"], ["TypeDisplayRepresentation"])
            cases = stack and stack[-1][0] == "DisplayCases"  # `.case: "Name"`, not a ternary
            mixed = "mixed" if not cases and beside_a_string(words, source[end:]) else ""
            found.append((line, text, [list(f) for f in stack] + [["", "title" if typed else label_of(words), -1, mixed]]))
            words.append('""')
        elif kind == "other" and token in "([{":
            callee = callee_of(words) if token == "(" else ""
            # A bare `[` or `{` passes on the argument it is, so a list of phrases is its call's.
            if token == "[" and words[-1:] == ["="] and any("DisplayRepresentation" in w for w in words):
                stack.append(["DisplayCases", "", 0, "["])  # an AppEnum's names, each a key
            elif token != "(" and stack:
                stack.append([stack[-1][0], label_of(words) or stack[-1][1], stack[-1][2], token])
            else:
                stack.append([callee, label_of(words) if token != "(" else "", 0, token])
            words = []
        elif kind == "other" and token in ")]}":
            if stack:
                stack.pop()
            words.append(token)
        elif kind == "other" and token == ",":
            if stack and stack[-1][3] == "(":  # in a list, the next item is the same argument
                stack[-1][2] += 1
                stack[-1][1] = ""
            words = []
        elif kind == "other" and token == ":" and words and stack and len(words) == 1 and words[0] != ")":
            stack[-1][1] = words[0]
            words.append(":")
        elif kind in ("word", "other"):
            words.append(token)
        line += source.count("\n", match.start(), end)
        i = end
    return found


def beside_a_string(words, after):
    """Whether a literal that follows `words` shares its argument with a String: a ternary's other
    branch or a `??` that isn't a literal. Swift then picks the String initializer, and nothing is
    looked up."""
    if words[-2:] == ["?", "?"]:
        return True
    if words[-1:] == ["?"]:
        other = re.match(r'\s*:\s*', after)
        # A literal, or another ternary that starts with one.
        return bool(other) and not re.match(r'(?:[^"(){},?]*\?\s*)?"', after[other.end():])
    label = len(words) == 2 and re.fullmatch(r"[A-Za-z_]\w*", words[0])
    return words[-1:] == [":"] and len(words) > 1 and not label and words[-2] != '""'


def callee_of(words):
    if not words or not re.fullmatch(r"[A-Za-z_]\w*", words[-1]):
        return ""
    name = words[-1]
    if len(words) >= 2 and words[-2] == ".":
        owner = words[-3] if len(words) >= 3 and re.fullmatch(r"[A-Za-z_]\w*", words[-3]) else ""
        if name == "append" and owner in ("Self", "Model"):
            return f"{owner}.{name}"
        if name in ("append",):
            return "list.append"
        return "." + name
    return name


def label_of(words):
    """The argument's label, only at its start: a ternary's colon isn't one."""
    return words[0] if len(words) == 2 and words[1] == ":" and re.fullmatch(r"[A-Za-z_]\w*", words[0]) else ""


def is_prose(text):
    words = text.replace("{}", " ")
    if re.search(r"[A-Za-z]{2,}[,.;:]?\s+[a-z]{2,}|[A-Z][a-z]+\s+[A-Za-z]", words):
        return True
    if re.search(r"\{\}\s+[a-z]{2,}(?![\w./:=-])|(?<![\w./:=-])[A-Za-z]{2,}\s+\{\}", text):  # "{} connected", "on {}"
        return True
    return re.fullmatch(r"\s*[A-Z][a-z’']+[.!?…]?\s*", words) is not None


def key_pattern(text):
    """A literal as the catalog's keys may write it: each interpolation a format specifier."""
    text = text.replace('\\"', '"').replace("\\n", "\n").replace("\\'", "'")
    text = re.sub(r"\\u\{([0-9A-Fa-f]+)\}", lambda m: chr(int(m.group(1), 16)), text)
    parts = [re.escape(part.replace("%", "%%") if "{}" in text else part) for part in text.split("{}")]
    return re.compile(r"(?:%(?:\d+\$)?(?:@|lld|llu|lf|d)|\$\{\w+\})".join(parts))


def problems(path, source, keys, phrases, allowed):
    page = path.rsplit("/", 1)[-1] in PAGES
    for line, text, calls in literals(source):
        if not is_prose(text):
            continue
        own_label = calls[-1][1]
        frames = [f[:3] for f in calls[:-1]]
        callee, label, argument = frames[-1] if frames else ["", "", 0]
        label = own_label or label
        if callee == "String" and frames and label in ("localized", "defaultValue", "comment"):
            if label == "localized" and not any(key_pattern(text).fullmatch(k) for k in keys):
                yield line, text, "isn't in the catalog"
            continue
        if page:
            continue
        if any(c in QUIET_CALLS for c, _, _ in frames) or label in QUIET_LABELS:
            continue
        if (path, text) in allowed:
            allowed[(path, text)] = True
            continue
        if label == "phrases" and callee == "AppShortcut":
            if text.replace("{}", "${applicationName}") not in phrases:
                yield line, text, "isn't in " + PHRASES
            continue
        in_key_place = label in KEY_LABELS or callee == "DisplayCases" \
            or label == "title" and callee in ("", "Parameter", "Property", "DisplayRepresentation") \
            or any(c in KEY_CALLS and a == 0 for c, _, a in frames) and label in ("", "title", "name", "key")
        if in_key_place:
            if not any(key_pattern(text).fullmatch(k) for k in keys):
                yield line, text, "looks localized but isn't in the catalog (a String branch beside it?)"
            elif calls[-1][3] == "mixed":
                yield line, text, "has a String beside it, so it isn't looked up: use String(localized:bundle:)"
            continue
        yield line, text, "is never looked up: use String(localized:bundle:), or list it in " + ALLOW


def missing_bundles(source):
    """The lines with a String(localized:) that names no bundle."""
    for match in re.finditer(r"String\(localized:", source):
        depth, j = 1, match.start() + len("String(")
        while j < len(source) and depth:
            depth += {"(": 1, ")": -1}.get(source[j], 0)
            j += 1
        if "bundle:" not in source[match.start():j]:
            yield source.count("\n", 0, match.start()) + 1


def read_allowed(root):
    allowed = {}
    allow = root / ALLOW
    if allow.exists():
        for line in allow.read_text().splitlines():
            if line and not line.startswith("#"):
                path, text = line.split("\t")[:2]
                allowed[(path, json.loads(text))] = False
    return allowed


def stale_or_missing(root, built):
    """Failures for the catalogs against the .stringsdata files of a build."""
    used = {}
    for file in Path(built).rglob("*.stringsdata"):
        for table, entries in json.loads(file.read_text()).get("tables", {}).items():
            used.setdefault(table, set()).update(entry["key"] for entry in entries)
    if not used.get("Localizable"):
        return [f"{built}: no extracted strings, build with SWIFT_EMIT_LOC_STRINGS=YES"]
    failures = []
    for table in ("Localizable", "AppShortcuts"):
        catalog = set(json.loads((root / f"Sources/{table}.xcstrings").read_text())["strings"])
        found = used.get(table, set())
        failures += [f"Sources/{table}.xcstrings: misses {json.dumps(key, ensure_ascii=False)}" for key in sorted(found - catalog)]
        failures += [f"Sources/{table}.xcstrings: nothing uses {json.dumps(key, ensure_ascii=False)}" for key in sorted(catalog - found)]
    return failures


def info_plist_drift(root):
    """InfoPlist.xcstrings' English is what the built app shows, so it has to be what project.yml says."""
    catalog, project = root / "Sources/InfoPlist.xcstrings", root / "project.yml"
    if not catalog.exists() or not project.exists():
        return []
    spec = project.read_text()
    return [f"Sources/InfoPlist.xcstrings: project.yml doesn't say {json.dumps(value, ensure_ascii=False)} ({key})"
            for key, entry in json.loads(catalog.read_text())["strings"].items()
            for value in [entry["localizations"]["en"]["stringUnit"]["value"]] if f": {value}\n" not in spec]


def check(root):
    keys = list(json.loads((root / CATALOG).read_text())["strings"])
    phrases = set()
    for key, entry in json.loads((root / PHRASES).read_text())["strings"].items():
        phrases.add(key)
        phrases.update(entry.get("localizations", {}).get("en", {}).get("stringSet", {}).get("values", []))
    allowed = read_allowed(root)
    failures = []
    for folder in ("Sources", "Widgets"):
        for file in sorted((root / folder).glob("*.swift")):
            if file.name in SKIPPED:
                continue
            path, source = f"{folder}/{file.name}", file.read_text()
            failures += [f"{path}:{line}: {json.dumps(text, ensure_ascii=False)} {why}" for line, text, why in problems(path, source, keys, phrases, allowed)]
            failures += [f"{path}:{line}: String(localized:) without bundle:" for line in missing_bundles(source)]
    failures += [f"{ALLOW}: {path} has no {json.dumps(text, ensure_ascii=False)} any more" for (path, text), used in allowed.items() if not used]
    return failures + info_plist_drift(root)


if __name__ == "__main__":
    args = sys.argv[1:]
    built = None
    if args[:1] == ["--built"]:
        built, args = args[1], args[2:]
    root = Path(args[0] if args else Path(__file__).resolve().parent.parent)
    found = check(root) + (stale_or_missing(root, built) if built else [])
    print("\n".join(found))
    sys.exit(1 if found else 0)
