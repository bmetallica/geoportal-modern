#!/usr/bin/env python3
"""
Quelltextkorrekturen für PHP 8.4, die sich nicht über die
Kompatibilitätsschicht (core/php8-compat.php) abfangen lassen.

Betroffen sind ausschließlich Konstrukte, an denen der PHP-Parser scheitert —
eine Datei mit Parse-Fehler wird nie ausgeführt, eine nachgereichte Funktion
hilft dort nicht.

Die Änderungen sind bewusst rein mechanisch und einzeln nachvollziehbar:

  (real)$x        -> (float)$x        (real)-Cast in PHP 8.0 entfernt
  $s{0}           -> $s[0]            geschweifte Offsets in PHP 8.0 entfernt
  function __autoload  -> spl_autoload_register()
  f(&$x)          -> f($x)            call-time pass-by-reference seit 5.4 verboten
  $HTTP_POST_VARS -> $_POST           in PHP 5.4 entfernt

Aufruf:
    scripts/php84-migrate.py app/mapbender            # Vorschau
    scripts/php84-migrate.py app/mapbender --apply    # schreiben
"""
import argparse
import re
import sys
from pathlib import Path

SUPERGLOBALS = {
    "HTTP_GET_VARS": "_GET",
    "HTTP_POST_VARS": "_POST",
    "HTTP_COOKIE_VARS": "_COOKIE",
    "HTTP_SERVER_VARS": "_SERVER",
    "HTTP_ENV_VARS": "_ENV",
    "HTTP_POST_FILES": "_FILES",
    "HTTP_SESSION_VARS": "_SESSION",
}

# $var{...} bzw. $var->prop{...} bzw. $var[i]{...}
CURLY_OFFSET = re.compile(
    r"(\$[A-Za-z_]\w*(?:(?:->\w+)|(?:\[[^\[\]]*\]))*)\{([^{}]+)\}"
)

# Nur an der Aufrufstelle verboten. Ausgenommen sind:
#   function f(&$x)   — Deklaration einer Referenzuebergabe (erlaubt)
#   use (&$x)         — Referenzbindung einer Closure (erlaubt)
#   array/list/isset/unset/empty — Sprachkonstrukte, keine Funktionsaufrufe
CALL_TIME_REF = re.compile(
    r"(?<!function )\b(?!function\b|fn\b|use\b|array\b|list\b|isset\b|unset\b|empty\b)"
    r"([A-Za-z_]\w*)\s*\(\s*&\s*(\$)"
)

# -----------------------------------------------------------------------------
# Zeichenketten und Kommentare sind tabu.
#
# In "@{$this->sType}$sArgs{$fmt->space()}{" steht kein Offset-Zugriff, sondern
# String-Interpolation — eine Ersetzung nach $sArgs[...] wuerde die Ausgabe
# zerstoeren. Deshalb werden alle Treffer verworfen, die innerhalb einer
# Zeichenkette, eines Kommentars oder eines Heredocs liegen.
# -----------------------------------------------------------------------------
_PROTECTED = re.compile(
    r"(?P<heredoc><<<'?(?P<label>[A-Za-z_]\w*)'?\r?\n.*?\r?\n\s*(?P=label)\b)"
    r"|(?P<block>/\*.*?\*/)"
    r"|(?P<line>//[^\n]*|\#[^\n]*)"
    r"|(?P<dq>\"(?:\\.|[^\"\\])*\")"
    r"|(?P<sq>'(?:\\.|[^'\\])*')",
    re.S,
)


def protected_ranges(text):
    """Zeichenbereiche, die nicht angefasst werden duerfen."""
    return [(m.start(), m.end()) for m in _PROTECTED.finditer(text)]


def _is_protected(pos, ranges):
    for start, end in ranges:
        if start <= pos < end:
            return True
        if start > pos:
            break
    return False


def sub_outside_strings(regex, replacement, text):
    """Wie re.sub, laesst aber Treffer in Zeichenketten und Kommentaren stehen."""
    ranges = protected_ranges(text)
    count = 0
    result = []
    last = 0
    for match in regex.finditer(text):
        if _is_protected(match.start(), ranges):
            continue
        result.append(text[last:match.start()])
        result.append(match.expand(replacement))
        last = match.end()
        count += 1
    result.append(text[last:])
    return "".join(result), count


_REAL_CAST = re.compile(r"\(\s*real\s*\)")


def fix_real_cast(text):
    return sub_outside_strings(_REAL_CAST, "(float)", text)


def fix_curly_offset(text):
    total = 0
    # Mehrfach anwenden, damit auch verschachtelte Faelle wie $a{$b{0}} erfasst werden.
    for _ in range(5):
        text, n = sub_outside_strings(CURLY_OFFSET, r"\1[\2]", text)
        total += n
        if n == 0:
            break
    return text, total


def fix_autoload(text):
    if not re.search(r"function\s+__autoload\s*\(", text):
        return text, 0
    # __autoload wurde in PHP 8.0 entfernt. Die Funktion bekommt einen eigenen
    # Namen und wird ueber spl_autoload_register() angemeldet — inhaltlich
    # dieselbe Wirkung.
    text = re.sub(
        r"function\s+__autoload\s*\(",
        "function mb_autoload_classes(",
        text,
        count=1,
    )
    marker = (
        "\n// __autoload() wurde in PHP 8.0 entfernt; die Funktion wird jetzt\n"
        "// ueber spl_autoload_register() angemeldet.\n"
        "spl_autoload_register('mb_autoload_classes');\n"
    )
    # Hinter die Funktionsdefinition setzen: ans Dateiende vor ein evtl. "?>".
    if re.search(r"\?>\s*$", text):
        text = re.sub(r"\?>\s*$", marker + "?>\n", text)
    else:
        text = text.rstrip() + "\n" + marker
    return text, 1


def fix_call_time_ref(text):
    return sub_outside_strings(CALL_TIME_REF, r"\1(\2", text)


def fix_superglobals(text):
    total = 0
    for old, new in SUPERGLOBALS.items():
        text, n = sub_outside_strings(re.compile(r"\$" + old + r"\b"), "$" + new, text)
        total += n
    return text, total


FIXERS = [
    ("real_cast", fix_real_cast),
    ("curly_offset", fix_curly_offset),
    ("autoload", fix_autoload),
    ("call_time_ref", fix_call_time_ref),
    ("superglobals", fix_superglobals),
]

# Mitgelieferte Fremdbibliotheken: Beispiel- und Testverzeichnisse werden von
# der Anwendung nie ausgefuehrt und bleiben unveraendert.
SKIP = re.compile(r"(/examples?/|/unit_testing/|/_demo/|/tests?/)")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("root")
    parser.add_argument("--apply", action="store_true", help="Änderungen schreiben")
    parser.add_argument("--include-vendor-demos", action="store_true")
    args = parser.parse_args()

    root = Path(args.root)
    totals = {name: 0 for name, _ in FIXERS}
    changed_files = []

    for path in sorted(root.rglob("*.php")):
        if not args.include_vendor_demos and SKIP.search("/" + str(path)):
            continue
        original = path.read_text(encoding="utf-8", errors="ignore")
        text = original
        per_file = {}
        for name, fixer in FIXERS:
            text, n = fixer(text)
            if n:
                per_file[name] = n
                totals[name] += n
        if text != original:
            changed_files.append((path, per_file))
            if args.apply:
                path.write_text(text, encoding="utf-8")

    verb = "geändert" if args.apply else "zu ändern"
    print(f"{len(changed_files)} Dateien {verb}\n")
    for path, per_file in changed_files:
        detail = ", ".join(f"{k}×{v}" for k, v in per_file.items())
        print(f"  {path.relative_to(root)}  ({detail})")
    print("\nSumme je Kategorie:")
    for name, count in totals.items():
        if count:
            print(f"  {name:<16} {count}")
    if not args.apply:
        print("\n(Vorschau — mit --apply werden die Änderungen geschrieben)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
