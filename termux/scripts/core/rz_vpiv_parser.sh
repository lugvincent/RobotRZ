#!/bin/bash
# =============================================================================
# SCRIPT  : rz_vpiv_parser.sh
# CHEMIN  : ~/robotRZ-smartSE/termux/scripts/core/rz_vpiv_parser.sh
#
# OBJECTIF
# --------
# Daemon central d'aiguillage des trames VPIV reçues via MQTT (topic SE/commande).
# Décode chaque trame, gère les urgences (Point C), les retours vocaux,
# puis dispatche vers le bon FIFO ou script selon la CAT et le MODULE.
#
# DESCRIPTION FONCTIONNELLE
# -------------------------
# 1. Écoute continue sur MQTT (SE/commande).
# 2. Validation format VPIV : $CAT:MODULE:PROP:INST:VALUE#
# 3. POINT C — urgence : si CAT=E + MODULE=Urg + PROP=etat + VALUE=danger
#              → lancement immédiat de safety_stop.sh
# 4. Retour vocal (si typePtge != 0) :
#    - COM:error → TTS "Erreur : ..."
#    - COM:info  → TTS "..."
#    - Urg:etat  → TTS selon code urgence
# 5. Aiguillage par CAT :
#    - CAT=A (Applications)  → fifo_appli_in   (rz_appli_manager.sh)
#    - CAT=V/F (Consignes)   → selon MODULE :
#        CamSE               → rz_camera_manager.sh
#        Appli/Zoom/TTS      → fifo_tasker_in
#        TorchSE / Voice     → gestionnaires dédiés
#        CfgS, Gyro, Mag, Sys, Mtr, STT et autres : RIEN ici (v2.6) —
#                              rz_state-manager.sh est lui-même abonné à
#                              SE/commande et les traite directement.
#    - CAT=A (Voice intent)  → fifo_tasker_in si MODULE=Voice
#    - CAT=I/E               → seulement Urg (ACK $I:Urg) et Voice (TTS urgence) ;
#                              le reste est traité par rz_state-manager.sh (v2.6)
#      EXCEPTION (v2.4) : MODULE=STT + PROP=intent → fichier de
#      corrélation dédié, PAS fifo_termux_in (voir NOUVEAUTÉS v2.4)
# 6. ACK VPIV (COM:info) envoyé sur SE/statut pour chaque trame traitée
#    (sauf exception STT.intent v2.4, voir ci-dessus).
#
# TABLE A — VPIV TRAITÉS (CAT entrants)
# --------------------------------------
#   CAT=V/F : Consignes SP→SE  (moteurs, caméra, config, ...)
#   CAT=A   : Applications SP→SE  (Appli.Baby, Appli.zoom, ExprTasker, ...)
#   CAT=E   : Événements SP→SE  (urgences, états)
#   CAT=I   : Informations SP→SE  (retours, ACK)
#
# INTERACTIONS
# ------------
#   Écoute  : MQTT topic SE/commande  (mosquitto_sub)
#   Publie  : MQTT topic SE/statut    (ACK, erreurs)
#   Publie  : MQTT topic SE/presence  (v2.8 : seulement EN_LIGNE après une
#             reconnexion ; le TESTAMENT « PERDU » est confié au broker, voir
#             lecteur_fifo_vers_mqtt). EN_LIGNE au démarrage et ARRET à l'arrêt
#             sont publiés par rz_start.sh.
#   Lit     : fifo/se_en_ligne        (v2.8 : témoin posé par rz_start.sh quand SE
#             est prêt ; s'il existe, une reconnexion republie EN_LIGNE)
#   Écrit   : fifo/fifo_termux_in     (= FILE DE SORTIE vers SP : tout ce qui y est
#                                       écrit est publié sur SE/statut, voir main())
#   Écrit   : fifo/fifo_tasker_in     (Tasker bridge)
#   Écrit   : fifo/fifo_appli_in      (rz_appli_manager.sh — CAT=A)
#   Écrit   : fifo/fifo_voice_in    (rz_voice_manager.sh — TTS, vol, output)
#   Écrit   : fifo/stt_ack/<id_requete>.ack  (v2.4 — voir NOUVEAUTÉS)
#   Lit     : config/global.json      (typePtge, pour retour vocal)
#   Lit     : fifo/fifo_termux_in     (trames SE→SP : managers capteurs)#   Appelle : scripts/core/safety_stop.sh  (Point C urgence)
#   Appelle : scripts/sensors/cam/rz_camera_manager.sh
#
# PRÉCAUTIONS
# -----------
# - fifo_appli_in doit exister (créé par fifo_manager.sh create).
# - Les trames CAT=A Appli sont transmises telles quelles à fifo_appli_in,
#   sans modification ni validation du contenu (délégué à rz_appli_manager.sh).
# - En cas de FIFO plein ou bloqué : l'écriture est non-bloquante (timeout 1s).
# - La boucle MQTT se relance automatiquement après chaque déconnexion (sleep 0.5s).
# - v2.4 : le dossier fifo/stt_ack/ est créé à la volée (mkdir -p) — pas
#   besoin de l'ajouter à fifo_manager.sh create.
# - v2.4 : une trame $I:STT:intent:<id>:...# ne repart JAMAIS vers SP
#   (ni fifo_termux_in, ni l'ACK générique de fin de fonction) — c'est
#   une réponse déjà destinée à SE (rz_stt_handler.sh), pas un événement
#   à faire remonter. Vérifié : le `return` dans ce cas précis saute bien
#   le bloc ACK générique en fin de process_command().
#
# DÉPENDANCES
# -----------
#   mosquitto_sub, mosquitto_pub, jq, termux-tts-speak
#   safety_stop.sh, rz_camera_manager.sh
#   inotify-tools (optionnel) : inotifywait pour le watcher vpiv_out.txt
#                               fallback polling 300ms si absent
#
# AUTEUR  : Vincent Philippe
# VERSION : 2.10 (02/12/2026 -- Claude : SIGNE DE VIE « EN_LIGNE » toutes les 30 s.
#           Constaté par Vincent le 02/12 (essai Wi-Fi coupé) : après le retour du
#           réseau, SP restait sur « liaison perdue ». Cause, vérifiée sur un vrai
#           broker : mosquitto_pub -l NE S'ARRÊTE PAS quand la liaison tombe, il se
#           RECONNECTE TOUT SEUL ; la v2.8 attendait sa mort pour republier EN_LIGNE,
#           ce qui n'arrivait jamais, et le message conservé restait « PERDU ».
#           Désormais, tant que SE est prêt (témoin fifo/se_en_ligne), EN_LIGNE est
#           republié toutes les PERIODE_PRESENCE_S secondes : retour constaté par SP
#           en 30 s au plus. SP (Présence SE 1.2) ne renvoie sa configuration qu'au
#           PASSAGE à EN_LIGNE, pas à chaque signe de vie.)
# VERSION PRÉCÉDENTE : 2.9  (29/11/2026 -- Claude : catégorie E réservée aux URGENCES (règle R0_DetectUrgence de SP : toute
#           trame E = urgence). Constaté le 29/11 : un simple « statusGyro = OFF »
#           mettait le robot en urgence. Décision de Vincent : corriger à la source,
#           les informations non urgentes partent en catégorie I.
#           Trame reçue invalide : $I:COM:error (Table A : COM.error est en I) au
#           lieu de $E:COM:error.)
# VERSION PRÉCÉDENTE : 2.8  (29/11/2026 -- Claude : PRÉSENCE DE SE (lot « Présence et
#           synchronisation »). La connexion permanente de publication vers SP
#           (mosquitto_pub -l) confie au broker un TESTAMENT (« Last Will and
#           Testament ») : si SE disparaît sans prévenir (téléphone éteint, Termux
#           tué, Wi-Fi perdu), le broker publie lui-même, au plus tard 15 s après,
#           $I:COM:presence:SE:PERDU# sur SE/presence (message conservé, « retain »).
#           Après une reconnexion, EN_LIGNE est republié si SE était prêt.
#           Voir lecteur_fifo_vers_mqtt().)
# VERSION PRÉCÉDENTE : 2.7  (28/11/2026 soir -- correctif Claude : FILE DE SORTIE FIABLE.
#           La FIFO fifo_termux_in était ouverte et refermée à chaque trame :
#           trames perdues et « Broken pipe » chez les managers. Voir la fonction
#           lecteur_fifo_vers_mqtt().)
# VERSION PRÉCÉDENTE : 2.6  (28/11/2026 -- correctif Claude : FIN DE L'ÉCHO DES ORDRES.
#           fifo_termux_in n'est lue que par la boucle « FIFO → MQTT SE/statut »
#           de ce script : c'est la file de SORTIE vers SP, pas une entrée des
#           managers (aucun autre script ne la lit). Y écrire un ordre reçu de SP
#           le renvoyait donc tel quel à SP. Constaté le 28/11/2026 : un
#           $V:Gyro:modeGyro:*:DATACont# faisait des allers-retours SE <-> SP,
#           en doublant à chaque tour (ce script ET rz_state-manager.sh l'écrivaient).
#           Corrigé : les ordres V/F des modules sans gestionnaire dédié, et les
#           trames I/E autres que Urg, ne sont plus écrits dans fifo_termux_in.
#           Leur traitement réel est dans rz_state-manager.sh (abonné à
#           SE/commande). L'ACK générique de réception ($I:COM:info:SE:ACK_...#)
#           est conservé : il ne porte pas la propriété et ne peut pas boucler.
#           Côté SP, fn_parse_vpiv_v3 v3.1 ignore aussi tout $V/$A venant de SE.)
# VERSION PRÉCÉDENTE : 2.5  (06/08/2026 -- correctif Claude : suppression du -C1 dans
#           la boucle MQTT principale, remplace par une connexion
#           persistante. Meme defaut et meme correctif que rz_state-
#           manager.sh v1.9 le meme jour -- fenetre morte ~0.5s apres
#           chaque message pouvait faire perdre un second message
#           rapproche du premier.
#
# NOUVEAUTÉS v2.4
# ---------------
# - Ajout d'un cas spécial dans process_command(), au tout début du bloc
#   CAT="I"|"E" : si MODULE=STT et PROP=intent, la trame ne suit PAS le
#   chemin générique (write_fifo FIFO_TERMUX, qui la republierait vers
#   SP sur SE/statut). Elle est écrite dans un fichier dédié
#   fifo/stt_ack/<INST>.ack (INST porte l'id_requete de corrélation,
#   généré par rz_stt_handler.sh v3.1 à l'émission de la capsule
#   STT.intent d'origine). C'est ce fichier que wait_for_ack() (nouveau
#   dans rz_stt_handler.sh v3.1) surveille pour savoir si SP a validé ou
#   rejeté une commande vocale nécessitant une résolution côté SP
#   (TRADUCTION/CALCUL/MACRO — voir schema_mecanisme_resolution_
#   intents_V1.html). Un `return` explicite évite que cette trame tombe
#   aussi dans l'ACK générique de fin de process_command().
# - Les NOUVEAUTÉS v2.3 (watch_vpiv_out) sont conservées à l'identique
#   ci-dessous, aucune modification.
#
# NOUVEAUTÉS v2.3 (conservées)
# -----------------------------
# - Ajout constante VPIV_OUT_FILE : /storage/emulated/0/Tasker/RobotRZ/vpiv_out.txt
# - Ajout fonction watch_vpiv_out() : surveille vpiv_out.txt écrit par Tasker
#   (scènes menu, boutons user) et injecte la trame dans fifo_termux_in
#   → mosquitto_pub SE/statut → SP.
#   Mode inotifywait si inotify-tools installé, sinon polling 300ms.
# - Ajout VPIV_WATCHER_PID : arrêt propre du watcher dans le trap EXIT.
# =============================================================================

# =============================================================================
# CONFIGURATION DES CHEMINS
# =============================================================================

if [ -d "/data/data/com.termux/files" ]; then
    BASE_DIR="/data/data/com.termux/files/home/robotRZ-smartSE/termux"
else
    BASE_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
fi

export CONFIG_DIR="$BASE_DIR/config"
FIFO_DIR="$BASE_DIR/fifo"
LOG_DIR="$BASE_DIR/logs"

FIFO_TASKER="$FIFO_DIR/fifo_tasker_in"
FIFO_TERMUX="$FIFO_DIR/fifo_termux_in"
FIFO_APPLI="$FIFO_DIR/fifo_appli_in"      # ← Ajout : CAT=A Applications
FIFO_VOICE="$FIFO_DIR/fifo_voice_in"   # module Voice (TTS, vol, output)
FIFO_RETURN="$FIFO_DIR/fifo_return"
STT_ACK_DIR="$FIFO_DIR/stt_ack"           # v2.4 — fichiers de corrélation ACK STT
VPIV_OUT_FILE="/storage/emulated/0/Tasker/RobotRZ/vpiv_out.txt"
LOG_FILE="$LOG_DIR/vpiv_parser.log"

MQTT_BROKER="robotz-vincent.duckdns.org"
MQTT_TOPIC="SE/commande"

# Lecture credentials MQTT depuis keys.json
KEYS_FILE="$BASE_DIR/config/keys.json"
MQTT_USER=$(jq -r '.MQTT_USER // empty' "$KEYS_FILE" 2>/dev/null)
MQTT_PASS=$(jq -r '.MQTT_PASS // empty' "$KEYS_FILE" 2>/dev/null)
MQTT_HOST=$(jq -r '.MQTT_HOST // empty' "$KEYS_FILE" 2>/dev/null)
# Fallback si keys.json absent
MQTT_BROKER="${MQTT_HOST:-robotz-vincent.duckdns.org}"

# ── (v2.8) Présence de SE ──
TOPIC_PRESENCE="SE/presence"
KEEPALIVE_S=10                       # le broker déclare SE perdu après 1,5 x 10 s = 15 s de silence
TEMOIN_EN_LIGNE="$FIFO_DIR/se_en_ligne"   # posé par rz_start.sh quand SE est prêt
PERIODE_PRESENCE_S=30                # (v2.10) signe de vie EN_LIGNE (voir lecteur_fifo_vers_mqtt)

# =============================================================================
# UTILITAIRES
# =============================================================================

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] [VPIV] $1" >> "$LOG_FILE"
    echo "$1"
}

# Écriture non-bloquante dans un FIFO (timeout 1s, évite blocage si lecteur absent)
write_fifo() {
    local fifo="$1"
    local trame="$2"
    if [ ! -p "$fifo" ]; then
        log "WARN : FIFO absent ($fifo) — trame perdue : $trame"
        return 1
    fi
    # Écriture avec timeout 1s pour ne pas bloquer le parser
    echo "$trame" > "$fifo" &
    local pid_w=$!
    ( sleep 1 && kill "$pid_w" 2>/dev/null ) &
    wait "$pid_w" 2>/dev/null
    return $?
}
# =============================================================================
# WATCHER vpiv_out.txt — Tasker → MQTT (SE→SP)
# Surveille le fichier écrit par Tasker (scènes menu, boutons user).
# Chaque modification → contenu injecté dans fifo_termux_in → mosquitto_pub SE/statut
#
# Utilise inotifywait si disponible (pkg install inotify-tools),
# sinon bascule sur polling toutes les 300ms (latence acceptable — non critique).
# =============================================================================

watch_vpiv_out() {
    log "Watcher vpiv_out.txt démarré : $VPIV_OUT_FILE"

    # Créer le fichier s'il n'existe pas (évite erreur inotifywait)
    mkdir -p "$(dirname "$VPIV_OUT_FILE")"
    touch "$VPIV_OUT_FILE"

    if command -v inotifywait &>/dev/null; then
        # ── Mode inotifywait (réactif, sans polling) ──
        log "Watcher mode : inotifywait"
        while true; do
            inotifywait -e close_write -e modify \
                "$VPIV_OUT_FILE" 2>/dev/null
            local trame
            trame=$(tr -d '\n' < "$VPIV_OUT_FILE" 2>/dev/null)
            if [ -n "$trame" ]; then
                log "Tasker→FIFO→MQTT : $trame"
                write_fifo "$FIFO_TERMUX" "$trame"
            fi
        done
    else
        # ── Mode polling (fallback si inotify-tools absent) ──
        log "Watcher mode : polling 300ms (installer inotify-tools recommandé)"
        local last=""
        while true; do
            local trame
            trame=$(tr -d '\n' < "$VPIV_OUT_FILE" 2>/dev/null)
            if [ -n "$trame" ] && [ "$trame" != "$last" ]; then
                last="$trame"
                log "Tasker→FIFO→MQTT : $trame"
                write_fifo "$FIFO_TERMUX" "$trame"
            fi
            sleep 0.3
        done
    fi
}

# =============================================================================
# INITIALISATION DES FIFOS
# =============================================================================

init_fifo() {
    mkdir -p "$FIFO_DIR"
    mkdir -p "$STT_ACK_DIR"
    [ -p "$FIFO_TASKER"  ] || mkfifo "$FIFO_TASKER"
    [ -p "$FIFO_TERMUX"  ] || mkfifo "$FIFO_TERMUX"
    [ -p "$FIFO_APPLI"   ] || mkfifo "$FIFO_APPLI"
    [ -p "$FIFO_VOICE"  ] || mkfifo "$FIFO_VOICE"
    [ -p "$FIFO_RETURN"  ] || mkfifo "$FIFO_RETURN"
    log "FIFOs initialisés"
}

# =============================================================================
# VALIDATION FORMAT VPIV
# Format : $CAT:MODULE:PROP:INST:VALUE#
# CAT    : un caractère (V F A I E)
# =============================================================================

validate_vpiv() {
    [[ "$1" =~ ^\$(.):([^:]+):([^:]+):([^:]+):(.*)#$ ]]
}

# =============================================================================
# PROCESS_COMMAND — Traitement d'une trame VPIV validée
# Les groupes BASH_REMATCH sont remplis par validate_vpiv() en amont.
# =============================================================================

process_command() {
    local msg="$1"
    local CAT="${BASH_REMATCH[1]}"
    local MODULE="${BASH_REMATCH[2]}"
    local PROP="${BASH_REMATCH[3]}"
    local INST="${BASH_REMATCH[4]}"
    local VAL="${BASH_REMATCH[5]}"

    log "Trame : CAT=$CAT MODULE=$MODULE PROP=$PROP INST=$INST VAL=$VAL"

    # =========================================================================
    # POINT C — URGENCE DANGER : réaction immédiate avant tout autre traitement
    # Déclenchement si SP confirme un état de danger (CAT=E, Urg.etat=danger)
    # =========================================================================
    if [[ "$CAT" == "E" && "$MODULE" == "Urg" && "$PROP" == "etat" && "$VAL" == "danger" ]]; then
        log "!!! ALERTE DANGER — Lancement safety_stop.sh !!!"
        bash "$BASE_DIR/scripts/core/safety_stop.sh"
        # On continue malgré tout pour envoyer l'ACK
    fi

    # =========================================================================
    # RETOUR VOCAL (si typePtge != 0 — pilotage vocal actif)
    # =========================================================================
    local ptge_mode
    ptge_mode=$(jq -r '.CfgS.typePtge // 0' "$CONFIG_DIR/global.json" 2>/dev/null)

    if [ "$ptge_mode" -ne 0 ]; then

        # --- Feedback COM vocal ---
        if [[ "$MODULE" == "COM" ]]; then
            local clean_msg
            clean_msg=$(echo "$VAL" | tr -d '"')
            [[ "$PROP" == "error" ]] && termux-tts-speak "Erreur : $clean_msg"
            [[ "$PROP" == "info"  ]] && termux-tts-speak "$clean_msg"
        fi

        # --- Feedback Urg vocal ---
        if [[ "$CAT" == "E" && "$MODULE" == "Urg" ]]; then
            case "$VAL" in
                "URG_LOW_BAT")     termux-tts-speak "Batterie critique." ;;
                "URG_CPU_CHARGE")  termux-tts-speak "Surcharge processeur." ;;
                "URG_OVERHEAT")    termux-tts-speak "Surchauffe détectée." ;;
                "danger")          termux-tts-speak "Alerte danger. Sécurité activée." ;;
                *)                 termux-tts-speak "Alerte sécurité." ;;
            esac
        fi
    fi

    # =========================================================================
    # AIGUILLAGE PAR CAT
    # =========================================================================

    case "$CAT" in

        # ---------------------------------------------------------------------
        # CAT = A — Applications Android (Appli.*, ExprTasker, Voice)
        # Deux cas :
        #   1. MODULE=Appli → rz_appli_manager.sh via fifo_appli_in
        #   2. MODULE=Voice ou autre CAT=A → fifo_tasker_in (Tasker)
        # ---------------------------------------------------------------------
        "A")
            if [[ "$MODULE" == "Appli" ]]; then
                # Transmission directe à rz_appli_manager.sh (délégation complète)
                log "CAT=A Appli → fifo_appli_in : $msg"
                write_fifo "$FIFO_APPLI" "$msg"
            elif [[ "$MODULE" == "Voice" ]]; then
                # Route toutes les trames Voice vers rz_voice_manager.sh
                # (TTS, vol, output) — supprime le conflit fifo_termux_in/stt_manager
                log "CAT=A Voice → fifo_voice_in : $msg"
                write_fifo "$FIFO_VOICE" "$msg"
            else
                # Autres CAT=A non-Appli → Tasker
                write_fifo "$FIFO_TASKER" "$msg"
            fi
            ;;

        # ---------------------------------------------------------------------
        # CAT = V (Consigne) ou F (Flux demandé)
        # Aiguillage par MODULE
        # ---------------------------------------------------------------------
        "V"|"F")
            case "$MODULE" in

                # Caméra → gestionnaire dédié
                "CamSE")
                    bash "$BASE_DIR/scripts/sensors/cam/rz_camera_manager.sh" \
                        "$PROP" "$VAL" "$INST"
                    ;;

                # Apps Android UI (Zoom dans mode non-Appli, TTS Tasker)
                "Zoom"|"TTS")
                    write_fifo "$FIFO_TASKER" "$msg"
                    ;;

                # Configuration système : traitée par rz_state-manager.sh, abonné
                # lui-même à SE/commande. (v2.6) PLUS d'écriture dans fifo_termux_in :
                # c'est la file de sortie vers SP, elle renvoyait l'ordre à SP.
                "CfgS")
                    log "CfgS : traité par rz_state-manager.sh (pas d'écho vers SP)"
                    ;;

                # Torche → gestionnaire dédié
                "TorchSE")
                    bash "$BASE_DIR/scripts/sensors/torch/rz_torch_manager.sh" \
                         "$PROP" "$VAL"
                    ;;

                # Voice (vol, output) → manager Voice dédié
                "Voice")
                    write_fifo "$FIFO_VOICE" "$msg"
                    ;;

                # Tous les autres modules (Gyro, Mag, Sys, Mtr, STT...) : traités
                # par rz_state-manager.sh (abonné à SE/commande), qui met à jour
                # la configuration du capteur et relance son manager (v2.0).
                # (v2.6) PLUS d'écriture dans fifo_termux_in : voir VERSION.
                *)
                    log "$MODULE.$PROP : délégué à rz_state-manager.sh (pas d'écho vers SP)"
                    ;;
            esac
            ;;

        # ---------------------------------------------------------------------
        # CAT = I (Information) ou E (Événement)
        # → fifo_termux_in pour traitement state-manager
        # Exceptions :
        #   - STT.intent (v2.4) → fichier de corrélation dédié, PAS fifo_termux_in
        #   - Urg → ACK systématique en plus
        # ---------------------------------------------------------------------
        "I"|"E")
            # ---------------------------------------------------------------
            # v2.4 — ACK de résolution STT (corrélation par id_requete)
            # Ne doit PAS repartir vers SP : cette trame est la réponse de
            # SP à une capsule STT.intent envoyée plus tôt par
            # rz_stt_handler.sh (v3.1, process_raw/wait_for_ack). Elle est
            # destinée à CETTE invocation précise du script, identifiée
            # par INST (= id_requete). `return` explicite pour ne PAS
            # tomber dans le write_fifo générique juste en dessous, ni
            # dans l'ACK MQTT générique en fin de fonction.
            # ---------------------------------------------------------------
            if [[ "$MODULE" == "STT" && "$PROP" == "intent" ]]; then
                mkdir -p "$STT_ACK_DIR"
                echo "$VAL" > "$STT_ACK_DIR/${INST}.ack"
                log "ACK STT.intent reçu — id_requete=$INST → $VAL"
                return
            fi

            # ACK urgence systématique (trame I, voulue : SP sait que SE a reçu l'urgence)
            # (v2.6) Les autres trames I/E venant de SP ne sont PLUS renvoyées à SP
            # (ex. le relais $I:Mtr:state, traité par rz_state-manager.sh) :
            # les republier pouvait boucler de la même façon que les ordres V.
            if [[ "$MODULE" == "Urg" ]]; then
                write_fifo "$FIFO_TERMUX" "\$I:Urg:${PROP}:SE:${VAL}#"
            fi
            # Propagation urgences vers Voice (TTS urgence interruptif)
            if [[ "$CAT" == "E" && "$MODULE" == "Urg" ]]; then
                write_fifo "$FIFO_VOICE" "$msg"
            fi
            ;;

        # ---------------------------------------------------------------------
        # CAT inconnue
        # ---------------------------------------------------------------------
        *)
            log "WARN : CAT inconnue '$CAT' — trame ignorée : $msg"
            mosquitto_pub -h "$MQTT_BROKER" -p 1883 \
                -u "$MQTT_USER" -P "$MQTT_PASS" \
                -t "SE/statut" \
                -m "\$I:COM:warn:SE:\"VPIV: CAT inconnue '${CAT}'\"#" \
                -q 0 >/dev/null 2>&1
            return
            ;;
    esac

    # =========================================================================
    # ACK MQTT — Confirmation de réception (optionnel, utile pour debug SP)
    # Format allégé : 4 premiers champs de la trame
    # (v2.4 : STT.intent ne passe jamais ici, cf. `return` ci-dessus)
    # =========================================================================
    local short_msg
    short_msg=$(echo "$msg" | cut -d':' -f1-4)
    mosquitto_pub -h "$MQTT_BROKER" -p 1883 \
        -u "$MQTT_USER" -P "$MQTT_PASS" \
        -t "SE/statut" \
        -m "\$I:COM:info:SE:ACK_${short_msg}#" \
        -q 0 >/dev/null 2>&1
}

# =============================================================================
# FONCTION : lecteur_fifo_vers_mqtt  (v2.7, 28/11/2026)
#
# Publie sur SE/statut tout ce que les managers SE écrivent dans fifo_termux_in.
#
# AVANT (v2.6 et antérieures) : « read -r trame < FIFO » dans une boucle.
#   Chaque tour OUVRAIT la FIFO, lisait UNE ligne, puis la REFERMAIT. Or quand
#   le lecteur referme une FIFO, tout ce qui reste dans son tampon est PERDU, et
#   un manager qui écrit à ce moment reçoit « Broken pipe » (constaté le 28/11 :
#   journal de rz_gyro_manager.sh rempli de « echo: write error: Broken pipe »).
#   Des trames étaient donc perdues au hasard, accusés de réception compris.
#   En plus, un mosquitto_pub par trame (connexion + déconnexion au broker à
#   chaque fois) limitait le débit à quelques trames par seconde.
#
# MAINTENANT :
#   1. la FIFO est ouverte UNE fois, en lecture-écriture (« exec 3<> ») : il y a
#      toujours un lecteur, elle ne se referme jamais entre deux trames, plus
#      aucune perte ni « Broken pipe » ;
#   2. UN seul mosquitto_pub permanent, en mode « -l » (une ligne lue = un
#      message publié), relancé au bout de 2 s s'il s'arrête (coupure réseau) ;
#      (v2.8) le journal n'écrit plus sur la sortie standard dans cette boucle :
#      en v2.7, chaque ligne « FIFO→MQTT : ... » partait AUSSI vers SP comme un
#      message (SP la rejetait : « Trame non-VPIV ignorée ») ;
#   3. le journal ne note plus les flux de mesures ($F...), qui le remplissaient
#      inutilement (plusieurs par seconde) ; toutes les autres trames y restent.
#
# (v2.8) PRÉSENCE : cette connexion permanente porte le TESTAMENT de SE.
#   - « -k 10 » : SE envoie un signe de vie au broker toutes les 10 s, même sans
#     trame à publier. Sans nouvelles pendant 15 s, le broker considère SE perdu.
#   - « --will-* » : message que le broker publiera À LA PLACE de SE s'il le perd
#     sans avoir été prévenu : $I:COM:presence:SE:PERDU# sur SE/presence, QoS 1,
#     conservé (« retain ») pour que SP le lise même s'il redémarre ensuite.
#   - « -i RZ_SE_statut » : identifiant FIXE. Quand SE se reconnecte, le broker
#     ferme l'ancienne connexion et publie son testament TOUT DE SUITE, puis SE
#     republie EN_LIGNE : l'ordre final est donc juste. (Avec un identifiant
#     changeant, le testament de l'ancienne connexion partait 15 s plus tard et
#     écrasait le EN_LIGNE.)
#     ✅ Vérifié avec un vrai broker mosquitto 2.0 : client tué -> PERDU aussitôt ;
#     client figé (réseau coupé) -> PERDU après 15 s ; reprise de session ->
#     testament de l'ancienne connexion publié aussitôt.
#   - Un arrêt NORMAL (rz_start.sh --stop) n'annonce pas PERDU de façon durable :
#     rz_start.sh publie ARRET juste après, qui remplace le message conservé.
#     SP distingue ainsi « SE arrêté » de « liaison perdue ».
#   - mosquitto_pub tourne en « coprocessus » (coproc) : ce script lui écrit les
#     trames et vérifie toutes les 5 s qu'il est vivant. S'il est mort (coupure
#     réseau), il est relancé avant d'écrire la trame suivante : aucune trame
#     n'est plus avalée par une connexion morte. Après chaque (re)lancement, si
#     SE est prêt (témoin fifo/se_en_ligne posé par rz_start.sh), EN_LIGNE est
#     republié : SP renvoie alors sa configuration, comme au démarrage.
# =============================================================================

# Lance (ou relance) la connexion permanente de publication vers SP.
demarrer_publication() {
    coproc PUB { mosquitto_pub -h "$MQTT_BROKER" -p 1883 -u "$MQTT_USER" -P "$MQTT_PASS" \
                     -i "RZ_SE_statut" -t "SE/statut" -q 0 -l -k "$KEEPALIVE_S" \
                     --will-topic "$TOPIC_PRESENCE" \
                     --will-payload "\$I:COM:presence:SE:PERDU#" \
                     --will-qos 1 --will-retain >/dev/null 2>&1; }
    exec 4>&"${PUB[1]}"              # copie stable du tuyau d'écriture vers mosquitto_pub
    PID_PUB=$PUB_PID
    sleep 1                          # laisse la connexion s'établir
    if [ -f "$TEMOIN_EN_LIGNE" ] && kill -0 "$PID_PUB" 2>/dev/null; then
        mosquitto_pub -h "$MQTT_BROKER" -p 1883 -u "$MQTT_USER" -P "$MQTT_PASS" \
            -t "$TOPIC_PRESENCE" -q 1 -r -m "\$I:COM:presence:SE:EN_LIGNE#" >/dev/null 2>&1 \
            && log "Présence : EN_LIGNE republié après (re)connexion" >/dev/null
    fi
}

# (v2.10) Signe de vie : republie EN_LIGNE (message conservé) si SE est prêt et que
# la dernière annonce date de plus de PERIODE_PRESENCE_S. Indispensable car le
# testament « PERDU » peut avoir été publié pendant une coupure réseau alors que
# mosquitto_pub, lui, s'est reconnecté sans s'arrêter (vérifié le 02/12/2026).
# $SECONDS : compteur de secondes de bash depuis le lancement du script.
DERNIERE_ANNONCE=0
signe_de_vie() {
    [ -f "$TEMOIN_EN_LIGNE" ] || return 0
    [ $(( SECONDS - DERNIERE_ANNONCE )) -ge "$PERIODE_PRESENCE_S" ] || return 0
    DERNIERE_ANNONCE=$SECONDS
    mosquitto_pub -h "$MQTT_BROKER" -p 1883 -u "$MQTT_USER" -P "$MQTT_PASS" \
        -t "$TOPIC_PRESENCE" -q 1 -r -m "\$I:COM:presence:SE:EN_LIGNE#" >/dev/null 2>&1
}

lecteur_fifo_vers_mqtt() {
    trap '' PIPE                     # écrire vers un mosquitto_pub mort : erreur, pas arrêt du script
    exec 3<> "$FIFO_TERMUX"          # ouverture permanente lecture-écriture (jamais de fin de fichier)
    demarrer_publication
    local trame
    while true; do
        signe_de_vie                 # (v2.10) au plus une annonce toutes les 30 s
        if read -r -t 5 trame <&3; then
            [ -n "$trame" ] || continue
            case "$trame" in
                \$F:*) ;;                                   # flux de mesures : pas journalisé
                *) log "FIFO→MQTT : $trame" >/dev/null ;;
            esac
            # Connexion morte ? relance AVANT d'écrire, pour ne pas perdre la trame.
            if ! kill -0 "$PID_PUB" 2>/dev/null; then
                log "WARN : publication MQTT SE/statut interrompue -- relance" >/dev/null
                sleep 2; demarrer_publication
            fi
            printf '%s\n' "$trame" >&4 2>/dev/null || {
                log "WARN : écriture vers mosquitto_pub impossible -- relance" >/dev/null
                sleep 2; demarrer_publication
                printf '%s\n' "$trame" >&4 2>/dev/null
            }
        else
            # Aucune trame depuis 5 s : on vérifie seulement que la connexion vit.
            if ! kill -0 "$PID_PUB" 2>/dev/null; then
                log "WARN : publication MQTT SE/statut interrompue -- relance" >/dev/null
                sleep 2; demarrer_publication
            fi
        fi
    done
}

# =============================================================================
# BOUCLE PRINCIPALE — Daemon MQTT
# Reconnexion automatique après chaque interruption mosquitto_sub.
# =============================================================================

main() {
    log "=========================================="
    log "Démarrage rz_vpiv_parser.sh  v2.10"
    log "=========================================="

    # Vérification dépendances
    if ! command -v jq &>/dev/null; then
        log "ERREUR CRITIQUE : jq non installé. Arrêt."
        exit 1
    fi
    if ! command -v mosquitto_sub &>/dev/null; then
        log "ERREUR CRITIQUE : mosquitto_sub non installé. Arrêt."
        exit 1
    fi

    init_fifo

    log "Écoute MQTT sur $MQTT_BROKER/$MQTT_TOPIC ..."

    # Boucle lecture FIFO → publication MQTT SE/statut (SE→SP) — voir v2.7
    lecteur_fifo_vers_mqtt &
    FIFO_READER_PID=$!

    # Watcher vpiv_out.txt — commandes Tasker → SP
    watch_vpiv_out &
    VPIV_WATCHER_PID=$!
    log "Watcher vpiv_out.txt démarré (PID $VPIV_WATCHER_PID)"
    
    # Boucle de reconnexion : connexion persistante, PAS de -C1.
    # (06/08/2026) AVANT ce correctif : -C1 forcait une reconnexion
    # complete apres CHAQUE message, creant une fenetre morte ~0.5s.
    # Meme defaut que celui trouve et corrige dans rz_state-manager.sh
    # v1.9 le meme jour -- deux messages rapproches sur SE/commande
    # pouvaient laisser le second se perdre si il tombait dans cette
    # fenetre. Cette version garde la connexion ouverte en continu et
    # ne relance que si mosquitto_sub sort reellement (coupure reseau
    # reelle) -- protection contre une coupure reelle toujours assuree,
    # sans la fenetre morte entre deux messages consecutifs.
    while true; do
        mosquitto_sub -h "$MQTT_BROKER" -p 1883 \
            -u "$MQTT_USER" -P "$MQTT_PASS" \
            -t "$MQTT_TOPIC" \
        | while read -r msg; do
            if validate_vpiv "$msg"; then
                process_command "$msg"
            else
                log "Trame invalide : '$msg'"
                mosquitto_pub -h "$MQTT_BROKER" -p 1883 \
                    -u "$MQTT_USER" -P "$MQTT_PASS" \
                    -t "SE/statut" \
                    -m "\$I:COM:error:SE:Trame_Invalide#" \
                    -q 0 >/dev/null 2>&1
            fi
        done
        log "Connexion MQTT perdue -- reconnexion..."
        # Pause courte avant reconnexion (évite boucle CPU si réseau absent)
        sleep 0.5
    done
}

# Nettoyage propre sur Ctrl+C ou kill
trap 'log "Arrêt du parser VPIV." ; kill "$FIFO_READER_PID" "$VPIV_WATCHER_PID" 2>/dev/null' EXIT
main