#!/usr/bin/env python3
"""
Sucht Variablen, denen eine Eigenschaft zugewiesen wird, ohne dass sie je
angelegt wurden.

    $result->success = true;        // $result kommt nirgends her

Bis PHP 7 legte PHP dabei stillschweigend ein ``stdClass`` an (Warnung
"Creating default object from empty value"). Seit PHP 8.0 ist es ein fataler
Fehler:

    Attempt to assign property "success" on null

Wie bei ``count()`` tritt der Fehler nur auf, wenn die Stelle tatsächlich
durchlaufen wird — er verteilt sich also über Wochen im Betrieb.

Abgrenzung zu ``php84-migrate.py --objects``
--------------------------------------------
Jener Schritt behandelt mehrstufige Pfade (``$a->b->c = …``, ``$a->b[0]->c = …``),
bei denen eine Zwischenebene fehlt. Hier geht es um die **erste** Ebene: die
Variable selbst existiert nicht.

Eine pauschale Umstellung wäre hier falsch — ``$this->x = 1`` und jede andere
Zuweisung an ein vorhandenes Objekt ist völlig in Ordnung. Deshalb wird je
Funktionsrumpf geprüft, ob die Variable überhaupt irgendwo herkommt:
Zuweisung, Parameter, ``foreach``, ``global``, ``list()`` oder ``catch``.

Aufruf:
    scripts/php84-find-uninit-objects.py app/mapbender
    scripts/php84-find-uninit-objects.py app/mapbender --apply
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import importlib.util

_spec = importlib.util.spec_from_file_location("scan", Path(__file__).parent / "php84-scan.py")
_scan = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_scan)

_mspec = importlib.util.spec_from_file_location("mig", Path(__file__).parent / "php84-migrate.py")
_mig = importlib.util.module_from_spec(_mspec)
_mspec.loader.exec_module(_mig)

SKIP = re.compile(r"(/examples?/|/unit_testing/|/_demo/|/tests?/)")
FUNC = re.compile(r"\bfunction\s+\w*\s*\(")

# $var->eigenschaft = …   (kein ==, kein =>, kein ->methode())
PROP_ASSIGN = re.compile(r"\$(?P<var>\w+)->(?P<prop>\w+)\s*=(?![=>])")

# Alle Formen, in denen eine Variable ihren Wert bekommt
SOURCES = [
    re.compile(r"\$(\w+)\s*=(?![=>])"),          # $x = …   (auch $x =& …)
    re.compile(r"function\s+\w*\s*\(([^)]*)\)"), # Parameterliste
    re.compile(r"foreach\s*\([^)]*\bas\b\s*&?\s*\$(\w+)"),
    re.compile(r"foreach\s*\([^)]*=>\s*&?\s*\$(\w+)"),
    re.compile(r"\bglobal\s+([^;]+);"),
    re.compile(r"\blist\s*\(([^)]*)\)"),
    re.compile(r"\bcatch\s*\([^)]*\$(\w+)\s*\)"),
    re.compile(r"\bas\s+&?\s*\$(\w+)"),
    re.compile(r"\buse\s*\(([^)]*)\)"),          # Closure-Bindung
]

# Variablen, die immer vorhanden sind
ALWAYS = {"this", "GLOBALS", "_GET", "_POST", "_REQUEST", "_SERVER",
          "_SESSION", "_COOKIE", "_FILES", "_ENV"}


def sources_in(block):
    """Alle Variablennamen, die in diesem Block irgendwoher einen Wert bekommen."""
    found = set()
    for pattern in SOURCES:
        for m in pattern.finditer(block):
            for name in re.findall(r"\$(\w+)", m.group(0)):
                found.add(name)
    return found


def split_functions(text):
    starts = [m.start() for m in FUNC.finditer(text)]
    bounds = starts + [len(text)]
    blocks = []
    if not starts:
        return [(0, text)]
    if starts[0] > 0:
        blocks.append((0, text[: starts[0]]))
    for i, start in enumerate(starts):
        blocks.append((start, text[start:bounds[i + 1]]))
    return blocks


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    apply = "--apply" in sys.argv
    root = Path(args[0] if args else "app/mapbender")

    findings = []
    per_file = {}

    for path in sorted(root.rglob("*.php")):
        if SKIP.search("/" + str(path)) or path.name == "php8-compat.php":
            continue
        raw = path.read_text(encoding="utf-8", errors="ignore")
        clean = _scan.strip_noise(raw)

        for offset, block in split_functions(clean):
            available = sources_in(block) | ALWAYS
            for m in PROP_ASSIGN.finditer(block):
                var = m.group("var")
                if var in available:
                    continue
                line = clean[: offset + m.start()].count("\n") + 1
                findings.append((path, line, var, m.group("prop"),
                                 raw.splitlines()[line - 1].strip()[:100]))
                per_file.setdefault(path, set()).add(var)

    for path, line, var, prop, src in findings:
        print(f"{path.relative_to(root)}:{line}  (${var}->{prop})  {src}")
    print(f"\n{len(findings)} Fundstellen in {len(per_file)} Dateien")

    if apply and per_file:
        changed = 0
        for path, names in per_file.items():
            raw = path.read_text(encoding="utf-8", errors="ignore")
            ranges = _mig.protected_ranges(raw)
            out, last, hits = [], 0, 0
            for m in PROP_ASSIGN.finditer(raw):
                if m.group("var") not in names:
                    continue
                if _mig._is_protected(m.start(), ranges):
                    continue
                if raw[max(0, m.start() - 7):m.start()].endswith("mb_obj("):
                    continue
                out.append(raw[last:m.start()])
                out.append(f"mb_obj(${m.group('var')})->{m.group('prop')} =")
                last = m.end()
                hits += 1
            out.append(raw[last:])
            if hits:
                path.write_text("".join(out), encoding="utf-8")
                changed += 1
        print(f"{len(findings)} Stellen in {changed} Dateien auf mb_obj() umgestellt")
    elif per_file:
        print("(Anzeige — mit --apply wird auf mb_obj() umgestellt)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
