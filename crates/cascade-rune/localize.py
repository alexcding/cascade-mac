#!/usr/bin/env python3
"""Write the Mac app's string catalog as one JSON file per language, holding only
the plain strings Rune's source uses. Usage: localize.py OUTPUT_FOLDER"""
import json
import pathlib
import re
import sys

here = pathlib.Path(__file__).resolve().parent
catalog = json.loads((here / "../../macos/Resources/Localizable.xcstrings").read_text())["strings"]
# Comments and quote characters come first, so that none of them opens a string.
TOKEN = re.compile(
    r"""//[^\n]*|/\*.*?\*/|b?r(?P<h>\#*)"(?P<raw>.*?)"(?P=h)|b?'(?:\\.[^']*|[^'\\])'|"(?P<text>(?:[^"\\]|\\.)*)\"""",
    re.S,
)


def strings(source):
    """Each string literal and whether it is what `tr` or `trf` is given."""
    for m in TOKEN.finditer(source):
        text = m["raw"]
        if m["text"] is not None:
            text = re.sub(r"\\\s*\n\s*", "", m["text"]).replace('\\"', '"').replace("\\n", "\n")
        if text is not None:
            before = source[max(0, m.start() - 80) : m.start()]
            yield text, re.search(r"\btrf?\(\s*$", before) is not None


# What the backend calls an automation's parts is shown in the window too.
sources = [*sorted((here / "src").rglob("*.rs")), here / "../cascade-backend/src/automation/catalog.rs"]
found = [s for p in sources for s in strings(p.read_text())]
used = {text for text, _ in found}
# The Mac's keys say what kind each value is; Rune writes them all `%@`.
def plain(s):
    return re.sub(r"%(\d+\$)?(?:lld|ld|d)", r"%\1@", s)


catalog = {plain(k): v for k, v in catalog.items()}
# A count the Mac inflects reads the same in every other language, for one or many.
for key, entry in list(catalog.items()):
    if one := re.fullmatch(r"\^\[%@ (\w+)\]\(inflect: true\)", key):
        catalog.setdefault(f"%@ {one[1]}s", entry)
# Phrases only Rune has, by language.
extra = here / "translations.json"
own = json.loads(extra.read_text()) if extra.exists() else {}
out = pathlib.Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
languages = {}
for english, entry in catalog.items():
    if english not in used:
        continue
    for language, value in entry.get("localizations", {}).items():
        unit = value.get("stringUnit", {})
        if language != "en" and unit.get("state") == "translated" and unit.get("value"):
            languages.setdefault(language, {})[english] = plain(unit["value"])
for language, phrases in own.items():
    words = languages.setdefault(language, {})
    for english, text in phrases.items():
        if english in used:
            words.setdefault(english, text)
for language, words in languages.items():
    (out / f"{language}.json").write_text(json.dumps(words, ensure_ascii=False, sort_keys=True))
wrapped = {text for text, marked in found if marked}
known = sum(s in catalog or all(s in o for o in own.values()) and bool(own) for s in wrapped)
print(f"{len(languages)} languages. {known} of {len(wrapped)} marked strings have a translation.")
if "--missing" in sys.argv:
    print("\n".join(sorted(s for s in wrapped if s not in catalog and not (own and all(s in o for o in own.values())))))
