#!/bin/bash
# =============================================================================
# SCRIPT  : rz_capteurs_flux.sh
# CHEMIN  : ~/robotRZ-smartSE/termux/scripts/sensors/rz_capteurs_flux.sh
#
# OBJECTIF
# --------
# SEUL lecteur des capteurs physiques du téléphone pour tout SE, et lecteur
# À LA DEMANDE : il ne tourne que si au moins un usage a besoin d'un capteur,
# et il ne lit que les capteurs demandés (économie de batterie et de processeur
# sur le smartphone SE).
#     fifo/capteurs/gyro.json   ->  [gx, gy, gz]   (rad/s, valeurs brutes Android)
#     fifo/capteurs/mag.json    ->  [mx, my, mz]   (µT,    valeurs brutes Android)
# Les managers (rz_gyro_manager.sh, rz_mg_manager.sh) lisent ces fichiers ; ils
# ne lancent JAMAIS termux-sensor eux-mêmes.
#
# UTILISATION (trois commandes)
# -----------------------------
#   bash rz_capteurs_flux.sh ajuster
#       Commande normale, appelée par rz_start.sh et rz_state-manager.sh.
#       Calcule les capteurs NÉCESSAIRES d'après les modes en vigueur :
#         modeGyro != OFF  ->  « Gyroscope »
#         modeMg   != OFF  ->  « Magnetometer »
#       (modes lus dans config/gyro_runtime.json et mag_runtime.json, à défaut
#       dans courant_init.json : MÊME source et même ordre que les managers).
#       Puis :
#         rien de nécessaire          -> lecteur arrêté, capteurs libérés ;
#         même liste que l'actuelle   -> on ne touche à rien (pas de coupure) ;
#         liste différente            -> lecteur arrêté puis relancé avec la
#                                        nouvelle liste (coupure d'environ 1 s).
#   bash rz_capteurs_flux.sh arreter
#       Arrête le lecteur et libère les capteurs (« termux-sensor -c »).
#   bash rz_capteurs_flux.sh lire "Gyroscope,Magnetometer"
#       Boucle de lecture elle-même. Lancée UNIQUEMENT par « ajuster », en
#       arrière-plan ; ne pas l'appeler à la main sauf pour un essai.
#
# POURQUOI UN SEUL LECTEUR (constaté sur le Doro le 28/11/2026)
# ------------------------------------------------------------
# 1. « termux-sensor -n 1 » (lecture à la demande) renvoie le plus souvent « {} »
#    et met plus d'une seconde.
# 2. termux-sensor n'est pas un programme unique : c'est un script qui en lance
#    d'autres et qui inscrit une demande auprès de l'application Termux:API.
#    Arrêter un manager laissait ces inscriptions actives : après quelques
#    relances, 10 sessions se disputaient les capteurs et plus aucune ne
#    recevait de mesure. Seul « termux-sensor -c » remet tout à zéro, mais il
#    libère TOUS les capteurs : on ne peut donc l'utiliser que si UN SEUL
#    programme s'en sert. C'est le rôle de ce script.
#
# DESCRIPTION DE LA BOUCLE « lire »
# ---------------------------------
# - Au démarrage et à l'arrêt : arrêt de tout termux-sensor restant + « -c ».
# - termux-sensor -s "<liste>" -d $DELAI_MS
#     | jq : une ligne « gyro [..] » ou « mag [..] » par mesure reçue
#     | écriture atomique (fichier .tmp puis renommage) du fichier du capteur.
#   Les variantes « Uncalibrated » et « Wakeup » sont écartées.
#   Si termux-sensor s'arrête, nettoyage puis relance au bout de 2 s.
# - Fraîcheur : les managers jugent eux-mêmes une mesure périmée par la date de
#   modification du fichier (plus de 2 s = capteur muet).
#
# ARTICULATION
# ------------
#   Appelé par : rz_start.sh 1.5      (« ajuster » au démarrage, après check_config,
#                                     « arreter » dans --stop)
#                rz_state-manager.sh 2.1 (« ajuster » après chaque ordre Gyro/Mag
#                                     appliqué, AVANT de relancer le manager)
#   Lu par     : rz_gyro_manager.sh 2.3, rz_mg_manager.sh 2.3
#   Fichiers   : fifo/capteurs/gyro.json, mag.json   (mesures)
#                fifo/capteurs/lecteur.pid           (PID de la boucle « lire »)
#                fifo/capteurs/lecteur.liste         (capteurs qu'elle lit)
#   Journal    : logs/capteurs_flux.log  (démarrages, arrêts, interruptions ;
#                pas une ligne par mesure)
#
# AJOUTER UN USAGE (odométrie, boussole...) PLUS TARD
# ---------------------------------------------------
#   Il suffit de compléter capteurs_necessaires() : un capteur est lu dès qu'AU
#   MOINS un usage en a besoin. Aucun autre script ne doit appeler termux-sensor.
#
# PRÉCAUTIONS
# -----------
# - Une seule boucle « lire » à la fois : « ajuster » s'en charge (fichier PID).
# - Aucun autre script SE ne doit appeler termux-sensor (rz_sys_monitor.sh v4.1
#   lit la température dans /sys, le Doro n'a pas de capteur « Temperature »).
# - Les noms de capteurs sont cherchés en partie et sans tenir compte des
#   majuscules ; liste du téléphone : « termux-sensor -l ».
# - Cadence fixe (DELAI_MS) quand le lecteur tourne : choix A de Vincent du
#   29/11/2026 ; une cadence qui suivrait freqCont reste possible plus tard.
#
# AUTEUR  : Vincent Philippe / Claude
# VERSION : 1.1  (29/11/2026) : lecteur À LA DEMANDE (remarque de Vincent :
#           ne pas faire tourner une tâche de fond inutile sur le smartphone).
#           Commandes ajuster / arreter / lire ; liste des capteurs calculée
#           d'après les modes Gyro et Mag.
# VERSION PRÉCÉDENTE : 1.0  (28/11/2026) : lecteur permanent des deux capteurs
#           (jamais déployé).
# =============================================================================

# ── Chemins ──────────────────────────────────────────────────────────────────
if [ -d "/data/data/com.termux/files" ]; then
    BASE_DIR="/data/data/com.termux/files/home/robotRZ-smartSE/termux"
else
    BASE_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
fi
FLUX_DIR="$BASE_DIR/fifo/capteurs"
CONFIG_DIR="$BASE_DIR/config"
LOG_FILE="$BASE_DIR/logs/capteurs_flux.log"
FICHIER_PID="$FLUX_DIR/lecteur.pid"       # PID de la boucle « lire » en cours
FICHIER_LISTE="$FLUX_DIR/lecteur.liste"   # capteurs qu'elle lit (ex. « Gyroscope »)
SCRIPT="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"

# ── Réglages ─────────────────────────────────────────────────────────────────
DELAI_MS=100                        # une mesure toutes les 100 ms (10 Hz), assez pour freqCont <= 10

mkdir -p "$FLUX_DIR" "$(dirname "$LOG_FILE")"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [CAPTEURS] $1" >> "$LOG_FILE"
}

# ── Remise à zéro des capteurs ───────────────────────────────────────────────
# Arrête toute session termux-sensor restante (la nôtre ou une ancienne), puis
# demande à Termux:API de libérer les capteurs (« -c »).
nettoyer_capteurs() {
    pkill -f "termux-sensor -s" 2>/dev/null
    sleep 0.3
    termux-sensor -c >/dev/null 2>&1
}

# =============================================================================
# PARTIE 1 : DÉCISION (« ajuster », « arreter »)
# =============================================================================

# Mode d'un capteur, lu comme le fait son manager : *_runtime.json d'abord,
# courant_init.json à défaut, « OFF » si rien n'est lisible.
#   $1 = fichier runtime (ex. gyro_runtime.json)   $2 = chemin jq (ex. .gyro.modeGyro)
lire_mode() {
    local m=""
    [ -f "$CONFIG_DIR/$1" ] && m=$(jq -r "$2 // empty" "$CONFIG_DIR/$1" 2>/dev/null)
    [ -z "$m" ] && [ -f "$CONFIG_DIR/courant_init.json" ] \
        && m=$(jq -r "$2 // empty" "$CONFIG_DIR/courant_init.json" 2>/dev/null)
    echo "${m:-OFF}"
}

# Liste des capteurs nécessaires, séparés par des virgules (vide = aucun).
# ⚠️ C'est ICI qu'on ajoutera les futurs usages (odométrie, boussole...).
capteurs_necessaires() {
    local liste=()
    [ "$(lire_mode gyro_runtime.json .gyro.modeGyro)" != "OFF" ] && liste+=("Gyroscope")
    [ "$(lire_mode mag_runtime.json  .mag.modeMg)"    != "OFF" ] && liste+=("Magnetometer")
    local IFS=','; echo "${liste[*]}"
}

# PID de la boucle « lire » si elle tourne vraiment (sinon rien).
pid_lecteur() {
    local pid
    pid=$(cat "$FICHIER_PID" 2>/dev/null)
    # « kill -0 » vérifie seulement que le processus existe ; la ligne de commande
    # confirme que c'est bien notre boucle (un PID peut être réutilisé par Android).
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null \
       && tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "rz_capteurs_flux.sh lire"; then
        echo "$pid"
    fi
}

# Arrête la boucle « lire » (son propre « trap » libère les capteurs), puis
# vérifie qu'il ne reste rien.
cmd_arreter() {
    local pid
    pid=$(pid_lecteur)
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null
        for _ in 1 2 3 4 5 6 7 8 9 10; do          # attente maximale : 2 s
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.2
        done
        kill -9 "$pid" 2>/dev/null                 # si elle résistait encore
    fi
    nettoyer_capteurs                              # filet de sécurité (orphelins éventuels)
    rm -f "$FICHIER_PID" "$FICHIER_LISTE" "$FLUX_DIR/gyro.json" "$FLUX_DIR/mag.json"
}

cmd_ajuster() {
    local voulu actuel pid
    voulu=$(capteurs_necessaires)
    pid=$(pid_lecteur)
    actuel=""
    [ -n "$pid" ] && actuel=$(cat "$FICHIER_LISTE" 2>/dev/null)

    if [ -z "$voulu" ]; then
        if [ -n "$pid" ]; then
            log "Aucun capteur nécessaire (Gyro et Mag sur OFF) : arrêt du lecteur"
            cmd_arreter
        fi
        return 0
    fi
    if [ -n "$pid" ] && [ "$voulu" = "$actuel" ]; then
        return 0                                   # déjà la bonne liste : aucune coupure
    fi
    [ -n "$pid" ] && log "Changement : « $actuel » -> « $voulu »" && cmd_arreter
    # Lancement détaché : « ajuster » rend la main tout de suite ; la boucle continue
    # après la fin de l'appelant (state-manager, rz_start).
    nohup bash "$SCRIPT" lire "$voulu" </dev/null >/dev/null 2>&1 &
    echo "$!" > "$FICHIER_PID"
    echo "$voulu" > "$FICHIER_LISTE"
}

# =============================================================================
# PARTIE 2 : BOUCLE DE LECTURE (« lire <liste> »)
# =============================================================================

# Filtre jq : une ligne « gyro [..] » ou « mag [..] » par mesure.
# termux-sensor écrit des objets JSON { "<nom du capteur>": { "values": [...] } } ;
# les objets vides « {} » ne produisent rien.
FILTRE='to_entries[]
  | select(.value | type == "object" and has("values"))
  | select(.key | test("Uncalibrated|Wakeup"; "i") | not)
  | (if (.key | test("gyroscope"; "i")) then "gyro"
     elif (.key | test("magnetometer"; "i")) then "mag"
     else empty end) + " " + (.value.values | tojson)'

cmd_lire() {
    local capteurs="$1"
    [ -n "$capteurs" ] || { log "ERREUR : « lire » sans liste de capteurs"; exit 1; }
    PID_FLUX=""                    # PID du dernier maillon du pipeline en cours

    # bash RETARDE l'exécution d'un trap tant qu'une commande au premier plan
    # tourne. Le pipeline est donc lancé en arrière-plan et on l'attend avec « wait »,
    # que le signal TERM interrompt immédiatement : l'arrêt est alors instantané.
    arreter_boucle() {
        trap - EXIT TERM INT       # évite un double passage (TERM puis EXIT)
        log "Arrêt : libération des capteurs"
        [ -n "$PID_FLUX" ] && kill "$PID_FLUX" 2>/dev/null
        nettoyer_capteurs          # tue termux-sensor (-> jq et la boucle s'arrêtent) + « -c »
        pkill -P $$ 2>/dev/null    # derniers enfants éventuels de ce script
        exit 0
    }
    trap 'arreter_boucle' EXIT TERM INT

    log "=========================================="
    log "Démarrage rz_capteurs_flux.sh v1.1 : « $capteurs », une mesure toutes les $DELAI_MS ms"
    log "=========================================="
    nettoyer_capteurs

    while true; do
        termux-sensor -s "$capteurs" -d "$DELAI_MS" 2>/dev/null \
            | jq -r --unbuffered "$FILTRE" 2>/dev/null \
            | while read -r capteur valeurs; do
                  # Écriture atomique : le manager ne lit jamais un fichier à moitié écrit
                  printf '%s\n' "$valeurs" > "$FLUX_DIR/$capteur.tmp" \
                      && mv -f "$FLUX_DIR/$capteur.tmp" "$FLUX_DIR/$capteur.json"
              done &
        PID_FLUX=$!
        wait "$PID_FLUX"           # interruptible par TERM (voir arreter_boucle)
        log "WARN : flux termux-sensor interrompu -- nettoyage et relance dans 2 s"
        nettoyer_capteurs
        sleep 2
    done
}

# =============================================================================
# AIGUILLAGE DES COMMANDES
# =============================================================================
case "${1:-ajuster}" in
    ajuster) cmd_ajuster ;;
    arreter) log "Arrêt demandé"; cmd_arreter ;;
    lire)    cmd_lire "$2" ;;
    *)       echo "Usage : $0 ajuster | arreter | lire \"Gyroscope,Magnetometer\"" >&2; exit 2 ;;
esac