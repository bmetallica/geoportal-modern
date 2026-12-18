<?php
/*
 * Sucht "nackte" Bezeichner, die PHP als Konstante liest, die aber nirgends
 * definiert sind.
 *
 *     $t = array('s', i, i);          // gemeint: 'i'
 *     array(value => "")              // gemeint: 'value' => ""
 *     dirname(__FILE___)              // Tippfehler
 *     $n = $array.length;             // JavaScript
 *
 * PHP 7 machte daraus mit einer Warnung die Zeichenkette ("i"), PHP 8 bricht
 * mit "Undefined constant" ab – erst, wenn die Stelle durchlaufen wird.
 * Gefunden bei einer Migration (OGC-API-Features-Proxy, Protokollierung).
 *
 * Konstanten aus define() im Bestand und aus conf/* gelten als definiert.
 * Deshalb am besten gegen die laufende Installation pruefen, deren conf-
 * Dateien die Standortkonstanten (CKAN_*, GEOS_* …) enthalten:
 *
 *     php scripts/php84-find-undefined-constants.php /data/mapbender
 *     php scripts/php84-find-undefined-constants.php /data/mapbender --zusammenfassung
 *
 * Grossgeschriebene Funde sind meist fehlende Standortkonstanten (Fatal nur,
 * wenn die Stelle ohne defined()-Pruefung erreicht wird), kleingeschriebene
 * fast immer echte Fehler.
 */
$args = array_values(array_filter(array_slice($argv, 1), function ($a) { return $a[0] !== '-'; }));
$summary = in_array('--zusammenfassung', $argv);
$root = rtrim($args[0] ?? 'app/mapbender', '/');
$defined = array_change_key_case(get_defined_constants(), CASE_UPPER);
$userConst = [];
$files = new RecursiveIteratorIterator(new RecursiveDirectoryIterator($root, FilesystemIterator::SKIP_DOTS));
$list = [];
foreach ($files as $f) {
    $p = $f->getPathname();
    if (!preg_match('/\.php$/', $p)) continue;
    if (preg_match('#/(examples?|unit_testing|_demo|tests?)/#', $p)) continue;
    $list[] = $p;
    $src = file_get_contents($p);
    if (preg_match_all('/define\s*\(\s*[\'"]([A-Za-z_][A-Za-z0-9_]*)[\'"]/i', $src, $m)) foreach ($m[1] as $c) $userConst[strtoupper($c)] = 1;
    if (preg_match_all('/\bconst\s+([A-Za-z_]\w*)\s*=/', $src, $m)) foreach ($m[1] as $c) $userConst[strtoupper($c)] = 1;
}
// Konstanten aus den conf-Dateien (mapbender.conf usw. liegen nicht im Repo)
foreach (glob("$root/conf/*") as $p) {
    $src = @file_get_contents($p);
    if ($src && preg_match_all('/define\s*\(\s*[\'"]([A-Za-z_][A-Za-z0-9_]*)[\'"]/i', $src, $m)) foreach ($m[1] as $c) $userConst[strtoupper($c)] = 1;
}
$skipPrev = [T_OBJECT_OPERATOR, T_DOUBLE_COLON, T_NEW, T_FUNCTION, T_CLASS, T_CONST, T_USE, T_NAMESPACE,
             T_INSTANCEOF, T_EXTENDS, T_IMPLEMENTS, T_INTERFACE, T_TRAIT, T_GOTO, T_AS, T_INSTEADOF, T_CASE];
if (defined('T_NULLSAFE_OBJECT_OPERATOR')) $skipPrev[] = T_NULLSAFE_OBJECT_OPERATOR;
if (defined('T_ENUM')) $skipPrev[] = T_ENUM;
$found = [];
foreach ($list as $p) {
    $lines = file($p);
    $t = @token_get_all(file_get_contents($p));
    $n = count($t);
    for ($i = 0; $i < $n; $i++) {
        if (!is_array($t[$i]) || $t[$i][0] !== T_STRING) continue;
        $name = $t[$i][1];
        $up = strtoupper($name);
        if (in_array($up, ['TRUE','FALSE','NULL','SELF','PARENT','STATIC','SID'])) continue;  // SID: zur Laufzeit
        if (isset($defined[$up]) || isset($userConst[$up])) continue;
        // vorheriges / naechstes bedeutsames Token
        $j = $i - 1; while ($j >= 0 && is_array($t[$j]) && in_array($t[$j][0], [T_WHITESPACE, T_COMMENT, T_DOC_COMMENT])) $j--;
        $k = $i + 1; while ($k < $n && is_array($t[$k]) && in_array($t[$k][0], [T_WHITESPACE, T_COMMENT, T_DOC_COMMENT])) $k++;
        $prev = $t[$j] ?? null; $next = $t[$k] ?? null;
        if (is_array($prev) && in_array($prev[0], $skipPrev)) continue;
        if ($next === '(' || (is_array($next) && $next[0] === T_DOUBLE_COLON)) continue;
        if ($next === ':' && ($prev === ';' || $prev === '{' || $prev === '}' || $prev === ')' )) continue; // Sprungmarke / Rueckgabetyp
        if ($prev === ':' ) continue;                 // Rueckgabetyp
        if (is_array($next) && $next[0] === T_VARIABLE) continue; // Typangabe vor Parameter
        if ($next === '&' || (is_array($next) && $next[0] === T_ELLIPSIS)) continue;
        if ($prev === '?' && is_array($next) && $next[0] === T_VARIABLE) continue;
        if ($prev === '|' || $next === '|') continue; // Union-Typen / catch (A|B $e)
        if (is_array($prev) && $prev[0] === T_NS_SEPARATOR) continue;
        if (is_array($next) && $next[0] === T_NS_SEPARATOR) continue;
        if ($prev === '(' && is_array($t[$j-1] ?? null) && in_array(strtolower($t[$j-1][1] ?? ''), ['catch'])) continue;
        if ($prev === ',' || $prev === '(') {
            // implements A, B  /  use A, B
            $q = $j; while ($q >= 0 && !(is_array($t[$q]) && in_array($t[$q][0], [T_IMPLEMENTS, T_USE, T_CATCH])) && $t[$q] !== ';' && $t[$q] !== '{') $q--;
            if ($q >= 0 && is_array($t[$q])) continue;
        }
        // abgesichert: defined('X') in derselben Zeile (if (defined('X') && X))
        // abgesichert auch im Block darunter: bis zu 6 Zeilen zurueck schauen
        $von = max(0, $t[$i][2] - 7);
        $zeile = implode('', array_slice($lines, $von, $t[$i][2] - $von));
        if (preg_match('/defined\s*\(\s*[\'"]' . preg_quote($name, '/') . '[\'"]/i', $zeile)) continue;
        $found[] = sprintf("%s:%d: %s", $p, $t[$i][2], $name);
    }
}
// kleingeschriebene zuerst (fast immer echte Fehler)
usort($found, function ($a, $b) {
    $la = ctype_lower(substr(strrchr($a, ' '), 1, 1)); $lb = ctype_lower(substr(strrchr($b, ' '), 1, 1));
    return $la === $lb ? strcmp($a, $b) : ($la ? -1 : 1);
});
if ($summary) {
    // je Name: Anzahl und erste Fundstelle
    $byName = [];
    foreach ($found as $f) { $n = substr(strrchr($f, ' '), 1); $byName[$n][] = substr($f, 0, strrpos($f, ':')); }
    uksort($byName, function ($a, $b) { $la = ctype_lower($a[0]); $lb = ctype_lower($b[0]); return $la === $lb ? strcmp($a, $b) : ($la ? -1 : 1); });
    foreach ($byName as $n => $locs) printf("%-36s %4dx  %s\n", $n, count($locs), $locs[0]);
} else {
    foreach ($found as $f) echo "$f\n";
}
fwrite(STDERR, count($found) . " Fundstellen\n");
