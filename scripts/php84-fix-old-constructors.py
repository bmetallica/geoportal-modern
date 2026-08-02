#!/usr/bin/env python3
"""
Konstruktoren nach PHP-4-Art auf ``__construct`` umstellen.

Bis PHP 7 galt eine Methode, die genauso heißt wie ihre Klasse, als
Konstruktor:

    class layer {
        function layer($id, $parent) { … }   // wurde bei new layer(…) gerufen
    }

Seit **PHP 8.0 ist diese Schreibweise ersatzlos entfernt**. Die Methode
existiert weiter, wird aber bei ``new`` nicht mehr aufgerufen — ohne Fehler,
ohne Warnung, ohne Eintrag im Protokoll.

Warum das besonders unangenehm ist
----------------------------------
Es gibt keinen Absturz, an dem man es merkt. Das Objekt entsteht, alle
Eigenschaften bleiben aber auf ihrem Vorgabewert. Der Schaden zeigt sich erst
weit entfernt in den Daten.

Gefunden wurde es an ``class layer``: Mapbender legt beim Einlesen der
Capabilities für jeden Layer ein ``new layer($pos, $parent)`` an. Da der
Konstruktor nicht mehr lief, blieben ``layer_id`` und ``layer_parent`` leer —
und damit landete **jeder Layer ohne Elternknoten und mit Position 0** in der
Datenbank. Der Ebenenbaum zeigte daraufhin alle Layer flach untereinander
statt nach Diensten gruppiert. Die Registrierung selbst meldete keinen Fehler.

Vorgehen
--------
Klassenkörper werden über Klammerzählung abgegrenzt, damit die Zuordnung
Methode → Klasse auch bei mehreren Klassen je Datei stimmt. Umgestellt wird
nur, wenn dieselbe Klasse **kein** ``__construct`` besitzt — sonst ist die
gleichnamige Methode seit jeher eine gewöhnliche Methode und darf nicht
angefasst werden.

String- und kommentarbewusst über ``protected_ranges()`` aus php84-migrate.py.

Aufruf:
    scripts/php84-fix-old-constructors.py app/mapbender
    scripts/php84-fix-old-constructors.py app/mapbender --apply
"""
import importlib.util
import re
import sys
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "mig", Path(__file__).parent / "php84-migrate.py")
_mig = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_mig)

SKIP = re.compile(r"(/unit_testing/|/examples?/|/tests?/)")
CLASS = re.compile(r"\bclass\s+(\w+)", re.I)
FUNC = re.compile(r"\bfunction\s+&?\s*(\w+)\s*\(", re.I)


def class_bodies(text, ranges):
    """(Name, Anfang, Ende) je Klasse — Ende über Klammerzählung."""
    out = []
    for m in CLASS.finditer(text):
        if _mig._is_protected(m.start(), ranges):
            continue
        brace = text.find("{", m.end())
        if brace < 0:
            continue
        depth, i = 0, brace
        while i < len(text):
            if not _mig._is_protected(i, ranges):
                if text[i] == "{":
                    depth += 1
                elif text[i] == "}":
                    depth -= 1
                    if depth == 0:
                        break
            i += 1
        out.append((m.group(1), brace, i))
    return out


def methods_in(text, ranges, start, end, inner):
    """Methoden direkt in dieser Klasse — verschachtelte Klassen ausgenommen."""
    for m in FUNC.finditer(text, start, end):
        if _mig._is_protected(m.start(), ranges):
            continue
        if any(a < m.start() < b for a, b in inner):
            continue
        yield m


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    apply = "--apply" in sys.argv
    root = Path(args[0] if args else "app/mapbender")

    umgestellt, uebersprungen = [], []

    for path in sorted(root.rglob("*.php")):
        if SKIP.search("/" + str(path)):
            continue
        raw = path.read_text(encoding="utf-8", errors="ignore")
        if "class" not in raw:
            continue
        ranges = _mig.protected_ranges(raw)
        bodies = class_bodies(raw, ranges)
        if not bodies:
            continue

        edits = []
        for name, start, end in bodies:
            inner = [(s, e) for n, s, e in bodies if s > start and e < end]
            hat_construct = False
            alt = None
            for m in methods_in(raw, ranges, start, end, inner):
                if m.group(1).lower() == "__construct":
                    hat_construct = True
                elif m.group(1).lower() == name.lower():
                    alt = m
            if alt is None:
                continue
            line = raw[:alt.start()].count("\n") + 1
            if hat_construct:
                uebersprungen.append((path, line, name))
            else:
                edits.append((alt, name))

        if not edits:
            continue
        edits.sort(key=lambda e: e[0].start(), reverse=True)
        neu = raw
        for m, name in edits:
            line = raw[:m.start()].count("\n") + 1
            umgestellt.append((path, line, name))
            # Nur den Methodennamen ersetzen, Formatierung bleibt erhalten.
            neu = neu[:m.start()] + re.sub(r"(\bfunction\s+&?\s*)\w+",
                                           r"\1__construct", m.group(0), count=1) \
                  + neu[m.end():]
        if apply:
            path.write_text(neu, encoding="utf-8")

    for path, line, name in umgestellt:
        print(f"  {path}:{line}  class {name}  ->  __construct")
    if uebersprungen:
        print("\nUnberuehrt (Klasse hat bereits __construct, also gewoehnliche Methode):")
        for path, line, name in uebersprungen:
            print(f"  {path}:{line}  class {name}")

    verb = "umgestellt" if apply else "umzustellen"
    print(f"\n{len(umgestellt)} Konstruktoren {verb}, "
          f"{len(uebersprungen)} bewusst unberuehrt")
    if not apply and umgestellt:
        print("(Vorschau — mit --apply werden die Aenderungen geschrieben)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
