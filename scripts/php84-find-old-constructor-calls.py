#!/usr/bin/env python3
"""
Sucht Aufrufe alter Konstruktornamen, deren Methode es nicht mehr gibt.

    class pdf_parser { function __construct($f) {...} }      // frueher: function pdf_parser()
    class fpdi_pdf_parser extends pdf_parser {
        function __construct(...) { parent::pdf_parser($f); }  // -> Fatal unter PHP 8
    }

php84-fix-old-constructors.py benennt PHP-4-Konstruktoren in __construct um,
Aufrufe wie parent::Elternklasse() oder $this->Klasse() bleiben dabei stehen
und enden mit "Call to undefined method". Gefunden bei einer Migration
(Druck mit PDF-Vorlage).

    scripts/php84-find-old-constructor-calls.py app/mapbender
"""
import re
import pathlib
import sys
root=pathlib.Path(sys.argv[1] if len(sys.argv)>1 else 'app/mapbender')
found=0
SKIP=re.compile(r"/(examples?|unit_testing|_demo|tests?)/")
files=[p for p in root.rglob('*.php') if not SKIP.search('/'+str(p))]
info={}  # class -> list of (parent, methods, file)
bodies=[]
for p in files:
    t=p.read_text(errors='ignore')
    t=re.sub(r'/\*.*?\*/', lambda m: '\n'*m.group(0).count('\n'), t, flags=re.S)
    t=re.sub(r'(?m)(^|[^:"\'])//[^\n]*', r'\1', t)
    t=re.sub(r'(?m)^\s*#[^\n]*', '', t)
    ms=list(re.finditer(r'\bclass\s+(\w+)(?:\s+extends\s+(\w+))?[^{;]*\{',t,re.I))
    for i,m in enumerate(ms):
        end=ms[i+1].start() if i+1<len(ms) else len(t)
        body=t[m.end():end]
        meth={x.lower() for x in re.findall(r'function\s+&?\s*(\w+)\s*\(',body,re.I)}
        info.setdefault(m.group(1).lower(),[]).append(((m.group(2) or '').lower(),meth,p))
        bodies.append((m.group(1).lower(),(m.group(2) or '').lower(),body,p,t[:m.end()].count('\n')))
def pick(c,near):
    cands=info.get(c,[])
    if not cands: return None
    same=[x for x in cands if x[2].parent==near.parent]
    return (same or cands)[0]
def has(c,meth,near):
    for _ in range(20):
        if not c: return False
        e=pick(c,near)
        if not e: return None
        if meth in e[1]: return True
        c=e[0]; near=e[2]
    return False
for c,par,body,p,off in bodies:
    for m in re.finditer(r'(parent\s*::|\$this\s*->|\b(\w+)\s*::)\s*(\w+)\s*\(',body):
        name=m.group(3).lower()
        anc=[c]; x=par; near=p
        while x and len(anc)<20:
            anc.append(x); e=pick(x,near)
            if not e: break
            x=e[0]; near=e[2]
        if name in anc and has(c,name,p) is False:
            found+=1
            print(f"{p}:{off+body[:m.start()].count(chr(10))+1}: {m.group(0)}  (alter Konstruktorname, Methode gibt es nicht mehr -> parent::__construct)")

print(f"{found} Aufrufe alter Konstruktornamen", file=sys.stderr)
