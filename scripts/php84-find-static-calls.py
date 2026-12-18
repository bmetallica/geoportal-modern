#!/usr/bin/env python3
"""
Sucht statische Aufrufe von Methoden, die gar nicht ``static`` sind.

    WmcFactory::createFromXml($xml)      // aber: public function createFromXml()

Bis PHP 7 war das eine Verwarnung, die Methode lief trotzdem. Seit PHP 8 ist es
ein fataler Fehler:

    Non-static method WmcFactory::createFromXml() cannot be called statically

Der Fehler tritt erst auf, wenn die betroffene Stelle wirklich durchlaufen wird
— etwa beim Aufbau des Kartenrahmens. Bei einer Pruefung, die nur Statuscodes
ansieht, bleibt er unsichtbar.

Vorgehen: alle Klassen und ihre Methoden einlesen, dann alle ``Klasse::methode``
-Aufrufe dagegen pruefen. Aufrufe auf ``self``, ``static``, ``parent`` und auf
Klassen, die im Bestand nicht gefunden werden, bleiben aussen vor.

Aufruf:
    scripts/php84-find-static-calls.py app/mapbender
    scripts/php84-find-static-calls.py app/mapbender --apply    # static ergaenzen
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

CLASS_DEF = re.compile(r"\bclass\s+(\w+)", re.I)
METHOD_DEF = re.compile(
    r"^\s*(?P<mods>(?:(?:public|protected|private|static|final|abstract)\s+)*)"
    r"function\s+&?\s*(?P<name>\w+)\s*\(",
    re.M | re.I,
)
# Auch kleingeschriebene Klassen (wmc::, mb_exception::): PHP unterscheidet bei
# Klassennamen keine Gross-/Kleinschreibung, die erste Fassung dieses Musters
# verlangte einen Grossbuchstaben und uebersah sie.
STATIC_CALL = re.compile(r"(?<![\w$>:])(?P<cls>[A-Za-z_]\w*)::(?P<method>\w+)\s*\(")
CLASS_EXT = re.compile(r"\bclass\s+(\w+)(?:\s+extends\s+(\w+))?", re.I)

IGNORE_CLASSES = {"self", "static", "parent", "mapbender", "pdo", "datetime"}

# Eingebaute PHP-Klassen kommen im Bestand nicht als Definition vor und fielen
# deshalb durch. Gefunden bei einer Migration (Speichern einer Karte:
# "Non-static method DOMDocument::loadXML() cannot be called statically").
# Diese Methoden sind Instanzmethoden; ein --apply ist hier nicht moeglich,
# die Stelle muss auf "$d = new DOMDocument(); $d->loadXML(...)" umgestellt
# werden (Rueckgabe false statt Ausnahme beachten).
BUILTIN_INSTANCE = {
    "DOMDocument": {"load", "loadxml", "loadhtml", "loadhtmlfile", "save",
                    "savexml", "savehtml", "savehtmlfile", "validate",
                    "schemavalidate", "schemavalidatesource", "xinclude",
                    "createelement", "createelementns", "importnode"},
    "DOMXPath": {"query", "evaluate", "registernamespace"},
    "XSLTProcessor": {"importstylesheet", "transformtodoc", "transformtoxml"},
}


PARENTS = {}


def collect_methods(files):
    """Liefert {klasse: {methode: (ist_static, Datei, Zeile)}} (Namen klein)."""
    classes = {}
    for path in files:
        text = path.read_text(encoding="utf-8", errors="ignore")
        clean = _scan.strip_noise(text)
        # Klassenbereiche grob abgrenzen: ab "class X" bis zur naechsten
        # Klassendefinition. Fuer diese Auswertung ausreichend.
        bounds = []
        for m in CLASS_EXT.finditer(clean):
            bounds.append((m.start(), m.group(1).lower()))
            if m.group(2):
                PARENTS[m.group(1).lower()] = m.group(2).lower()
        for i, (start, name) in enumerate(bounds):
            end = bounds[i + 1][0] if i + 1 < len(bounds) else len(clean)
            body = clean[start:end]
            methods = classes.setdefault(name, {})
            for m in METHOD_DEF.finditer(body):
                is_static = "static" in m.group("mods").lower()
                line = clean[: start + m.start()].count("\n") + 1
                # Gleichnamige Klassen in mehreren Dateien (z.B. zusammengefasste
                # Bibliotheksdateien): eine nicht-statische Fassung gewinnt
                key = m.group("name").lower()
                if key not in methods or not is_static:
                    methods[key] = (is_static, path, line)
    return classes


def lookup(classes, cls, method):
    """Methode in der Klasse oder ihren Elternklassen suchen."""
    for _ in range(10):
        if cls in classes and method in classes[cls]:
            return classes[cls][method]
        cls = PARENTS.get(cls)
        if not cls:
            return None
    return None


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    apply = "--apply" in sys.argv
    root = Path(args[0] if args else "app/mapbender")

    files = [p for p in sorted(root.rglob("*.php")) if not SKIP.search("/" + str(p))]
    classes = collect_methods(files)

    findings = []
    builtin_findings = []
    missing = []          # Methode in Klasse und Eltern nicht gefunden
    for path in files:
        text = path.read_text(encoding="utf-8", errors="ignore")
        clean = _scan.strip_noise(text)
        for m in STATIC_CALL.finditer(clean):
            cls_shown, method = m.group("cls"), m.group("method").lower()
            cls = cls_shown.lower()
            builtin = {k.lower(): v for k, v in BUILTIN_INSTANCE.items()}.get(cls)
            if builtin and method in builtin and cls not in classes:
                line = clean[: m.start()].count("\n") + 1
                builtin_findings.append((path, line, cls_shown, m.group("method")))
                continue
            if cls in IGNORE_CLASSES or cls not in classes:
                continue
            info = lookup(classes, cls, method)
            if info is None:
                line = clean[: m.start()].count("\n") + 1
                missing.append((path, line, cls_shown, m.group("method")))
                continue
            is_static, def_path, def_line = info
            if not is_static:
                line = clean[: m.start()].count("\n") + 1
                findings.append((path, line, cls_shown, m.group("method"), def_path, def_line))

    # Nach betroffener Methodendefinition gruppieren
    targets = {}
    for path, line, cls, method, def_path, def_line in findings:
        targets.setdefault((cls, method, def_path, def_line), []).append((path, line))

    for (cls, method, def_path, def_line), uses in sorted(targets.items(), key=lambda x: -len(x[1])):
        print(f"{cls}::{method}()  — Definition {def_path.relative_to(root)}:{def_line} (nicht static)")
        for path, line in uses[:6]:
            print(f"      aufgerufen in {path.relative_to(root)}:{line}")
        if len(uses) > 6:
            print(f"      … und {len(uses) - 6} weitere")

    for path, line, cls, method in missing:
        print(f"{cls}::{method}()  — Methode nicht gefunden (Tippfehler, __callStatic "
              f"oder fehlende Klasse?): {path.relative_to(root)}:{line}")
    for path, line, cls, method in builtin_findings:
        print(f"{cls}::{method}()  — eingebaute Instanzmethode, von Hand umstellen: "
              f"{path.relative_to(root)}:{line}")

    print(f"\n{len(findings)} statische Aufrufe auf {len(targets)} nicht-statische Methoden"
          + (f", {len(builtin_findings)} auf eingebaute Instanzmethoden" if builtin_findings else ""))

    if apply and targets:
        changed = set()
        for (cls, method, def_path, def_line), _uses in sorted(targets.items()):
            text = def_path.read_text(encoding="utf-8", errors="ignore")

            # Deklaration ueber den Methodennamen suchen statt ueber die
            # Zeilennummer: die Zeilenzaehlung ist bei mehrzeiligen
            # Kommentarbloecken nicht zuverlaessig genug fuer eine Ersetzung.
            pattern = re.compile(
                r"(?P<indent>^[ \t]*)"
                r"(?P<mods>(?:(?:public|protected|private|final)\s+)*)"
                r"(?P<fn>function\s+&?\s*" + re.escape(method) + r"\s*\()",
                re.M | re.I,
            )
            match = pattern.search(text)
            if not match:
                print(f"  ! Deklaration von {cls}::{method}() nicht gefunden "
                      f"in {def_path.relative_to(root)}")
                continue
            if re.search(r"\bstatic\b", match.group(0), re.I):
                continue

            mods = match.group("mods").strip()
            replacement = (match.group("indent")
                           + (mods + " " if mods else "public ")
                           + "static "
                           + match.group("fn"))
            text = text[:match.start()] + replacement + text[match.end():]
            def_path.write_text(text, encoding="utf-8")
            changed.add(def_path)
            print(f"  static ergaenzt: {def_path.relative_to(root)}  {cls}::{method}()")
        print(f"\n{len(changed)} Dateien geaendert")
        return 0

    elif targets:
        print("(Anzeige — mit --apply wird 'static' ergaenzt)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
