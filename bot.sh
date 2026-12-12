#!/bin/sh
# openvpn-bot — Telegram bot for OpenVPN client management on OpenWrt
#
# Интерфейс — одно сообщение-панель с inline-кнопками, которое бот
# редактирует на месте. Сообщения пользователя удаляются, в чате остаются
# только панель и .ovpn-файлы (по одному на клиента).

CONFIG_FILE="${OVPNBOT_CONFIG:-/etc/ovpnbot.conf}"
[ -f "$CONFIG_FILE" ] || { echo "Config not found: $CONFIG_FILE"; exit 1; }
. "$CONFIG_FILE"

# Всё ниже можно переопределить в конфиге
OVPN_DIR="${OVPN_DIR:-/etc/openvpn}"
PKI_DIR="${PKI_DIR:-$OVPN_DIR/pki}"
CLIENTS_DIR="${CLIENTS_DIR:-$OVPN_DIR/clients}"
SERVER_CONF="${SERVER_CONF:-$OVPN_DIR/server.conf}"
STATE_DIR="${STATE_DIR:-/tmp/ovpnbot_state}"
LOG="${LOG:-/var/log/ovpnbot.log}"
DEBUG="${DEBUG:-0}"

OFFSET_FILE="$STATE_DIR/offset"
TMP_UPD="$STATE_DIR/update.json"
LOG_MAX=262144          # /var/log на OpenWrt живёт в RAM — не даём логу расти
CRL_DAYS=3650           # по умолчанию easyrsa даёт CRL на 180 дней, после чего
                        # OpenVPN отклоняет ВСЕХ клиентов
CRL_REFRESH=604800      # перевыпуск CRL раз в неделю

export EASYRSA_PKI="$PKI_DIR"
export EASYRSA_BATCH=1

umask 077               # .ovpn содержат приватные ключи
mkdir -p "$STATE_DIR" "$CLIENTS_DIR"

API="https://api.telegram.org/bot$TOKEN"

NAME_RE_NEW='^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$'
NAME_RE_ANY='^[A-Za-z0-9][A-Za-z0-9._-]{0,47}$'

# ─── Утилиты ──────────────────────────────────────────────────────────────────

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
dbg() { [ "$DEBUG" = 1 ] && log "DEBUG $*"; return 0; }

rotate_log() {
    [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt "$LOG_MAX" ] && mv -f "$LOG" "$LOG.1"
    return 0
}

is_admin() {
    local a
    for a in $ADMIN_IDS; do [ "$a" = "$1" ] && return 0; done
    return 1
}

h() { printf '%s' "$1" | sed 's/&/\&amp;/g;s/</\&lt;/g;s/>/\&gt;/g'; }

get_state()   { cat "$STATE_DIR/state_$1" 2>/dev/null || echo idle; }
set_state()   { echo "$2" > "$STATE_DIR/state_$1"; }
clear_state() { rm -f "$STATE_DIR/state_$1"; }

# ─── Telegram API ─────────────────────────────────────────────────────────────

# URL с токеном передаём через stdin (-K -), чтобы токен не светился в `ps`
api() {
    local method=$1; shift
    printf 'url = "%s/%s"\n' "$API" "$method" | curl -s --max-time 40 -K - "$@"
}

json_ok() { grep -q '"ok": *true'; }
msg_id()  { grep -o '"message_id": *[0-9]*' | head -1 | grep -o '[0-9]*$'; }

KB_NONE='{"inline_keyboard":[]}'
LP_OFF='link_preview_options={"is_disabled":true}'

# chat text [kb] → печатает message_id
tg_send() {
    local r
    r=$(api sendMessage -d "chat_id=$1" --data-urlencode "text=$2" -d parse_mode=HTML \
        --data-urlencode "$LP_OFF" --data-urlencode "reply_markup=${3:-$KB_NONE}")
    echo "$r" | json_ok || log "WARN sendMessage: $(printf '%s' "$r" | head -c 300)"
    echo "$r" | msg_id
}

# chat message_id text [kb] → 0 если отредактировано
tg_edit() {
    local r
    r=$(api editMessageText -d "chat_id=$1" -d "message_id=$2" --data-urlencode "text=$3" \
        -d parse_mode=HTML --data-urlencode "$LP_OFF" --data-urlencode "reply_markup=${4:-$KB_NONE}")
    echo "$r" | json_ok && return 0
    echo "$r" | grep -q 'message is not modified' && return 0
    dbg "editMessageText: $r"
    return 1
}

tg_delete() {
    [ -n "$2" ] || return 0
    api deleteMessage -d "chat_id=$1" -d "message_id=$2" > /dev/null
}

# chat file caption → печатает message_id
# --form-string: иначе curl трактует значение, начинающееся с '<' или '@', как файл
tg_send_doc() {
    local r
    r=$(api sendDocument --form-string "chat_id=$1" -F "document=@$2" \
        --form-string "caption=$3" --form-string "parse_mode=HTML")
    echo "$r" | json_ok || log "WARN sendDocument: $(printf '%s' "$r" | head -c 300)"
    echo "$r" | msg_id
}

tg_answer_cb() {
    if [ -n "$2" ]; then
        api answerCallbackQuery -d "callback_query_id=$1" --data-urlencode "text=$2" > /dev/null
    else
        api answerCallbackQuery -d "callback_query_id=$1" > /dev/null
    fi
}

# ─── Панель (одно сообщение на чат) ───────────────────────────────────────────

panel_file() { echo "$STATE_DIR/panel_$1"; }

# chat mode text kb; mode=edit — править текущую панель, new — пересоздать внизу
show() {
    local chat=$1 mode=$2 text=$3 kb=$4 pf mid
    pf=$(panel_file "$chat")
    mid=$(cat "$pf" 2>/dev/null)
    if [ "$mode" = edit ] && [ -n "$mid" ] && tg_edit "$chat" "$mid" "$text" "$kb"; then
        return 0
    fi
    tg_delete "$chat" "$mid"
    mid=$(tg_send "$chat" "$text" "$kb")
    if [ -n "$mid" ]; then echo "$mid" > "$pf"; else rm -f "$pf"; fi
}

# ─── PKI ──────────────────────────────────────────────────────────────────────

sconf() {
    [ -f "$SERVER_CONF" ] || return 0
    awk -v k="$1" '$1==k { $1=""; sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); print; exit }' "$SERVER_CONF"
}

abs_path() { case "$1" in /*) echo "$1" ;; *) echo "$OVPN_DIR/$1" ;; esac; }

server_cert_name() {
    local c
    c=$(sconf cert)
    [ -n "$c" ] && basename "$c" .crt
}

# Активные клиенты: действующие (V) записи index.txt, у которых есть cert и key.
# Раньше брался список файлов issued/ — в старых easyrsa отозванный cert там
# остаётся, и клиент продолжал висеть в списке.
list_clients() {
    local srv n
    [ -f "$PKI_DIR/index.txt" ] || return 0
    srv=$(server_cert_name)
    awk -F'\t' '$1=="V" { n=$NF; sub(/.*\/CN=/, "", n); sub(/\/.*/, "", n); print n }' \
        "$PKI_DIR/index.txt" | sort -u | while read -r n; do
        [ "$n" = server ] || [ "$n" = "$srv" ] && continue
        echo "$n" | grep -qE "$NAME_RE_ANY" || continue
        [ -f "$PKI_DIR/issued/$n.crt" ] && [ -f "$PKI_DIR/private/$n.key" ] && echo "$n"
    done
}

client_exists() { list_clients | grep -qxF "$1"; }
name_taken()    { [ -e "$PKI_DIR/issued/$1.crt" ] || [ -e "$PKI_DIR/private/$1.key" ] || [ -e "$PKI_DIR/reqs/$1.req" ] || [ "$1" = server ] || [ "$1" = "$(server_cert_name)" ]; }

generate_client() {
    local out ret
    out=$(cd "$OVPN_DIR" && easyrsa build-client-full "$1" nopass 2>&1); ret=$?
    if [ $ret -ne 0 ] && [ ! -f "$PKI_DIR/issued/$1.crt" ]; then
        # не оставляем полусозданный req/key, иначе имя навсегда «занято»
        rm -f "$PKI_DIR/reqs/$1.req" "$PKI_DIR/private/$1.key"
    fi
    echo "$out"
    return $ret
}

refresh_crl() {
    local out dst
    out=$(cd "$OVPN_DIR" && EASYRSA_CRL_DAYS=$CRL_DAYS easyrsa gen-crl 2>&1) || {
        log "ERROR gen-crl: $out"; return 1; }
    chmod 644 "$PKI_DIR/crl.pem"       # OpenVPN после drop privileges читает как nobody
    dst=$(sconf crl-verify); dst=${dst%% *}
    if [ -n "$dst" ]; then
        dst=$(abs_path "$dst")
        if [ "$dst" != "$PKI_DIR/crl.pem" ]; then cp -f "$PKI_DIR/crl.pem" "$dst" && chmod 644 "$dst"; fi
    fi
    return 0
}

revoke_client() {
    local out
    out=$(cd "$OVPN_DIR" && easyrsa revoke "$1" 2>&1) || { echo "$out"; return 1; }
    refresh_crl || return 1
    rm -f "$CLIENTS_DIR/$1.ovpn"
}

# Блок tls-auth/tls-crypt и параметры шифрования берём из server.conf,
# а не захардкоженные — иначе при отличиях конфиг не подключается.
tls_section() {
    local mode="" key="" line
    if [ -f "$SERVER_CONF" ] && grep -q '^<tls-crypt>' "$SERVER_CONF"; then
        mode=tls-crypt; key=$(sed -n '/^<tls-crypt>/,/^<\/tls-crypt>/p' "$SERVER_CONF" | sed '1d;$d')
    elif [ -f "$SERVER_CONF" ] && grep -q '^<tls-auth>' "$SERVER_CONF"; then
        mode=tls-auth; key=$(sed -n '/^<tls-auth>/,/^<\/tls-auth>/p' "$SERVER_CONF" | sed '1d;$d')
    else
        line=$(awk '$1=="tls-crypt" || $1=="tls-auth" { print $1, $2; exit }' "$SERVER_CONF" 2>/dev/null)
        if [ -n "$line" ]; then
            mode=${line%% *}; key=$(cat "$(abs_path "${line#* }")") || return 1
        elif [ ! -f "$SERVER_CONF" ] || grep -q '^tls-crypt-v2' "$SERVER_CONF"; then
            [ -f "$SERVER_CONF" ] && log "WARN tls-crypt-v2 не поддерживается, пробую ta.key"
            mode=tls-auth; key=$(cat "$PKI_DIR/ta.key") || return 1
        fi
    fi
    [ -z "$mode" ] && return 0
    [ "$mode" = tls-auth ] && echo "key-direction 1"
    printf '<%s>\n%s\n</%s>\n' "$mode" "$key" "$mode"
}

build_ovpn() {
    local name=$1 out="$CLIENTS_DIR/$1.ovpn" dev=tun proto cipher dciphers auth comp tls srvcrt
    [ -f "$PKI_DIR/issued/$name.crt" ] && [ -f "$PKI_DIR/private/$name.key" ] || return 1

    case "$(sconf dev)" in tap*) dev=tap ;; esac
    case "$PROTO" in tcp6*) proto=tcp6 ;; tcp*) proto=tcp ;; udp6*) proto=udp6 ;; *) proto=udp ;; esac
    cipher=$(sconf cipher); dciphers=$(sconf data-ciphers); auth=$(sconf auth)
    [ -z "$cipher$dciphers" ] && cipher=AES-256-GCM
    comp=$(awk '$1=="compress" || $1=="comp-lzo" { print; exit }' "$SERVER_CONF" 2>/dev/null)
    tls=$(tls_section) || { log "ERROR tls key not readable"; return 1; }
    srvcrt=$(sconf cert)

    {
        echo "client"
        echo "dev $dev"
        echo "proto $proto"
        echo "remote $HOST $PORT"
        echo "resolv-retry infinite"
        echo "nobind"
        echo "persist-key"
        echo "persist-tun"
        # защита от MITM чужим клиентским сертификатом — только если у сервера есть serverAuth
        if [ -n "$srvcrt" ] && openssl x509 -in "$(abs_path "$srvcrt")" -noout -text 2>/dev/null \
            | grep -q 'TLS Web Server Authentication'; then
            echo "remote-cert-tls server"
        fi
        [ -n "$dciphers" ] && echo "data-ciphers $dciphers"
        [ -n "$cipher" ]   && echo "cipher $cipher"
        [ -n "$auth" ]     && echo "auth $auth"
        [ -n "$comp" ]     && echo "$comp"
        echo "verb 3"
        echo "<ca>"; cat "$PKI_DIR/ca.crt"; echo "</ca>"
        echo "<cert>"; openssl x509 -in "$PKI_DIR/issued/$name.crt"; echo "</cert>"
        echo "<key>"; cat "$PKI_DIR/private/$name.key"; echo "</key>"
        [ -n "$tls" ] && echo "$tls"
    } > "$out.tmp" && mv -f "$out.tmp" "$out" || return 1
    echo "$out"
}

# ─── Отправка конфигов ────────────────────────────────────────────────────────

# Храним id последнего отправленного файла каждого клиента в каждом чате,
# чтобы при повторной выдаче заменять его, а при отзыве — удалять.
doc_file() { echo "$STATE_DIR/doc_$2@$1"; }   # chat name

config_caption() {
    printf '%s' "<b>📄 $1.ovpn</b>

<b>Как подключиться:</b>
1️⃣ Установите клиент: <a href=\"https://play.google.com/store/apps/details?id=de.blinkt.openvpn\">Android</a> · <a href=\"https://apps.apple.com/app/openvpn-connect/id590379981\">iOS</a> · <a href=\"https://openvpn.net/client/client-connect-vpn-for-windows/\">Windows</a> · <a href=\"https://tunnelblick.net/downloads.html\">macOS</a> · Linux: <code>apt install openvpn</code>
2️⃣ Импортируйте этот файл в приложение
3️⃣ Нажмите «Подключить»

⚠️ В файле приватный ключ — не пересылайте его посторонним."
}

send_config() {
    local chat=$1 name=$2 ovpn df mid
    ovpn=$(build_ovpn "$name") || return 1
    df=$(doc_file "$chat" "$name")
    tg_delete "$chat" "$(cat "$df" 2>/dev/null)"
    mid=$(tg_send_doc "$chat" "$ovpn" "$(config_caption "$name")")
    [ -n "$mid" ] || return 1
    echo "$mid" > "$df"
}

drop_docs() {
    local f chat
    for f in "$STATE_DIR"/doc_"$1"@*; do
        [ -f "$f" ] || continue
        chat=${f##*@}
        tg_delete "$chat" "$(cat "$f")"
        rm -f "$f"
    done
}

# ─── Экраны ───────────────────────────────────────────────────────────────────

KB_MAIN='{"inline_keyboard":[[{"text":"➕ Новый клиент","callback_data":"new"}],[{"text":"📄 Конфиг","callback_data":"getlist"},{"text":"📋 Список","callback_data":"list"}],[{"text":"❌ Отозвать","callback_data":"rvklist"}]]}'
KB_BACK='{"inline_keyboard":[[{"text":"« Назад","callback_data":"main"}]]}'
KB_CANCEL='{"inline_keyboard":[[{"text":"✖️ Отмена","callback_data":"cancel"}]]}'

# prefix icon → клавиатура клиентов по 2 в ряд + «Назад»
clients_kb() {
    local kb="" row="" c btn
    for c in $(list_clients); do
        btn="{\"text\":\"$2 $c\",\"callback_data\":\"$1:$c\"}"
        if [ -z "$row" ]; then row=$btn; else kb="$kb${kb:+,}[$row,$btn]"; row=""; fi
    done
    [ -n "$row" ] && kb="$kb${kb:+,}[$row]"
    echo "{\"inline_keyboard\":[$kb${kb:+,}[{\"text\":\"« Назад\",\"callback_data\":\"main\"}]]}"
}

screen_main() {   # chat mode [note]
    local n note=""
    n=$(list_clients | grep -c .)
    [ -n "$3" ] && note="$3

"
    show "$1" "$2" "${note}<b>🔐 OpenVPN Manager</b>
Сервер: <code>$(h "$HOST"):$(h "$PORT")</code> ($(h "$PROTO"))
Активных клиентов: $n" "$KB_MAIN"
}

screen_list() {
    local clients text c i=0
    clients=$(list_clients)
    if [ -z "$clients" ]; then
        text="📋 Клиентов пока нет."
    else
        text="📋 <b>Активные клиенты:</b>"
        for c in $clients; do i=$((i + 1)); text="$text
$i. <code>$c</code>"; done
    fi
    show "$1" "$2" "$text" "$KB_BACK"
}

screen_getlist() {
    [ -z "$(list_clients)" ] && { screen_main "$1" "$2" "Клиентов пока нет."; return; }
    show "$1" "$2" "📄 <b>Чей конфиг прислать?</b>" "$(clients_kb get 📄)"
}

screen_rvklist() {
    [ -z "$(list_clients)" ] && { screen_main "$1" "$2" "Нет клиентов для отзыва."; return; }
    show "$1" "$2" "❌ <b>Кого отозвать?</b>" "$(clients_kb rvk ❌)"
}

screen_rvkconfirm() {   # chat name
    client_exists "$2" || { screen_main "$1" edit "❌ Клиент <b>$(h "$2")</b> не найден."; return; }
    show "$1" edit "⚠️ Отозвать <b>$2</b>?

Новые подключения будут отклоняться сразу, текущая сессия оборвётся при ближайшем пересогласовании ключей (обычно до часа). Действие необратимо." \
        "{\"inline_keyboard\":[[{\"text\":\"✅ Да, отозвать\",\"callback_data\":\"rvk!:$2\"}],[{\"text\":\"« Отмена\",\"callback_data\":\"rvklist\"}]]}"
}

screen_new() {   # chat mode [error]
    local err=""
    [ -n "$3" ] && err="$3

"
    set_state "$1" await_name
    show "$1" "$2" "${err}✏️ <b>Новый клиент</b>
Отправьте имя: латиница, цифры, <code>_</code> и <code>-</code>, до 32 символов." "$KB_CANCEL"
}

# ─── Действия ─────────────────────────────────────────────────────────────────

do_create() {   # chat name
    local chat=$1 name=$2 res
    if ! printf '%s' "$name" | grep -qE "$NAME_RE_NEW" || [ "$(printf '%s' "$name" | wc -l)" -ne 0 ]; then
        screen_new "$chat" edit "❌ Недопустимое имя."; return
    fi
    if name_taken "$name"; then
        screen_new "$chat" edit "❌ Имя <b>$name</b> уже занято."; return
    fi
    clear_state "$chat"
    show "$chat" edit "⏳ Генерирую сертификат <b>$name</b>…" "$KB_NONE"
    if ! res=$(generate_client "$name"); then
        log "ERROR generate $name: $res"
        screen_main "$chat" edit "❌ Не удалось создать <b>$name</b>. Подробности: <code>$(h "$LOG")</code>"
        return
    fi
    log "INFO created $name"
    if send_config "$chat" "$name"; then
        screen_main "$chat" new "✅ Клиент <b>$name</b> создан, конфиг выше."
    else
        screen_main "$chat" edit "⚠️ Сертификат <b>$name</b> создан, но конфиг отправить не удалось. Попробуйте «📄 Конфиг»."
    fi
}

do_get() {   # chat name
    local chat=$1 name=$2
    client_exists "$name" || { screen_main "$chat" edit "❌ Клиент <b>$(h "$name")</b> не найден."; return; }
    if send_config "$chat" "$name"; then
        log "INFO resent config $name"
        screen_main "$chat" new "📄 Конфиг <b>$name</b> отправлен выше."
    else
        log "ERROR send config $name"
        screen_main "$chat" edit "❌ Не удалось отправить конфиг <b>$name</b>."
    fi
}

do_revoke() {   # chat name
    local chat=$1 name=$2 res
    client_exists "$name" || { screen_main "$chat" edit "❌ Клиент <b>$(h "$name")</b> не найден."; return; }
    show "$chat" edit "⏳ Отзываю <b>$name</b>…" "$KB_NONE"
    if ! res=$(revoke_client "$name"); then
        log "ERROR revoke $name: $res"
        screen_main "$chat" edit "❌ Ошибка отзыва <b>$name</b>. Подробности: <code>$(h "$LOG")</code>"
        return
    fi
    drop_docs "$name"
    log "INFO revoked $name"
    screen_main "$chat" edit "✅ Клиент <b>$name</b> отозван."
}

# ─── Обработчики ──────────────────────────────────────────────────────────────

process_message() {   # chat from text message_id
    local chat=$1 text=$3 state
    if ! is_admin "$2"; then
        tg_send "$chat" "⛔ Нет доступа." > /dev/null
        log "WARN unauthorized $2"
        return
    fi
    tg_delete "$chat" "$4"          # не копим сообщения пользователя

    state=$(get_state "$chat")
    if [ "$state" = await_name ]; then
        case "$text" in
            /cancel) clear_state "$chat"; screen_main "$chat" edit "Отменено."; return ;;
            /*)      clear_state "$chat" ;;
            *)       do_create "$chat" "$text"; return ;;
        esac
    fi

    case "$text" in
        /newclient)   screen_new "$chat" new ;;
        /getclient)   screen_getlist "$chat" new ;;
        /listclients) screen_list "$chat" new ;;
        /revoke)      screen_rvklist "$chat" new ;;
        *)            screen_main "$chat" new ;;   # /start, /help и всё прочее — меню внизу
    esac
}

process_callback() {   # chat from data cb_id message_id
    local chat=$1 data=$3 mid=$5 pf old
    if ! is_admin "$2"; then
        tg_answer_cb "$4" "⛔ Нет доступа"
        log "WARN unauthorized callback $2"
        return
    fi
    tg_answer_cb "$4"

    # сообщение с нажатой кнопкой становится панелью, старая панель удаляется
    if [ -n "$mid" ]; then
        pf=$(panel_file "$chat"); old=$(cat "$pf" 2>/dev/null)
        if [ "$old" != "$mid" ]; then tg_delete "$chat" "$old"; echo "$mid" > "$pf"; fi
    fi
    clear_state "$chat"

    case "$data" in
        main)                screen_main "$chat" edit ;;
        cancel)              screen_main "$chat" edit "Отменено." ;;
        new)                 screen_new "$chat" edit ;;
        list)                screen_list "$chat" edit ;;
        getlist)             screen_getlist "$chat" edit ;;
        rvklist)             screen_rvklist "$chat" edit ;;
        get:*|getclient:*)   do_get "$chat" "${data#*:}" ;;
        rvk!:*)              do_revoke "$chat" "${data#*:}" ;;
        rvk:*|revoke:*)      screen_rvkconfirm "$chat" "${data#*:}" ;;   # revoke: — кнопки старой версии
        *)                   screen_main "$chat" edit ;;
    esac
}

# ─── Main loop ────────────────────────────────────────────────────────────────

log "INFO bot started (host=$HOST port=$PORT proto=$PROTO)"

api setMyCommands --data-urlencode 'commands=[{"command":"start","description":"Меню"},{"command":"newclient","description":"Создать клиента"},{"command":"getclient","description":"Получить конфиг"},{"command":"listclients","description":"Список клиентов"},{"command":"revoke","description":"Отозвать клиента"}]' > /dev/null

refresh_crl
LAST_CRL=$(date +%s)

OFFSET=0
if [ -f "$OFFSET_FILE" ]; then OFFSET=$(cat "$OFFSET_FILE")
elif [ -f /tmp/ovpnbot_offset ]; then OFFSET=$(cat /tmp/ovpnbot_offset)   # от старой версии
fi
case "$OFFSET" in ''|*[!0-9]*) OFFSET=0 ;; esac

while true; do
    rotate_log
    NOW=$(date +%s)
    if [ $((NOW - LAST_CRL)) -ge $CRL_REFRESH ]; then refresh_crl; LAST_CRL=$NOW; fi

    # limit=1: в ответе ровно один апдейт, поэтому весь файл = один апдейт
    api getUpdates -d "offset=$OFFSET" -d limit=1 -d timeout=25 \
        --data-urlencode 'allowed_updates=["message","callback_query"]' > "$TMP_UPD" 2>/dev/null
    if ! json_ok < "$TMP_UPD"; then
        # ошибка сети / 409 (запущен второй экземпляр или стоит webhook) / неверный токен
        [ -s "$TMP_UPD" ] && log "WARN getUpdates: $(head -c 300 "$TMP_UPD")"
        sleep 5; continue
    fi

    UPD_ID=$(grep -o '"update_id":[0-9]*' "$TMP_UPD" | head -1 | grep -o '[0-9]*$')
    [ -z "$UPD_ID" ] && continue
    OFFSET=$((UPD_ID + 1))
    echo "$OFFSET" > "$OFFSET_FILE"
    # Telegram ставит перевод строки после "update_id":N, — склеиваем ответ
    # в одну строку, иначе построчный grep не видит "message"/"callback_query"
    UPD=$(tr -d '\r\n' < "$TMP_UPD")

    if echo "$UPD" | grep -q '"update_id": *[0-9]*, *"callback_query"'; then
        CB_ID=$(echo "$UPD" | grep -o '"callback_query":{"id":"[^"]*"' | sed 's/.*"id":"//;s/"$//')
        FROM_ID=$(echo "$UPD" | grep -o '"callback_query":{"id":"[^"]*","from":{"id":[0-9]*' | grep -o '[0-9]*$')
        # Единственный "chat" в callback — message.chat. Старый regex требовал
        # отсутствия '}' до "chat", но перед ним стоит объект message.from{...},
        # поэтому CHAT_ID был пустым и ответы на кнопки уходили в никуда.
        CHAT_ID=$(echo "$UPD" | grep -o '"chat":{"id":-\{0,1\}[0-9]*' | head -1 | grep -o '\-\{0,1\}[0-9]*$')
        [ -z "$CHAT_ID" ] && CHAT_ID=$FROM_ID
        MID=$(echo "$UPD" | grep -o '"message":{"message_id":[0-9]*' | head -1 | grep -o '[0-9]*$')
        DATA=$(echo "$UPD" | grep -o '"data":"[^"]*"' | tail -1 | sed 's/"data":"//;s/"$//')
        dbg "callback from=$FROM_ID chat=$CHAT_ID mid=$MID data=$DATA"
        [ -n "$CB_ID" ] && process_callback "$CHAT_ID" "$FROM_ID" "$DATA" "$CB_ID" "$MID"
    elif echo "$UPD" | grep -q '"update_id": *[0-9]*, *"message"'; then
        MID=$(echo "$UPD" | grep -o '"message_id":[0-9]*' | head -1 | grep -o '[0-9]*$')
        FROM_ID=$(echo "$UPD" | grep -o '"from":{"id":[0-9]*' | head -1 | grep -o '[0-9]*$')
        CHAT_ID=$(echo "$UPD" | grep -o '"chat":{"id":-\{0,1\}[0-9]*' | head -1 | grep -o '\-\{0,1\}[0-9]*$')
        TEXT=$(echo "$UPD" | grep -o '"text":"[^"]*"' | head -1 | sed 's/"text":"//;s/"$//')
        case "$TEXT" in /*@*) TEXT=${TEXT%%@*} ;; esac   # /cmd@botname → /cmd
        dbg "message from=$FROM_ID chat=$CHAT_ID text=$TEXT"
        [ -n "$TEXT" ] && [ -n "$CHAT_ID" ] && process_message "$CHAT_ID" "$FROM_ID" "$TEXT" "$MID"
    else
        log "WARN skipped update $UPD_ID: $(printf '%s' "$UPD" | cut -c1-200)"
    fi
done
