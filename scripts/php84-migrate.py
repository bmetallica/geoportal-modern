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
    parser.add_argument("--objects", action="store_true",
                        help="nur die Objekt-Autovivifikation umstellen")
    parser.add_argument("--counts", action="store_true",
                        help="nur count() auf zusammengesetzten Ausdruecken umstellen")
    parser.add_argument("--counts-all", action="store_true",
                        help="ALLE count()-Aufrufe auf mb_count() umstellen")
    args = parser.parse_args()

    if args.objects:
        return run_objects(args.root, args.apply, args.include_vendor_demos)

    if args.counts:
        return run_counts(args.root, args.apply, args.include_vendor_demos)

    if args.counts_all:
        return run_counts_all(args.root, args.apply, args.include_vendor_demos)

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




# =============================================================================
#  Zusatzschritt: Objekt-Autovivifikation aus Array-Elementen
#
#  Getrennt vom Hauptlauf, weil er deutlich mehr Stellen beruehrt (661) und
#  deshalb einzeln nachvollziehbar bleiben soll:
#      scripts/php84-migrate.py app/mapbender --objects           # Vorschau
#      scripts/php84-migrate.py app/mapbender --objects --apply
# =============================================================================

# Ausdruck aus Variable, Eigenschafts- und Array-Zugriffen mit mindestens einer
# Zwischenebene, gefolgt von einer Eigenschaftszuweisung.
#
# Gemessen an PHP 8.4 (nachgeprueft, nicht angenommen):
#   $obj->a       = 1   unbedenklich, keine Zwischenebene
#   $obj->a->b    = 1   Fehler, wenn a nicht gesetzt ist
#   $obj->a[0]->b = 1   Fehler, wenn a[0] nicht gesetzt ist
#
# Erfasst werden deshalb nur Ausdruecke mit mindestens einem Zugriff vor der
# abschliessenden Eigenschaft.
OBJ_VIVIFY = re.compile(
    r"(\$\w+"                                            # Basisvariable
    r"(?:[ \t]*->[ \t]*(?:\w+|\$\w+|\{[^{}]*\})"         # ->eigenschaft
    r"|[ \t]*\[(?:[^\[\]]|\[[^\[\]]*\])*\])+"             # oder [index], auch [$row["id"]]
    r")[ \t]*->[ \t]*(\w+|\$\w+|\{[^{}]*\})\s*=(?![=>])"  # ->eigenschaft = (kein == / =>)
)
# Die abschliessende Eigenschaft kann auch geschweift geschrieben sein:
#   $out->liste[$i]->{'id'} = ...
# Diese Schreibweise fehlte zunaechst im Muster. Aufgefallen ist das erst, als
# die Organisationsliste zum ersten Mal Inhalt hatte — vorher wurde die Schleife
# nie betreten und der Fehler blieb unsichtbar.
#
# Zweite Luecke, gefunden beim Durchspielen der Downloadmodule: zwischen
# Eigenschaft und Index darf ein Leerzeichen stehen. Genau so ist
# mod_linkedDataProxy.php geschrieben:
#
#   $returnObject->links [0]->rel = "self";
#
# Das Muster verlangte den Index unmittelbar hinter dem Namen und ging an
# solchen Zeilen vorbei. Die REST-Schnittstelle fuer Downloads (GeoJSON,
# SHAPEZIP) endete dadurch in "Attempt to assign property on null".
# Waagerechte Leerzeichen sind jetzt an allen Zugriffsstellen erlaubt --
# bewusst nur [ \t], damit sich das Muster nicht ueber Zeilenenden hinweg
# durch den Quelltext frisst.
#
# Dritte Luecke, gefunden im Kartenclient: der Eigenschaftsname darf eine
# Variable sein. class_map.php schreibt
#
#   $newLayer->layer_dimension[$index]->$key = $value;
#
# in einer Schleife ueber get_object_vars(). Auch das ist eine Zuweisung an
# eine noch nicht angelegte Stelle und damit unter PHP 8 ein Fatal.
#
# Vierte Luecke, gefunden bei einer Migration (Karten/WMC luden nicht,
# map.php HTTP 500): der Index darf selbst einen Indexzugriff enthalten.
# class_wmc.php::updateUrlsFromDb() schreibt
#
#   $dbStyleArray[$row["fkey_layer_id"]][$numberOfStyles]->name = $row["name"];
#
# Das Muster liess im Index keine eckigen Klammern zu und uebersah die Zeile.
# Eine Verschachtelungsebene ist jetzt erlaubt.


# Ein einzelner Zugriffsschritt: ->name, ->$var, ->{ausdruck} oder [index].
ZUGRIFF = re.compile(r"[ \t]*->[ \t]*(\w+|\$\w+|\{[^{}]*\})|[ \t]*(\[(?:[^\[\]]|\[[^\[\]]*\])*\])")

# Eine bereits umgestellte Zuweisung: mb_obj(<kette>)->eigenschaft =
BEREITS_UMGESTELLT = re.compile(
    r"mb_obj\([ \t]*(\$\w+"
    r"(?:[ \t]*->[ \t]*(?:\w+|\$\w+|\{[^{}]*\})|[ \t]*\[(?:[^\[\]]|\[[^\[\]]*\])*\])*"
    r")[ \t]*\)[ \t]*->[ \t]*(\w+|\$\w+|\{[^{}]*\})\s*=(?![=>])"
)


def _kette_absichern(ausdruck):
    """Legt mb_obj() um JEDE Zwischenebene einer Zugriffskette.

    Aus  $result->options->editable
    wird mb_obj(mb_obj($result)->options)->editable

    Nur die aeusserste Ebene abzusichern genuegt nicht: um ->editable
    ueberhaupt zu erreichen, muss $result->options schon ein Objekt sein.
    Genau daran scheiterte die Zeitdimension (WMS-T):

        mb_obj($result->options->editable)->updateTime = true;
        -> Attempt to modify property "editable" on null

    Indexzugriffe bleiben unangetastet -- ein fehlendes Feld legt PHP beim
    Schreiben weiterhin selbst an, nur Objekte nicht mehr.
    """
    basis = re.match(r"\$\w+", ausdruck)
    if not basis:
        return ausdruck
    ergebnis = basis.group(0)
    pos = basis.end()
    while pos < len(ausdruck):
        m = ZUGRIFF.match(ausdruck, pos)
        if not m:
            # Unerwartete Schreibweise: lieber unveraendert lassen.
            return ausdruck
        if m.group(1) is not None:
            ergebnis = f"mb_obj({ergebnis})->{m.group(1)}"
        else:
            ergebnis += m.group(2)
        pos = m.end()
    return ergebnis


def fix_object_vivification(text):
    """Setzt mb_obj() um jede Zwischenebene, die noch nicht abgesichert ist."""
    ranges = protected_ranges(text)

    # Erst die bereits umgestellten Stellen nachziehen: sie sichern nur die
    # aeusserste Ebene ab und wurden vom Muster unten uebersprungen.
    out, last, count = [], 0, 0
    for match in BEREITS_UMGESTELLT.finditer(text):
        if _is_protected(match.start(), ranges):
            continue
        kette = _kette_absichern(match.group(1))
        neu = f"mb_obj({kette})->{match.group(2)} ="
        if neu == match.group(0).rstrip():
            continue
        out.append(text[last:match.start()])
        out.append(neu)
        last = match.end()
        count += 1
    out.append(text[last:])
    text = "".join(out)

    ranges = protected_ranges(text)
    out, last = [], 0
    for match in OBJ_VIVIFY.finditer(text):
        if _is_protected(match.start(), ranges):
            continue
        # bereits umgestellte Stellen nicht doppelt einpacken
        if text[max(0, match.start() - 7):match.start()].endswith("mb_obj("):
            continue
        out.append(text[last:match.start()])
        out.append(f"mb_obj({_kette_absichern(match.group(1))})->{match.group(2)} =")
        last = match.end()
        count += 1
    out.append(text[last:])
    return "".join(out), count


def run_objects(root, apply, include_vendor):
    total, changed = 0, []
    for path in sorted(Path(root).rglob("*.php")):
        if not include_vendor and SKIP.search("/" + str(path)):
            continue
        original = path.read_text(encoding="utf-8", errors="ignore")
        text, n = fix_object_vivification(original)
        if n:
            total += n
            changed.append((path, n))
            if apply:
                path.write_text(text, encoding="utf-8")
    verb = "geändert" if apply else "zu ändern"
    print(f"{len(changed)} Dateien {verb}, {total} Stellen\n")
    for path, n in sorted(changed, key=lambda x: -x[1]):
        print(f"  {n:>4}  {path.relative_to(Path(root))}")
    if not apply:
        print("\n(Vorschau — mit --apply werden die Änderungen geschrieben)")
    return 0

# =============================================================================
#  Zusatzschritt: count() auf zusammengesetzten Ausdrücken
#
#      count($obj->prop)      count($row['spalte'])      count($a->b[0]->c)
#
#  Solche Ausdrücke sind null, solange die Eigenschaft bzw. das Element nicht
#  befüllt wurde — bei Diensten, die ein optionales Element nicht mitliefern,
#  ist das der Normalfall. Bis PHP 7 ergab count(null) den Wert 0 und die
#  zugehörige Schleife lief schlicht nicht an. Seit PHP 8 ist es ein TypeError,
#  der die gesamte Anfrage abbricht — und zwar nur bei genau diesen Daten,
#  weshalb er bei oberflächlichen Tests unsichtbar bleibt.
#
#  Ersetzt wird durch mb_count() (core/php8-compat.php), das für Arrays und
#  Countable-Objekte deckungsgleich mit count() ist. Ein Fehlalarm der Heuristik
#  bleibt deshalb folgenlos.
#
#  Reine lokale Variablen — count($liste) — bleiben unangetastet; die werden
#  von scripts/php84-find-uninit-arrays.py gesondert untersucht.
#
#      scripts/php84-migrate.py app/mapbender --counts
#      scripts/php84-migrate.py app/mapbender --counts --apply
# =============================================================================

COUNT_COMPOUND = re.compile(
    r"(?<![\w>])count\s*\(\s*"
    r"(\$\w+(?:->(?:\w+|\{[^{}]*\})|\[[^\[\]]*\])+)"
    r"\s*\)"
)


def fix_compound_counts(text):
    return sub_outside_strings(COUNT_COMPOUND, r"mb_count(\1)", text)


def run_counts(root, apply, include_vendor):
    total, changed = 0, []
    for path in sorted(Path(root).rglob("*.php")):
        if not include_vendor and SKIP.search("/" + str(path)):
            continue
        original = path.read_text(encoding="utf-8", errors="ignore")
        text, n = fix_compound_counts(original)
        if n:
            total += n
            changed.append((path, n))
            if apply:
                path.write_text(text, encoding="utf-8")
    verb = "geändert" if apply else "zu ändern"
    print(f"{len(changed)} Dateien {verb}, {total} Stellen")
    for path, n in sorted(changed, key=lambda x: -x[1])[:10]:
        print(f"  {n:>4}  {path.relative_to(Path(root))}")
    if not apply:
        print("\n(Vorschau — mit --apply werden die Änderungen geschrieben)")
    return 0


# =============================================================================
#  Zusatzschritt: ALLE count()-Aufrufe auf mb_count() umstellen
#
#  Begründung
#  ----------
#  count() auf null ist im Bestand die hartnäckigste Fehlerquelle. Bis PHP 7
#  ergab count(null) den Wert 0 und count("Text") den Wert 1; der Code verlässt
#  sich an vielen Stellen darauf, ohne dass man ihnen ansieht, ob der Wert auch
#  null sein kann. Seit PHP 8 ist jeder dieser Fälle ein TypeError, der die
#  gesamte Anfrage abbricht — und zwar nur bei bestimmten Daten (leeres
#  Abfrageergebnis, nicht gesetzte Eigenschaft, fehlendes optionales Element).
#  Solche Fehler tauchen im Betrieb einzeln und über Wochen verteilt auf.
#
#  Gezielte Suchen haben bereits 961 Stellen erfasst. Danach traten weitere auf
#  (class_wmc.php beim Aufbau des Kartenrahmens), weil sich statisch nicht
#  entscheiden lässt, ob eine gewöhnliche lokale Variable null sein kann.
#
#  Deshalb wird die Fehlerklasse hier vollständig geschlossen: mb_count() ist
#  für Arrays und Countable-Objekte deckungsgleich mit count() — dieselbe
#  Rückgabe, kein Verhaltensunterschied. Nur für null und Skalare bildet es das
#  Verhalten von PHP 7 nach, statt abzubrechen.
#
#  Rückweg: die Ersetzung ist mechanisch umkehrbar
#  (sed -i 's/\bmb_count(/count(/g').
#
#      scripts/php84-migrate.py app/mapbender --counts-all
#      scripts/php84-migrate.py app/mapbender --counts-all --apply
# =============================================================================

COUNT_ANY = re.compile(r"(?<![\w>$])count\s*\(")


def fix_all_counts(text):
    return sub_outside_strings(COUNT_ANY, "mb_count(", text)


def run_counts_all(root, apply, include_vendor):
    total, changed = 0, []
    for path in sorted(Path(root).rglob("*.php")):
        if not include_vendor and SKIP.search("/" + str(path)):
            continue
        # Die Kompatibilitätsschicht selbst darf nicht umgeschrieben werden —
        # mb_count() ruft intern count() auf.
        if path.name == "php8-compat.php":
            continue
        original = path.read_text(encoding="utf-8", errors="ignore")
        text, n = fix_all_counts(original)
        if n:
            total += n
            changed.append((path, n))
            if apply:
                path.write_text(text, encoding="utf-8")
    verb = "geändert" if apply else "zu ändern"
    print(f"{len(changed)} Dateien {verb}, {total} Stellen")
    for path, n in sorted(changed, key=lambda x: -x[1])[:8]:
        print(f"  {n:>4}  {path.relative_to(Path(root))}")
    if not apply:
        print("\n(Vorschau — mit --apply werden die Änderungen geschrieben)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
