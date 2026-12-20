#!/bin/sh
# =============================================================================
#  dustbin-helper – Staubbehälter-Status für Valetudo-Roboter per MQTT
#  Zielgeräte: Roborock S5 (armv7, Ubuntu/upstart) und S7 (aarch64, busybox)
#
#  Veröffentlicht den Status im Valetudo-Standard-Topic:
#     <topicPrefix>/<identifier>/AttachmentStateAttribute/dustbin   true|false
#  und ein Info-JSON unter:
#     <topicPrefix>/<identifier>/DustbinHelper/status
#
#  Erkennungsquellen:
#   1. Valetudo-API: Fehler "Behälter fehlt" (Roborock-Fehlercode 9)
#   2. Logdateien der Original-Firmware (Regex frei konfigurierbar,
#      passende Muster findet "dustbin.sh learn")
#
#  Befehle: install | uninstall | start | stop | restart | status | run
#           test-mqtt | publish <true|false> | learn | report | log
#
#  Reines POSIX-sh (busybox ash, dash, bash), keine externen Pakete nötig.
# =============================================================================

VERSION="1.4.1"

# Echten Pfad ermitteln – auch wenn über einen Symlink im PATH aufgerufen
SELF="$(readlink -f "$0" 2>/dev/null)"
if [ -z "$SELF" ]; then
    SELF="$0"
    while [ -L "$SELF" ]; do
        _lt="$(readlink "$SELF")"
        case "$_lt" in /*) SELF="$_lt" ;; *) SELF="$(dirname "$SELF")/$_lt" ;; esac
    done
fi
BASE_DIR="$(cd "$(dirname "$SELF")" && pwd)"
CONF="${DUSTBIN_CONF:-$BASE_DIR/dustbin.conf}"
RUN_DIR="/tmp/dustbin-helper"
PID_FILE="$RUN_DIR/supervisor.pid"
LOG_FILE="$RUN_DIR/dustbin.log"
HOOK_BEGIN="# >>> dustbin-helper >>>"
HOOK_END="# <<< dustbin-helper <<<"

# ----------------------------------------------------------------- Defaults --
MQTT_HOST=""
MQTT_PORT="1883"
MQTT_USER=""
MQTT_PASS=""
MQTT_CLIENT_ID=""
MQTT_BACKEND="auto"          # auto | mosquitto | nc | bash
TOPIC_PREFIX=""              # leer = aus Valetudo-Config (Standard: valetudo)
IDENTIFIER=""                # leer = aus Valetudo-Config
DUSTBIN_TOPIC=""             # leer = <prefix>/<id>/AttachmentStateAttribute/dustbin
VALETUDO_URL="http://127.0.0.1"
VALETUDO_USER=""
VALETUDO_PASS=""
VALETUDO_CONFIG=""           # leer = automatisch suchen
POLL_INTERVAL="2"            # Sekunden zwischen Log-Prüfungen
API_INTERVAL="10"            # Sekunden zwischen API-Abfragen (0 = aus)
REPUBLISH_INTERVAL="300"     # retained-Status regelmäßig erneut senden
INITIAL_STATE="true"         # Status beim Start (true|false|leer = erst bei Ereignis)
LOG_FILES="/run/shm/*.log /dev/shm/*.log /mnt/data/rockrobo/rrlog/*.log /data/rockrobo/rrlog/*.log"
LOG_FILES_DEFAULT="$LOG_FILES"
PRESET="auto"                # auto = bekannte Muster nutzen, wenn keine eigenen gesetzt | off
SOUND_WATCH="auto"           # auto (per Preset) | on | off – geöffnete Ansage-Dateien beobachten
SOUND_PROCESS="RoboController"
SOUND_REMOVED_REGEX='/bin_out\.(wav|ogg)'
SOUND_INSERTED_REGEX='/bin_in\.(wav|ogg)'
SOUND_POLL="0.3"             # Sekunden (Bruchteile via sleep oder bash, sonst 1 s)
RRLOG_LEVEL=""               # z. B. 6 (INFO): Firmware-Loglevel in rrlog.conf erzwingen; leer = nicht anfassen
RRLOG_CONF="/opt/rockrobo/rrlog/rrlog.conf"
RRLOG_ARCHIVE_DIR=""         # leer = /mnt/data/rockrobo/rrlog bzw. /data/rockrobo/rrlog
RRLOG_ARCHIVE_MAX_MB=""      # >0: älteste Log-Archive löschen, wenn größer | 0 = aus | leer = Preset (Roborock: 50)
RRLOG_PRUNE_INTERVAL="600"   # Sekunden zwischen Größenprüfungen
REMOVED_REGEX=""             # Logzeile beim Entnehmen  (via "learn" ermitteln)
INSERTED_REGEX=""            # Logzeile beim Einsetzen  (via "learn" ermitteln)
API_MISSING_REGEX='missing_dustbin|[Dd]ustbin (is )?(missing|not installed)|[Bb]in (is )?missing|"error_code": *9[,}]'
DEBUG="0"                    # 1 = ausführliches Log + API-Antworten speichern
LOG_MAX_KB="256"

[ -f "$CONF" ] && . "$CONF"

mkdir -p "$RUN_DIR" "$RUN_DIR/off" 2>/dev/null

# ------------------------------------------------------------------ Helpers --
have() { command -v "$1" >/dev/null 2>&1; }

log() {
    _lvl="$1"; shift
    [ "$_lvl" = "DEBUG" ] && [ "$DEBUG" != "1" ] && return 0
    _line="$(date '+%Y-%m-%d %H:%M:%S') [$_lvl] $*"
    echo "$_line" >> "$LOG_FILE"
    [ -n "$FOREGROUND" ] && echo "$_line" >&2
    return 0
}

rotate_log() {
    [ -f "$LOG_FILE" ] || return 0
    _s="$(file_size "$LOG_FILE")"
    if [ "${_s:-0}" -gt $((LOG_MAX_KB * 1024)) ]; then
        mv -f "$LOG_FILE" "$LOG_FILE.1"
        log INFO "Log rotiert"
    fi
}

file_size() {
    stat -c %s "$1" 2>/dev/null && return 0
    # Fallback: ls -l Spalte 5
    ls -ln "$1" 2>/dev/null | awk '{print $5}'
}

now() { date +%s; }

busybox_has() {
    for _bb in "$BASE_DIR/busybox" busybox; do
        if [ -x "$_bb" ] || have "$_bb"; then
            "$_bb" --list 2>/dev/null | grep -qx "$1" && { echo "$_bb"; return 0; }
        fi
    done
    return 1
}

find_nc() {
    have nc && { echo "nc"; return 0; }
    _bb="$(busybox_has nc)" && { echo "$_bb nc"; return 0; }
    return 1
}

bash_tcp_ok() {
    have bash || return 1
    bash -c 'exec 3<>/dev/tcp/127.0.0.1/80' 2>/dev/null && return 0
    # Port 80 evtl. zu, aber /dev/tcp grundsätzlich vorhanden?
    bash -c '[ -n "$BASH_VERSION" ]' 2>/dev/null
}

detect_backend() {
    case "$MQTT_BACKEND" in
        mosquitto|nc|bash) echo "$MQTT_BACKEND"; return 0 ;;
    esac
    have mosquitto_pub && { echo mosquitto; return 0; }
    find_nc >/dev/null && { echo nc; return 0; }
    have bash && { echo bash; return 0; }
    echo none
}

find_valetudo_config() {
    if [ -n "$VALETUDO_CONFIG" ] && [ -f "$VALETUDO_CONFIG" ]; then
        echo "$VALETUDO_CONFIG"; return 0
    fi
    for _c in /data/valetudo_config.json /mnt/data/valetudo_config.json \
              /mnt/data/valetudo/valetudo_config.json /data/valetudo/valetudo_config.json; do
        [ -f "$_c" ] && { echo "$_c"; return 0; }
    done
    return 1
}

json_str() {  # json_str <key> <file>  – erster String-Wert des Keys
    grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$2" 2>/dev/null \
        | head -n 1 | sed 's/.*:[[:space:]]*"\(.*\)"$/\1/'
}

autodetect() {
    _vc="$(find_valetudo_config)" || _vc=""
    if [ -n "$_vc" ]; then
        [ -z "$IDENTIFIER" ]   && IDENTIFIER="$(json_str identifier "$_vc")"
        [ -z "$TOPIC_PREFIX" ] && TOPIC_PREFIX="$(json_str topicPrefix "$_vc")"
        [ -z "$MQTT_HOST" ]    && MQTT_HOST="$(json_str host "$_vc")"
        # MQTT-Zugangsdaten aus dem "credentials"-Block der Valetudo-Config
        if [ -z "$MQTT_USER" ]; then
            grep -A4 '"credentials"' "$_vc" 2>/dev/null > "$RUN_DIR/cred.tmp"
            if grep -q '"enabled"[[:space:]]*:[[:space:]]*true' "$RUN_DIR/cred.tmp"; then
                MQTT_USER="$(json_str username "$RUN_DIR/cred.tmp")"
                [ -z "$MQTT_PASS" ] && MQTT_PASS="$(json_str password "$RUN_DIR/cred.tmp")"
                MQTT_CRED_SOURCE="Valetudo-Config"
            fi
            rm -f "$RUN_DIR/cred.tmp"
        fi
    fi
    [ -z "$TOPIC_PREFIX" ] && TOPIC_PREFIX="valetudo"
    [ -z "$MQTT_CLIENT_ID" ] && MQTT_CLIENT_ID="dustbin-helper-${IDENTIFIER:-robot}"
    BASE_TOPIC="$TOPIC_PREFIX/$IDENTIFIER"
    [ -z "$DUSTBIN_TOPIC" ] && DUSTBIN_TOPIC="$BASE_TOPIC/AttachmentStateAttribute/dustbin"
    STATUS_TOPIC="$BASE_TOPIC/DustbinHelper/status"
    BACKEND="$(detect_backend)"
    apply_preset
}

apply_preset() {
    PRESET_ACTIVE=""
    [ "$PRESET" = "off" ] && return 0
    [ -d /opt/rockrobo ] || [ -f /run/shm/EVENTTASK_normal.log ] || [ -f /dev/shm/EVENTTASK_normal.log ] || return 0
    PRESET_ACTIVE="roborock"
    # 1) Neuere Firmware (S7 verifiziert): RE_Mcu_BinOut / RE_Mcu_BinIn in EVENTTASK_normal.log
    if [ -z "$REMOVED_REGEX$INSERTED_REGEX" ]; then
        REMOVED_REGEX='RE_Mcu_BinOut'
        INSERTED_REGEX='RE_Mcu_BinIn'
        if [ "$LOG_FILES" = "$LOG_FILES_DEFAULT" ]; then
            if [ -d /run/shm ]; then LOG_FILES="/run/shm/EVENTTASK_normal.log"; else LOG_FILES="/dev/shm/EVENTTASK_normal.log"; fi
        fi
    fi
    # 2) Ältere Firmware (S5 verifiziert): RoboController öffnet bin_out.wav / bin_in.wav
    [ "$SOUND_WATCH" = "auto" ] && SOUND_WATCH="on"
    # 3) rrlog-Archiv auf dem Flash begrenzen, falls nicht explizit konfiguriert
    if [ -z "$RRLOG_ARCHIVE_MAX_MB" ]; then RRLOG_ARCHIVE_MAX_MB="50"; RRLOG_ARCHIVE_LIMIT_SRC="Preset"; fi
    return 0
}

check_config() {
    _ok=0
    [ -z "$MQTT_HOST" ]  && { log ERROR "MQTT_HOST nicht gesetzt (dustbin.conf)"; _ok=1; }
    [ -z "$IDENTIFIER" ] && { log ERROR "IDENTIFIER nicht gesetzt und nicht aus Valetudo-Config lesbar"; _ok=1; }
    [ "$BACKEND" = "none" ] && { log ERROR "Kein MQTT-Backend (mosquitto_pub, nc oder bash) gefunden – siehe README"; _ok=1; }
    [ -n "$MQTT_PASS" ] && [ -z "$MQTT_USER" ] && { log ERROR "MQTT_PASS ohne MQTT_USER ist bei MQTT 3.1.1 nicht erlaubt"; _ok=1; }
    return $_ok
}

# --------------------------------------------------- MQTT 3.1.1 (roh, QoS 0) --
_byte() { printf "\\$(printf '%03o' "$1")"; }
_u16()  { _byte $(( ($1 >> 8) & 255 )); _byte $(( $1 & 255 )); }
_blen() { printf %s "$1" | wc -c | tr -d ' '; }
_mstr() { _u16 "$(_blen "$1")"; printf %s "$1"; }
_remlen() {
    _n="$1"
    while :; do
        _b=$(( _n % 128 )); _n=$(( _n / 128 ))
        [ "$_n" -gt 0 ] && _b=$(( _b | 128 ))
        _byte "$_b"
        [ "$_n" -gt 0 ] || break
    done
}

mqtt_build() {  # mqtt_build <topic> <payload>  → CONNECT + PUBLISH(retain) + DISCONNECT
    _mb_t="$1"; _mb_p="$2"
    _mb_flags=2
    [ -n "$MQTT_USER" ] && _mb_flags=$(( _mb_flags | 128 ))
    [ -n "$MQTT_PASS" ] && _mb_flags=$(( _mb_flags | 64 ))
    _mb_rl=$(( 10 + 2 + $(_blen "$MQTT_CLIENT_ID") ))
    [ -n "$MQTT_USER" ] && _mb_rl=$(( _mb_rl + 2 + $(_blen "$MQTT_USER") ))
    [ -n "$MQTT_PASS" ] && _mb_rl=$(( _mb_rl + 2 + $(_blen "$MQTT_PASS") ))
    _mb_prl=$(( 2 + $(_blen "$_mb_t") + $(_blen "$_mb_p") ))
    _byte 16; _remlen "$_mb_rl"
    _mstr "MQTT"; _byte 4; _byte "$_mb_flags"; _u16 60
    _mstr "$MQTT_CLIENT_ID"
    if [ -n "$MQTT_USER" ]; then _mstr "$MQTT_USER"; fi
    if [ -n "$MQTT_PASS" ]; then _mstr "$MQTT_PASS"; fi
    _byte 49; _remlen "$_mb_prl"; _mstr "$_mb_t"; printf %s "$_mb_p"
    _byte 224; _byte 0
}

hex_dump() {  # hex_dump <datei> <anzahl bytes>  – ohne zwingend od zu brauchen
    if have od; then
        dd if="$1" bs="$2" count=1 2>/dev/null | od -An -tx1 | tr -s ' \n' ' ' | sed 's/^ //;s/ $//'
    elif have hexdump; then
        dd if="$1" bs="$2" count=1 2>/dev/null | hexdump -v -e '1/1 "%02x "' | sed 's/ $//'
    else
        # Steuerzeichen 0x00-0x05 als a-f sichtbar machen, Rest als Zeichen
        dd if="$1" bs="$2" count=1 2>/dev/null | tr '\000\001\002\003\004\005' 'abcdef' | tr -cd '[:print:]'
        printf ' (ohne od: a=00 b=01 c=02 ...)'
    fi
}

parse_connack() {  # gibt 0-5 oder "none" aus; benötigt nur dd + tr
    # CONNACK = 0x20 0x02 0x00 <rc>  → nach tr: " ca<rc als a-f>"
    _cs="$(dd if="$1" bs=4 count=1 2>/dev/null | tr '\000\001\002\003\004\005' 'abcdef')"
    case "$_cs" in
        " ca"a) echo 0 ;; " ca"b) echo 1 ;; " ca"c) echo 2 ;;
        " ca"d) echo 3 ;; " ca"e) echo 4 ;; " ca"f) echo 5 ;;
        "") echo none ;;
        *) echo "unerwartet" ;;
    esac
}

connack_text() {
    case "$1" in
        0) echo "OK" ;;
        1) echo "Protokollversion abgelehnt" ;;
        2) echo "Client-ID abgelehnt" ;;
        3) echo "Broker nicht verfügbar" ;;
        4) echo "Benutzername/Passwort falsch" ;;
        5) echo "nicht autorisiert" ;;
        none) echo "keine Antwort (Host/Port falsch, Firewall oder TLS-Port?)" ;;
        unerwartet) echo "unerwartete Antwort vom Broker (kein MQTT 3.1.1?)" ;;
        *) echo "unbekannt ($1)" ;;
    esac
}

run_with_timeout() {  # run_with_timeout <sek> <cmd...>
    _to="$1"; shift
    "$@" &
    _cp=$!
    ( sleep "$_to"; kill "$_cp" 2>/dev/null ) >/dev/null 2>&1 &
    _wp=$!
    wait "$_cp"; _rc=$?
    kill "$_wp" 2>/dev/null; wait "$_wp" 2>/dev/null
    return $_rc
}

_send_nc() {
    _nc="$(find_nc)" || return 1
    ( cat "$RUN_DIR/pkt.bin"; sleep 2 ) | $_nc "$MQTT_HOST" "$MQTT_PORT" > "$RUN_DIR/resp.bin" 2>"$RUN_DIR/nc.err"
    _rc=$?
    [ -s "$RUN_DIR/nc.err" ] && log WARN "nc meldet (rc=$_rc): $(head -c 300 "$RUN_DIR/nc.err" 2>/dev/null | tr '\n' ' ')"
    return $_rc
}

_send_bash() {
    bash -c 'exec 3<>"/dev/tcp/$0/$1" || exit 1; cat "$2" >&3; cat <&3 > "$3"' \
        "$MQTT_HOST" "$MQTT_PORT" "$RUN_DIR/pkt.bin" "$RUN_DIR/resp.bin" 2>>"$LOG_FILE"
}

available_backends() {
    _ab=""
    have mosquitto_pub && _ab="mosquitto"
    find_nc >/dev/null && _ab="$_ab nc"
    have bash && _ab="$_ab bash"
    echo $_ab
}

mqtt_publish() {  # mqtt_publish <topic> <payload>  – bei "auto" mit Fallback auf andere Backends
    _mqtt_publish_via "$BACKEND" "$1" "$2" && return 0
    [ "$MQTT_BACKEND" != "auto" ] && return 1
    # Broker hat geantwortet (z. B. Auth-Fehler) → anderes Backend hilft nicht
    case "$LAST_CONNACK" in [1-9]) return 1 ;; esac
    for _alt in $(available_backends); do
        [ "$_alt" = "$BACKEND" ] && continue
        log INFO "Versuche Fallback-Backend: $_alt"
        if _mqtt_publish_via "$_alt" "$1" "$2"; then
            log INFO "Backend '$_alt' funktioniert – wechsle von '$BACKEND'"
            BACKEND="$_alt"; return 0
        fi
    done
    return 1
}

_mqtt_publish_via() {  # _mqtt_publish_via <backend> <topic> <payload>   (retained)
    _be="$1"; _topic="$2"; _payload="$3"
    log DEBUG "MQTT -> $_topic = $_payload (Backend: $_be)"
    case "$_be" in
        mosquitto)
            set -- -h "$MQTT_HOST" -p "$MQTT_PORT" -i "$MQTT_CLIENT_ID" -r -q 0 -t "$_topic" -m "$_payload"
            [ -n "$MQTT_USER" ] && set -- "$@" -u "$MQTT_USER"
            [ -n "$MQTT_PASS" ] && set -- "$@" -P "$MQTT_PASS"
            if run_with_timeout 10 mosquitto_pub "$@" 2>>"$LOG_FILE"; then
                LAST_CONNACK=0; return 0
            fi
            LAST_CONNACK="mosquitto_pub-Fehler"; log WARN "mosquitto_pub fehlgeschlagen"; return 1
            ;;
        nc|bash)
            mqtt_build "$_topic" "$_payload" > "$RUN_DIR/pkt.bin"
            : > "$RUN_DIR/resp.bin"
            if [ "$_be" = "nc" ]; then run_with_timeout 8 _send_nc; else run_with_timeout 8 _send_bash; fi
            LAST_CONNACK="$(parse_connack "$RUN_DIR/resp.bin")"
            log DEBUG "CONNACK roh: '$(hex_dump "$RUN_DIR/resp.bin" 4)' -> $LAST_CONNACK"
            if [ "$LAST_CONNACK" = "0" ]; then return 0; fi
            log WARN "MQTT-Publish via $_be fehlgeschlagen: $(connack_text "$LAST_CONNACK")"
            return 1
            ;;
        *)
            log ERROR "Kein MQTT-Backend verfügbar"; return 1 ;;
    esac
}

# ------------------------------------------------------------- Valetudo-API --
http_get() {  # http_get <pfad>  → Body auf stdout
    _url="$VALETUDO_URL$1"
    if have curl; then
        if [ -n "$VALETUDO_USER" ]; then
            curl -fsS -m 5 -u "$VALETUDO_USER:$VALETUDO_PASS" "$_url"
        else
            curl -fsS -m 5 "$_url"
        fi
        return $?
    fi
    _wg=""
    have wget && _wg="wget"
    [ -z "$_wg" ] && _bb="$(busybox_has wget)" && _wg="$_bb wget"
    if [ -n "$_wg" ]; then
        if [ -n "$VALETUDO_USER" ]; then
            _url="$(echo "$_url" | sed "s#://#://$VALETUDO_USER:$VALETUDO_PASS@#")"
        fi
        $_wg -q -T 5 -O - "$_url" 2>/dev/null
        return $?
    fi
    if have bash; then
        _hp="${VALETUDO_URL#*://}"; _h="${_hp%%:*}"; _po=80
        [ "$_hp" != "$_h" ] && _po="${_hp#*:}"
        bash -c 'exec 3<>"/dev/tcp/$0/$1" || exit 1
                 printf "GET %s HTTP/1.0\r\nHost: %s\r\nConnection: close\r\n\r\n" "$2" "$0" >&3
                 cat <&3' "$_h" "$_po" "$1" 2>/dev/null | sed '1,/^\r*$/d'
        return $?
    fi
    return 1
}

# ------------------------------------------------------------ Zustandslogik --
STATE=""
LAST_CHANGE="0"
LAST_SOURCE="start"
API_MISSING="0"
LAST_PUBLISH="0"

publish_status_json() {
    _sj="{\"version\":\"$VERSION\",\"dustbin\":${STATE:-null},\"source\":\"$LAST_SOURCE\",\"lastChange\":$LAST_CHANGE,\"timestamp\":$(now),\"backend\":\"$BACKEND\",\"logPatterns\":$([ -n "$REMOVED_REGEX$INSERTED_REGEX" ] && echo true || echo false)}"
    mqtt_publish "$STATUS_TOPIC" "$_sj" || true
}

set_state() {  # set_state <true|false> <quelle>
    if [ "$1" != "$STATE" ]; then
        log INFO "Staubbehälter: ${STATE:-unbekannt} -> $1  (Quelle: $2)"
        STATE="$1"; LAST_CHANGE="$(now)"; LAST_SOURCE="$2"
        echo "$STATE $LAST_CHANGE $LAST_SOURCE" > "$RUN_DIR/state"
        publish_now
    fi
}

publish_now() {
    [ -z "$STATE" ] && return 0
    if mqtt_publish "$DUSTBIN_TOPIC" "$STATE"; then
        LAST_PUBLISH="$(now)"
        publish_status_json
        return 0
    fi
    return 1
}

watch_logs() {
    [ -z "$REMOVED_REGEX$INSERTED_REGEX" ] && return 0
    _comb=""
    [ -n "$REMOVED_REGEX" ]  && _comb="($REMOVED_REGEX)"
    [ -n "$INSERTED_REGEX" ] && _comb="${_comb:+$_comb|}($INSERTED_REGEX)"
    for _f in $LOG_FILES; do
        [ -f "$_f" ] || continue
        _key="$(echo "$_f" | tr '/ ' '__')"
        _of="$RUN_DIR/off/$_key"
        _size="$(file_size "$_f")"; _size="${_size:-0}"
        if [ ! -f "$_of" ]; then echo "$_size" > "$_of"; log DEBUG "Beobachte $_f ab Byte $_size"; continue; fi
        _off="$(cat "$_of")"; _off="${_off:-0}"
        if [ "$_size" -lt "$_off" ]; then log DEBUG "$_f wurde rotiert"; _off=0; fi
        [ "$_size" -eq "$_off" ] && continue
        tail -c +$(( _off + 1 )) "$_f" > "$RUN_DIR/chunk" 2>/dev/null
        _n="$(file_size "$RUN_DIR/chunk")"
        echo $(( _off + ${_n:-0} )) > "$_of"
        _last="$(grep -E "$_comb" "$RUN_DIR/chunk" 2>/dev/null | tail -n 1)"
        [ -z "$_last" ] && continue
        log DEBUG "Treffer in $_f: $_last"
        if [ -n "$INSERTED_REGEX" ] && echo "$_last" | grep -Eq "$INSERTED_REGEX"; then
            set_state true "log:$(basename "$_f")"
        elif [ -n "$REMOVED_REGEX" ] && echo "$_last" | grep -Eq "$REMOVED_REGEX"; then
            set_state false "log:$(basename "$_f")"
        fi
    done
}

check_api() {
    [ "$API_INTERVAL" = "0" ] && return 0
    _json="$(http_get /api/v2/robot/state/attributes)"
    if [ -z "$_json" ]; then log DEBUG "Valetudo-API nicht erreichbar"; return 0; fi
    [ "$DEBUG" = "1" ] && printf '%s\n' "$_json" > "$RUN_DIR/last_attributes.json"
    if printf '%s' "$_json" | grep -Eq "$API_MISSING_REGEX"; then
        [ "$API_MISSING" = "0" ] && log DEBUG "API meldet: Behälter fehlt"
        API_MISSING=1
        set_state false "api:error"
    elif [ "$API_MISSING" = "1" ]; then
        API_MISSING=0
        set_state true "api:error-cleared"
    fi
}

# ------------------------------------------------ Firmware-Log (rrlogd) --
rrlog_current_level() {
    sed -n 's/^LOG_LEVEL=\([0-9]*\).*/\1/p' "$RRLOG_CONF" 2>/dev/null | head -n 1
}

ensure_rrlog_level() {
    [ -z "$RRLOG_LEVEL" ] && return 0
    if [ ! -f "$RRLOG_CONF" ]; then log WARN "RRLOG_LEVEL gesetzt, aber $RRLOG_CONF fehlt"; return 0; fi
    _cur="$(rrlog_current_level)"
    if [ "$_cur" = "$RRLOG_LEVEL" ]; then log DEBUG "rrlog LOG_LEVEL ist bereits $RRLOG_LEVEL"; return 0; fi
    if ! grep -q '^LOG_LEVEL=' "$RRLOG_CONF"; then log WARN "$RRLOG_CONF enthält kein LOG_LEVEL – nichts geändert"; return 0; fi
    if [ ! -w "$RRLOG_CONF" ] || ! touch "$RRLOG_CONF" 2>/dev/null; then
        log WARN "$RRLOG_CONF nicht beschreibbar (Root-Dateisystem read-only?) – LOG_LEVEL bleibt $_cur"
        return 0
    fi
    [ -f "$BASE_DIR/rrlog.conf.orig" ] || cp -f "$RRLOG_CONF" "$BASE_DIR/rrlog.conf.orig"
    sed "s/^LOG_LEVEL=.*/LOG_LEVEL=$RRLOG_LEVEL/" "$RRLOG_CONF" > "$RUN_DIR/rrlog.conf.tmp" \
        && cat "$RUN_DIR/rrlog.conf.tmp" > "$RRLOG_CONF"
    rm -f "$RUN_DIR/rrlog.conf.tmp"
    log WARN "rrlog LOG_LEVEL $_cur -> $RRLOG_LEVEL gesetzt (Original: $BASE_DIR/rrlog.conf.orig) – wirksam nach Neustart des Roboters"
}

rrlog_archive_dir() {
    if [ -n "$RRLOG_ARCHIVE_DIR" ]; then echo "$RRLOG_ARCHIVE_DIR"; return 0; fi
    for _ad in /mnt/data/rockrobo/rrlog /data/rockrobo/rrlog; do
        [ -d "$_ad" ] && { echo "$_ad"; return 0; }
    done
    return 1
}

prune_rrlog() {
    [ "${RRLOG_ARCHIVE_MAX_MB:-0}" -gt 0 ] 2>/dev/null || return 0
    _ad="$(rrlog_archive_dir)" || return 0
    case "$_ad" in */rrlog) ;; *) log WARN "RRLOG_ARCHIVE_DIR '$_ad' endet nicht auf /rrlog – Aufräumen übersprungen"; return 0 ;; esac
    _kb="$(du -sk "$_ad" 2>/dev/null | awk '{print $1}')"
    _max=$(( RRLOG_ARCHIVE_MAX_MB * 1024 ))
    log DEBUG "rrlog-Archiv $_ad: ${_kb:-?} KB (Limit $_max KB)"
    [ -n "$_kb" ] && [ "$_kb" -gt "$_max" ] || return 0
    # Archiv-Ordner heißen <Zähler>.<Datum>_…  → Namenssortierung = zeitliche Reihenfolge
    ls -1 "$_ad" 2>/dev/null | grep -E '^[0-9]{6}\.' | sort > "$RUN_DIR/rrlog_entries"
    _newest="$(tail -n 1 "$RUN_DIR/rrlog_entries")"
    _del=0; _before="$_kb"
    while read -r _e; do
        [ "$_kb" -le "$_max" ] && break
        [ -z "$_e" ] || [ "$_e" = "$_newest" ] && continue
        _sz="$(du -sk "$_ad/$_e" 2>/dev/null | awk '{print $1}')"
        rm -rf "${_ad:?}/${_e:?}" && { _kb=$(( _kb - ${_sz:-0} )); _del=$(( _del + 1 )); }
    done < "$RUN_DIR/rrlog_entries"
    rm -f "$RUN_DIR/rrlog_entries"
    log INFO "rrlog-Archiv aufgeräumt: $_del Ordner gelöscht, $_before KB -> $_kb KB (Limit $_max KB)"
}

cmd_rrlog_restore() {
    if [ ! -f "$BASE_DIR/rrlog.conf.orig" ]; then echo "Keine Sicherung $BASE_DIR/rrlog.conf.orig vorhanden."; return 1; fi
    cat "$BASE_DIR/rrlog.conf.orig" > "$RRLOG_CONF" && echo "Original wiederhergestellt (LOG_LEVEL=$(rrlog_current_level)). Bitte RRLOG_LEVEL in der Config leeren und Roboter neu starten."
}

# ------------------------------------------------------ Ansage-Erkennung --
SOUND_PID=""
SOUND_NEXT_SEARCH="0"

sound_find_pid() {
    for _pp in /proc/[0-9]*; do
        _cl="$(tr '\000' ' ' < "$_pp/cmdline" 2>/dev/null)"
        case "$_cl" in
            *dustbin.sh*) ;;
            *"$SOUND_PROCESS"*) echo "${_pp#/proc/}"; return 0 ;;
        esac
    done
    return 1
}

watch_sound() {
    [ "$SOUND_WATCH" = "on" ] || return 0
    if [ -z "$SOUND_PID" ] || [ ! -d "/proc/$SOUND_PID" ]; then
        [ "$(now)" -lt "$SOUND_NEXT_SEARCH" ] && return 0
        SOUND_PID="$(sound_find_pid)"
        if [ -z "$SOUND_PID" ]; then
            SOUND_NEXT_SEARCH=$(( $(now) + 30 ))
            log DEBUG "Prozess $SOUND_PROCESS nicht gefunden – neuer Versuch in 30 s"
            return 0
        fi
        log INFO "Beobachte Ansagen von $SOUND_PROCESS (PID $SOUND_PID)"
    fi
    _snd="$(ls -l "/proc/$SOUND_PID/fd" 2>/dev/null | grep -E "$SOUND_REMOVED_REGEX|$SOUND_INSERTED_REGEX")"
    [ -z "$_snd" ] && return 0
    log DEBUG "Ansage erkannt: ${_snd##*-> }"
    if printf '%s' "$_snd" | grep -Eq "$SOUND_INSERTED_REGEX"; then
        set_state true "sound:${_snd##*/}"
    else
        set_state false "sound:${_snd##*/}"
    fi
}

init_short_sleep() {
    SHORT_SLEEP_MODE="sleep1"
    if sleep 0.01 2>/dev/null; then
        SHORT_SLEEP_MODE="sleep"
    elif have bash; then
        rm -f "$RUN_DIR/sleep.fifo"; mkfifo "$RUN_DIR/sleep.fifo" 2>/dev/null && SHORT_SLEEP_MODE="bash"
    fi
    log DEBUG "Kurzer Schlaf über: $SHORT_SLEEP_MODE"
}

short_sleep() {
    case "$SHORT_SLEEP_MODE" in
        sleep) sleep "$SOUND_POLL" ;;
        bash)  bash -c 'read -r -t "$1" _ <> "$0"' "$RUN_DIR/sleep.fifo" "$SOUND_POLL" 2>/dev/null ;;
        *)     sleep 1 ;;
    esac
}

cmd_run() {
    autodetect
    log INFO "dustbin-helper $VERSION startet (PID $$, Backend $BACKEND, Topic $DUSTBIN_TOPIC)"
    if ! check_config; then
        log ERROR "Konfiguration unvollständig – warte 60 s und beende"
        sleep 60; exit 1
    fi
    [ -n "$PRESET_ACTIVE" ] && log INFO "Preset '$PRESET_ACTIVE' aktiv: entnommen='$REMOVED_REGEX' eingesetzt='$INSERTED_REGEX' in $LOG_FILES"
    [ "$SOUND_WATCH" = "on" ] && log INFO "Ansage-Erkennung aktiv: $SOUND_PROCESS öffnet '$SOUND_REMOVED_REGEX' / '$SOUND_INSERTED_REGEX'"
    [ -z "$REMOVED_REGEX$INSERTED_REGEX" ] && log INFO "Keine Log-Muster gesetzt – nur API-Erkennung aktiv (für Muster: 'dustbin.sh learn')"
    ensure_rrlog_level
    rm -f "$RUN_DIR"/off/* 2>/dev/null
    watch_logs   # Startpositionen der Logdateien sofort festhalten
    check_api
    if [ -z "$STATE" ] && [ -n "$INITIAL_STATE" ]; then
        set_state "$INITIAL_STATE" "initial"
    fi
    [ "$SOUND_WATCH" = "on" ] && { init_short_sleep; watch_sound; }
    prune_rrlog
    _last_api="$(now)"; _last_logs=0; _last_prune="$(now)"; _loop=0
    while :; do
        _ts="$(now)"
        watch_sound
        if [ $(( _ts - _last_logs )) -ge "$POLL_INTERVAL" ]; then
            watch_logs; _last_logs="$_ts"
        fi
        if [ $(( _ts - _last_api )) -ge "$API_INTERVAL" ] && [ "$API_INTERVAL" != "0" ]; then
            check_api; _last_api="$_ts"
        fi
        if [ $(( _ts - _last_prune )) -ge "$RRLOG_PRUNE_INTERVAL" ]; then
            prune_rrlog; _last_prune="$_ts"
        fi
        if [ -n "$STATE" ] && [ $(( _ts - LAST_PUBLISH )) -ge "$REPUBLISH_INTERVAL" ]; then
            log DEBUG "Heartbeat-Publish"
            publish_now
        fi
        _loop=$(( _loop + 1 ))
        [ $(( _loop % 500 )) -eq 0 ] && rotate_log
        if [ "$SOUND_WATCH" = "on" ]; then short_sleep; else sleep "$POLL_INTERVAL"; fi
    done
}

# -------------------------------------------------------- Prozesssteuerung --
is_running() {
    [ -f "$PID_FILE" ] || return 1
    _p="$(cat "$PID_FILE" 2>/dev/null)"
    [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null
}

cmd_supervise() {
    echo $$ > "$PID_FILE"
    _child=""
    trap '[ -n "$_child" ] && kill "$_child" 2>/dev/null; rm -f "$PID_FILE"; exit 0' TERM INT
    while :; do
        "$SELF" run &
        _child=$!
        wait "$_child"
        log WARN "Hauptprozess beendet (rc=$?) – Neustart in 10 s"
        sleep 10
    done
}

cmd_start() {
    ensure_profile_overlay "$BASE_DIR" >/dev/null 2>&1
    if is_running; then echo "Läuft bereits (PID $(cat "$PID_FILE"))"; return 0; fi
    nohup "$SELF" supervise >/dev/null 2>&1 &
    sleep 1
    if is_running; then echo "Gestartet (PID $(cat "$PID_FILE")). Log: $LOG_FILE"; else echo "Start fehlgeschlagen – siehe $LOG_FILE"; return 1; fi
}

cmd_stop() {
    if is_running; then
        kill "$(cat "$PID_FILE")" 2>/dev/null
        sleep 1
        echo "Gestoppt."
    else
        echo "Läuft nicht."
    fi
    # Reste aufräumen (z. B. nach kill -9)
    for _p in $({ ps ax 2>/dev/null || ps; } | grep "[d]ustbin.sh run" | awk '{print $1}'); do kill "$_p" 2>/dev/null; done
    rm -f "$PID_FILE"
}

cmd_status() {
    autodetect
    echo "dustbin-helper $VERSION"
    if is_running; then echo "Dienst:        läuft (PID $(cat "$PID_FILE"))"; else echo "Dienst:        gestoppt"; fi
    if [ -f "$RUN_DIR/state" ]; then
        read -r _s _c _src < "$RUN_DIR/state"
        echo "Behälter:      $_s  (seit $(date -d "@$_c" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$_c"), Quelle $_src)"
    else
        echo "Behälter:      unbekannt"
    fi
    echo "MQTT:          $MQTT_HOST:$MQTT_PORT  Backend: $BACKEND  User: ${MQTT_USER:-<keiner>}"
    echo "Topic:         $DUSTBIN_TOPIC"
    echo "Log-Muster:    entnommen='${REMOVED_REGEX}'  eingesetzt='${INSERTED_REGEX}'${PRESET_ACTIVE:+  (Preset $PRESET_ACTIVE)}"
    echo "Log-Dateien:   $LOG_FILES"
    _rad="$(rrlog_archive_dir)"
    echo "Firmware-Log:  LOG_LEVEL=$(rrlog_current_level)${RRLOG_LEVEL:+ (Soll $RRLOG_LEVEL)}  Archiv: ${_rad:-?} $(du -sk "$_rad" 2>/dev/null | awk '{printf "%.1f MB", $1/1024}')  Limit: $([ "${RRLOG_ARCHIVE_MAX_MB:-0}" -gt 0 ] 2>/dev/null && echo "$RRLOG_ARCHIVE_MAX_MB MB${RRLOG_ARCHIVE_LIMIT_SRC:+ ($RRLOG_ARCHIVE_LIMIT_SRC)}" || echo aus)"
    echo "Ansagen:       $SOUND_WATCH  ($SOUND_PROCESS: '$SOUND_REMOVED_REGEX' / '$SOUND_INSERTED_REGEX')"
    echo "Autostart:     $(hook_status)"
    echo "Im PATH:       $(path_status)"
    echo "Konfiguration: $CONF"
    echo "--- letzte Logzeilen ($LOG_FILE) ---"
    tail -n 15 "$LOG_FILE" 2>/dev/null
}

# ------------------------------------------------------------ Installation --
pick_data_dir() {
    for _d in /data /mnt/data; do
        if [ -d "$_d" ] && [ -w "$_d" ]; then echo "$_d"; return 0; fi
    done
    return 1
}

write_default_conf() {
    cat > "$1" <<'EOF'
# dustbin-helper Konfiguration
# Leere Werte werden – soweit möglich – aus der Valetudo-Config gelesen.

MQTT_HOST=""              # IP/Hostname des Brokers (leer = aus Valetudo)
MQTT_PORT="1883"          # nur unverschlüsselt (kein TLS)
MQTT_USER=""
MQTT_PASS=""
MQTT_BACKEND="auto"       # auto | mosquitto | nc | bash

TOPIC_PREFIX=""           # leer = aus Valetudo (Standard "valetudo")
IDENTIFIER=""             # leer = aus Valetudo

VALETUDO_URL="http://127.0.0.1"
VALETUDO_USER=""          # nur falls Basic-Auth im Valetudo-Webinterface aktiv
VALETUDO_PASS=""

# Für Roborock sind die Muster eingebaut (PRESET="auto"). Eigene Muster überschreiben das Preset.
PRESET="auto"
# Eigene Muster aus "dustbin.sh learn" (erweiterte Regex, grep -E):
REMOVED_REGEX=""
INSERTED_REGEX=""
# LOG_FILES="/run/shm/*.log /dev/shm/*.log /mnt/data/rockrobo/rrlog/*.log /data/rockrobo/rrlog/*.log"
# Firmware-Log: Loglevel erzwingen (S5: 6 nötig für EVENTTASK-Log) und Archiv begrenzen
RRLOG_LEVEL=""
# Leer = Standard (Roborock: 50 MB), 0 = nie löschen, sonst Limit in MB
RRLOG_ARCHIVE_MAX_MB=""

API_INTERVAL="10"
POLL_INTERVAL="2"
REPUBLISH_INTERVAL="300"
INITIAL_STATE="true"
DEBUG="0"
EOF
}

hook_status() {
    for _h in /data/_root_postboot.sh /mnt/data/_root_postboot.sh /mnt/reserve/_root.sh /etc/rc.local; do
        grep -q "$HOOK_BEGIN" "$_h" 2>/dev/null && { echo "aktiv in $_h"; return 0; }
    done
    [ -f /etc/init/dustbin-helper.conf ] && { echo "aktiv als upstart-Job /etc/init/dustbin-helper.conf"; return 0; }
    echo "nicht eingerichtet"
}

remove_hook_block() {  # aus Datei $1 entfernen
    [ -f "$1" ] || return 0
    grep -q "$HOOK_BEGIN" "$1" || return 0
    sed "/$HOOK_BEGIN/,/$HOOK_END/d" "$1" > "$1.dbtmp" && cat "$1.dbtmp" > "$1" && rm -f "$1.dbtmp"
}

cmd_install() {
    _dd="$(pick_data_dir)" || { echo "FEHLER: weder /data noch /mnt/data beschreibbar"; exit 1; }
    _target="$_dd/dustbin-helper"
    mkdir -p "$_target"
    if [ "$SELF" != "$_target/dustbin.sh" ]; then cp -f "$SELF" "$_target/dustbin.sh"; fi
    chmod 755 "$_target/dustbin.sh"
    if [ -f "$BASE_DIR/dustbin.conf" ] && [ "$BASE_DIR" != "$_target" ] && [ ! -f "$_target/dustbin.conf" ]; then
        cp -f "$BASE_DIR/dustbin.conf" "$_target/dustbin.conf"
    fi
    [ -f "$_target/dustbin.conf" ] || write_default_conf "$_target/dustbin.conf"
    chmod 600 "$_target/dustbin.conf"
    echo "Installiert nach $_target"

    # vorhandene Hooks entfernen (idempotent)
    for _h in /data/_root_postboot.sh /mnt/data/_root_postboot.sh /mnt/reserve/_root.sh /etc/rc.local; do remove_hook_block "$_h"; done
    rm -f /etc/init/dustbin-helper.conf 2>/dev/null

    _block="$HOOK_BEGIN
( sleep 30; $_target/dustbin.sh start ) >/dev/null 2>&1 &
$HOOK_END"
    _done=""
    for _h in /data/_root_postboot.sh /mnt/data/_root_postboot.sh; do
        if [ -f "$_h" ] && [ -w "$_h" ]; then
            printf '\n%s\n' "$_block" >> "$_h"; chmod +x "$_h"
            echo "Autostart: Block in $_h eingetragen"; _done=1; break
        fi
    done
    # Roborock mit dustbuilder: rc.local (read-only) ruft /mnt/reserve/_root.sh auf
    if [ -z "$_done" ] && [ -f /mnt/reserve/_root.sh ]; then
        _pb="$(grep -o '/[A-Za-z0-9_./-]*_root_postboot\.sh' /mnt/reserve/_root.sh 2>/dev/null | head -n 1)"
        if [ -n "$_pb" ] && [ -w "$(dirname "$_pb")" ]; then
            [ -f "$_pb" ] || printf '#!/bin/sh\n' > "$_pb"
            printf '\n%s\n' "$_block" >> "$_pb"; chmod +x "$_pb"
            echo "Autostart: $_pb (wird von /mnt/reserve/_root.sh aufgerufen)"; _done=1
        elif [ -w /mnt/reserve/_root.sh ]; then
            awk -v b="$_block" 'NR==1 {print; print b; next} {print}' /mnt/reserve/_root.sh > /mnt/reserve/_root.sh.dbtmp \
                && cat /mnt/reserve/_root.sh.dbtmp > /mnt/reserve/_root.sh && rm -f /mnt/reserve/_root.sh.dbtmp
            echo "Autostart: Block in /mnt/reserve/_root.sh eingetragen"; _done=1
        fi
    fi
    if [ -z "$_done" ] && [ -d /etc/init ] && [ -w /etc/init ] && have initctl; then
        cat > /etc/init/dustbin-helper.conf <<EOF
description "dustbin-helper (Valetudo Staubbehälter -> MQTT)"
start on started valetudo or runlevel [2345]
stop on runlevel [016]
respawn
respawn limit 10 120
pre-start exec sleep 30
exec $_target/dustbin.sh run
EOF
        echo "Autostart: upstart-Job /etc/init/dustbin-helper.conf angelegt"; _done=upstart
    fi
    if [ -z "$_done" ] && [ -f /etc/rc.local ] && [ -w /etc/rc.local ]; then
        if grep -q '^exit 0' /etc/rc.local; then
            awk -v b="$_block" '/^exit 0/ && !x {print b; x=1} {print}' /etc/rc.local > /etc/rc.local.dbtmp \
                && cat /etc/rc.local.dbtmp > /etc/rc.local && rm -f /etc/rc.local.dbtmp
        else
            printf '\n%s\n' "$_block" >> /etc/rc.local
        fi
        echo "Autostart: Block in /etc/rc.local eingetragen"; _done=1
    fi
    if [ -z "$_done" ]; then
        echo "WARNUNG: Kein Autostart-Mechanismus gefunden. Bitte 'dustbin.sh report' ausführen und mir schicken."
    fi

    install_path "$_target"
    echo
    echo "Nächste Schritte:"
    echo "  1. vi $_target/dustbin.conf   (MQTT_USER/MQTT_PASS prüfen)"
    echo "  2. $_target/dustbin.sh test-mqtt"
    if [ "$_done" = "upstart" ]; then
        echo "  3. start dustbin-helper        (upstart)"
    else
        echo "  3. $_target/dustbin.sh start"
    fi
}

# ------------------------------------------------------- Befehl im PATH --
PATH_LINK_DIRS="${PATH_LINK_DIRS:-/usr/local/bin /usr/local/sbin /usr/bin /usr/sbin /bin}"
PATH_MARK="# dustbin-helper-path"

path_profiles() {
    _hm="${HOME:-/root}"
    echo "$_hm/.profile"
    have bash && echo "$_hm/.bashrc"
    echo "$_hm/.ashrc"
}

install_path() {  # install_path <zielordner>
    # 1) Symlink in ein beschreibbares Verzeichnis aus dem PATH (S5: Root-FS beschreibbar)
    for _pd in $PATH_LINK_DIRS; do
        case ":$PATH:" in *":$_pd:"*) ;; *) continue ;; esac
        [ -d "$_pd" ] && [ -w "$_pd" ] || continue
        if ln -sf "$1/dustbin.sh" "$_pd/dustbin.sh" 2>/dev/null && [ -L "$_pd/dustbin.sh" ]; then
            echo "Befehl:    dustbin.sh  (Symlink $_pd/dustbin.sh -> $1/dustbin.sh)"
            return 0
        fi
    done
    # 2) Root-FS read-only (S7): Ordner über die Shell-Profile in den PATH aufnehmen
    _pline="case \":\$PATH:\" in *\":$1:\"*) ;; *) export PATH=\"\$PATH:$1\" ;; esac $PATH_MARK"
    _pok=""
    for _pf in $(path_profiles); do
        [ -d "$(dirname "$_pf")" ] || continue
        if [ -f "$_pf" ] && grep -q "$PATH_MARK" "$_pf"; then _pok="$_pok $_pf"; continue; fi
        if { [ -f "$_pf" ] && [ -w "$_pf" ]; } || { [ ! -e "$_pf" ] && touch "$_pf" 2>/dev/null; }; then
            printf '%s\n' "$_pline" >> "$_pf" 2>/dev/null && _pok="$_pok $_pf"
        fi
    done
    if [ -n "$_pok" ]; then
        echo "Befehl:    dustbin.sh  (PATH ergänzt in:$_pok)"
        echo "           Wirksam ab der nächsten SSH-Anmeldung oder sofort mit:  export PATH=\"\$PATH:$1\""
        return 0
    fi
    # 3) Auch $HOME read-only (S7): /etc/profile beim Booten per Bind-Mount durch eine Kopie mit PATH-Zeile überlagern
    if [ -f /etc/profile ] && have mount; then
        touch "$1/.path_overlay"
        if ensure_profile_overlay "$1"; then
            echo "Befehl:    dustbin.sh  (/etc/profile per Bind-Mount überlagert, wird bei jedem Start erneuert)"
            echo "           Wirksam ab der nächsten SSH-Anmeldung oder sofort mit:  export PATH=\"\$PATH:$1\""
            return 0
        fi
        rm -f "$1/.path_overlay"
    fi
    echo "Befehl:    konnte nicht in den PATH eingetragen werden (Dateisystem schreibgeschützt)."
    echo "           Pro Sitzung:  export PATH=\"\$PATH:$1\""
    return 1
}

profile_overlay_active() { grep -q "$PATH_MARK" /etc/profile 2>/dev/null; }

ensure_profile_overlay() {  # ensure_profile_overlay <ordner> – idempotent, für Boot und install
    _od="${1:-$BASE_DIR}"
    [ -f "$_od/.path_overlay" ] || return 0
    profile_overlay_active && return 0
    # /etc/profile ist hier das Original der Firmware → Kopie mit PATH-Zeile erzeugen
    { cat /etc/profile; echo
      echo "case \":\$PATH:\" in *\":$_od:\"*) ;; *) export PATH=\"\$PATH:$_od\" ;; esac $PATH_MARK"
    } > "$_od/profile.overlay"
    chmod 644 "$_od/profile.overlay"
    if mount -o bind "$_od/profile.overlay" /etc/profile 2>>"$LOG_FILE" && profile_overlay_active; then
        log INFO "/etc/profile mit PATH-Eintrag überlagert (Bind-Mount)"
        return 0
    fi
    log WARN "Bind-Mount von /etc/profile fehlgeschlagen"
    return 1
}

remove_profile_overlay() {
    profile_overlay_active && umount /etc/profile 2>/dev/null
    rm -f "$BASE_DIR/.path_overlay" "$BASE_DIR/profile.overlay"
}

uninstall_path() {
    remove_profile_overlay
    for _pd in $PATH_LINK_DIRS; do
        if [ -L "$_pd/dustbin.sh" ]; then
            case "$(readlink "$_pd/dustbin.sh")" in */dustbin-helper/dustbin.sh) rm -f "$_pd/dustbin.sh" ;; esac
        fi
    done
    for _pf in $(path_profiles); do
        [ -f "$_pf" ] && grep -q "$PATH_MARK" "$_pf" || continue
        grep -v "$PATH_MARK" "$_pf" > "$_pf.dbtmp"; cat "$_pf.dbtmp" > "$_pf"; rm -f "$_pf.dbtmp"
    done
}

path_status() {
    _cv="$(command -v dustbin.sh 2>/dev/null)"
    if [ -n "$_cv" ]; then echo "ja ($_cv)"; return 0; fi
    profile_overlay_active && { echo "nach neuer Anmeldung (/etc/profile überlagert)"; return 0; }
    for _pf in $(path_profiles); do
        [ -f "$_pf" ] && grep -q "$PATH_MARK" "$_pf" && { echo "nach neuer Anmeldung ($_pf)"; return 0; }
    done
    echo "nein – 'dustbin.sh install' ausführen"
}

cmd_uninstall() {
    cmd_stop >/dev/null 2>&1
    have initctl && initctl stop dustbin-helper >/dev/null 2>&1
    for _h in /data/_root_postboot.sh /mnt/data/_root_postboot.sh /mnt/reserve/_root.sh /etc/rc.local; do remove_hook_block "$_h"; done
    rm -f /etc/init/dustbin-helper.conf
    uninstall_path
    echo "Autostart und PATH-Eintrag entfernt. Dateien liegen weiter in $BASE_DIR (bei Bedarf: rm -r $BASE_DIR)."
}

# ---------------------------------------------------------------- Debugging --
cmd_test_mqtt() {
    FOREGROUND=1; DEBUG=1
    autodetect
    echo "Broker:   $MQTT_HOST:$MQTT_PORT"
    echo "User:     ${MQTT_USER:-<keiner>}${MQTT_CRED_SOURCE:+  (aus $MQTT_CRED_SOURCE)}  Passwort: $([ -n "$MQTT_PASS" ] && echo gesetzt || echo leer)"
    echo "Client:   $MQTT_CLIENT_ID"
    echo "Topic:    $BASE_TOPIC/DustbinHelper/test"
    echo "Backends: $(available_backends)  (MQTT_BACKEND=$MQTT_BACKEND, gewählt: $BACKEND)"
    _ncb="$(find_nc)" && echo "nc:       $_ncb – $($_ncb -h </dev/null 2>&1 | head -n 1)"
    check_config || { echo "=> Konfiguration unvollständig"; return 1; }
    _any=1
    for _tb in $(available_backends); do
        echo; echo "--- Test mit Backend: $_tb"
        if _mqtt_publish_via "$_tb" "$BASE_TOPIC/DustbinHelper/test" "test $_tb $(date '+%Y-%m-%d %H:%M:%S')"; then
            echo "=> OK via $_tb"; _any=0
        else
            echo "=> FEHLER via $_tb: $(connack_text "$LAST_CONNACK")"
            [ -s "$RUN_DIR/resp.bin" ] && echo "Antwort roh: $(hex_dump "$RUN_DIR/resp.bin" 16)"
        fi
    done
    echo
    if [ "$_any" = "0" ]; then
        echo "=> Mindestens ein Backend funktioniert. Bei 'auto' wird automatisch gewechselt;"
        echo "   alternativ MQTT_BACKEND=\"<name>\" in der Config fest setzen."
    else
        echo "=> Kein Backend erfolgreich."
        [ -z "$MQTT_USER" ] && echo "   Hinweis: MQTT_USER ist leer – nutzt Valetudo Zugangsdaten für den Broker?"
        return 1
    fi
}

cmd_publish() {
    case "$1" in true|false) ;; *) echo "Aufruf: dustbin.sh publish true|false"; return 1 ;; esac
    FOREGROUND=1
    autodetect; check_config || return 1
    STATE="$1"; LAST_SOURCE="manual"; LAST_CHANGE="$(now)"
    publish_now && echo "Gesendet: $DUSTBIN_TOPIC = $1"
}

LEARN_DIRS="${LEARN_DIRS:-/run/shm /dev/shm /tmp /var/log /mnt/data/rockrobo /data/rockrobo /mnt/data /data}"
learn_dirs="$LEARN_DIRS"

# Dateigrößen aller Kandidaten in einem Rutsch (xargs + ls statt ein Prozess pro Datei)
learn_sizes() {  # learn_sizes <liste> <ziel>  → "größe pfad"
    xargs ls -ln < "$1" 2>/dev/null \
        | awk '{s=$5; for(i=1;i<=8;i++) $i=""; sub(/^ +/, ""); print s" "$0}' > "$2"
}

learn_prepare() {  # Kandidatenliste + erster Snapshot
    find $learn_dirs -maxdepth 3 -type f 2>/dev/null \
        | grep -v -e "^$RUN_DIR" -e "^$BASE_DIR" -e '\.db$' -e '/valetudo$' -e '\.bin$' -e '\.tar' -e '\.gz$' \
        | sort -u > "$1/files.list"
    learn_sizes "$1/files.list" "$1/snap0"
}

learn_status_line() {  # kurze Valetudo-Statuszeile
    _lj="$(http_get /api/v2/robot/state/attributes 2>/dev/null)"
    [ -z "$_lj" ] && { echo "Valetudo-API: nicht erreichbar"; return; }
    _lv="$(printf '%s' "$_lj" | tr '{' '\n' | grep -A2 StatusStateAttribute | grep -o '"value":"[^"]*"' | head -n 1)"
    _lm="$(printf '%s' "$_lj" | grep -o '"message":"[^"]*"' | head -n 1)"
    echo "Valetudo-Status: ${_lv:-?} ${_lm}"
}

learn_step() {  # learn_step <alter snapshot> <neuer snapshot> <phasenordner>
    _t0="$(now)"
    mkdir -p "$3"
    learn_sizes "$_ld/files.list" "$2"
    awk 'NR==FNR { old[$2]=$1; next } ($2 in old) && $1 != old[$2] { print old[$2], $1, $2 }' "$1" "$2" \
        > "$3/geaenderte_dateien.txt"
    while read -r _old _new _f; do
        if [ "$_new" -gt "$_old" ] 2>/dev/null; then
            _name="$(echo "$_f" | tr '/' '_')"
            tail -c +$(( _old + 1 )) "$_f" 2>/dev/null | tail -n 500 > "$3/$_name.txt"
        fi
    done < "$3/geaenderte_dateien.txt"
    cat "$3"/_*.txt 2>/dev/null > "$3/alle_neuen_zeilen.txt"
    http_get /api/v2/robot/state/attributes > "$3/valetudo_attributes.json" 2>/dev/null
    dmesg 2>/dev/null | tail -n 30 > "$3/dmesg_tail.txt"
    _nf="$(wc -l < "$3/geaenderte_dateien.txt" | tr -d ' ')"
    _nl="$(wc -l < "$3/alle_neuen_zeilen.txt" | tr -d ' ')"
    echo "      -> $_nf Datei(en) geändert, $_nl neue Zeile(n)  ($(( $(now) - _t0 )) s)"
    sed 's/^/         /' "$3/geaenderte_dateien.txt" | head -n 10
}

learn_show_candidates() {  # neue Zeilen ohne Grundrauschen anzeigen
    _cand="$1/kandidaten.txt"
    # Zahlen/Zeitstempel neutralisieren, damit Rauschzeilen auch mit anderer Uhrzeit wegfallen
    awk 'NR==FNR { n=$0; gsub(/[0-9]+/, "#", n); seen[n]=1; next }
         { n=$0; gsub(/[0-9]+/, "#", n); if (!(n in seen)) print }' \
        "$_ld/1_ruhe/alle_neuen_zeilen.txt" "$1/alle_neuen_zeilen.txt" > "$_cand"
    _nc="$(wc -l < "$_cand" | tr -d ' ')"
    echo "      -> $_nc Zeile(n), die nicht im Grundrauschen vorkommen:"
    if [ "$_nc" -gt 0 ]; then
        if grep -qiE 'bin|dust|box|err|warn|sound|voice|play' "$_cand"; then
            grep -iE 'bin|dust|box|err|warn|sound|voice|play' "$_cand" | tail -n 15 | sed 's/^/         * /'
        else
            tail -n 10 "$_cand" | sed 's/^/         - /'
        fi
        echo "         (alle Kandidaten: $_cand)"
    else
        echo "         keine – evtl. schreibt die Firmware hierfür nichts in Dateien"
    fi
    echo "      $(learn_status_line)"
}

cmd_learn() {
    _ld="$RUN_DIR/learn-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$_ld"
    echo "=== Lernmodus ($VERSION) ==="
    echo "Roboter in die Ladestation stellen. Nicht abbrechen, jeder Schritt meldet sich."
    echo "Ergebnisse: $_ld"
    echo

    echo "[1/4] Erfasse Dateien in: $learn_dirs"
    _t0="$(now)"
    learn_prepare "$_ld"
    echo "      -> $(wc -l < "$_ld/files.list" | tr -d ' ') Dateien in $(( $(now) - _t0 )) s erfasst"
    echo "      $(learn_status_line)"
    echo

    echo "[2/4] Ruhe-Messung: 20 s NICHTS am Roboter machen"
    printf "      "
    for _i in 20 15 10 5; do printf "%s.. " "$_i"; sleep 5; done
    echo "fertig, werte aus ..."
    learn_step "$_ld/snap0" "$_ld/snap1" "$_ld/1_ruhe"
    echo

    echo "[3/4] BEREIT: Staubbehälter jetzt ENTNEHMEN."
    printf "      Ca. 5 s warten (Ansage abwarten), dann Enter drücken: "
    read -r _x
    echo "      werte aus ..."
    learn_step "$_ld/snap1" "$_ld/snap2" "$_ld/2_entnommen"
    learn_show_candidates "$_ld/2_entnommen"
    echo

    echo "[4/4] BEREIT: Staubbehälter jetzt wieder EINSETZEN."
    printf "      Ca. 5 s warten, dann Enter drücken: "
    read -r _x
    echo "      werte aus ..."
    learn_step "$_ld/snap2" "$_ld/snap3" "$_ld/3_eingesetzt"
    learn_show_candidates "$_ld/3_eingesetzt"
    echo

    echo "=== Fertig ==="
    echo "Bitte jetzt 'dustbin.sh report' ausführen und mir die Datei schicken."
}

# ------------------------------------------------------------------- Probe --
# Für Firmwares, die beim Staubbehälter nichts in Logdateien schreiben (z. B. S5):
# beobachtet geöffnete Sounddateien, /sys-Schalter/GPIOs, Interrupts und Firmware-Konfig.

probe_pids() {
    for _pp in /proc/[0-9]*; do
        _cmd="$(tr '\000' ' ' < "$_pp/cmdline" 2>/dev/null)"
        case "$_cmd" in
            *RoboController*|*AppProxy*|*player*|*rr_loader*|*rrlogd*|*WatchDoge*|*SysUpdate*) echo "${_pp#/proc/}" ;;
        esac
    done
}

probe_sample() {  # eine Zeile pro Merkmal
    for _pid in $PROBE_PIDS; do
        ls -l "/proc/$_pid/fd" 2>/dev/null | grep -iE '\.(wav|ogg|mp3|pcm)|sound|audio|/dev/snd' \
            | sed "s#.*-> #fd[$_pid]=#"
    done
    for _sw in /sys/class/switch/*/state; do
        [ -f "$_sw" ] && echo "$_sw=$(cat "$_sw" 2>/dev/null)"
    done
    for _g in /sys/class/gpio/gpio*/value; do
        [ -f "$_g" ] && echo "$_g=$(cat "$_g" 2>/dev/null)"
    done
    for _f in /run/shm/StateChange /run/shm/PersistInfo; do
        [ -f "$_f" ] && echo "$_f=$(md5sum "$_f" 2>/dev/null | cut -c1-12)"
    done
}

probe_window() {  # probe_window <sekunden> <ausgabedatei>
    _end=$(( $(now) + $1 ))
    : > "$2"
    while [ "$(now)" -lt "$_end" ]; do
        probe_sample | while IFS= read -r _l; do echo "$(date +%H:%M:%S) $_l"; done >> "$2"
        sleep 0.25 2>/dev/null || sleep 1
    done
}

probe_report_phase() {  # neue Merkmale gegenüber Ruhe anzeigen
    cut -d' ' -f2- "$_pd/ruhe.txt" | sort -u > "$_pd/ruhe_set.txt"
    cut -d' ' -f2- "$1" | sort -u > "$1.set"
    _new="$(grep -vxF -f "$_pd/ruhe_set.txt" "$1.set")"
    if [ -n "$_new" ]; then
        echo "$_new" | head -n 15 | sed 's/^/         * /'
    else
        echo "         keine Änderung bei Sounddateien/Schaltern/GPIOs erkannt"
    fi
    cat /proc/interrupts > "$1.irq_after" 2>/dev/null
    awk 'NR==FNR { a[$1]=$2; next } ($1 in a) && $2 != a[$1] { d=$2-a[$1]; if (d>0 && d<20) print "         IRQ " $0 "  (+" d ")" }' \
        "$1.irq_before" "$1.irq_after" 2>/dev/null | cut -c1-110 | head -n 8
}

cmd_probe() {
    _pd="$RUN_DIR/probe-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$_pd"
    echo "=== Probe ($VERSION) – für Firmwares ohne Logzeile ==="
    echo "Ergebnisse: $_pd"
    PROBE_PIDS="$(probe_pids | tr '\n' ' ')"
    echo "Beobachtete Prozesse: $PROBE_PIDS"
    {
        echo "## rrlog-Konfiguration"
        for _c in /opt/rockrobo/rrlog/*.conf /opt/rockrobo/rrlog/*.cfg /mnt/data/rockrobo/rrlog/*.conf; do
            [ -f "$_c" ] && { echo "--- $_c"; cat "$_c"; }
        done
        echo; echo "## Sounddateien mit bin/dust"
        find /opt/rockrobo/resources /mnt/resources /mnt/data/rockrobo -maxdepth 4 2>/dev/null | grep -iE 'bin|dust' | grep -iE '\.(wav|ogg|mp3)$' | head -n 40
        echo; echo "## /sys/class/switch"; ls -la /sys/class/switch 2>/dev/null
        echo; echo "## /sys/class/gpio"; ls /sys/class/gpio 2>/dev/null
        echo; echo "## Prozesse"; for _pid in $PROBE_PIDS; do echo "$_pid $(tr '\000' ' ' < /proc/$_pid/cmdline)"; done
    } > "$_pd/firmware.txt" 2>&1
    echo "      Firmware-Infos gesammelt ($(wc -l < "$_pd/firmware.txt" | tr -d ' ') Zeilen)"
    echo

    echo "[1/3] Ruhe-Messung 10 s: NICHTS am Roboter machen ..."
    cat /proc/interrupts > "$_pd/ruhe.txt.irq_before" 2>/dev/null
    probe_window 10 "$_pd/ruhe.txt"
    echo "      fertig ($(wc -l < "$_pd/ruhe.txt" | tr -d ' ') Messwerte)"
    echo

    printf "[2/3] Enter drücken und DANN SOFORT den Behälter ENTNEHMEN (10 s Messung): "
    read -r _x
    cat /proc/interrupts > "$_pd/entnommen.txt.irq_before" 2>/dev/null
    probe_window 10 "$_pd/entnommen.txt"
    echo "      Neu gegenüber Ruhe:"
    probe_report_phase "$_pd/entnommen.txt"
    echo

    printf "[3/3] Enter drücken und DANN SOFORT den Behälter EINSETZEN (10 s Messung): "
    read -r _x
    cat /proc/interrupts > "$_pd/eingesetzt.txt.irq_before" 2>/dev/null
    probe_window 10 "$_pd/eingesetzt.txt"
    echo "      Neu gegenüber Ruhe:"
    probe_report_phase "$_pd/eingesetzt.txt"
    echo
    echo "=== Fertig – bitte 'dustbin.sh report' ausführen und mir schicken ==="
}

redact() {  # Passwörter/Token in Datei $1 schwärzen
    sed -E "s/([Pp][Aa][Ss][Ss][A-Za-z_]*|[Pp][Ss][Kk]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt])([\"']?[[:space:]]*[:=][[:space:]]*[\"']?)[^\"' ,}]*/\1\2***/g" "$1" > "$1.r" 2>/dev/null \
        && mv -f "$1.r" "$1"
}

cmd_report() {
    autodetect
    _rd="$RUN_DIR/report"
    rm -rf "$_rd"; mkdir -p "$_rd"
    {
        echo "dustbin-helper $VERSION  –  Report vom $(date)"
        echo; echo "## System"; uname -a; uptime
        echo; echo "## Modell"
        grep -hsE 'model|did|device' /mnt/default/device.conf /data/device.conf /mnt/data/device.conf 2>/dev/null | grep -vi key
        echo; echo "## CPU"; grep -m 3 -E 'model name|Hardware|Processor' /proc/cpuinfo
        echo; echo "## Speicher"; df -h 2>/dev/null; free 2>/dev/null
        echo; echo "## Mounts"; mount 2>/dev/null | grep -E ' / | /data| /mnt/data| /tmp'
        echo; echo "## Prozesse"; { ps ax 2>/dev/null || ps; } | grep -iE 'valetudo|dustbin|player|rrlog|Appproxy|RoboController' | grep -v grep
        echo; echo "## Autostart"; hook_status
        for _h in /data/_root_postboot.sh /mnt/data/_root_postboot.sh /mnt/reserve/_root.sh /etc/rc.local /etc/init/dustbin-helper.conf; do
            [ -f "$_h" ] && { echo "--- $_h"; cat "$_h"; }
        done
    } > "$_rd/system.txt" 2>&1
    {
        for _t in sh bash busybox nc curl wget mosquitto_pub stat find tail head dd tr od hexdump awk sed tar gzip initctl timeout; do
            printf '%-14s %s\n' "$_t" "$(command -v "$_t" 2>/dev/null || echo '-')"
        done
        echo; echo "busybox-Applets:"; busybox --list 2>/dev/null | tr '\n' ' '; echo
        [ -x "$BASE_DIR/busybox" ] && { echo "eigene busybox:"; "$BASE_DIR/busybox" --list | tr '\n' ' '; echo; }
        echo; echo "Gewähltes Backend: $BACKEND"
    } > "$_rd/tools.txt" 2>&1
    {
        echo "CONF=$CONF"
        for _v in MQTT_HOST MQTT_PORT MQTT_USER MQTT_BACKEND TOPIC_PREFIX IDENTIFIER DUSTBIN_TOPIC VALETUDO_URL \
                  POLL_INTERVAL API_INTERVAL REPUBLISH_INTERVAL INITIAL_STATE LOG_FILES REMOVED_REGEX INSERTED_REGEX \
                  API_MISSING_REGEX PRESET PRESET_ACTIVE SOUND_WATCH SOUND_PROCESS SOUND_REMOVED_REGEX SOUND_INSERTED_REGEX SOUND_POLL RRLOG_LEVEL RRLOG_ARCHIVE_DIR RRLOG_ARCHIVE_MAX_MB DEBUG; do
            eval "echo \"$_v=\${$_v}\""
        done
        echo "MQTT_PASS=$([ -n "$MQTT_PASS" ] && echo '*** (gesetzt)' || echo '<leer>')"
        echo "VALETUDO_PASS=$([ -n "$VALETUDO_PASS" ] && echo '*** (gesetzt)' || echo '<leer>')"
        echo "Valetudo-Config: $(find_valetudo_config || echo 'nicht gefunden')"
        echo "rrlog LOG_LEVEL (ist): $(rrlog_current_level)"
        echo "rrlog-Archiv: $(du -sk "$(rrlog_archive_dir)" 2>/dev/null)  Einträge: $(ls -1 "$(rrlog_archive_dir)" 2>/dev/null | wc -l)"
    } > "$_rd/config_effektiv.txt"
    [ -f "$CONF" ] && cp "$CONF" "$_rd/dustbin.conf"
    cp "$LOG_FILE" "$LOG_FILE.1" "$_rd/" 2>/dev/null
    cp "$RUN_DIR/state" "$RUN_DIR/last_attributes.json" "$_rd/" 2>/dev/null
    http_get /api/v2/robot/state/attributes > "$_rd/valetudo_attributes.json" 2>&1
    http_get /api/v2/robot > "$_rd/valetudo_robot.json" 2>&1
    http_get /api/v2/valetudo/version > "$_rd/valetudo_version.json" 2>&1
    http_get /api/v2/robot/capabilities > "$_rd/valetudo_capabilities.json" 2>&1
    { for _d in $learn_dirs; do echo "--- $_d"; ls -la "$_d" 2>/dev/null; done
      echo "--- LOG_FILES"; ls -la $LOG_FILES 2>/dev/null; } > "$_rd/dateien.txt"
    ( cmd_test_mqtt ) > "$_rd/mqtt_test.txt" 2>&1
    for _l in "$RUN_DIR"/learn-* "$RUN_DIR"/probe-*; do [ -d "$_l" ] && cp -r "$_l" "$_rd/"; done
    find "$_rd" -type f | while read -r _f; do redact "$_f"; done

    _out="/tmp/dustbin-report-$(date +%Y%m%d-%H%M%S).tar.gz"
    ( cd "$RUN_DIR" && tar czf "$_out" report 2>/dev/null ) || ( cd "$RUN_DIR" && tar cf "${_out%.gz}" report && _out="${_out%.gz}" )
    [ -f "$_out" ] || _out="${_out%.gz}"
    echo "Report erstellt: $_out"
    echo "Passwörter sind geschwärzt – bitte trotzdem kurz durchsehen."
    echo "Holen (am PC):   scp -O root@<roboter-ip>:$_out ."
}

# --------------------------------------------------------------------- Main --
case "$1" in
    run)        FOREGROUND="${FOREGROUND:-}"; [ -t 2 ] && FOREGROUND=1; cmd_run ;;
    supervise)  cmd_supervise ;;
    start)      cmd_start ;;
    stop)       cmd_stop ;;
    restart)    cmd_stop; cmd_start ;;
    status)     cmd_status ;;
    install)    cmd_install ;;
    uninstall)  cmd_uninstall ;;
    test-mqtt)  cmd_test_mqtt ;;
    publish)    cmd_publish "$2" ;;
    learn)      cmd_learn ;;
    probe)      cmd_probe ;;
    rrlog-restore) cmd_rrlog_restore ;;
    report)     cmd_report ;;
    log)        tail -n 50 -f "$LOG_FILE" ;;
    version)    echo "$VERSION" ;;
    *)
        cat <<EOF
dustbin-helper $VERSION – Staubbehälter-Status für Valetudo per MQTT

  install         nach /data bzw. /mnt/data kopieren + Autostart einrichten
  uninstall       Autostart entfernen
  start|stop|restart|status
  run             im Vordergrund laufen (zum Testen, Strg+C beendet)
  test-mqtt       Verbindung zum Broker testen
  publish X       true/false einmalig senden (openHAB testen)
  learn           Log-Muster für Entnehmen/Einsetzen ermitteln
  rrlog-restore   Original-rrlog.conf zurückspielen
  probe           Alternative Signale suchen (Sounddateien, GPIOs) – falls learn nichts findet
  report          Debug-Archiv erstellen (zum Weitergeben)
  log             Log live verfolgen
EOF
        ;;
esac
