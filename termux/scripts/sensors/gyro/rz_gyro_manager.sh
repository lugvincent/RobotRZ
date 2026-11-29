#!/bin/bash
# =============================================================================
# SCRIPT  : rz_gyro_manager.sh
# CHEMIN  : ~/robotRZ-smartSE/termux/scripts/sensors/gyro/rz_gyro_manager.sh
#
# OBJECTIF
# --------
# Gestionnaire du capteur gyroscope du smartphone (SE).
# Fait le pont entre le capteur Android et SP (via MQTT/VPIV). (v2.3) La mesure
# vient de fifo/capteurs/gyro.json, tenu par rz_capteurs_flux.sh : ce manager
# n'appelle jamais termux-sensor.
#
# DESCRIPTION FONCTIONNELLE
# -------------------------
# 1. Charge la configuration depuis gyro_runtime.json (généré par check_config.sh)
#    ou depuis courant_init.json en fallback.
# 2. Envoie les ACK de réception à SP pour modeGyro, paraGyro, angleVSEBase.
# 3. Selon le mode actif, publie les données via la FIFO fifo_termux_in :
#       - DATACont : flux brut à freqCont Hz  → $F:Gyro:dataContGyro:*:[x,y,z]#
#       - DATAMoy  : flux moyenne à freqMoy Hz → $F:Gyro:dataMoyGyro:*:[x,y,z]#
#       - ALERTE   : surveille les seuils      → $E:Gyro:statusGyro:*:ALERTE#  (URGENCE)
#       - OFF      : aucun flux, signale OFF
# 4. Envoie statusGyro uniquement en cas de changement d'état. (v2.4) Catégorie I
#    (information) pour OFF, OK et ERROR ; catégorie E (urgence) SEULEMENT pour
#    ALERTE (inclinaison dépassée : sécurité anti-chute). Voir update_status().
#
# FLUX DE DONNÉES
# ---------------
#   Manager → fifo_termux_in → rz_vpiv_parser.sh → MQTT → SP
#   (Le manager n'appelle JAMAIS mosquitto_pub directement)
#
# TABLE A - PROPRIETES IMPLÉMENTÉES
# -----------------------------------
# SP → SE (réception depuis courant_init.json / gyro_runtime.json) :
#   modeGyro     enum  OFF|DATACont|DATAMoy|ALERTE
#   paraGyro     obj   {freqCont, freqMoy, seuilMesure{x,y,z}, seuilAlerte{x,y}, nbValPourMoy}
#   angleVSEBase num   deg×10  (angle vertical machine BASE+THB, correction tangage)
#
# SE → SP (publication MQTT) :
#   modeGyro     I   ACK réception du mode
#   paraGyro     I   ACK réception des paramètres (image réelle utilisée)
#   angleVSEBase I   ACK réception de l'angle
#   dataContGyro F   [x,y,z] rad/s×100  (FLUX, si modeGyro=DATACont)
#   dataMoyGyro  F   [x,y,z] rad/s×100  (FLUX, si modeGyro=DATAMoy)
#   statusGyro   E   OFF|OK|ALERTE|ERROR (EVT, uniquement si changement)
#
# ARTICULATION AVEC LES AUTRES SCRIPTS
# --------------------------------------
# - check_config.sh      : génère gyro_runtime.json depuis courant_init.json (à lancer avant)
# - courant_init.sh      : (dev) simule l'envoi SP, génère courant_init.json
# - rz_vpiv_parser.sh    : publie sur MQTT (SE/statut) ce que ce manager écrit dans
#                          fifo_termux_in ; il ne touche pas à la config du gyro
# - rz_state-manager.sh  : (v2.0+) reçoit les ordres $V:Gyro de SP, écrit
#                          gyro_runtime.json, ajuste le lecteur des capteurs (v2.1)
#                          puis RELANCE ce manager, qui renvoie les accusés réels
# - rz_capteurs_flux.sh  : (v2.3) seul lecteur des capteurs, lancé à la demande ;
#                          écrit fifo/capteurs/gyro.json lu ici
# - error_handler.sh     : pour signaler les urgences si défaut capteur
#
# PRECAUTIONS
# -----------
# - Le capteur gyroscope n'est pas disponible sur tous les smartphones.
#   (v2.1) En cas d'absence : statusGyro = ERROR et rien n'est publié. La
#   simulation n'existe plus que sur demande explicite : RZ_SIMULATION=1.
# - Les valeurs rad/s sont multipliées par 100 pour éviter les flottants (règle Table A).
# - angleVSEBase est envoyé par SP comme flux (CAT=F) : dynamique hors paraGyro.
#   Ce script le lit depuis la config au démarrage ; un changement envoyé par SP
#   est appliqué par rz_state-manager.sh, qui relance ce manager.
# - Le script tourne en boucle infinie. Lancer en arrière-plan ou via un service.
#
# DEPENDANCES
# -----------
#   - jq           : manipulation JSON
#   - rz_capteurs_flux.sh : fournit la mesure (fifo/capteurs/gyro.json)
#   - awk           : calcul période (flottant)
#   - fifo_termux_in: pipe nommée créée par fifo_manager.sh (obligatoire)
#
# AUTEUR  : Vincent Philippe
# VERSION : 2.4  (29/11/2026 - Claude) : catégorie E réservée aux URGENCES (règle R0_DetectUrgence de SP : toute
#           trame E = urgence). Constaté le 29/11 : un simple « statusGyro = OFF »
#           mettait le robot en urgence. Décision de Vincent : corriger à la source,
#           les informations non urgentes partent en catégorie I.
#           statusGyro : $I pour OFF/OK/ERROR, $E pour ALERTE uniquement.
# VERSION PRÉCÉDENTE : 2.3  (28/11/2026 nuit - correctif Claude) : le manager ne lance plus
#   termux-sensor ; il lit la dernière mesure dans fifo/capteurs/gyro.json, tenu
#   par rz_capteurs_flux.sh, SEUL lecteur des capteurs du téléphone (les sessions
#   termux-sensor orphelines de la v2.2 finissaient par bloquer les capteurs).
# VERSION PRÉCÉDENTE : 2.2  (28/11/2026 soir - correctif Claude) : capteur lu EN CONTINU
#   (termux-sensor -n 1 renvoyait « {} » 4 fois sur 5), nom « Gyroscope »,
#   tolérance de 3 lectures ratées avant statusGyro ERROR (fin des alternances).
# VERSION PRÉCÉDENTE : 2.1  (28/11/2026 - correctif Claude) :
#   1. lecture robuste du capteur (valeurs imbriquées sous le nom du capteur) ;
#   2. plus de simulation silencieuse : capteur illisible = aucune donnée publiée,
#      statusGyro ERROR, simulation seulement si RZ_SIMULATION=1 ;
#   3. paraGyro et angleVSEBase relus au BON endroit de gyro_runtime.json
#      (check_config.sh les écrit sous « .gyro » ; la v2.0 les cherchait à la
#      racine et prenait donc toujours les valeurs par défaut, sans le dire) ;
#   4. une acquisition ratée saute l'envoi (« acquire_measure || continue »).
#   Le mode peut désormais changer en cours de route : rz_state-manager.sh v2.0
#   met à jour gyro_runtime.json et RELANCE ce script, qui renvoie ses accusés.
# VERSION PRÉCÉDENTE : 2.0  (Conformité Table A - VPIV corrigés - MQTT réel)
# DATE    : 2026-03-03
# =============================================================================

# =============================================================================
# CONFIGURATION CHEMINS
# =============================================================================

# Détection dynamique : smartphone ou PC de développement
if [ -d "/data/data/com.termux/files" ]; then
    BASE_DIR="/data/data/com.termux/files/home/robotRZ-smartSE/termux"
else
    BASE_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
fi

# Fichier runtime généré par check_config.sh (source principale au démarrage)
RUNTIME_JSON="$BASE_DIR/config/gyro_runtime.json"

# Fallback si gyro_runtime.json absent (dev sans check_config.sh)
COURANT_JSON="$BASE_DIR/config/courant_init.json"

LOG_FILE="$BASE_DIR/logs/gyro.log"

# FIFO de sortie : le manager écrit ici, rz_vpiv_parser.sh lit et publie MQTT
# Architecture : Manager → fifo_termux_in → Parser → MQTT → SP
FIFO_OUT="$BASE_DIR/fifo/fifo_termux_in"

# =============================================================================
# VALEURS PAR DÉFAUT (écrasées par load_config)
# =============================================================================

modeGyro="OFF"
angleVSEBase=0
statusGyro=""       # Vide au démarrage pour forcer le premier envoi statusGyro

# Paramètres paraGyro
freqCont=10         # Fréquence flux continu en Hz
freqMoy=2           # Fréquence flux moyenne en Hz
nbValPourMoy=5      # Nombre de valeurs pour calculer la moyenne
seuilMesureX=10     # Seuil filtrage bruit axe X (rad/s×100) - valeurs < ignorées
seuilMesureY=10     # Seuil filtrage bruit axe Y
seuilMesureZ=5      # Seuil filtrage bruit axe Z
seuilAlerteX=300    # Seuil déclenchement alerte axe X (roulis)
seuilAlerteY=300    # Seuil déclenchement alerte axe Y (tangage, après correction angleVSEBase)

# =============================================================================
# FONCTIONS UTILITAIRES
# =============================================================================

# Journalisation dans le fichier log
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [GYRO] $1" >> "$LOG_FILE"
}

# Envoi d'une trame VPIV vers le parser via la FIFO fifo_termux_in.
# Le parser (rz_vpiv_parser.sh) lit cette FIFO et publie sur MQTT.
# Architecture : Manager → FIFO → Parser → MQTT → SP
# Usage : send_vpiv "$trame_vpiv"
send_vpiv() {
    local trame="$1"

    # Vérification que la FIFO existe et est bien une pipe nommée
    if [ ! -p "$FIFO_OUT" ]; then
        log "WARN : FIFO $FIFO_OUT absente ou invalide. Trame perdue : $trame"
        return 1
    fi

    # Écriture non-bloquante dans la FIFO (timeout 2s pour éviter le blocage
    # si personne ne lit de l'autre côté)
    echo "$trame" > "$FIFO_OUT" &
    local pid_write=$!
    sleep 2 && kill "$pid_write" 2>/dev/null &   # Watchdog anti-blocage
    wait "$pid_write" 2>/dev/null

    log "FIFO → $trame"
}

# =============================================================================
# CHARGEMENT DE LA CONFIGURATION
# =============================================================================
# Lit gyro_runtime.json si présent (généré par check_config.sh),
# sinon lit courant_init.json directement (fallback développement).
# Envoie les ACK VPIV à SP après chargement.

load_config() {

    local src_file

    # --- Sélection source de config ---
    if [ -f "$RUNTIME_JSON" ]; then
        src_file="$RUNTIME_JSON"
        log "Config source : gyro_runtime.json"
    elif [ -f "$COURANT_JSON" ]; then
        src_file="$COURANT_JSON"
        log "WARN : gyro_runtime.json absent, fallback sur courant_init.json"
    else
        log "ERREUR CRITIQUE : Aucun fichier de config trouvé. Arrêt."
        send_vpiv "\$I:Gyro:statusGyro:*:ERROR#"      # (v2.4) I : panne, pas urgence
        exit 1
    fi

    # --- Lecture du mode ---
    modeGyro=$(jq -r '.modeGyro // .gyro.modeGyro // "OFF"' "$src_file")

    # --- Lecture paraGyro ---
    # Chemin différent selon que c'est gyro_runtime.json ou courant_init.json
    local para_prefix
    if [ "$src_file" = "$RUNTIME_JSON" ]; then
        para_prefix=".gyro"  # gyro_runtime.json : champs sous .gyro (v2.1 ; v2.0 disait « racine », à tort)
    else
        para_prefix=".gyro"  # courant_init.json : champs sous .gyro
    fi

    freqCont=$(jq -r "${para_prefix}.paraGyro.freqCont // 10"        "$src_file")
    freqMoy=$(jq -r "${para_prefix}.paraGyro.freqMoy // 2"           "$src_file")
    nbValPourMoy=$(jq -r "${para_prefix}.paraGyro.nbValPourMoy // 5"  "$src_file")
    seuilMesureX=$(jq -r "${para_prefix}.paraGyro.seuilMesure.x // 10" "$src_file")
    seuilMesureY=$(jq -r "${para_prefix}.paraGyro.seuilMesure.y // 10" "$src_file")
    seuilMesureZ=$(jq -r "${para_prefix}.paraGyro.seuilMesure.z // 5"  "$src_file")
    seuilAlerteX=$(jq -r "${para_prefix}.paraGyro.seuilAlerte.x // 300" "$src_file")
    seuilAlerteY=$(jq -r "${para_prefix}.paraGyro.seuilAlerte.y // 300" "$src_file")
    angleVSEBase=$(jq -r "${para_prefix}.angleVSEBase // 0"            "$src_file")

    log "Config chargée : mode=$modeGyro freqCont=$freqCont freqMoy=$freqMoy nbVal=$nbValPourMoy angle=$angleVSEBase"
    log "  seuilMesure=[${seuilMesureX},${seuilMesureY},${seuilMesureZ}] seuilAlerte=[${seuilAlerteX},${seuilAlerteY}]"

    # --- ACK modeGyro → SP (Table A : $I:Gyro:modeGyro:*:<mode>#) ---
    send_vpiv "\$I:Gyro:modeGyro:*:${modeGyro}#"

    # --- ACK paraGyro → SP : image réelle des paramètres utilisés (Table A : $I:Gyro:paraGyro:*:{...}#) ---
    # On renvoie l'objet complet avec tous les champs pour que SP puisse vérifier
    local ack_para
    ack_para="{\"freqCont\":${freqCont},\"freqMoy\":${freqMoy},\"seuilMesure\":[${seuilMesureX},${seuilMesureY},${seuilMesureZ}],\"seuilAlerte\":[${seuilAlerteX},${seuilAlerteY}],\"nbValPourMoy\":${nbValPourMoy}}"
    send_vpiv "\$I:Gyro:paraGyro:*:${ack_para}#"

    # --- ACK angleVSEBase → SP (Table A : $I:Gyro:angleVSEBase:*:<val>#) ---
    send_vpiv "\$I:Gyro:angleVSEBase:*:${angleVSEBase}#"
}

# =============================================================================
# GESTION DU STATUS GYRO
# =============================================================================
# Envoie statusGyro UNIQUEMENT si l'état change (évite le flood MQTT).
# Table A (classeur 1.4) : $I:Gyro:statusGyro:*:OFF|OK|ERROR#   (information)
#                          $E:Gyro:statusGyro:*:ALERTE#         (URGENCE, sécurité anti-chute)

update_status() {
    local new_status="$1"

    if [ "$new_status" != "$statusGyro" ]; then
        statusGyro="$new_status"
        # (v2.4) Seule ALERTE est une urgence pour SP (catégorie E) ; le reste est une information.
        if [ "$statusGyro" = "ALERTE" ]; then
            send_vpiv "\$E:Gyro:statusGyro:*:${statusGyro}#"
        else
            send_vpiv "\$I:Gyro:statusGyro:*:${statusGyro}#"
        fi
        log "statusGyro → $statusGyro"
    fi
}

# =============================================================================
# SIMULATION MESURE (fallback développement)
# =============================================================================
# Génère des valeurs aléatoires dans la plage ±300 rad/s×100.
# À DÉSACTIVER en production réelle (remplacer par read_real_sensor uniquement).

simulate_measure() {
    x=$((RANDOM % 600 - 300))
    y=$((RANDOM % 600 - 300))
    z=$((RANDOM % 600 - 300))
}

# =============================================================================
# LECTURE DU CAPTEUR (v2.3, 28/11/2026) : depuis le fichier tenu par rz_capteurs_flux.sh
# =============================================================================
# Ce manager ne lance PLUS termux-sensor (v2.2 le faisait : chaque relance
# laissait une session orpheline, et au bout de quelques relances plus aucune
# ne recevait de mesure -- 10 sessions constatées sur le Doro le 28/11).
# Le seul lecteur des capteurs est rz_capteurs_flux.sh (lancé À LA DEMANDE par
# rz_start.sh et rz_state-manager.sh, avant ce manager, si son mode n'est pas OFF),
# qui écrit la dernière mesure dans fifo/capteurs/gyro.json : [a, b, c] en rad/s.
FICHIER_MESURE="$BASE_DIR/fifo/capteurs/gyro.json"
AGE_MAX_S=2                   # mesure plus vieille : périmée (capteur muet ou lecteur arrêté)
echecs_lecture=0              # lectures ratées consécutives
SEUIL_ECHECS=3                # au-delà : capteur déclaré muet (une seule fois)

# Remplit x, y, z (valeur × 100, arrondie : pas de décimale en VPIV).
# Retourne 1 si le fichier manque, est périmé ou illisible.
read_real_sensor() {
    [ -f "$FICHIER_MESURE" ] || return 1
    local age
    age=$(( $(date +%s) - $(stat -c %Y "$FICHIER_MESURE" 2>/dev/null || echo 0) ))
    [ "$age" -le "$AGE_MAX_S" ] || return 1
    read -r x y z < <(jq -r 'map(. * 100 | round) | "\(.[0]) \(.[1]) \(.[2])"' "$FICHIER_MESURE" 2>/dev/null)
    [ -n "$x" ] && [ -n "$y" ] && [ -n "$z" ] && [ "$z" != "null" ]
}

acquire_measure() {
    # (v2.1) Plus de simulation silencieuse : capteur muet = rien n'est publié.
    #        Simulation possible pour le développement : RZ_SIMULATION=1.
    # (v2.3) La mesure vient du fichier tenu par rz_capteurs_flux.sh.
    # (v2.2) Tolérance : une lecture ratée isolée n'est plus signalée ; le
    #        capteur n'est déclaré muet qu'après $SEUIL_ECHECS échecs DE SUITE
    #        (fin des alternances ERROR / OK du 28/11).
    if [ "${RZ_SIMULATION:-0}" = "1" ]; then
        simulate_measure
        return 0
    fi
    if read_real_sensor; then
        if [ "$echecs_lecture" -ge "$SEUIL_ECHECS" ]; then
            log "Capteur réel de nouveau lisible"; update_status "OK"
        fi
        echecs_lecture=0
        return 0
    fi
    echecs_lecture=$((echecs_lecture + 1))
    if [ "$echecs_lecture" -eq "$SEUIL_ECHECS" ]; then
        log "ERREUR : aucune mesure récente dans $FICHIER_MESURE depuis $SEUIL_ECHECS essais (rz_capteurs_flux.sh arrêté ?) -- rien n'est publié. Pour simuler : RZ_SIMULATION=1"
        update_status "ERROR"
    fi
    sleep 1
    return 1
}

# =============================================================================
# FILTRAGE BRUIT
# =============================================================================
# Si la valeur absolue est inférieure au seuil de mesure → mise à zéro.
# Règle Table A : moyenne calculée uniquement sur valeurs > seuilMesure.

apply_noise_filter() {
    # ${x#-} = valeur absolue de x (supprime le signe moins éventuel)
    [ "${x#-}" -lt "$seuilMesureX" ] && x=0
    [ "${y#-}" -lt "$seuilMesureY" ] && y=0
    [ "${z#-}" -lt "$seuilMesureZ" ] && z=0
}

# =============================================================================
# MODE DATACont — Flux continu haute fréquence
# =============================================================================
# Publie les valeurs brutes à freqCont Hz.
# Table A : $F:Gyro:dataContGyro:*:[x,y,z]#   (rad/s×100)
# Ici vitesses angulaires brutes, utilisées pour l'odométrie côté SP/Arduino.

mode_dataCont() {
    # Calcul de la période d'attente entre deux envois (en secondes, float)
    local period
    period=$(awk "BEGIN {printf \"%.4f\", 1/$freqCont}")

    log "Mode DATACont démarré (freqCont=${freqCont}Hz, période=${period}s)"
    update_status "OK"

    while [ "$modeGyro" = "DATACont" ]; do

        sleep "$period"

        acquire_measure || continue   # (v2.1) capteur illisible : on saute
        apply_noise_filter   # Supprime le bruit, pas de seuil alerte en mode continu

        # Publication du flux vers SP (Table A : dataContGyro)
        send_vpiv "\$F:Gyro:dataContGyro:*:[${x},${y},${z}]#"

    done

    log "Mode DATACont terminé (modeGyro changé à $modeGyro)"
}

# =============================================================================
# MODE DATAMoy — Flux de valeurs moyennées
# =============================================================================
# Accumule nbValPourMoy mesures valides (> seuilMesure) puis publie la moyenne.
# Envoi à freqMoy Hz.
# Table A : $F:Gyro:dataMoyGyro:*:[x,y,z]#   (rad/s×100)

mode_dataMoy() {
    local period
    period=$(awk "BEGIN {printf \"%.4f\", 1/$freqMoy}")

    log "Mode DATAMoy démarré (freqMoy=${freqMoy}Hz, nbValPourMoy=${nbValPourMoy})"
    update_status "OK"

    while [ "$modeGyro" = "DATAMoy" ]; do

        sleep "$period"

        # Accumulation des mesures valides (non nulles après filtrage)
        local count=0 sumX=0 sumY=0 sumZ=0

        while [ "$count" -lt "$nbValPourMoy" ]; do

            acquire_measure || continue   # (v2.1) capteur illisible : on saute
            apply_noise_filter

            # Règle Table A : n'intégrer dans la moyenne que les valeurs non nulles
            if [ "$x" -ne 0 ] || [ "$y" -ne 0 ] || [ "$z" -ne 0 ]; then
                sumX=$((sumX + x))
                sumY=$((sumY + y))
                sumZ=$((sumZ + z))
                count=$((count + 1))
            fi

        done

        # Calcul de la moyenne entière
        local avgX=$((sumX / nbValPourMoy))
        local avgY=$((sumY / nbValPourMoy))
        local avgZ=$((sumZ / nbValPourMoy))

        # Publication flux moyen vers SP (Table A : dataMoyGyro)
        send_vpiv "\$F:Gyro:dataMoyGyro:*:[${avgX},${avgY},${avgZ}]#"

    done

    log "Mode DATAMoy terminé (modeGyro changé à $modeGyro)"
}

# =============================================================================
# MODE ALERTE — Surveillance des seuils angulaires
# =============================================================================
# Surveille en continu les axes X (roulis) et Y (tangage).
# Le tangage est corrigé par angleVSEBase pour compenser l'inclinaison machine.
# Déclenche statusGyro=ALERTE si un seuil est dépassé.
# Table A : $E:Gyro:statusGyro:*:ALERTE#

mode_alerte() {
    log "Mode ALERTE démarré (seuilAlerteX=$seuilAlerteX, seuilAlerteY=$seuilAlerteY, angleVSEBase=$angleVSEBase)"
    update_status "OK"

    while [ "$modeGyro" = "ALERTE" ]; do

        acquire_measure || continue   # (v2.1) capteur illisible : on saute
        apply_noise_filter

        # Correction tangage : on soustrait l'angle de référence machine (angleVSEBase)
        # pour obtenir l'écart par rapport à la verticale réelle
        local y_corr=$((y - angleVSEBase))

        # Test de dépassement de seuil (valeur absolue)
        if [ "${x#-}" -gt "$seuilAlerteX" ] || \
           [ "${y_corr#-}" -gt "$seuilAlerteY" ]; then
            update_status "ALERTE"
            log "  ALERTE : x=${x} (seuil${seuilAlerteX}) y_corr=${y_corr} (seuil${seuilAlerteY})"
        else
            update_status "OK"
        fi

        sleep 0.1   # Fréquence de scrutation : 10 Hz (fixe en mode alerte)

    done

    log "Mode ALERTE terminé (modeGyro changé à $modeGyro)"
}

# =============================================================================
# MAIN — Point d'entrée principal
# =============================================================================

main() {
    log "=========================================="
    log "Démarrage rz_gyro_manager.sh  v2.4"
    log "=========================================="

    # Vérification des dépendances
    if ! command -v jq &>/dev/null; then
        log "ERREUR CRITIQUE : jq non installé. Arrêt."
        exit 1
    fi

    # Vérification que la FIFO de sortie est accessible
    if [ ! -p "$FIFO_OUT" ]; then
        log "WARN : FIFO $FIFO_OUT absente au démarrage. Lancer fifo_manager.sh create."
        # On continue : la FIFO peut être créée entre-temps
    fi

    # Chargement de la configuration et envoi des ACK vers SP
    load_config

    # Aiguillage vers le mode actif
    log "Lancement mode : $modeGyro"
    case "$modeGyro" in

        OFF)
            update_status "OFF"
            log "Mode OFF : aucun flux. Script terminé normalement."
            ;;

        DATACont)
            mode_dataCont
            ;;

        DATAMoy)
            mode_dataMoy
            ;;

        ALERTE)
            mode_alerte
            ;;

        *)
            # Mode inconnu : signaler l'erreur à SP et sortir
            log "ERREUR : modeGyro inconnu = '$modeGyro'"
            update_status "ERROR"
            exit 1
            ;;
    esac

    log "rz_gyro_manager.sh terminé."
}

# Lancement
main