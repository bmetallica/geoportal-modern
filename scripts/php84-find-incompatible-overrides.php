<?php
/*
 * Sucht ueberschriebene Methoden, deren Signatur nicht zur Elternklasse passt.
 *
 *     class FPDF     { function Image($file, $x = null, $y = null, ...) }
 *     class FPDF_TPL extends FPDF { function Image($file, $x, $y, ...) }
 *
 * PHP 7 meldete das als Warnung, PHP 8 bricht beim Laden der Klasse ab:
 *   "Declaration of FPDF_TPL::Image(...) must be compatible with FPDF::Image(...)"
 * Gefunden bei einer Migration (Druck/PDF-Erzeugung brach komplett ab).
 *
 * Geprueft wird nach den Regeln, die PHP 8 erzwingt:
 *   - die Kindmethode darf nicht mehr Pflichtparameter haben als die Elternmethode
 *   - sie muss mindestens so viele Parameter annehmen
 *   - Uebergabe per Referenz muss gleich sein
 *   - static darf sich nicht aendern
 * Typangaben werden nicht verglichen (im Bestand praktisch nicht vorhanden).
 *
 *     php scripts/php84-find-incompatible-overrides.php app/mapbender
 */
$root = rtrim($argv[1] ?? 'app/mapbender', '/');
$classes = [];   // name => [parent, file, methods => [name => info]]
$it = new RecursiveIteratorIterator(new RecursiveDirectoryIterator($root, FilesystemIterator::SKIP_DOTS));
foreach ($it as $f) {
    $p = $f->getPathname();
    if (!preg_match('/\.php$/', $p) || preg_match('#/(examples?|unit_testing|_demo|tests?)/#', $p)) continue;
    $t = @token_get_all(file_get_contents($p));
    $n = count($t); $depth = 0; $cls = null; $clsDepth = -1;
    for ($i = 0; $i < $n; $i++) {
        $tok = $t[$i];
        if ($tok === '{' || (is_array($tok) && in_array($tok[0], [T_CURLY_OPEN, T_DOLLAR_OPEN_CURLY_BRACES]))) { $depth++; continue; }
        if ($tok === '}') { $depth--; if ($cls && $depth == $clsDepth) $cls = null; continue; }
        if (!is_array($tok)) continue;
        if ($tok[0] === T_CLASS && !$cls) {
            // anonyme Klassen ueberspringen
            $j = $i + 1; while (is_array($t[$j]) && $t[$j][0] === T_WHITESPACE) $j++;
            if (!is_array($t[$j]) || $t[$j][0] !== T_STRING) continue;
            $name = strtolower($t[$j][1]); $parent = null;
            for ($k = $j; $k < $n && $t[$k] !== '{'; $k++) {
                if (is_array($t[$k]) && $t[$k][0] === T_EXTENDS) {
                    $q = $k + 1; while (is_array($t[$q]) && $t[$q][0] === T_WHITESPACE) $q++;
                    $parent = strtolower(ltrim($t[$q][1], '\\'));
                }
            }
            $cls = $name; $clsDepth = $depth;
            if (!isset($classes[$name])) $classes[$name] = ['parent' => $parent, 'file' => $p, 'display' => $t[$j][1], 'methods' => []];
            continue;
        }
        if ($tok[0] === T_FUNCTION && $cls && $depth == $clsDepth + 1) {
            $j = $i + 1; while (is_array($t[$j]) && $t[$j][0] === T_WHITESPACE) $j++;
            if ($t[$j] === '&') { $j++; while (is_array($t[$j]) && $t[$j][0] === T_WHITESPACE) $j++; }
            if (!is_array($t[$j])) continue;
            $mname = strtolower($t[$j][1]);
            // Modifikatoren davor
            $static = false; $private = false;
            for ($b = $i - 1; $b >= 0 && is_array($t[$b]) && in_array($t[$b][0], [T_WHITESPACE, T_STATIC, T_PUBLIC, T_PROTECTED, T_PRIVATE, T_FINAL, T_ABSTRACT, T_COMMENT, T_DOC_COMMENT]); $b--) {
                if ($t[$b][0] === T_STATIC) $static = true;
                if ($t[$b][0] === T_PRIVATE) $private = true;
            }
            // Parameterliste
            while ($t[$j] !== '(') $j++;
            $params = []; $cur = null; $pd = 0;
            for ($k = $j; $k < $n; $k++) {
                $x = $t[$k];
                if ($x === '(' || $x === '[') { $pd++; if ($pd == 1) continue; }
                if ($x === ')' || $x === ']') { $pd--; if ($pd == 0) { if ($cur) $params[] = $cur; break; } }
                if ($pd != 1) continue;
                if ($x === ',') { if ($cur) $params[] = $cur; $cur = null; continue; }
                if ($x === '&' || (is_array($x) && $x[0] === T_AMPERSAND_FOLLOWED_BY_VAR_OR_VARARG)) { $cur = $cur ?: ['ref' => false, 'opt' => false, 'var' => false]; $cur['ref'] = true; continue; }
                if (is_array($x) && $x[0] === T_ELLIPSIS) { $cur = $cur ?: ['ref' => false, 'opt' => false, 'var' => false]; $cur['var'] = true; continue; }
                if (is_array($x) && $x[0] === T_VARIABLE) { $cur = $cur ?: ['ref' => false, 'opt' => false, 'var' => false]; $cur['name'] = $x[1]; continue; }
                if ($x === '=') { $cur['opt'] = true; continue; }
            }
            $line = $t[$i][2];
            $classes[$cls]['methods'][$mname] = ['params' => $params, 'static' => $static, 'private' => $private, 'line' => $line, 'display' => $t[$j - 0][1] ?? $mname];
        }
    }
}
function sig($m) {
    $req = 0; $tot = 0; $var = false;
    foreach ($m['params'] as $p) { if ($p['var']) { $var = true; continue; } $tot++; if (!$p['opt']) $req++; }
    return [$req, $tot, $var];
}
$found = 0;
foreach ($classes as $cname => $c) {
    foreach ($c['methods'] as $mname => $m) {
        if ($mname === '__construct') continue;              // Konstruktoren sind frei
        $pc = $c['parent']; $seen = 0;
        while ($pc && isset($classes[$pc]) && $seen++ < 20) {
            if (isset($classes[$pc]['methods'][$mname])) {
                $pm = $classes[$pc]['methods'][$mname];
                if ($pm['private']) break;
                [$creq, $ctot, $cvar] = sig($m); [$preq, $ptot, $pvar] = sig($pm);
                $probleme = [];
                if ($creq > $preq) $probleme[] = "mehr Pflichtparameter ($creq statt $preq)";
                if (!$cvar && $ctot < $ptot) $probleme[] = "weniger Parameter ($ctot statt $ptot)";
                for ($k = 0; $k < min(count($m['params']), count($pm['params'])); $k++) {
                    if ($m['params'][$k]['ref'] !== $pm['params'][$k]['ref']) { $probleme[] = "Referenz-Uebergabe bei Parameter " . ($k + 1) . " abweichend"; break; }
                }
                if ($m['static'] !== $pm['static']) $probleme[] = "static abweichend";
                if ($probleme) {
                    $found++;
                    printf("%s:%d  %s::%s()  passt nicht zu %s::%s()  (%s:%d) – %s\n",
                        $c['file'], $m['line'], $c['display'], $mname, $classes[$pc]['display'], $mname,
                        $classes[$pc]['file'], $pm['line'], implode('; ', $probleme));
                }
                break;
            }
            $pc = $classes[$pc]['parent'];
        }
    }
}
fwrite(STDERR, "$found unvertraegliche Ueberschreibungen\n");
