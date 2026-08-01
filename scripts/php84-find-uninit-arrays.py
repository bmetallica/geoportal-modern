#!/usr/bin/env python3
"""
Sucht Variablen, die nur über ``$x[] = ...`` befüllt und anschließend mit
``count($x)`` geprüft werden, ohne vorher als Array angelegt worden zu sein.

Warum das eine eigene Suche wert ist
------------------------------------
Das Muster ist im Bestand verbreitet:

    while ($row = db_fetch_array($res)) {
        $logId[] = $row['log_id'];
    }
    if (count($logId) > 0) { ... }

Liefert die Abfrage keine Zeile, bleibt ``$logId`` undefiniert. Bis PHP 7 ergab
``count(null)`` den Wert 0 (mit Notiz) und der else-Zweig lief — genau wie
beabsichtigt. Unter PHP 8 wirft ``count()`` einen TypeError und bricht die
gesamte Anfrage ab. Der Fehler tritt also **nur bei leerem Ergebnis** auf und
bleibt bei oberflächlichen Tests unentdeckt.

Die Suche arbeitet je Funktionsrumpf, damit gleichnamige Variablen in
verschiedenen Funktionen nicht miteinander verwechselt werden.

Behebung
--------
Mit ``--apply`` wird an genau diesen Stellen ``count(...)`` durch ``mb_count(...)``
ersetzt (definiert in ``core/php8-compat.php``). ``mb_count()`` verhaelt sich fuer
Arrays und Countable-Objekte identisch zu ``count()`` und liefert daneben — wie
PHP 7 — 0 fuer null und 1 fuer Skalare.

Dass die Ersetzung auch einen Fehlalarm der Heuristik unbeschadet uebersteht,
ist Absicht: fuer gueltige Eingaben sind beide Funktionen deckungsgleich.

Der Alternativweg — vor jeder Schleife ein ``$x = array();`` einzufuegen — waere
bei 379 Stellen deutlich fehleranfaelliger, weil die richtige Einfuegestelle vom
Gueltigkeitsbereich und der Schleifenschachtelung abhaengt.

Aufruf:
    scripts/php84-find-uninit-arrays.py app/mapbender            # nur anzeigen
    scripts/php84-find-uninit-arrays.py app/mapbender --apply    # ersetzen
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import importlib.util

_spec = importlib.util.spec_from_file_location("scan", Path(__file__).parent / "php84-scan.py")
_scan = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_scan)

SKIP = re.compile(r"(/examples?/|/unit_testing/|/_demo/|/tests?/)")

APPEND = re.compile(r"\$(\w+)\s*\[\s*\]\s*=")
INIT = re.compile(r"\$(\w+)\s*=\s*(array\s*\(|\[)")
COUNT = re.compile(r"count\s*\(\s*\$(\w+)\s*\)")
# Grobe Zerlegung in Funktionsrümpfe; für diese Heuristik ausreichend.
FUNC = re.compile(r"\bfunction\s+\w+\s*\(")


def split_functions(text):
    """Liefert (Startzeile, Text) je Funktionsrumpf, plus den Rest der Datei."""
    starts = [m.start() for m in FUNC.finditer(text)] or []
    bounds = starts + [len(text)]
    blocks = []
    if starts and starts[0] > 0:
        blocks.append((0, text[: starts[0]]))
    for i, start in enumerate(starts):
        blocks.append((start, text[start:bounds[i + 1]]))
    if not starts:
        blocks.append((0, text))
    return blocks


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    apply = "--apply" in sys.argv
    root = Path(args[0] if args else "app/mapbender")
    findings = []
    changed_files = 0

    risky = {}

    for path in sorted(root.rglob("*.php")):
        if SKIP.search("/" + str(path)):
            continue
        raw = path.read_text(encoding="utf-8", errors="ignore")
        clean = _scan.strip_noise(raw)

        for offset, block in split_functions(clean):
            appended = set(APPEND.findall(block))
            initialised = set(INIT.findall(block))
            for m in COUNT.finditer(block):
                name = m.group(1)
                if name in appended and name not in initialised:
                    line = clean[: offset + m.start()].count("\n") + 1
                    findings.append((path, line, raw.splitlines()[line - 1].strip()[:110], name))
                    risky.setdefault(path, set()).add(name)

    if apply:
        for path, names in risky.items():
            raw = path.read_text(encoding="utf-8", errors="ignore")
            clean = _scan.strip_noise(raw)
            out, last, hits = [], 0, 0
            for m in COUNT.finditer(clean):
                if m.group(1) not in names:
                    continue
                out.append(raw[last:m.start()])
                out.append(f"mb_count(${m.group(1)})")
                last = m.end()
                hits += 1
            out.append(raw[last:])
            if hits:
                path.write_text("".join(out), encoding="utf-8")
                changed_files += 1
        print(f"{len(findings)} Stellen in {changed_files} Dateien auf mb_count() umgestellt")
        return 0

    for path, line, src, name in findings:
        print(f"{path.relative_to(root)}:{line}  (${name})  {src}")
    print(f"\n{len(findings)} Fundstellen in {len(risky)} Dateien")
    print("(Anzeige — mit --apply wird ersetzt)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
