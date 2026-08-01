#!/usr/bin/env python3
"""
Bestandsaufnahme: welche PHP-8-Unverträglichkeiten stecken im Alt-Code?

Rein lesend. Zählt die Fundstellen je Kategorie und zeigt auf Wunsch die
betroffenen Zeilen an. Grundlage für scripts/php84-migrate.py.

Aufruf:
    scripts/php84-scan.py app/mapbender            # Übersicht
    scripts/php84-scan.py app/mapbender --detail each_call
"""
import argparse
import re
import sys
from pathlib import Path

# Kommentare und Zeichenketten werden vor der Suche entfernt, damit
# Dokumentationstexte und SQL-Fragmente nicht mitgezählt werden.
_STRIP = re.compile(
    r"""(?P<comment>//[^\n]*|\#[^\n]*|/\*.*?\*/)"""
    r"""|(?P<string>'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*")""",
    re.S,
)


def strip_noise(text):
    """Ersetzt Kommentare und Zeichenketten durch Leerzeichen.

    Zeilenumbrueche bleiben erhalten, damit die Zeilennummern des bereinigten
    Textes weiterhin zu denen der Originaldatei passen — mehrzeilige Kommentare
    wuerden die Zaehlung sonst verschieben.
    """
    def repl(match):
        return "".join("\n" if ch == "\n" else " " for ch in match.group(0))
    return _STRIP.sub(repl, text)


# Muster werden gegen den bereinigten Text geprüft.
CHECKS = {
    # --- harte Syntaxfehler (Datei lässt sich nicht einmal parsen) ---
    "real_cast":        (r"\(\s*real\s*\)", "(real)-Cast entfernt — (float) benutzen"),
    "curly_offset":     (r"\$[A-Za-z_]\w*(?:->\w+|\[[^\]]*\])*\{[^}]", "geschweifte Zeichen-/Array-Zugriffe entfernt"),
    "autoload_fn":      (r"function\s+__autoload\s*\(", "__autoload() entfernt — spl_autoload_register()"),
    # Achtung: "function foo(&$x)" ist die erlaubte Deklaration einer
    # Referenzuebergabe. Verboten ist nur das & an der AUFRUFSTELLE.
    "call_time_ref":    (r"(?<!function )(?<!function  )\b(?!function\b|fn\b)[a-zA-Z_]\w*\s*\(\s*&\s*\$", "Call-time pass-by-reference entfernt"),

    # --- entfernte Funktionen (fataler Laufzeitfehler) ---
    "magic_quotes":     (r"get_magic_quotes_(gpc|runtime)\s*\(", "get_magic_quotes_* entfernt"),
    "each_call":        (r"(?<![\w>])each\s*\(", "each() entfernt"),
    "create_function":  (r"create_function\s*\(", "create_function() entfernt"),
    "ereg":             (r"(?<![\w>])eregi?(_replace)?\s*\(", "ereg-Familie entfernt — preg benutzen"),
    "split_call":       (r"(?<![\w>])spliti?\s*\(", "split()/spliti() entfernt — preg_split/explode"),
    "http_vars":        (r"\$HTTP_(GET|POST|COOKIE|SERVER|ENV|POST_FILES|SESSION)_VARS", "$HTTP_*_VARS entfernt"),
    "mysql_old":        (r"(?<![\w>])mysql_(query|connect|pconnect|fetch_\w+|select_db|real_escape_string|close|error|num_rows|insert_id)\s*\(",
                         "mysql-Erweiterung entfernt — mysqli/PDO"),
    "money_format":     (r"(?<![\w>])money_format\s*\(", "money_format() entfernt"),
    "restore_iw":       (r"restore_include_path\s*\(", "restore_include_path() entfernt"),
    "memcache_class":   (r"new\s+Memcache\b", "Erweiterung 'memcache' fuer PHP 8 nicht verfuegbar"),

    # --- veraltet, laeuft noch, erzeugt aber Deprecation-Meldungen ---
    "utf8_funcs":       (r"(?<![\w>])utf8_(encode|decode)\s*\(", "utf8_encode/decode veraltet (8.2)"),
    "strftime":         (r"(?<![\w>])strftime\s*\(", "strftime() veraltet (8.1)"),
    "dyn_prop_risk":    (r"@?\$this->\w+\s*=", "moegliche dynamische Eigenschaft (8.2 veraltet)"),
    "filter_san_str":   (r"FILTER_SANITIZE_STRING", "FILTER_SANITIZE_STRING veraltet (8.1)"),
    "libxml_entity":    (r"libxml_disable_entity_loader\s*\(", "libxml_disable_entity_loader veraltet (8.0)"),
    "implicit_null":    (r"function\s+\w+\s*\([^)]*\b(?:int|float|string|bool|array)\s+\$\w+\s*=\s*null", "implizit nullbarer Parameter (8.4 veraltet)"),
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("root")
    parser.add_argument("--detail", help="Kategorie, deren Fundstellen gezeigt werden")
    parser.add_argument("--limit", type=int, default=25)
    args = parser.parse_args()

    root = Path(args.root)
    files = sorted(root.rglob("*.php"))
    if not files:
        print(f"Keine PHP-Dateien unter {root}", file=sys.stderr)
        return 1

    counts = {key: [0, set()] for key in CHECKS}
    details = []

    for path in files:
        try:
            text = path.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        clean = strip_noise(text)
        lines = clean.splitlines()
        raw_lines = text.splitlines()

        for key, (pattern, _desc) in CHECKS.items():
            regex = re.compile(pattern)
            for num, line in enumerate(lines, 1):
                if regex.search(line):
                    counts[key][0] += 1
                    counts[key][1].add(path)
                    if args.detail == key and len(details) < args.limit:
                        rel = path.relative_to(root)
                        details.append(f"{rel}:{num}: {raw_lines[num - 1].strip()[:140]}")

    print(f"{len(files)} PHP-Dateien unter {root}\n")
    print(f"{'Kategorie':<18} {'Stellen':>8} {'Dateien':>8}  Bedeutung")
    print("-" * 100)
    for key, (pattern, desc) in CHECKS.items():
        hits, fileset = counts[key]
        if hits:
            print(f"{key:<18} {hits:>8} {len(fileset):>8}  {desc}")

    if args.detail:
        print(f"\nFundstellen fuer '{args.detail}':")
        for line in details:
            print("  " + line)
    return 0


if __name__ == "__main__":
    sys.exit(main())
