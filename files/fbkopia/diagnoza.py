#!/usr/bin/env python3
# Diagnoza bazy po tescie odtworzenia (fbkopia.yml): uruchamiana na PBS, gdy zwykle odtworzenie kopii
# sie nie udalo, a odtworzenie z -i (bez indeksow) tak. Pracuje na TESTOWEJ bazie (test.fdb), nie na produkcji.
# Sprawdza wszystko naraz (gbak zatrzymuje sie na pierwszym bledzie):
#   - indeksy unikalne (PK/UNIQUE): proba aktywacji, przy bledzie lista zduplikowanych wartosci klucza,
#   - klucze obce: proba aktywacji, przy bledzie liczba i przyklady osieroconych wierszy,
#   - kolumny NOT NULL: liczba pustych wartosci (+ przyklady kluczy wierszy),
#   - dodatkowe tabele bez klucza (np. LOG.REC_ID): liczba powtorzen.
# Wynik: JSON na stdout. Uzycie: diagnoza.py <test.fdb> [TABELA.KOLUMNA ...]
import json, os, subprocess, sys, tempfile, time

ISQL = os.path.join(os.environ.get('FIREBIRD', '/opt/firebird25'), 'bin', 'isql')
DB = sys.argv[1]
DODATKOWE = [a.split('.', 1) for a in sys.argv[2:] if '.' in a]
PRZYKLADY = 10


def q(name):
    return '"' + name.replace('"', '""') + '"'


def sql(text, ddl=False):
    with tempfile.NamedTemporaryFile('w', suffix='.sql', delete=False, dir=os.environ.get('FIREBIRD_TMP')) as f:
        f.write(('SET AUTODDL ON;\n' if ddl else '') + 'SET HEADING OFF;\nSET LIST OFF;\n' + text + '\nCOMMIT;\n')
        path = f.name
    try:
        r = subprocess.run([ISQL, '-q', '-m', '-ch', 'UTF8', '-i', path, DB], capture_output=True, text=True, errors='replace')
    finally:
        os.unlink(path)
    return [l.rstrip() for l in r.stdout.splitlines()]


def rows(text, ddl=False):
    """wiersze zaczynajace sie od 'R|' (separator |)"""
    return [l.strip()[2:].split('|') for l in sql(text, ddl) if l.strip().startswith('R|')]


def aktywuj(indeksy):
    """ALTER INDEX ... ACTIVE dla kazdego; zwraca {indeks: tekst_bledu} dla nieudanych"""
    if not indeksy:
        return {}
    s = []
    for i in indeksy:
        s.append(f"SELECT 'MARK|{i}' FROM RDB$DATABASE;\nALTER INDEX {q(i)} ACTIVE;\nCOMMIT;")
    bledy, biez = {}, None
    for l in sql('\n'.join(s), ddl=True):
        t = l.strip()
        if t.startswith('MARK|'):
            biez = t[5:]
        elif biez and t and not t.startswith('SQL>'):
            bledy.setdefault(biez, []).append(t)
    return {k: ' '.join(v)[:400] for k, v in bledy.items()}


t0 = time.time()
wynik = {'unikalne': [], 'obce': [], 'nulle': [], 'dodatkowe': [], 'statystyka': {}}

# --- metadane -------------------------------------------------------------------------------------
idx = rows("""SELECT 'R|'||TRIM(i.RDB$INDEX_NAME)||'|'||TRIM(i.RDB$RELATION_NAME)||'|'||COALESCE(TRIM(c.RDB$CONSTRAINT_TYPE),'')
  ||'|'||COALESCE(i.RDB$UNIQUE_FLAG,0)||'|'||COALESCE(TRIM(c.RDB$CONSTRAINT_NAME),'')||'|'||COALESCE(TRIM(i.RDB$FOREIGN_KEY),'')
FROM RDB$INDICES i LEFT JOIN RDB$RELATION_CONSTRAINTS c ON c.RDB$INDEX_NAME = i.RDB$INDEX_NAME
WHERE COALESCE(i.RDB$SYSTEM_FLAG,0) = 0 AND i.RDB$INDEX_INACTIVE = 1;""")
seg = {}
for i, f in rows("SELECT 'R|'||TRIM(RDB$INDEX_NAME)||'|'||TRIM(RDB$FIELD_NAME) FROM RDB$INDEX_SEGMENTS ORDER BY RDB$INDEX_NAME, RDB$FIELD_POSITION;"):
    seg.setdefault(i, []).append(f)
pk_tabeli = {}
for i, tab, typ, uniq, cn, fk in idx:
    if typ == 'PRIMARY KEY':
        pk_tabeli[tab] = seg.get(i, [])
for i, tab, typ, uniq, cn, fk in rows("""SELECT 'R|'||TRIM(i.RDB$INDEX_NAME)||'|'||TRIM(i.RDB$RELATION_NAME)||'|PRIMARY KEY|1||'
FROM RDB$INDICES i JOIN RDB$RELATION_CONSTRAINTS c ON c.RDB$INDEX_NAME = i.RDB$INDEX_NAME
WHERE c.RDB$CONSTRAINT_TYPE = 'PRIMARY KEY' AND COALESCE(i.RDB$SYSTEM_FLAG,0) = 0;"""):
    pk_tabeli.setdefault(tab, seg.get(i, []))

wynik['statystyka']['indeksow_nieaktywnych_po_odtworzeniu'] = len(idx)


def klucz_sql(tab, alias=''):
    """wyrazenie z wartoscia klucza glownego wiersza (do przykladow)"""
    cols = pk_tabeli.get(tab)
    if not cols:
        return "'DB_KEY '||" + (alias + '.' if alias else '') + 'RDB$DB_KEY'
    return "||', '||".join(f"'{c}='||COALESCE(CAST({alias + '.' if alias else ''}{q(c)} AS VARCHAR(60)),'NULL')" for c in cols)


# --- 1. indeksy unikalne (PK / UNIQUE / unikalne bez ograniczenia) --------------------------------
unik = [r for r in idx if r[3] == '1']
bledy = aktywuj([r[0] for r in unik])
wynik['statystyka']['indeksow_unikalnych'] = len(unik)
for i, tab, typ, uniq, cn, fk in unik:
    if i not in bledy:
        continue
    cols = seg.get(i, [])
    # natural scan (indeks jest nieaktywny) - +0 / ||'' nie jest potrzebne
    lista = ', '.join(q(c) for c in cols)
    wart = "||', '||".join(f"'{c}='||COALESCE(CAST({q(c)} AS VARCHAR(60)),'NULL')" for c in cols)
    gr = rows(f"SELECT 'R|'||COUNT(*) FROM (SELECT {lista} FROM {q(tab)} WHERE {' AND '.join(q(c)+' IS NOT NULL' for c in cols)} GROUP BY {lista} HAVING COUNT(*) > 1);")
    ex = rows(f"SELECT FIRST {PRZYKLADY} 'R|'||{wart}||'|'||COUNT(*) FROM {q(tab)} WHERE {' AND '.join(q(c)+' IS NOT NULL' for c in cols)} GROUP BY {lista} HAVING COUNT(*) > 1;")
    # pusty klucz glowny (kolumna PK bez flagi NOT NULL w metadanych - kontrola NOT NULL tego nie widzi)
    puste, puste_ex = 0, []  # bez przykladow: RDB$DB_KEY to dane binarne
    if typ == 'PRIMARY KEY':
        war = ' OR '.join(q(c) + ' IS NULL' for c in cols)
        p = rows(f"SELECT 'R|'||COUNT(*) FROM {q(tab)} WHERE {war};")
        puste = int(p[0][0]) if p and p[0][0].isdigit() else 0
    wynik['unikalne'].append({'tabela': tab, 'indeks': i, 'ograniczenie': cn, 'typ': typ or 'UNIQUE INDEX',
                              'pustych_w_kluczu': puste, 'puste_przyklady': puste_ex,
                              'kolumny': cols, 'zduplikowanych_wartosci': int(gr[0][0]) if gr else None,
                              'przyklady': [{'klucz': e[0], 'wierszy': int(e[1])} for e in ex], 'blad': bledy[i]})

# --- 2. klucze obce -------------------------------------------------------------------------------
obce = [r for r in idx if r[2] == 'FOREIGN KEY']
bledy = aktywuj([r[0] for r in obce])
wynik['statystyka']['kluczy_obcych'] = len(obce)
par_tab = {r[0]: r[1] for r in rows("SELECT 'R|'||TRIM(RDB$INDEX_NAME)||'|'||TRIM(RDB$RELATION_NAME) FROM RDB$INDICES WHERE COALESCE(RDB$SYSTEM_FLAG,0)=0;")}
for i, tab, typ, uniq, cn, fk in obce:
    if i not in bledy:
        continue
    cols, pcols, ptab = seg.get(i, []), seg.get(fk, []), par_tab.get(fk, '?')
    nn = ' AND '.join(f'c.{q(c)} IS NOT NULL' for c in cols)
    join = ' AND '.join(f'p.{q(pc)} = c.{q(c)}' for c, pc in zip(cols, pcols))
    wart = "||', '||".join(f"'{c}='||CAST(c.{q(c)} AS VARCHAR(60))" for c in cols)
    ile = rows(f"SELECT 'R|'||COUNT(*) FROM {q(tab)} c WHERE {nn} AND NOT EXISTS (SELECT 1 FROM {q(ptab)} p WHERE {join});")
    ex = rows(f"SELECT FIRST {PRZYKLADY} 'R|'||{klucz_sql(tab, 'c')}||'|'||{wart} FROM {q(tab)} c WHERE {nn} AND NOT EXISTS (SELECT 1 FROM {q(ptab)} p WHERE {join});")
    wynik['obce'].append({'tabela': tab, 'ograniczenie': cn, 'kolumny': cols, 'tabela_nadrzedna': ptab,
                          'osieroconych_wierszy': int(ile[0][0]) if ile else None,
                          'przyklady': [{'wiersz': e[0], 'wartosc': e[1]} for e in ex], 'blad': bledy[i]})

# --- 3. NOT NULL ------------------------------------------------------------------------------------
nnk = {}
for tab, col in rows("""SELECT 'R|'||TRIM(rf.RDB$RELATION_NAME)||'|'||TRIM(rf.RDB$FIELD_NAME)
FROM RDB$RELATION_FIELDS rf JOIN RDB$RELATIONS r ON r.RDB$RELATION_NAME = rf.RDB$RELATION_NAME
JOIN RDB$FIELDS f ON f.RDB$FIELD_NAME = rf.RDB$FIELD_SOURCE
WHERE COALESCE(r.RDB$SYSTEM_FLAG,0) = 0 AND r.RDB$VIEW_BLR IS NULL AND f.RDB$COMPUTED_BLR IS NULL
  AND (rf.RDB$NULL_FLAG = 1 OR f.RDB$NULL_FLAG = 1);"""):
    nnk.setdefault(tab, []).append(col)
wynik['statystyka']['kolumn_not_null'] = sum(len(v) for v in nnk.values())
for tab, cols in sorted(nnk.items()):
    expr = "||'|'||".join(f"SUM(IIF({q(c)} IS NULL,1,0))" for c in cols)
    r = rows(f"SELECT 'R|'||{expr} FROM {q(tab)};")
    if not r:
        continue
    for c, n in zip(cols, r[0]):
        if n.strip().isdigit() and int(n) > 0:
            ex = rows(f"SELECT FIRST {PRZYKLADY} 'R|'||{klucz_sql(tab)} FROM {q(tab)} WHERE {q(c)} IS NULL;")
            wynik['nulle'].append({'tabela': tab, 'kolumna': c, 'pustych': int(n), 'przyklady': [e[0] for e in ex]})

# --- 4. dodatkowe kontrole (tabele bez klucza, np. LOG.REC_ID) -------------------------------------
for tab, col in DODATKOWE:
    r = rows(f"SELECT 'R|'||COUNT(*)||'|'||COALESCE(SUM(n - 1),0) FROM (SELECT COUNT(*) n FROM {q(tab)} GROUP BY {q(col)} HAVING COUNT(*) > 1);")
    if r and r[0][0].isdigit() and int(r[0][0]) > 0:
        wynik['dodatkowe'].append({'tabela': tab, 'kolumna': col, 'powtorzonych_wartosci': int(r[0][0]), 'nadmiarowych_wierszy': int(r[0][1])})

wynik['statystyka']['sekund'] = int(time.time() - t0)
print(json.dumps(wynik, ensure_ascii=False))
