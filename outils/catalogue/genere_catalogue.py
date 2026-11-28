#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# =============================================================================
# NOM      : genere_catalogue.py
# CHEMIN   : ProjetRZ/outils/catalogue/genere_catalogue.py
#
# OBJECTIF
# --------
#   Produire catalogueRZ.json, la version « opérationnelle » de la Table A :
#   un fichier JSON en LECTURE SEULE, lu par Node-RED (page Diag, futurs flows
#   de gestion des capteurs/actionneurs) pour connaître, pour chaque propriété
#   VPIV : sa plage ou ses choix possibles, son unité et son facteur d'échelle,
#   son sens de circulation, si elle doit être visible dans l'interface...
#   Décision de Vincent du 28/11/2026 (catalogue séparé, enrichedVars intact).
#
# CONTENU DU FICHIER PRODUIT
# --------------------------
#   {
#     "_entete":    qui l'a produit, quand, depuis quelle Table A (empreinte),
#                   combien de variables/propriétés, avertissements ;
#     "variables":  { VAR: { "proprietes": { PROP: {
#                       "visible":  true si au moins une ligne INTERFACE = oui,
#                       "lignes":   [ une entrée par ligne de la Table A ] } } } },
#     "constantes": {}   <- PHASE 2 (constantes de calibrage cachées dans le code,
#                           avec leur emplacement). Vide pour l'instant.
#   }
#   Une même propriété a souvent PLUSIEURS lignes dans la Table A (la commande
#   SP->SE en CAT=V, l'accusé de réception SE->SP en CAT=I...) qui n'ont pas
#   forcément le même format (ex. Appli.zoom : On|Off à l'aller, OK|FAIL au
#   retour). On garde donc toutes les lignes, chacune avec ses propres champs.
#
# RÈGLES DE FIABILITÉ
# -------------------
#   1. Aucune information n'est perdue : chaque champ de la Table A est recopié
#      tel quel (« brut »). Les champs « interprétés » (min, max, choix, unité,
#      facteur) sont un PLUS, calculés seulement quand le texte est clair.
#   2. Quand le texte n'est pas interprétable sans risque, le champ interprété
#      vaut null : le consommateur se rabat sur le brut. On ne devine jamais.
#   3. La Table A n'est jamais modifiée (lecture seule).
#   4. Le fichier produit est déterministe : même Table A -> même contenu
#      (seule la date de génération change).
#
# ARTICULATION
# ------------
#   Entrée  : outils/vpiv/TableA_VPIV_EX_corrige.csv  (Table A de référence au
#             28/11/2026 : séparateur « ; », UTF-8 avec BOM, 15 colonnes)
#   Sortie  : node-red/config/catalogueRZ.json  (versionné dans Git) puis copié
#             sur le RPi dans /home/rzServeur/robotRZ/data/catalogueRZ.json
#   Lu par  : nœud « Chargement catalogueRZ » (onglet Gtion_Init) -> global.catalogueRZ
#   Doc     : docs/tables_RZ_descripteur.md (§4 : sens de chaque colonne)
#
# UTILISATION (depuis la racine ProjetRZ)
# ---------------------------------------
#   python outils/catalogue/genere_catalogue.py  outils/vpiv/TableA_VPIV_EX_corrige.csv  node-red/config/catalogueRZ.json
#   -> affiche un résumé et les avertissements ; code de sortie 0 si tout va bien.
#
# PRÉCAUTIONS
# -----------
#   - min / max sont en valeur de TRAME (ex. Mag.DataContMg 0–3600 en deg × 10,
#     soit 0–360 °) : la valeur réelle s'obtient en divisant par « facteur ».
#   - Relancer ce script À CHAQUE modification de la Table A, puis recopier le
#     fichier sur le RPi et redéployer (ou relancer le chargement).
#   - La valeur INTERFACE « VPIV+MQTT » (22 lignes) n'est pas décrite dans
#     tables_RZ_descripteur.md §4.13 : elle est recopiée telle quelle et
#     signalée en avertissement ; elle ne rend PAS la propriété « visible ».
#
# VERSION : 1.0 - 28/11/2026 - Vincent Philippe / Claude
# =============================================================================

import csv
import hashlib
import json
import re
import sys
from collections import OrderedDict
from datetime import datetime
from pathlib import Path

VERSION_GENERATEUR = "genere_catalogue.py v1.0"
COLONNES_ATTENDUES = ['SOURCE', 'VAR', 'PROP', 'CAT', 'TYPE', 'FORMAT_VALUE', 'CODAGE', 'DIRECTION',
                      'INSTANCE', 'COMPLEXE', 'CYCLE', 'NATURE', 'INTERFACE', 'VPIV_EX', 'NOTES']

# ══ SECTION 1 : PETITS OUTILS ═══════════════════════════════════════════════

def propre(texte):
    """Nettoie une cellule : espaces aux bords ; '_' et '—' (case vide voulue) -> None."""
    t = (texte or '').strip()
    return None if t in ('', '_', '—') else t


def nombre(texte):
    """'100' -> 100 ; '-90' -> -90 ; '+90' -> 90 ; '1.5' -> 1.5 ; sinon None."""
    t = texte.strip().replace('+', '')
    if re.fullmatch(r'-?\d+', t):
        return int(t)
    if re.fullmatch(r'-?\d+\.\d+', t):
        return float(t)
    return None


# ══ SECTION 2 : INTERPRÉTATION DE FORMAT_VALUE (plage ou choix) ═════════════
# Renvoie un dict { "min", "max", "choix" } dont les champs inconnus valent None.

def interpreter_format(type_, fmt):
    res = {'min': None, 'max': None, 'choix': None}
    if fmt is None:
        return res
    f = fmt.strip()

    # 2a. Plage « a–b » ou « a-b » ou « a..b » (tiret long, court ou deux points)
    m = re.fullmatch(r'(-?\d+(?:\.\d+)?)\s*(?:–|-|\.\.)\s*(-?\d+(?:\.\d+)?)', f)
    if m and type_ == 'number':
        res['min'], res['max'] = nombre(m.group(1)), nombre(m.group(2))
        return res

    # 2b. « +90 à -90 » (bornes dans n'importe quel ordre)
    m = re.fullmatch(r'([+-]?\d+)\s*à\s*([+-]?\d+)', f)
    if m and type_ == 'number':
        a, b = nombre(m.group(1)), nombre(m.group(2))
        res['min'], res['max'] = min(a, b), max(a, b)
        return res

    # 2c. Borne seule : « ≥ 0 », « > 0 », « ≤ 10 », « < 10 »
    m = re.fullmatch(r'(≥|>=|>|≤|<=|<)\s*(-?\d+(?:\.\d+)?)', f)
    if m and type_ == 'number':
        op, v = m.group(1), nombre(m.group(2))
        if op in ('≥', '>='):
            res['min'] = v
        elif op == '>':
            res['min'] = v          # borne stricte : on garde la borne, le brut dit « > »
        elif op in ('≤', '<='):
            res['max'] = v
        else:
            res['max'] = v
        return res

    # 2d. Liste de choix « A|B|C » ou « 0=ARRET|1=VEILLE » (enum et boolean)
    #     On refuse les listes qui contiennent un gabarit (<...>, '...') ou des
    #     espaces/parenthèses : texte descriptif, pas une liste exhaustive.
    if type_ in ('enum', 'boolean'):
        morceaux = [x.strip() for x in f.split('|')]          # une valeur seule (« OK ») donne une liste d'un choix
        if all(re.fullmatch(r'[A-Za-z0-9_.+\-]+(=[A-Za-z0-9_.+\-]+)?', x) for x in morceaux):
            choix = []
            for x in morceaux:
                if '=' in x:
                    v, lib = x.split('=', 1)
                    choix.append({'valeur': v, 'libelle': lib})
                else:
                    choix.append({'valeur': x, 'libelle': x})
            res['choix'] = choix
        return res

    return res   # texte libre, gabarit, « voir COMPLEXE » : seul le brut fait foi


# ══ SECTION 3 : INTERPRÉTATION DE CODAGE (unité et facteur) ══════════════════
# « deg × 10 » -> unité deg, facteur 10 : valeur réelle = valeur trame / 10
# « %»        -> unité %, facteur 1
# « ×1000 »   -> pas d'unité, facteur 1000
# Codages composés (« mm;mm;mrad », « ms/ms/ms/ADC ») ou commentés -> None (brut seul).

def interpreter_codage(cod):
    res = {'unite': None, 'facteur': None}
    if cod is None:
        return res
    c = cod.strip()
    # Codage composé ou commenté : on ne l'interprète pas (le brut fait foi).
    compose = (';' in c or '(' in c
               or c.lower().startswith('voir') or c.startswith('même')
               or ('/' in c and not re.fullmatch(r'[A-Za-zµ°]+/s(\s*[×x]\s*\d+)?', c)))   # « rad/s × 100 » reste simple
    if compose:
        return res
    m = re.fullmatch(r'(.*?)\s*[×x]\s*(\d+)', c)
    if m:
        res['unite'] = m.group(1).strip() or None
        res['facteur'] = int(m.group(2))
        return res
    if re.fullmatch(r'[A-Za-zµ°%/]+', c):
        res['unite'], res['facteur'] = c, 1
    return res


# ══ SECTION 4 : LECTURE DE LA TABLE A ════════════════════════════════════════

def lire_table(chemin):
    brut = Path(chemin).read_bytes()
    empreinte = hashlib.sha256(brut).hexdigest()[:16]
    texte = brut.decode('utf-8-sig')
    lecteur = csv.DictReader(texte.splitlines(), delimiter=';')
    if lecteur.fieldnames != COLONNES_ATTENDUES:
        sys.exit(f"ARRÊT : colonnes inattendues dans {chemin}\n  lues    : {lecteur.fieldnames}\n  prévues : {COLONNES_ATTENDUES}")
    return list(lecteur), empreinte


# ══ SECTION 5 : CONSTRUCTION DU CATALOGUE ════════════════════════════════════

def construire(lignes, nom_source, empreinte):
    variables = OrderedDict()
    avertissements = []
    nb_lignes = 0

    for num, l in enumerate(lignes, start=2):          # start=2 : n° de ligne dans le tableur (1 = en-tête)
        var, prop = propre(l['VAR']), propre(l['PROP'])
        if not var or not prop:
            avertissements.append(f"ligne {num} ignorée : VAR ou PROP vide")
            continue
        nb_lignes += 1
        type_ = propre(l['TYPE'])
        fmt, cod = propre(l['FORMAT_VALUE']), propre(l['CODAGE'])
        interface = propre(l['INTERFACE'])
        if interface not in (None, 'oui'):
            avertissements.append(f"ligne {num} {var}.{prop} : INTERFACE « {interface} » non décrite (§4.13) — non visible")

        entree = OrderedDict([
            ('ligneTableA', num),
            ('source', propre(l['SOURCE'])),
            ('cat', propre(l['CAT'])),
            ('direction', propre(l['DIRECTION'])),
            ('instance', propre(l['INSTANCE'])),
            ('type', type_),
            ('format', fmt),                               # brut, fait foi
            ('codage', cod),                               # brut, fait foi
            ('cycle', propre(l['CYCLE'])),
            ('nature', propre(l['NATURE'])),
            ('interface', interface),
            ('complexe', propre(l['COMPLEXE'])),
            ('exemple', propre(l['VPIV_EX'])),
            ('notes', propre(l['NOTES'])),
        ])
        entree.update(interpreter_format(type_, fmt))     # min, max, choix (ou None)
        entree.update(interpreter_codage(cod))            # unite, facteur (ou None)

        v = variables.setdefault(var, OrderedDict([('proprietes', OrderedDict())]))
        p = v['proprietes'].setdefault(prop, OrderedDict([('visible', False), ('lignes', [])]))
        p['lignes'].append(entree)
        if interface == 'oui':
            p['visible'] = True

    nb_props = sum(len(v['proprietes']) for v in variables.values())
    entete = OrderedDict([
        ('nom', 'catalogueRZ'),
        ('role', "Version opérationnelle de la Table A, en lecture seule, pour Node-RED (page Diag, flows de gestion). "
                 "Ne pas modifier à la main : régénérer avec outils/catalogue/genere_catalogue.py."),
        ('sourceTableA', nom_source),
        ('empreinteTableA', empreinte),
        ('genereLe', datetime.now().isoformat(timespec='seconds')),
        ('generateur', VERSION_GENERATEUR),
        ('nbVariables', len(variables)),
        ('nbProprietes', nb_props),
        ('nbLignes', nb_lignes),
        ('conventions', OrderedDict([
            ('min_max', "Exprimés en valeur de TRAME (brute), comme FORMAT_VALUE. Valeur réelle = brute / facteur."),
            ('facteur', "Issu de CODAGE « unité × N » : la trame porte réel × N. facteur 1 = pas de transformation."),
            ('null', "Champ interprété inconnu ou non interprétable sans risque : se reporter au champ brut (format, codage)."),
            ('ligneTableA', "Numéro de ligne dans le tableur (1 = en-tête), pas le numéro de ligne physique du CSV."),
        ])),
        ('avertissements', avertissements),
    ])
    return OrderedDict([('_entete', entete), ('variables', variables), ('constantes', OrderedDict())])


# ══ SECTION 6 : PROGRAMME PRINCIPAL ══════════════════════════════════════════

def main():
    if len(sys.argv) != 3:
        sys.exit("Usage : genere_catalogue.py <TableA.csv> <catalogueRZ.json>")
    src, dst = sys.argv[1], sys.argv[2]
    lignes, empreinte = lire_table(src)
    cat = construire(lignes, Path(src).name, empreinte)
    Path(dst).write_text(json.dumps(cat, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')

    e = cat['_entete']
    toutes = [li for v in cat['variables'].values() for p in v['proprietes'].values() for li in p['lignes']]
    print(f"catalogueRZ.json écrit : {e['nbVariables']} variables, {e['nbProprietes']} propriétés, {e['nbLignes']} lignes")
    print(f"  plages interprétées : {sum(1 for x in toutes if x['min'] is not None or x['max'] is not None)}")
    print(f"  listes de choix     : {sum(1 for x in toutes if x['choix'])}")
    print(f"  unités interprétées : {sum(1 for x in toutes if x['unite'] or x['facteur'])}")
    print(f"  propriétés visibles : {sum(1 for v in cat['variables'].values() for p in v['proprietes'].values() if p['visible'])}")
    print(f"  avertissements      : {len(e['avertissements'])}")
    for a in e['avertissements'][:30]:
        print('   - ' + a)


if __name__ == '__main__':
    main()
