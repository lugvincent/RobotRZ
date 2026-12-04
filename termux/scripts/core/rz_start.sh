#!/bin/bash
# =============================================================================
# SCRIPT  : rz_start.sh
# CHEMIN  : ~/robotRZ-smartSE/termux/scripts/core/rz_start.sh
#
# OBJECTIF
# --------
# Script de démarrage automatique du système SE RobotRZ.
# Lance dans le bon ordre tous les daemons et managers selon la
# configuration courante (courant_init.json).
#
# DESCRIPTION FONCTIONNELLE
# -------------------------
# 1. Vérification des dépendances (jq, mosquitto)
# 2. Test connexion MQTT broker (avec retry)
# 3. Vérification/création des FIFOs
# 4. Lancement core :
#    - rz_vpiv_parser.sh    (daemon MQTT ↔ FIFO)
#    - rz_state-manager.sh  (état global)
#    - rz_appli_manager.sh  (daemon routage CAT=A — Zoom/NavGPS/IA_Conv/ExprTasker/tasker)
# 5. Lancement managers capteurs selon courant_init.json :
#    - rz_sys_monitor.sh   si modeSys != OFF  (toujours en pratique)
#    - rz_gyro_manager.sh  si modeGyro != OFF
#    - rz_mg_manager.sh    si modeMg != OFF
#    - rz_microSe_manager.sh si modeMicro != off
#    - rz_voice_manager.sh   toujours (TTS requis avant STT)
#    - rz_stt_manager.sh     si modeSTT != OFF  (après voice — TTS "prêt" doit sortir)
#    ⚠️ rz_camera_manager.sh N'EST PAS un daemon — voir note V1.2 ci-dessous.
# 6. Envoi trame d'annonce vers SP : $I:COM:info:SE:SE_READY#
#    (v1.6) + PRÉSENCE : $I:COM:presence:SE:EN_LIGNE# sur SE/presence (conservé,
#    « retain ») et pose du témoin fifo/se_en_ligne. SP répond en envoyant sa
#    configuration (modes et paramètres des capteurs SE) : SP reste maître.
# 7. Attente infinie (les daemons tournent en arrière-plan)
#
# ⚠️ NOTE V1.2 (juin 2026) — rz_camera_manager.sh retiré de ce script
# ---------------------------------------------------------------------------
# rz_camera_manager.sh est un script ONE-SHOT (pas un daemon) : il est appelé
# à la demande par rz_vpiv_parser.sh à chaque trame VPIV CAT=V/F MODULE=CamSE,
# avec 3 arguments (PROP VAL INST). Voir rz_vpiv_parser.sh ligne ~240-243.
# Le lancer ici sans argument (comme avant V1.2) provoquait un exit 1 immédiat
# (PROP vide → case par défaut → erreur), faussant cmd_status() et polluant
# camera_manager.log sans impact fonctionnel réel (la caméra, pilotée par
# Tasker via rz_tasker_bridge.sh, fonctionne indépendamment de ce faux daemon).
#
# UTILISATION
# -----------
#   bash rz_start.sh          Démarrage normal
#   bash rz_start.sh --stop   Arrêt propre de tous les managers, puis (v1.6)
#                             annonce $I:COM:presence:SE:ARRET# à SP
#   bash rz_start.sh --status Affiche l'état des processus
#
# ARTICULATION
# ------------
#   Lit    : termux/config/courant_init.json (modes des managers)
#   Lit    : termux/config/keys.json (credentials MQTT)
#   Lance  : rz_vpiv_parser.sh, rz_state-manager.sh
#   Lance  : managers capteurs selon config
#   Publie : $I:COM:info:SE:SE_READY# sur SE/statut au démarrage
#   Publie : (v1.6) SE/presence, conservé : EN_LIGNE (fin du démarrage), ARRET
#            (fin de --stop). PERDU n'est jamais publié par SE : c'est le
#            testament confié au broker par rz_vpiv_parser.sh 2.8.
#   Écrit  : (v1.6) fifo/se_en_ligne, témoin lu par rz_vpiv_parser.sh 2.8
#
# PRÉCAUTIONS
# -----------
# - Tuer les processus existants avant de relancer (évite les doublons)
# - Attendre que le parser soit prêt avant de lancer les managers
# - Les managers écrivent dans fifo_termux_in → ne pas lancer avant le parser
# - check_config.sh doit avoir été exécuté au moins une fois
#   pour que les *_runtime.json existent
# - rz_camera_manager.sh NE DOIT PAS être ajouté à start_sensors()/cmd_stop()/
#   cmd_status() : c'est un one-shot invoqué par rz_vpiv_parser.sh, pas un daemon.
#
# DÉPENDANCES
# -----------
#   jq, mosquitto_sub, mosquitto_pub
#   rz_vpiv_parser.sh, rz_state-manager.sh
#   rz_sys_monitor.sh, rz_gyro_manager.sh, rz_mg_manager.sh
#   rz_capteurs_flux.sh (lecteur unique des capteurs, lancé à la demande)
#   rz_voice_manager.sh, rz_stt_manager.sh
#
# AUTEUR  : Vincent Philippe
# VERSION : 1.8  (04/12/2026 - Claude : le mode du micro (MicroSE) est lu comme le fait
#                 son manager : config/sensors/mic_config.json d'abord (c'est là que
#                 rz_state-manager.sh 2.3 écrit les ordres de SP), courant_init.json
#                 à défaut. Même correction que la 1.7 pour Sys, Gyro et Mag.)
# VERSION PRÉCÉDENTE : 1.7  (29/11/2026 - Claude : modes Sys, Gyro et Mag lus comme le font les
#                 managers et le lecteur des capteurs : *_runtime.json d'abord,
#                 courant_init.json à défaut (fonction mode_capteur). Avant, rz_start
#                 lisait courant_init.json seul : un capteur passé à OFF depuis SP
#                 (écrit dans *_runtime.json) était quand même lancé, s'arrêtait
#                 aussitôt (mode OFF) et rz_start affichait à tort « échec au
#                 démarrage » (constaté par Vincent le 29/11 à 10h27).)
# VERSION PRÉCÉDENTE : 1.6  (29/11/2026 - Claude : PRÉSENCE DE SE. Annonce EN_LIGNE à la fin du
#                 démarrage, ARRET à la fin de --stop (sujet SE/presence, conservé),
#                 témoin fifo/se_en_ligne. Numéro de version affiché au démarrage
#                 tiré de VERSION_SCRIPT : il disait encore « v1.4 » en v1.5.)
# VERSION PRÉCÉDENTE : 1.5  (29/11/2026 - Claude : rz_capteurs_flux.sh, seul lecteur des capteurs,
#                 est lancé À LA DEMANDE : « ajuster » dans start_sensors() (rien
#                 ne tourne si Gyro et Mag sont sur OFF), « arreter » dans --stop.
#                 --status indique quels capteurs il lit.)
# VERSION PRÉCÉDENTE : 1.4  (28/11/2026 - Claude : lancement permanent de
#                 rz_capteurs_flux.sh 1.0 -- jamais déployée)
# VERSION ANTÉRIEURE : 1.3  (ajout rz_appli_manager.sh au démarrage core — daemon CAT=A absent depuis
#                 la création initiale du script, confirmé manquant lors d'un test du pattern LockSE)
# DATE    : 2026-06-29
# =============================================================================

# =============================================================================
# CONFIGURATION CHEMINS
# =============================================================================

if [ -d "/data/data/com.termux/files" ]; then
    BASE_DIR="/data/data/com.termux/files/home/robotRZ-smartSE/termux"
else
    BASE_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
fi

SCRIPTS_DIR="$BASE_DIR/scripts"
CONFIG_DIR="$BASE_DIR/config"
LOG_DIR="$BASE_DIR/logs"
FIFO_DIR="$BASE_DIR/fifo"
VERSION_SCRIPT="1.8"                        # affichée au démarrage (à tenir à jour avec l'en-tête)
TEMOIN_EN_LIGNE="$FIFO_DIR/se_en_ligne"    # (v1.6) « SE prêt » : lu par rz_vpiv_parser.sh

COURANT_INIT="$CONFIG_DIR/courant_init.json"
KEYS_FILE="$CONFIG_DIR/keys.json"
LOG_FILE="$LOG_DIR/rz_start.log"

# =============================================================================
# CREDENTIALS MQTT
# =============================================================================

MQTT_USER=$(jq -r '.MQTT_USER // empty' "$KEYS_FILE" 2>/dev/null)
MQTT_PASS=$(jq -r '.MQTT_PASS // empty' "$KEYS_FILE" 2>/dev/null)
MQTT_HOST=$(jq -r '.MQTT_HOST // empty' "$KEYS_FILE" 2>/dev/null)
MQTT_HOST="${MQTT_HOST:-192.168.1.40}"

# =============================================================================
# UTILITAIRES
# =============================================================================

mkdir -p "$LOG_DIR"

log() {
    local msg="$1"
    local level="${2:-INFO}"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [START] [$level] $msg" | tee -a "$LOG_FILE"
}

ok()   { log "✓ $1" "OK";   }
warn() { log "⚠ $1" "WARN"; }
err()  { log "✗ $1" "ERR";  }

# Lecture d'une valeur dans courant_init.json
cfg() {
    jq -r "$1 // empty" "$COURANT_INIT" 2>/dev/null
}

# (v1.7) Mode d'un capteur lu COMME LE FAIT SON MANAGER : config/<fichier runtime>
# d'abord (c'est là que rz_state-manager.sh écrit les ordres de SP), sinon
# courant_init.json.   $1 = fichier runtime (ex. gyro_runtime.json)   $2 = chemin jq
mode_capteur() {
    local m=""
    [ -f "$CONFIG_DIR/$1" ] && m=$(jq -r "$2 // empty" "$CONFIG_DIR/$1" 2>/dev/null)
    [ -z "$m" ] && m=$(cfg "$2")
    echo "$m"
}

# Tuer proprement un ou plusieurs processus par pattern
# mapfile stocke les PIDs dans un tableau → évite le word splitting non quoté
kill_process() {
    local pattern="$1"
    local -a pids
    mapfile -t pids < <(pgrep -f "$pattern" 2>/dev/null)
    if [ "${#pids[@]}" -gt 0 ]; then
        kill "${pids[@]}" 2>/dev/null
        sleep 0.5
        ok "Processus '$pattern' arrêté (PID ${pids[*]})"
    fi
}

# Lancer un script en arrière-plan avec log
start_bg() {
    local name="$1"
    local script="$2"
    shift 2
    if [ ! -f "$script" ]; then
        warn "$name : script introuvable ($script)"
        return 1
    fi
    bash "$script" "$@" >> "$LOG_DIR/${name}.log" 2>&1 &
    local pid=$!
    sleep 1
    if kill -0 "$pid" 2>/dev/null; then
        ok "$name démarré (PID $pid)"
        return 0
    else
        err "$name : échec au démarrage — voir $LOG_DIR/${name}.log"
        return 1
    fi
}

# =============================================================================
# COMMANDE --stop
# =============================================================================

cmd_stop() {
    log "Arrêt de tous les managers SE..."
    # (v1.6) Le témoin est retiré D'ABORD : le parseur ne doit plus republier EN_LIGNE.
    rm -f "$TEMOIN_EN_LIGNE"
    kill_process "rz_vpiv_parser"
    kill_process "rz_state-manager"
    kill_process "rz_appli_manager"
    kill_process "rz_sys_monitor"
    kill_process "rz_gyro_manager"
    kill_process "rz_mg_manager"
    kill_process "rz_microSe_manager"
    kill_process "rz_stt_manager"
    kill_process "rz_voice_manager"
    # (v1.5) Lecteur des capteurs arrêté + sessions termux-sensor restantes tuées +
    # « termux-sensor -c » : sans cela, des sessions orphelines bloquaient les
    # capteurs au démarrage suivant (10 constatées le 28/11/2026).
    bash "$SCRIPTS_DIR/sensors/rz_capteurs_flux.sh" arreter && ok "Capteurs libérés (termux-sensor -c)"
    # (v1.6) Annonce d'arrêt VOLONTAIRE, publiée APRÈS l'arrêt du parseur : si sa
    # connexion avait laissé partir le testament « PERDU », ARRET le remplace
    # (le broker ne conserve que le dernier message de SE/presence).
    sleep 1
    if mosquitto_pub -h "$MQTT_HOST" -p 1883 -u "$MQTT_USER" -P "$MQTT_PASS" \
           -t "SE/presence" -q 1 -r -m "\$I:COM:presence:SE:ARRET#" >/dev/null 2>&1; then
        ok "Présence : ARRET annoncé à SP"
    else
        warn "Présence : ARRET non annoncé (broker injoignable) -- SP verra « liaison perdue »"
    fi
    log "Arrêt terminé."
}

# =============================================================================
# COMMANDE --status
# =============================================================================

cmd_status() {
    log "=== État des processus SE ==="
    local procs=(
        "rz_vpiv_parser"
        "rz_state-manager"
        "rz_appli_manager"
        "rz_sys_monitor"
        "rz_gyro_manager"
        "rz_mg_manager"
        "rz_microSe_manager"
        "rz_voice_manager"
        "rz_stt_manager"
    )
    for proc in "${procs[@]}"; do
        local pid
        pid=$(pgrep -f "$proc" 2>/dev/null)
        if [ -n "$pid" ]; then
            ok "$proc (PID $pid)"
        else
            warn "$proc : non démarré"
        fi
    done
    # (v1.5) Lecteur des capteurs : arrêté est NORMAL si Gyro et Mag sont sur OFF.
    local liste
    liste=$(cat "$BASE_DIR/fifo/capteurs/lecteur.liste" 2>/dev/null)
    if pgrep -f "rz_capteurs_flux.sh lire" >/dev/null 2>&1; then
        ok "rz_capteurs_flux : lit « $liste »"
    else
        ok "rz_capteurs_flux : arrêté (aucun capteur demandé -- normal si Gyro et Mag sont sur OFF)"
    fi
}

# =============================================================================
# ÉTAPE 1 — Vérification des dépendances
# =============================================================================

check_deps() {
    log "--- Vérification dépendances ---"
    local ok=true
    for dep in jq mosquitto_pub mosquitto_sub; do
        if command -v "$dep" &>/dev/null; then
            ok "$dep disponible"
        else
            err "$dep manquant — installez-le avec : pkg install $dep"
            ok=false
        fi
    done
    if [ ! -f "$COURANT_INIT" ]; then
        err "courant_init.json absent ($COURANT_INIT)"
        err "Exécutez d'abord : bash $CONFIG_DIR/check_config.sh"
        ok=false
    fi
    $ok || exit 1
}

# =============================================================================
# ÉTAPE 2 — Test connexion MQTT (avec retry)
# =============================================================================

check_mqtt() {
    log "--- Test connexion MQTT ($MQTT_HOST) ---"
    local max_retry=5
    local retry=0
    while [ $retry -lt $max_retry ]; do
        if mosquitto_pub -h "$MQTT_HOST" -p 1883 \
            -u "$MQTT_USER" -P "$MQTT_PASS" \
            -t "SE/statut" \
            -m "\$I:COM:info:SE:SE_CONNECTING#" \
            -q 0 >/dev/null 2>&1; then
            ok "Broker MQTT accessible ($MQTT_HOST)"
            return 0
        fi
        retry=$((retry + 1))
        warn "Broker inaccessible — tentative $retry/$max_retry (attente 5s...)"
        sleep 5
    done
    err "Broker MQTT inaccessible après $max_retry tentatives"
    err "Vérifiez la connexion réseau et l'adresse $MQTT_HOST"
    exit 1
}

# =============================================================================
# ÉTAPE 3 — Vérification/création FIFOs
# =============================================================================

check_fifos() {
    log "--- Vérification FIFOs ---"
    mkdir -p "$FIFO_DIR"
    local fifos=(
        "fifo_termux_in"
        "fifo_tasker_in"
        "fifo_appli_in"
        "fifo_voice_in"
        "fifo_return"
    )
    for fifo in "${fifos[@]}"; do
        local path="$FIFO_DIR/$fifo"
        if [ ! -p "$path" ]; then
            mkfifo "$path"
            ok "FIFO créée : $fifo"
        else
            ok "FIFO OK : $fifo"
        fi
    done
}

# =============================================================================
# ÉTAPE 4 — Lancement core (parser + state-manager)
# =============================================================================

start_core() {
    log "--- Lancement core ---"

    # Tuer les anciens processus s'ils tournent
    kill_process "rz_vpiv_parser"
    kill_process "rz_state-manager"
    sleep 1

    # Parser VPIV — daemon central MQTT ↔ FIFO
    start_bg "vpiv_parser" "$SCRIPTS_DIR/core/rz_vpiv_parser.sh"
    sleep 2  # Laisser le parser s'initialiser avant de lancer les managers

    # State-manager — gestion état global (global.json)
    start_bg "state_manager" "$SCRIPTS_DIR/core/rz_state-manager.sh"
    sleep 1

    # Appli manager — daemon routage CAT=A (Zoom, NavGPS, IA_Conv, ExprTasker, tasker)
    # Toujours démarré : aucune dépendance à courant_init.json, lit fifo_appli_in en continu.
    # ⚠️ Ajouté V1.3 (juin 2026) — absent depuis la création initiale du script, ce qui
    #    empêchait tout pilotage SP→SE des applications Android tant qu'il n'était pas
    #    lancé manuellement. Confirmé lors d'un test fonctionnel du pattern LockSE.
    kill_process "rz_appli_manager"
    start_bg "appli_manager" "$SCRIPTS_DIR/appli/rz_appli_manager.sh"

    # (v1.5) Le lecteur des capteurs n'est plus lancé ici : voir start_sensors().
    sleep 1
}

# =============================================================================
# ÉTAPE 5 — Lancement managers capteurs selon courant_init.json
# =============================================================================

start_sensors() {
    log "--- Lancement managers capteurs ---"

    # --- Sys monitor ---
    local mode_sys
    mode_sys=$(mode_capteur sys_runtime.json '.sys.modeSys')
    if [ -n "$mode_sys" ] && [ "$mode_sys" != "OFF" ]; then
        kill_process "rz_sys_monitor"
        start_bg "sys_monitor" "$SCRIPTS_DIR/sensors/sys/rz_sys_monitor.sh"
    else
        warn "Sys monitor : mode=$mode_sys — non démarré"
    fi

    # --- (v1.5) Lecteur UNIQUE des capteurs du téléphone (gyroscope, magnétomètre) ---
    # Lancé AVANT les managers Gyro et Mag, qui lisent ses fichiers
    # fifo/capteurs/*.json, et seulement si l'un d'eux en a besoin. « ajuster »
    # relit lui-même les modes (même source que les managers).
    bash "$SCRIPTS_DIR/sensors/rz_capteurs_flux.sh" ajuster
    if [ -s "$BASE_DIR/fifo/capteurs/lecteur.liste" ]; then
        ok "Lecteur des capteurs : « $(cat "$BASE_DIR/fifo/capteurs/lecteur.liste") »"
    else
        warn "Lecteur des capteurs : non démarré (Gyro et Mag sur OFF)"
    fi

    # --- Gyro ---
    local mode_gyro
    mode_gyro=$(mode_capteur gyro_runtime.json '.gyro.modeGyro')
    if [ -n "$mode_gyro" ] && [ "$mode_gyro" != "OFF" ]; then
        kill_process "rz_gyro_manager"
        start_bg "gyro_manager" "$SCRIPTS_DIR/sensors/gyro/rz_gyro_manager.sh"
    else
        warn "Gyro manager : mode=$mode_gyro — non démarré"
    fi

    # --- Magnétomètre ---
    local mode_mg
    mode_mg=$(mode_capteur mag_runtime.json '.mag.modeMg')
    if [ -n "$mode_mg" ] && [ "$mode_mg" != "OFF" ]; then
        kill_process "rz_mg_manager"
        start_bg "mg_manager" "$SCRIPTS_DIR/sensors/Mg/rz_mg_manager.sh"
    else
        warn "Mag manager : mode=$mode_mg — non démarré"
    fi

    # --- Micro SE ---
    local mode_micro
    mode_micro=$(mode_capteur sensors/mic_config.json '.mic.modeMicro')   # (v1.8)
    if [ -n "$mode_micro" ] && [ "$mode_micro" != "off" ] && [ "$mode_micro" != "OFF" ]; then
        kill_process "rz_microSe_manager"
        start_bg "micro_manager" "$SCRIPTS_DIR/sensors/mic/rz_microSe_manager.sh"
    else
        warn "Micro manager : mode=$mode_micro — non démarré"
    fi

    # --- Caméra ---
    # ⚠️ RETIRÉ V1.2 (juin 2026) : rz_camera_manager.sh N'EST PAS un daemon.
    # Il est invoqué à la demande par rz_vpiv_parser.sh (CAT=V/F MODULE=CamSE),
    # avec 3 arguments (PROP VAL INST) — voir rz_vpiv_parser.sh ligne ~240-243.
    # Le lancer ici sans argument provoquait un exit 1 immédiat (PROP vide),
    # sans impact fonctionnel réel mais polluant les logs et cmd_status().
    # La caméra (IP Webcam Pro via Tasker/RZ_CamStart/RZ_CamStop) ne dépend
    # d'aucun daemon lancé par ce script.

    # --- Voice manager ---
    # Toujours démarré : TTS requis pour les feedbacks vocaux de tous les managers.
    # Doit être actif AVANT STT (le TTS "STT prêt" doit pouvoir sortir).
    # Lit voice_config.json généré par check_config.sh depuis courant_init.json.
    kill_process "rz_voice_manager"
    start_bg "voice_manager" "$SCRIPTS_DIR/sensors/voice/rz_voice_manager.sh"
    sleep 1  # Laisser fifo_voice_in s'ouvrir avant de lancer STT

    # --- STT ---
    local mode_stt
    mode_stt=$(cfg '.stt.modeSTT')
    if [ -n "$mode_stt" ] && [ "$mode_stt" != "OFF" ]; then
        kill_process "rz_stt_manager"
        start_bg "stt_manager" "$SCRIPTS_DIR/sensors/stt/rz_stt_manager.sh"
    else
        warn "STT manager : mode=$mode_stt — non démarré"
    fi
}

# =============================================================================
# ÉTAPE 6 — Annonce SE_READY vers SP
# =============================================================================

announce_ready() {
    sleep 2
    mosquitto_pub -h "$MQTT_HOST" -p 1883 \
        -u "$MQTT_USER" -P "$MQTT_PASS" \
        -t "SE/statut" \
        -m "\$I:COM:info:SE:SE_READY#" \
        -q 1 >/dev/null 2>&1
    ok "Annonce SE_READY envoyée vers SP"
    # (v1.6) Présence : SE est prêt. Conservé (« -r ») pour que SP le lise même
    # s'il démarre après SE. SP répond en envoyant sa configuration.
    touch "$TEMOIN_EN_LIGNE"
    if mosquitto_pub -h "$MQTT_HOST" -p 1883 -u "$MQTT_USER" -P "$MQTT_PASS" \
           -t "SE/presence" -q 1 -r -m "\$I:COM:presence:SE:EN_LIGNE#" >/dev/null 2>&1; then
        ok "Présence : EN_LIGNE annoncé -- SP va envoyer sa configuration"
    else
        warn "Présence : EN_LIGNE non annoncé (broker injoignable)"
    fi
}

# =============================================================================
# MAIN
# =============================================================================

main() {
    log "=========================================="
    log "Démarrage rz_start.sh v$VERSION_SCRIPT"
    log "=========================================="

    case "${1:-}" in
        --stop)
            cmd_stop
            exit 0
            ;;
        --status)
            cmd_status
            exit 0
            ;;
    esac

    rm -f "$TEMOIN_EN_LIGNE"        # (v1.6) témoin d'une session précédente non arrêtée
    check_deps
    check_mqtt
    check_fifos
    start_core
    start_sensors
    announce_ready

    log "=========================================="
    log "SE opérationnel — tous les managers actifs"
    log "  bash rz_start.sh --status  pour vérifier"
    log "  bash rz_start.sh --stop    pour arrêter"
    log "=========================================="
}

main "$@"