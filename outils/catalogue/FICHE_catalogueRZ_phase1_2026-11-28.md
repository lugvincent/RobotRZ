# DOC-5 — catalogueRZ, phase 1 : mise en place
28/11/2026

## Ce que c'est
`catalogueRZ.json` est la **version opérationnelle de la Table A**. Il est généré depuis `outils/vpiv/TableA_VPIV_EX_corrige.csv` et contient 24 variables, 159 propriétés et 253 lignes. Node-RED le lit en **lecture seule**. Aucun flux existant ne s'en sert encore : la page Diag sera la première à l'utiliser.
Pour chaque propriété, on trouve **tous les champs de la Table A tels quels**, et en plus, quand le texte est clair :
- `min` / `max` : en valeur de **trame**, la valeur réelle étant égale à trame ÷ facteur ;
- `choix` : par exemple `5 = ERREUR` ;
- `unite` / `facteur` : par exemple `deg`, × 10 ;
- `visible` : vrai si la colonne INTERFACE vaut `oui`.

Les champs `constantes` sont **vides** : c'est la phase 2.

| Fichier | Où le ranger (dans `ProjetRZ`) |
|---|---|
| `genere_catalogue.py` | `outils\catalogue\` (nouveau dossier) |
| `test_catalogue.py` | `outils\catalogue\` |
| `catalogueRZ.json` | `node-red\config\` (sur Git) **et** sur le RPi (étape 3) |
| `import_chargement_catalogueRZ.json` | `AA-Doc-horsGit\B - SP - Node-RED\` (sert une fois) |
| `Chargement_catalogueRZ_v1.0.js` | idem (lisible, pour mémoire : c'est le code du nœud importé) |

## Étape 1 — Ranger les fichiers
Range les fichiers comme indiqué dans le tableau.

## Étape 2 (facultative) — Vérifier sur ton PC que le générateur tourne
Dans le terminal de VS Code, depuis `ProjetRZ`, tape une commande à la fois :
1. `python outils\catalogue\genere_catalogue.py outils\vpiv\TableA_VPIV_EX_corrige.csv node-red\config\catalogueRZ.json`
   ✔ Attendu : `catalogueRZ.json écrit : 24 variables, 159 propriétés, 253 lignes`, suivi de 22 avertissements « VPIV+MQTT » (voir la question en fin de fiche).
2. `python outils\catalogue\test_catalogue.py outils\vpiv\TableA_VPIV_EX_corrige.csv node-red\config\catalogueRZ.json`
   ✔ Attendu : `Résultat : 11 réussis, 0 échoués`

Si `python` n'est pas reconnu, passe cette étape : le `catalogueRZ.json` fourni est déjà généré et testé.

## Étape 3 — Déposer le fichier sur le RPi
Il doit aller **dans le même dossier que `globalSave.json`** : `/home/rzServeur/robotRZ/data/`.
Depuis le terminal de VS Code, sur le PC, dans `ProjetRZ` :

`scp node-red\config\catalogueRZ.json rzServeur@192.168.1.40:/home/rzServeur/robotRZ/data/`

Il te demandera le mot de passe du RPi.
🔬 J'ai déduit le nom d'utilisateur `rzServeur` du chemin `/home/rzServeur`. Si ce n'est pas le bon, mets le tien. Si tu préfères, WinSCP ou une session VNC font aussi l'affaire : il suffit que le fichier arrive dans ce dossier.

## Étape 4 — Ajouter le nœud de chargement dans Node-RED
Ici l'import convient, car ce sont **4 nœuds nouveaux** : il n'y a rien à remplacer.
1. Ouvre l'onglet **`Gtion_Init`** et reste dessus.
2. Menu ☰ → **Importer** → choisis `import_chargement_catalogueRZ.json` → **Importer**.
3. Les 4 nœuds suivent la souris : clique dans une zone vide pour les poser. Un commentaire, l'inject « Charger catalogueRZ », la fonction « Chargement catalogueRZ » et un debug apparaissent.
4. **Déployer**.

✔ Attendu, 3 secondes après le déploiement :
- dans le panneau Debug : **« catalogueRZ chargé »** avec `variables: 24, proprietes: 159` ;
- sous le nœud « Chargement catalogueRZ » : un point vert **« 159 propriétés (2026-11-28) »**. Ce nœud n'est pas dans un sous-flux, donc son état s'affiche.

Si le point est jaune avec « fichier absent », le fichier n'est pas dans le bon dossier : refais l'étape 3, puis **clique sur l'inject** pour recharger, sans redéployer.

## Quand la Table A change
1. Régénère : commande 1 de l'étape 2.
2. Recopie : étape 3.
3. Clique sur l'inject « Charger catalogueRZ ».
4. Mets `catalogueRZ.json` sur Git avec la Table A.

---
## Vérifié / à confirmer
✅ 11 contrôles passent : aucune ligne perdue ; tous les champs bruts identiques à la Table A ; cas réels bien interprétés (Sys CPU 0–100 %, Mag 0–3600 en deg × 10, modeRZ avec 5 = ERREUR, Odom.pos laissé brut car son codage est composé) ; même Table A = même catalogue.
✅ Le nœud de chargement, essayé hors Node-RED dans 5 situations (fichier absent, JSON cassé, fichier qui n'est pas un catalogue, fichier correct, réglages `settings.js` absents), réagit à chaque fois par un message clair, sans rien casser.
🔬 Nom d'utilisateur SSH du RPi (étape 3).

## Une question pour toi
Les 22 lignes **Odom** ont `INTERFACE = VPIV+MQTT`, une valeur que la documentation (§ 4.13) ne décrit pas : elle ne connaît que `oui` et `_`. Pour l'instant, je les considère comme **non visibles**. Que voulais-tu dire par là ? Si c'est « visible », je change une ligne du script.
