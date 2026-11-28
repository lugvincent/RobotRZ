#!/usr/bin/env python3
# =============================================================================
# NOM     : test_catalogue.py — contrôles du catalogue produit par genere_catalogue.py
# USAGE   : python test_catalogue.py <TableA.csv> <catalogueRZ.json>
# CONTRÔLES : aucune ligne perdue ; chaque champ brut identique à la Table A ;
#   cas connus interprétés correctement ; déterminisme (2 générations = même contenu).
# VERSION : 1.0 - 28/11/2026 - Vincent Philippe / Claude
# =============================================================================
import csv, json, subprocess, sys, tempfile
from pathlib import Path
src, cat_path = sys.argv[1], sys.argv[2]
cat = json.loads(Path(cat_path).read_text(encoding='utf-8'))
rows = list(csv.DictReader(Path(src).read_text(encoding='utf-8-sig').splitlines(), delimiter=';'))
ok = ko = 0
def test(nom, cond):
    global ok, ko
    print(('  ✓ ' if cond else '  ✗ ') + nom); ok += cond; ko += (not cond)

lignes = {l['ligneTableA']: (v, p, l) for v, dv in cat['variables'].items() for p, dp in dv['proprietes'].items() for l in dp['lignes']}
test(f"aucune ligne perdue ({len(rows)} lignes Table A)", len(lignes) == len(rows))
def brut(x): x = (x or '').strip(); return None if x in ('', '_', '—') else x
ecarts = [n for n, r in enumerate(rows, start=2)
          if (lignes[n][2]['format'], lignes[n][2]['codage'], lignes[n][2]['exemple'], lignes[n][2]['notes'], lignes[n][0], lignes[n][1])
          != (brut(r['FORMAT_VALUE']), brut(r['CODAGE']), brut(r['VPIV_EX']), brut(r['NOTES']), brut(r['VAR']), brut(r['PROP']))]
test("champs bruts identiques à la Table A (VAR, PROP, FORMAT, CODAGE, exemple, notes)", not ecarts)
L = lambda v, p, cat_=None: [l for l in cat['variables'][v]['proprietes'][p]['lignes'] if cat_ is None or l['cat'] == cat_][0]
test("Sys.dataContCpu : 0–100 %", (L('Sys','dataContCpu')['min'], L('Sys','dataContCpu')['max'], L('Sys','dataContCpu')['unite']) == (0, 100, '%'))
test("Mag.DataContMg : 0–3600, deg, facteur 10", (L('Mag','DataContMg')['max'], L('Mag','DataContMg')['unite'], L('Mag','DataContMg')['facteur']) == (3600, 'deg', 10))
test("Gyro.dataContGyro : rad/s × 100, pas de plage inventée", (L('Gyro','dataContGyro')['unite'], L('Gyro','dataContGyro')['facteur'], L('Gyro','dataContGyro')['min']) == ('rad/s', 100, None))
m = L('CfgS', 'modeRZ', 'I')
test("CfgS.modeRZ (A→SP) : 6 choix avec libellés, 5=ERREUR", len(m['choix']) == 6 and m['choix'][5] == {'valeur': '5', 'libelle': 'ERREUR'})
test("Odom.pos : codage composé non interprété (brut seul)", (L('Odom','pos')['unite'], L('Odom','pos')['facteur'], L('Odom','pos')['codage']) == (None, None, 'mm;mm;mrad'))
test("Sys.modeSys visible (INTERFACE oui)", cat['variables']['Sys']['proprietes']['modeSys']['visible'] is True)
test("Appli.zoom : On|Off à l'aller, OK|FAIL au retour", [x['valeur'] for x in L('Appli','zoom','A')['choix']] == ['On','Off'] and [x['valeur'] for x in L('Appli','zoom','I')['choix']] == ['OK','FAIL'])
test("constantes : vide (phase 2)", cat['constantes'] == {})
with tempfile.TemporaryDirectory() as d:
    for i in (1, 2):
        subprocess.run([sys.executable, str(Path(__file__).parent / 'genere_catalogue.py'), src, f'{d}/c{i}.json'], check=True, capture_output=True)
    a, b = (json.loads(Path(f'{d}/c{i}.json').read_text(encoding='utf-8')) for i in (1, 2))
    a['_entete'].pop('genereLe'); b['_entete'].pop('genereLe')
    test("déterministe (hors date de génération)", a == b)
print(f"\nRésultat : {ok} réussis, {ko} échoués"); sys.exit(1 if ko else 0)
