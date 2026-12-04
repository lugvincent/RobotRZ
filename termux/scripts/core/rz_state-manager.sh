#!/bin/bash
# =============================================================================
# SCRIPT: rz_state-manager.sh
# CHEMIN: ~/robotRZ-smartSE/termux/scripts/core/rz_state-manager.sh
#
# OBJECTIF
# --------
# Gestionnaire centralise des etats SE du robot RobotRZ.
# Lit les trames VPIV depuis MQTT (SE/commande), met a jour global.json,
# recalcule le contexte STT et synchronise l'etat vers Tasker.
#
# DESCRIPTION FONCTIONNELLE
# -------------------------
#   - Recoit les trames VPIV via mosquitto_sub (topic SE/commande)
#   - Traite les modules : CfgS, Mtr, STT, et (v2.0) Gyro, Mag, Sys, (v2.3) MicroSE :
#     un ordre de mode ou de paramètres d'un capteur SE est VALIDÉ, écrit dans son
#     fichier *_runtime.json, puis le manager du capteur est RELANCÉ. (v2.1) Pour
#     Gyro et Mag, le lecteur unique des capteurs (rz_capteurs_flux.sh) est d'abord
#     AJUSTÉ : démarré, arrêté ou relancé selon les capteurs encore nécessaires.
#     Au démarrage,
#     le manager relit ce fichier et renvoie lui-même l'accusé réel à SP
#     ($I:Gyro:modeGyro:*:<mode>#...) : c'est cet accusé, et lui seul, qui confirme.
#   - Met a jour global.json apres chaque changement d'etat (ecriture atomique)
#   - Calcule STT.context selon modeRZ / typePtge / mouvement moteur (Mtr.state)
#   - Copie global.json vers /sdcard/Tasker/RobotRZ/ apres chaque ecriture
#     (requis par la tache Tasker RZ_OuvreEtat pour lire l'etat SE)
#   - Envoie les ACK VPIV $I:*# sur MQTT SE/statut
#
# LOGIQUE STT.context (revisee juin 2026)
# -----------------------------------------
# Table modeRZ -> STT.context (base) :
#   0 (ARRET)        -> Inactif
#   1 (VEILLE)        -> Mixte  (permissif par conception ; SEUL risque reel :
#                                 deplacement initie alors que modeRZ reste VEILLE)
#   2 (FIXE)          -> Mixte  (deja securise : moteurs deplacement bloques
#                                 par typePtge/Table A, pas besoin de restreindre STT)
#   3 (DEPLACEMENT)   -> Cmde   (uniquement -- securite + rapidite pendant deplacement)
#   4 (AUTONOME)      -> Mixte
#   5 (ERREUR)        -> Inactif
#
# typePtge doit etre Vocal(1) ou Laisse+Vocal(4), sinon -> Inactif (pas de pilotage
# vocal active du tout).
#
# RAFFINEMENT SECURITE -- detection mouvement via Mtr.state :
#   Mtr.state (Table A, CAT=I, format "L,R,A", direction A->SP) est relaye par SP
#   vers SE sur SE/commande : $I:Mtr:state:*:L,R,A#
#   Si modeRZ=1 (VEILLE) ET mouvement detecte (L!=0 ou R!=0) -> Cmde force
#   (au lieu de Mixte), pour eviter qu'une conversation Gemini ne distraie
#   pendant un deplacement initie en mode VEILLE.
#   ATTENTION : ce cablage SP->SE (relai Mtr.state) n'est peut-etre pas encore
#   actif cote Node-RED. En son absence, L et R restent a leur derniere valeur
#   connue (0 par defaut) -- comportement sans danger, simplement pas de
#   detection mouvement tant que le cablage SP n'est pas fait.
#
# INTERACTIONS
# ------------
#   Lit    : config/global.json                    (etat courant)
#   Ecrit  : config/global.json                    (mises a jour etat)
#   Copie  : /sdcard/Tasker/RobotRZ/global.json    (sync Tasker)
#   Publie : MQTT SE/statut                        (ACK transitions)
#   Lit    : config/keys.json                      (credentials MQTT)
#
# PRECAUTIONS
# -----------
# - Ecriture atomique via fichier .tmp + mv (evite corruption JSON)
# - sync_to_tasker() silencieux si /sdcard/Tasker/RobotRZ/ absent
# - STT.modeSTT=OFF -> STT.context force a Inactif (Python ignorera a la prochaine detection)
# - Jamais de pattern A && B || C (SC2015) -- utiliser if/then/else
# - Robot.speed N'EXISTE PAS dans Table A -- ne jamais l'utiliser (corrige juin 2026,
#   remplace par Mtr.state qui est la variable VPIV reelle et documentee)
# - (13/07/2026) mosquitto_sub tourne desormais en boucle de reconnexion (-C1 +
#   while true + sleep 0.5) -- AVANT ce correctif, une seule coupure MQTT faisait
#   sortir tout le script sans redemarrage automatique. Confirme en conditions
#   reelles : script reste mort du 29/06 au 13/07/2026 (2 semaines) suite a une
#   coupure reseau, sans autre signe que "Connection error" dans le log.
#
# DEPENDANCES
# -----------
#   jq, mosquitto_sub, mosquitto_pub
#   config/keys.json, config/global.json
#
# AUTEUR  : Vincent Philippe
# VERSION : 2.3  (04/12/2026 -- Claude : MICRO DU DORO (MicroSE) PILOTABLE À CHAUD
#           (lot Micro). modeMicro et paraMicro sont validés, écrits dans
#           config/sensors/mic_config.json (clé .mic, celle que lit
#           rz_microSe_manager.sh), puis le manager est relancé et renvoie
#           lui-même l'accusé. Mode « off » : le manager est ARRÊTÉ (pas de
#           processus inutile, micro libéré pour la voix) et c'est le
#           state-manager qui envoie l'accusé, puisqu'il n'y a plus de manager
#           pour le faire. Voir appliquer_config_capteur().)
# VERSION PRÉCÉDENTE : 2.2  (29/11/2026 -- Claude : COMMENTAIRES SEULEMENT, code inchangé. La
#           précaution d'appliquer_config_capteur() disait que SP renvoie sa
#           configuration « après SE_READY » : ce renvoi n'existait pas ; il existe
#           maintenant (lot « Présence et synchronisation »), sur EN_LIGNE.)
# VERSION PRÉCÉDENTE : 2.1  (29/11/2026 -- Claude : après un ordre Gyro ou Mag écrit dans son
#           *_runtime.json, appel de « rz_capteurs_flux.sh ajuster » AVANT la relance
#           du manager. Le lecteur des capteurs ne tourne ainsi que si Gyro ou Mag en
#           a besoin, et ne lit que les capteurs demandés (remarque de Vincent :
#           économie de moyens sur le smartphone SE). Voir appliquer_config_capteur().)
# VERSION PRÉCÉDENTE : 2.0  (28/11/2026 -- correctif Claude : APPLICATION À CHAUD DES CAPTEURS SE.
#           AVANT : le cas "Gyro"|"MG" se contentait d'écrire l'ordre reçu dans
#           fifo_termux_in -- or cette FIFO est la file de SORTIE vers SP (lue
#           seulement par rz_vpiv_parser.sh, qui la publie sur SE/statut). Effets
#           constatés le 28/11/2026 : (1) l'ordre n'atteignait jamais le manager du
#           capteur (qui ne lit sa config qu'au démarrage), (2) il revenait à SP et
#           bouclait, (3) "MG" ne correspondait pas au nom Table A "Mag" : les
#           ordres Mag étaient ignorés. Voir appliquer_config_capteur().
#           Le nom "MG" reste accepté par compatibilité.)
# VERSION PRÉCÉDENTE : 1.9  (06/08/2026 -- correctif Claude : suppression du -C1 dans
#           la boucle MQTT principale, remplace par une connexion
#           persistante. -C1 (introduit en v1.7) forcait une reconnexion
#           apres chaque message, creant une fenetre morte ~0.5s pendant
#           laquelle un message rapproche du precedent pouvait etre perdu
#           en silence -- confirme en test reel (typePtge perdu quand
#           envoye juste apres modeRZ par INTENT_Valider_Config).
#           v1.8 (06/08/2026) -- calculate_stt_context() ne publiait
#           jamais son resultat vers SP (MQTT SE/statut). Ajout d'un
#           mosquitto_pub direct, meme principe que le cas "modeSTT".
#           v1.7 (13/07/2026) -- boucle de reconnexion MQTT ajoutee dans
#           main(), sur le meme principe que rz_vpiv_parser.sh v2.4.
# DATE PRECEDENTE : 2026-06-19 (v1.6)
# =============================================================================

# --- CONFIGURATION DES CHEMINS ---
BASE_DIR="/data/data/com.termux/files/home/robotRZ-smartSE/termux"
GLOBAL_CONFIG="$BASE_DIR/config/global.json"
LOG_FILE="$BASE_DIR/logs/state_manager.log"
LOG_DIR="$BASE_DIR/logs"
SCRIPTS_DIR="$BASE_DIR/scripts"
CONFIG_DIR="$BASE_DIR/config"

# Chemin Tasker -- requis par RZ_OuvreEtat pour lire l'etat SE
TASKER_GLOBAL="/sdcard/Tasker/RobotRZ/global.json"

# --- CREDENTIALS MQTT depuis keys.json ---
KEYS_FILE="$BASE_DIR/config/keys.json"
MQTT_USER=$(jq -r '.MQTT_USER // empty' "$KEYS_FILE" 2>/dev/null)
MQTT_PASS=$(jq -r '.MQTT_PASS // empty' "$KEYS_FILE" 2>/dev/null)
MQTT_HOST=$(jq -r '.MQTT_HOST // empty' "$KEYS_FILE" 2>/dev/null)
# Fallback si keys.json absent
MQTT_HOST="${MQTT_HOST:-robotz-vincent.duckdns.org}"

# --- INITIALISATION ---
mkdir -p "$(dirname "$LOG_FILE")"

log() {
    local level="INFO"
    [[ -n "$2" ]] && level="$2"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $1" >> "$LOG_FILE"
}

# =============================================================================
# FONCTION : sync_to_tasker
# Copie global.json vers /sdcard/Tasker/RobotRZ/ apres chaque ecriture.
# Requis par la tache Tasker RZ_OuvreEtat pour lire l'etat SE.
# Silencieux si le dossier Tasker est absent (Tasker non installe / SD absent).
# Utilise if/then/else -- jamais de pattern A && B || C (SC2015).
# =============================================================================
sync_to_tasker() {
    local tasker_dir
    tasker_dir="$(dirname "$TASKER_GLOBAL")"
    if [ -d "$tasker_dir" ]; then
        if cp "$GLOBAL_CONFIG" "$TASKER_GLOBAL" 2>/dev/null; then
            log "Sync Tasker OK" "DEBUG"
        else
            log "Sync Tasker echouee" "WARN"
        fi
    fi
}

# =============================================================================
# FONCTION : calculate_stt_context
#
# Logique (revisee juin 2026) :
#   1. modeRZ=0|5            -> Inactif
#   2. typePtge != 1 et != 4 -> Inactif (pilotage vocal pas actif)
#   3. modeRZ=1 (VEILLE) ET mouvement detecte (Mtr.state L!=0 ou R!=0)
#                             -> Cmde force (protection deplacement en VEILLE)
#   4. Sinon, table de base :
#        1 (VEILLE)      -> Mixte
#        2 (FIXE)        -> Mixte
#        3 (DEPLACEMENT) -> Cmde
#        4 (AUTONOME)    -> Mixte
# =============================================================================
calculate_stt_context() {
    local modeRZ
    modeRZ=$(jq -r '.CfgS.modeRZ // 0' "$GLOBAL_CONFIG")
    local modePtge
    modePtge=$(jq -r '.CfgS.typePtge // 0' "$GLOBAL_CONFIG")
    local mtr_l
    mtr_l=$(jq -r '.Mtr.state.L // 0' "$GLOBAL_CONFIG")
    local mtr_r
    mtr_r=$(jq -r '.Mtr.state.R // 0' "$GLOBAL_CONFIG")
    local context="Inactif"
    local en_mouvement=false

    if [[ "$mtr_l" != "0" || "$mtr_r" != "0" ]]; then
        en_mouvement=true
    fi

    log "Calcul contexte STT (RZ:$modeRZ, Ptge:$modePtge, L:$mtr_l, R:$mtr_r, mvt:$en_mouvement)"

    if [[ "$modeRZ" == "0" || "$modeRZ" == "5" ]]; then
        context="Inactif"
    elif [[ "$modePtge" != "1" && "$modePtge" != "4" ]]; then
        context="Inactif"
    elif [[ "$modeRZ" == "1" && "$en_mouvement" == "true" ]]; then
        # VEILLE + mouvement detecte : seul cas a risque -- force Cmde
        context="Cmde"
        log "VEILLE + mouvement detecte -- STT.context force a Cmde (securite)" "WARN"
    else
        case "$modeRZ" in
            1)   context="Mixte"  ;;
            2)   context="Mixte"  ;;
            3)   context="Cmde"   ;;
            4)   context="Mixte"  ;;
            *)   context="Inactif" ;;
        esac
    fi

    jq --arg ctx "$context" '.STT.context=$ctx' "$GLOBAL_CONFIG" > "${GLOBAL_CONFIG}.tmp" \
    && mv "${GLOBAL_CONFIG}.tmp" "$GLOBAL_CONFIG"

    log "STT.context defini sur : $context"

    # (06/08/2026) ACK direct vers SP -- meme principe que le cas "modeSTT"
    # juste plus bas dans ce fichier. AVANT ce correctif : cette fonction ne
    # publiait jamais rien vers MQTT SE/statut pour STT.context -- seul
    # trigger.txt (SE -> Tasker, local) etait ecrit. RZ_STT_Context (Tasker)
    # demarre bien AutoVoice/Gemini localement, mais aucune action n'y
    # renvoie de confirmation vers SP. Consequence confirmee en test reel :
    # RZ_STT.context._last restait bloque sur "Inactif" cote SP, quel que
    # soit le contexte reellement calcule cote SE.
    mosquitto_pub -h "$MQTT_HOST" -p 1883 \
        -u "$MQTT_USER" -P "$MQTT_PASS" \
        -t "SE/statut" -m "\$I:STT:context:SE:${context}#"

    sync_to_tasker
    # Notifier Tasker du changement de contexte STT
    # -> met a jour %RZsttContext via profil Fichier_ModifieParSE -> RZ_Dispatch -> RZ_STT_Context
    local trigger_file="/sdcard/Tasker/RobotRZ/trigger.txt"
    if [ -d "$(dirname "$trigger_file")" ]; then
       printf '{"task":"RZ_STT_Context","param":"%s","ts":"%s"}' \
              "$context" "$(date +%s)" \
            > "$trigger_file"
    fi
}

# =============================================================================
# FONCTION : handle_state_transition
# =============================================================================
handle_state_transition() {
    local key="$1"
    local value="$2"

    log "Transition demandee : $key -> $value" "UPDATE"

    jq --arg val "$value" ".CfgS.$key=(\$val|tonumber)" "$GLOBAL_CONFIG" > "${GLOBAL_CONFIG}.tmp" \
    && mv "${GLOBAL_CONFIG}.tmp" "$GLOBAL_CONFIG"

    mosquitto_pub -h "$MQTT_HOST" -p 1883 \
        -u "$MQTT_USER" -P "$MQTT_PASS" \
        -t "SE/statut" -m "\$I:CfgS:$key:*:$value#"

    calculate_stt_context
}

# =============================================================================
# FONCTION : appliquer_config_capteur  (v2.0, 28/11/2026)
#
# Applique À CHAUD un ordre SP sur un capteur SE (Gyro, Mag, Sys, et MicroSE en v2.3) :
#   1. reconnaît le capteur et la propriété (sinon : refus) ;
#   2. VALIDE la valeur selon la Table A (liste de modes, objet JSON, nombre) ;
#   3. l'écrit dans le fichier *_runtime.json du capteur (écriture atomique
#      .tmp + mv), au chemin lu par le manager (.gyro / .mag / .sys) ;
#   3bis. (v2.1) Gyro et Mag : AJUSTE le lecteur unique des capteurs
#      (rz_capteurs_flux.sh ajuster), qui relit les modes et ne lit que les
#      capteurs encore nécessaires (aucun si Gyro et Mag sont sur OFF) ;
#   4. RELANCE le manager (arrêt puis démarrage, comme rz_start.sh) : au
#      démarrage il relit le fichier et envoie lui-même les accusés réels
#      ($I:<VAR>:<prop>:*:<valeur>#). C'est la seule confirmation envoyée à SP.
# En cas de refus : $I:COM:warn:SE:"..."# vers SP, rien n'est modifié.
#
# PRÉCAUTIONS
#   - Le changement dure jusqu'au prochain check_config.sh, qui régénère les
#     *_runtime.json depuis courant_init.json. C'est voulu : SP reste maître et
#     renvoie sa configuration quand SE s'annonce EN_LIGNE (v2.2 : c'est fait
#     depuis le 29/11/2026 par le nœud « Présence SE » de SP, sur le sujet
#     SE/presence ; voir rz_start.sh 1.6 et rz_vpiv_parser.sh 2.8).
#   - Relancer un manager coupe son flux une à deux secondes : normal.
#   - (v2.3) MicroSE : si le mode en vigueur est « off » après l'écriture, le
#     manager est arrêté et NON relancé (économie, et le micro reste libre pour
#     la commande vocale d'AutoVoice). Le state-manager envoie alors lui-même
#     l'accusé $I:MicroSE:<prop>:*:<valeur>#.
# =============================================================================
envoyer_sp() {
    mosquitto_pub -h "$MQTT_HOST" -p 1883 \
        -u "$MQTT_USER" -P "$MQTT_PASS" \
        -t "SE/statut" -m "$1"
}

appliquer_config_capteur() {
    local module="$1" prop="$2" valeur="$3"
    local fichier cle script journal motif modes_ok

    # --- 1. Quel capteur ? (fichier runtime, clé JSON, script, journal, motif pgrep) ---
    case "$module" in
        "Gyro")
            fichier="$CONFIG_DIR/gyro_runtime.json"; cle="gyro"
            script="$SCRIPTS_DIR/sensors/gyro/rz_gyro_manager.sh"; journal="gyro_manager"; motif="rz_gyro_manager"
            modes_ok="OFF DATACont DATAMoy ALERTE" ;;
        "Mag"|"MG")                                   # "MG" : ancien nom, gardé par compatibilité
            module="Mag"
            fichier="$CONFIG_DIR/mag_runtime.json"; cle="mag"
            script="$SCRIPTS_DIR/sensors/Mg/rz_mg_manager.sh"; journal="mg_manager"; motif="rz_mg_manager"
            modes_ok="OFF DATABrutCont DATAGeoCont DATAGeoMoy DATAMgCont DATAMgMoy" ;;
        "Sys")
            fichier="$CONFIG_DIR/sys_runtime.json"; cle="sys"
            script="$SCRIPTS_DIR/sensors/sys/rz_sys_monitor.sh"; journal="sys_monitor"; motif="rz_sys_monitor"
            modes_ok="OFF FLOW MOY ALERTE" ;;
        "MicroSE")                                    # (v2.3) micro du Doro (niveau sonore)
            fichier="$CONFIG_DIR/sensors/mic_config.json"; cle="mic"
            script="$SCRIPTS_DIR/sensors/mic/rz_microSe_manager.sh"; journal="micro_manager"; motif="rz_microSe_manager"
            modes_ok="off normal intensite orientation surveillance" ;;   # en minuscules (Table A)
        *)
            log "$module.$prop : capteur sans application à chaud -- ignoré" "WARN"
            return ;;
    esac

    # --- 2. Validation de la valeur selon la propriété (Table A) ---
    local filtre_jq                                   # expression jq qui pose la valeur
    case "$prop" in
        modeGyro|modeMg|modeSys|modeMicro)
            # Le mode doit faire partie de la liste exacte (espaces ajoutés pour un test « mot entier »)
            if [[ " $modes_ok " != *" $valeur "* ]]; then
                log "$module.$prop = '$valeur' refusé (attendu : $modes_ok)" "WARN"
                envoyer_sp "\$I:COM:warn:SE:\"$module.$prop refusé : $valeur hors liste\"#"
                return
            fi
            filtre_jq=".${cle}.${prop} = \$v" ;;
        paraGyro|paraMg|paraSys|paraMicro)
            # Doit être un objet JSON ; il REMPLACE l'objet entier (comme le décrit la Table A)
            if ! echo "$valeur" | jq -e 'type == "object"' >/dev/null 2>&1; then
                log "$module.$prop refusé : objet JSON attendu" "WARN"
                envoyer_sp "\$I:COM:warn:SE:\"$module.$prop refusé : objet JSON attendu\"#"
                return
            fi
            filtre_jq=".${cle}.${prop} = (\$v | fromjson)" ;;
        angleVSEBase)
            # Entier 0..3600 (deg × 10)
            if ! [[ "$valeur" =~ ^[0-9]+$ ]] || [ "$valeur" -gt 3600 ]; then
                log "$module.$prop = '$valeur' refusé (entier 0..3600 attendu)" "WARN"
                envoyer_sp "\$I:COM:warn:SE:\"$module.$prop refusé : 0..3600 attendu\"#"
                return
            fi
            filtre_jq=".${cle}.${prop} = (\$v | tonumber)" ;;
        *)
            log "$module.$prop : propriété non pilotable à chaud -- ignorée" "WARN"
            return ;;
    esac

    # --- 3. Écriture atomique dans le fichier runtime ---
    # Fichier absent (check_config.sh jamais lancé) : on part d'un objet vide ; le
    # manager complètera les paramètres manquants avec ses valeurs par défaut.
    mkdir -p "$(dirname "$fichier")"                 # (v2.3) config/sensors/ pour le micro
    [ -f "$fichier" ] || echo "{\"$cle\":{}}" > "$fichier"
    if jq --arg v "$valeur" "$filtre_jq" "$fichier" > "${fichier}.tmp" 2>/dev/null; then
        mv "${fichier}.tmp" "$fichier"
        log "$module.$prop = $valeur écrit dans $(basename "$fichier")" "UPDATE"
    else
        rm -f "${fichier}.tmp"
        log "$module.$prop : écriture impossible dans $fichier" "ERROR"
        envoyer_sp "\$I:COM:warn:SE:\"$module.$prop : écriture config impossible\"#"
        return
    fi

    # --- 3bis. (v2.1) Lecteur des capteurs ajusté AVANT la relance du manager ---
    # Le manager relancé trouve ainsi le lecteur déjà en route. « ajuster » ne
    # coupe rien si la liste des capteurs nécessaires n'a pas changé (ex. un
    # simple changement de paramètres, ou DATACont -> DATAMoy).
    if [ "$module" = "Gyro" ] || [ "$module" = "Mag" ]; then
        bash "$SCRIPTS_DIR/sensors/rz_capteurs_flux.sh" ajuster
        log "$module : lecteur des capteurs ajusté (liste : $(cat "$BASE_DIR/fifo/capteurs/lecteur.liste" 2>/dev/null || echo aucun))" "UPDATE"
    fi

    # --- 4. Relance du manager (il renverra lui-même l'accusé réel à SP) ---
    local pids
    pids=$(pgrep -f "$motif")
    if [ -n "$pids" ]; then
        # shellcheck disable=SC2086   # découpage voulu : plusieurs PID possibles
        kill $pids 2>/dev/null
        sleep 0.5
    fi
    # (v2.3) MicroSE sur « off » : on n'en relance PAS (économie, micro libre pour
    # la voix). L'accusé vient donc d'ici. Le mode est relu dans le fichier, car un
    # ordre paraMicro arrivé pendant que le micro est sur off ne doit rien lancer.
    if [ "$module" = "MicroSE" ] && [ "$(jq -r '.mic.modeMicro // "off"' "$fichier" 2>/dev/null)" = "off" ]; then
        envoyer_sp "\$I:MicroSE:${prop}:*:${valeur}#"
        log "MicroSE : mode off -- manager arrêté, non relancé ; accusé envoyé par le state-manager" "UPDATE"
        return
    fi
    if [ -f "$script" ]; then
        nohup bash "$script" >> "$LOG_DIR/${journal}.log" 2>&1 &
        log "$module : manager relancé (PID $!) -- accusé attendu de sa part" "UPDATE"
    else
        log "$module : script introuvable ($script)" "ERROR"
    fi
}

# =============================================================================
# FONCTION : process_mqtt_command
# =============================================================================
process_mqtt_command() {
    local msg="$1"

    if [[ $msg =~ ^\$(.):([^:]+):([^:]+):([^:]+):(.*)#$ ]]; then
        local TYPE="${BASH_REMATCH[1]}"
        local MODULE="${BASH_REMATCH[2]}"
        local PROP="${BASH_REMATCH[3]}"
        local VALUE="${BASH_REMATCH[5]}"

        log "Parsing MQTT: [$TYPE] $MODULE.$PROP = $VALUE"

        case "$MODULE" in
            "CfgS")
                [[ "$PROP" == "modeRZ" || "$PROP" == "typePtge" ]] \
                    && handle_state_transition "$PROP" "$VALUE"
                ;;
            "Mtr")
                # ----------------------------------------------------------------
                # Mtr.state : releve par SP depuis Arduino, relaye vers SE.
                # Format VALUE : "L,R,A" (Table A : Mtr.state, CAT=I, A->SP)
                # Utilise par calculate_stt_context pour detecter un mouvement
                # en cours (protection deplacement initie en modeRZ=1 VEILLE).
                # ----------------------------------------------------------------
                if [[ "$PROP" == "state" ]]; then
                    local mtr_l mtr_r mtr_a
                    IFS=',' read -r mtr_l mtr_r mtr_a <<< "$VALUE"
                    jq --arg l "${mtr_l:-0}" --arg r "${mtr_r:-0}" --arg a "${mtr_a:-0}" \
                        '.Mtr.state.L=($l|tonumber) | .Mtr.state.R=($r|tonumber) | .Mtr.state.A=($a|tonumber)' \
                        "$GLOBAL_CONFIG" > "${GLOBAL_CONFIG}.tmp" \
                    && mv "${GLOBAL_CONFIG}.tmp" "$GLOBAL_CONFIG"
                    log "Mtr.state mis a jour : L=$mtr_l R=$mtr_r A=$mtr_a"
                    calculate_stt_context   # sync_to_tasker appele en fin de calculate
                fi
                ;;
            "STT")
                # ----------------------------------------------------------------
                # Commandes SP -> STT
                # modeSTT : KWS = ecoute active | OFF = inactif
                #   OFF -> STT.context force Inactif (Python ignorera a la prochaine detection)
                #   KWS -> recalcul contexte selon modeRZ / typePtge / Mtr.state
                # paraSTT : mise a jour parametres PocketSphinx (objet JSON)
                # ----------------------------------------------------------------
                case "$PROP" in
                    "modeSTT")
                        jq --arg v "$VALUE" '.STT.modeSTT=$v' "$GLOBAL_CONFIG" \
                            > "${GLOBAL_CONFIG}.tmp" \
                        && mv "${GLOBAL_CONFIG}.tmp" "$GLOBAL_CONFIG"
                        log "STT.modeSTT=$VALUE" "UPDATE"
                        if [[ "$VALUE" == "OFF" ]]; then
                            jq '.STT.context="Inactif"' "$GLOBAL_CONFIG" \
                                > "${GLOBAL_CONFIG}.tmp" \
                            && mv "${GLOBAL_CONFIG}.tmp" "$GLOBAL_CONFIG"
                            log "STT.context force Inactif (mode OFF)"
                            sync_to_tasker
                        else
                            calculate_stt_context   # sync_to_tasker appele en fin
                        fi
                        mosquitto_pub -h "$MQTT_HOST" -p 1883 \
                            -u "$MQTT_USER" -P "$MQTT_PASS" \
                            -t "SE/statut" -m "\$I:STT:modeSTT:SE:${VALUE}#"
                        ;;
                    "paraSTT")
                        # VALUE est un objet JSON : {"threshold":"1e-20","keyphrase":"rz",...}
                        jq --argjson v "$VALUE" '.STT.paraSTT=$v' "$GLOBAL_CONFIG" \
                            > "${GLOBAL_CONFIG}.tmp" \
                        && mv "${GLOBAL_CONFIG}.tmp" "$GLOBAL_CONFIG"
                        log "STT.paraSTT mis a jour" "UPDATE"
                        sync_to_tasker
                        ;;
                    *)
                        log "STT.$PROP : propriete inconnue -- ignoree" "DEBUG"
                        ;;
                esac
                ;;
            "Gyro"|"Mag"|"MG"|"Sys"|"MicroSE")
                # (v2.0) Application à chaud, voir appliquer_config_capteur().
                # AVANT : printf "$msg" > fifo_termux_in -- renvoyait l'ordre à SP.
                if [[ "$TYPE" == "V" ]]; then
                    appliquer_config_capteur "$MODULE" "$PROP" "$VALUE"
                fi
                ;;
            *)
                log "Module inconnu ou ignore : $MODULE" "DEBUG"
                ;;
        esac
    else
        log "Trame invalide recue : $msg" "ERROR"
    fi
}

# =============================================================================
# BOUCLE PRINCIPALE
# =============================================================================
main() {
    log "=== Demarrage du Gestionnaire d'Etat (SE) ==="

    if [[ ! -f "$GLOBAL_CONFIG" ]]; then
        log "Global config absente. Creation d'une structure de base." "WARN"
        echo '{"CfgS":{"modeRZ":1,"typePtge":0},"Mtr":{"state":{"L":0,"R":0,"A":0}},"STT":{"modeSTT":"OFF","context":"Inactif"},"Sys":{}}' \
            > "$GLOBAL_CONFIG"
        sync_to_tasker
    fi

    # Garantit un STT.context coherent des le demarrage, meme si global.json
    # existait deja sans bloc STT complet (ex: genere par original_init.sh)
    log "Calcul initial du contexte STT au demarrage"
    calculate_stt_context

    log "En attente de commandes sur SE/commande..."

    # (06/08/2026) Connexion persistante, PAS de -C1. AVANT ce correctif
    # (v1.7, 13/07/2026) : -C1 forcait une reconnexion complete apres
    # CHAQUE message, creant une fenetre morte d'environ 0.5s. Confirme
    # en test reel : quand INTENT_Valider_Config envoie deux commandes
    # coup sur coup (modeRZ puis typePtge, sans delai volontaire), la
    # seconde pouvait arriver pendant cette fenetre et etre perdue en
    # silence -- typePtge restait alors sur son ancienne valeur, sans
    # aucune erreur visible nulle part. Cette version garde la connexion
    # ouverte en continu (donc aucune fenetre morte entre deux messages
    # consecutifs) et ne relance que si mosquitto_sub sort reellement
    # (coupure reseau reelle) -- protection contre le blocage silencieux
    # du 29/06-13/07/2026 toujours assuree, sans le nouvel effet de bord.
    while true; do
        mosquitto_sub -h "$MQTT_HOST" -p 1883 \
            -u "$MQTT_USER" -P "$MQTT_PASS" \
            -t "SE/commande" \
        | while read -r msg; do
            process_mqtt_command "$msg"
        done
        log "Connexion MQTT perdue -- reconnexion..." "WARN"
        sleep 0.5
    done
}
main