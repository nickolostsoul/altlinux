#!/bin/bash
# Интерактивная подготовка рабочей станции ALT Linux под 1С:УПП.
# Не запускает действий, пока администратор не подтвердит введённые параметры.
# Пароли в отчёт и лог не пишутся.
#
# Запуск: sudo bash preinstall-upp.sh

set -u

LOG=/var/log/preinstall-upp.log
DIST_DEFAULT=/var/tmp/1c-dist
TMPLTS=/opt/1cv8/tmplts
VNC_PASS_FILE=/etc/x11vnc.pass
VNC_SCRIPT=/usr/local/sbin/startvnc.sh
LIGHTDM_DROPIN=/etc/lightdm/lightdm.conf.d/90-x11vnc.conf
CHRONY_BEGIN="# BEGIN preinstall-upp"
CHRONY_END="# END preinstall-upp"
PLATFORM_NICK_DEFAULT=Platform83
UPP_NICK_DEFAULT=Enterprise13
# Порог смены имён архивов платформы на releases.1c.ru (как в install1C.sh).
PLATFORM_NAME_CUTOVER=8.3.25.1286

REPORT_OK=()
REPORT_FAIL=()
REPORT_WARN=()

COOKIE=""
ONEC_USER=""
ONEC_PASSWORD=""
VNC_PASSWORD=""

log() {
    printf '%s\n' "$*" | tee -a "$LOG"
}

prompt() {
    printf '%s' "$*" >/dev/tty
}

prompt_line() {
    printf '%s\n' "$*" >/dev/tty
}

ok() {
    REPORT_OK+=("$1")
    log "OK: $1"
}

fail() {
    REPORT_FAIL+=("$1")
    log "ОШИБКА: $1"
}

warn() {
    REPORT_WARN+=("$1")
    log "ВНИМАНИЕ: $1"
}

die_early() {
    printf '%s\n' "$*" >&2
    exit 1
}

yes_no() {
    # $1 prompt, $2 default y|n
    local answer default="$2" hint
    if [[ "$default" == "y" ]]; then
        hint="[Y/n]"
    else
        hint="[y/N]"
    fi
    while true; do
        prompt "$1 $hint "
        IFS= read -r answer </dev/tty || true
        answer="${answer:-$default}"
        case "${answer,,}" in
            y|yes|д|да) return 0 ;;
            n|no|н|нет) return 1 ;;
            *) prompt_line "Введите y или n." ;;
        esac
    done
}

ask_required() {
    # $1 prompt, result in REPLY
    local value
    while true; do
        prompt "$1"
        IFS= read -r value </dev/tty || true
        if [[ -n "${value// }" ]]; then
            REPLY="$value"
            return 0
        fi
        prompt_line "Значение не может быть пустым."
    done
}

ask_secret() {
    # $1 prompt, $2 confirm prompt. Result in REPLY. Empty is rejected.
    local first second
    while true; do
        prompt "$1"
        IFS= read -rs first </dev/tty || true
        printf '\n' >/dev/tty
        if [[ -z "$first" ]]; then
            prompt_line "Пароль не может быть пустым."
            continue
        fi
        prompt "$2"
        IFS= read -rs second </dev/tty || true
        printf '\n' >/dev/tty
        if [[ "$first" != "$second" ]]; then
            prompt_line "Пароли не совпали, повторите."
            continue
        fi
        REPLY="$first"
        return 0
    done
}

version_ge() {
    # true if $1 >= $2 (GNU sort -V)
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

valid_platform_ver() {
    [[ "$1" =~ ^8\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

valid_upp_ver() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( "$1" >= 1 && "$1" <= 65535 ))
}

valid_host() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

cleanup() {
    unset VNC_PASSWORD ONEC_PASSWORD || true
    if [[ -n "$COOKIE" && -f "$COOKIE" ]]; then
        rm -f "$COOKIE"
    fi
}
trap cleanup EXIT

require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        die_early "Запустите скрипт от root: sudo bash $0"
    fi
}

ask_parameters() {
    prompt_line ""
    prompt_line "Предустановка ALT Linux и установка 1С:УПП"
    prompt_line "Сначала собираются параметры. Система не меняется до подтверждения."
    prompt_line ""

    ask_secret "Пароль VNC для администратора: " "Повторите пароль VNC: "
    VNC_PASSWORD="$REPLY"
    if ((${#VNC_PASSWORD} < 6)); then
        die_early "Пароль VNC короче 6 символов. Запустите скрипт ещё раз."
    fi

    while true; do
        prompt "Порт VNC [5900]: "
        IFS= read -r VNC_PORT </dev/tty || true
        VNC_PORT="${VNC_PORT:-5900}"
        valid_port "$VNC_PORT" && break
        prompt_line "Нужен порт от 1 до 65535."
    done

    while true; do
        prompt "NTP-сервер (chrony) [srv_dc1.gidra.oit]: "
        IFS= read -r NTP_SERVER </dev/tty || true
        NTP_SERVER="${NTP_SERVER:-srv_dc1.gidra.oit}"
        valid_host "$NTP_SERVER" && break
        prompt_line "Недопустимое имя сервера."
    done

    if yes_no "Обновить систему (dist-upgrade) и ядро (update-kernel)?" y; then
        DO_UPGRADE=yes
    else
        DO_UPGRADE=no
    fi

    if yes_no "Ставить OpenJDK 21 (платформе 1С обычно не нужен)?" n; then
        DO_JAVA=yes
    else
        DO_JAVA=no
    fi

    prompt_line ""
    prompt_line "Учётная запись portal.1c.ru / releases.1c.ru (ИТС, с доступом к УПП)."
    ask_required "Логин 1С: "
    ONEC_USER="$REPLY"
    ask_secret "Пароль 1С: " "Повторите пароль 1С: "
    ONEC_PASSWORD="$REPLY"

    while true; do
        prompt "Версия платформы 1С (например 8.3.27.1688): "
        IFS= read -r PLATFORM_VER </dev/tty || true
        valid_platform_ver "$PLATFORM_VER" && break
        prompt_line "Нужен полный номер вида 8.3.xx.xxxx."
    done

    prompt "Проект платформы на releases.1c.ru [$PLATFORM_NICK_DEFAULT]: "
    IFS= read -r PLATFORM_NICK </dev/tty || true
    PLATFORM_NICK="${PLATFORM_NICK:-$PLATFORM_NICK_DEFAULT}"

    while true; do
        prompt "Версия конфигурации 1С:УПП [1.3.288.3]: "
        IFS= read -r UPP_VER </dev/tty || true
        UPP_VER="${UPP_VER:-1.3.288.3}"
        valid_upp_ver "$UPP_VER" && break
        prompt_line "Нужен номер вида 1.3.xxx.x."
    done

    prompt "Проект УПП на releases.1c.ru [$UPP_NICK_DEFAULT]: "
    IFS= read -r UPP_NICK </dev/tty || true
    UPP_NICK="${UPP_NICK:-$UPP_NICK_DEFAULT}"

    prompt_line "Состав платформы:"
    prompt_line "  1) толстый и тонкий клиент"
    prompt_line "  2) клиент и сервер 1С"
    while true; do
        prompt "Выбор [2]: "
        IFS= read -r mode </dev/tty || true
        mode="${mode:-2}"
        case "$mode" in
            1)
                INSTALL_MODE="client"
                PLATFORM_COMPONENTS="client_full,client_thin,client_thin_fib,ru"
                ;;
            2)
                INSTALL_MODE="client+server"
                PLATFORM_COMPONENTS="client_full,client_thin,client_thin_fib,server,ws,server_admin,config_storage_server,ru"
                ;;
            *)
                prompt_line "Введите 1 или 2."
                continue
                ;;
        esac
        break
    done

    if yes_no "Дистрибутив УПП: полный шаблон (не обновление cfu)?" y; then
        UPP_KIND="full"
    else
        UPP_KIND="update"
    fi

    if yes_no "Создать файловую базу, если в дистрибутиве найдётся 1cv8.cf?" n; then
        DO_FILEBASE=yes
        prompt "Каталог файловой базы [/var/1c/bases/upp]: "
        IFS= read -r FILEBASE </dev/tty || true
        FILEBASE="${FILEBASE:-/var/1c/bases/upp}"
    else
        DO_FILEBASE=no
        FILEBASE=""
    fi

    prompt "Каталог для скачанных дистрибутивов [$DIST_DEFAULT]: "
    IFS= read -r DIST </dev/tty || true
    DIST="${DIST:-$DIST_DEFAULT}"
}

confirm_parameters() {
    local mode_text upp_text upgrade_text java_text base_text
    case "$INSTALL_MODE" in
        client) mode_text="клиент (толстый и тонкий)" ;;
        *) mode_text="клиент и сервер" ;;
    esac
    if [[ "$UPP_KIND" == "full" ]]; then
        upp_text="полный дистрибутив, шаблон в $TMPLTS"
    else
        upp_text="только обновление (cfu), в существующую базу не загружается"
    fi
    if [[ "$DO_UPGRADE" == "yes" ]]; then
        upgrade_text="да (dist-upgrade и update-kernel)"
    else
        upgrade_text="нет"
    fi
    if [[ "$DO_JAVA" == "yes" ]]; then
        java_text="да"
    else
        java_text="нет"
    fi
    if [[ "$DO_FILEBASE" == "yes" ]]; then
        base_text="да, $FILEBASE (только при наличии 1cv8.cf)"
    else
        base_text="нет"
    fi

    prompt_line ""
    prompt_line "================ ПРОВЕРЬТЕ ПАРАМЕТРЫ ================"
    prompt_line "VNC:            пароль задан, порт $VNC_PORT, экран :0"
    prompt_line "NTP:            $NTP_SERVER"
    prompt_line "Обновление ОС:  $upgrade_text"
    prompt_line "OpenJDK 21:     $java_text"
    prompt_line "Логин 1С:       $ONEC_USER"
    prompt_line "Пароль 1С:      задан"
    prompt_line "Платформа:      $PLATFORM_NICK $PLATFORM_VER"
    prompt_line "Состав:         $mode_text"
    prompt_line "УПП:            $UPP_NICK $UPP_VER"
    prompt_line "Дистрибутив:    $upp_text"
    prompt_line "Файловая база:  $base_text"
    prompt_line "Каталог дистр.: $DIST"
    prompt_line "Лог:            $LOG"
    prompt_line "===================================================="
    prompt_line "До подтверждения пакеты не ставятся и файлы не меняются."
    if ! yes_no "Начать работу с этими параметрами?" n; then
        prompt_line "Отменено. Изменений нет."
        exit 0
    fi
}

run_logged() {
    # $1 title, rest: command. Returns command exit code.
    local title="$1"
    shift
    log "---- $title"
    set +e
    "$@" >>"$LOG" 2>&1
    local rc=$?
    set -e
    if (( rc == 0 )); then
        ok "$title"
    else
        fail "$title (код $rc)"
    fi
    return "$rc"
}

configure_vnc() {
    log "---- Пароль и автозапуск VNC"
    if ! command -v x11vnc >/dev/null 2>&1; then
        fail "x11vnc не установлен, VNC не настроен"
        return 1
    fi
    if ! x11vnc -storepasswd "$VNC_PASSWORD" "$VNC_PASS_FILE" >>"$LOG" 2>&1; then
        fail "Не удалось записать пароль VNC"
        return 1
    fi
    chmod 600 "$VNC_PASS_FILE" || true
    unset VNC_PASSWORD || true
    ok "Пароль VNC записан в $VNC_PASS_FILE (режим 600)"

    install -d -m 755 /usr/local/sbin
    cat > "$VNC_SCRIPT" << EOF
#!/bin/bash
# Запускается LightDM как display-setup-script. Ненулевой код ломает вход в графику.
if [[ ! -x /usr/bin/x11vnc || ! -f $VNC_PASS_FILE ]]; then
    exit 0
fi
/usr/bin/x11vnc -display :0 -dontdisconnect -notruecolor -noxfixes -shared -forever \\
    -rfbport $VNC_PORT -bg -rfbauth $VNC_PASS_FILE -o /var/log/x11vnc.log \\
    >/dev/null 2>&1 || true
exit 0
EOF
    chmod 755 "$VNC_SCRIPT"

    if [[ -d /etc/lightdm || -f /etc/lightdm/lightdm.conf ]]; then
        install -d -m 755 /etc/lightdm/lightdm.conf.d
        cat > "$LIGHTDM_DROPIN" << EOF
[Seat:*]
display-setup-script=$VNC_SCRIPT
EOF
        ok "VNC: пароль в $VNC_PASS_FILE, автозапуск через $LIGHTDM_DROPIN"
    else
        warn "LightDM не найден. Скрипт $VNC_SCRIPT записан, но автозапуск не подключён"
    fi
    if systemctl is-active --quiet firewalld 2>/dev/null; then
        warn "firewalld активен, порт $VNC_PORT может быть закрыт"
    fi
    return 0
}

configure_chrony() {
    log "---- Синхронизация времени"
    local conf=/etc/chrony.conf unit=""
    if [[ ! -f "$conf" ]]; then
        install -d -m 755 /var/lib/chrony
        cat > "$conf" << EOF
driftfile /var/lib/chrony/drift
rtcsync
EOF
    fi
    local tmp
    tmp="$(mktemp)"
    awk -v begin="$CHRONY_BEGIN" -v end="$CHRONY_END" '
        $0 == begin { skip = 1; next }
        $0 == end { skip = 0; next }
        skip != 1 { print }
    ' "$conf" > "$tmp"
    cat >> "$tmp" << EOF
$CHRONY_BEGIN
server $NTP_SERVER iburst prefer
maxdistance 16.0
makestep 1.0 3
$CHRONY_END
EOF
    cat "$tmp" > "$conf"
    rm -f "$tmp"

    systemctl disable --now systemd-timesyncd >>"$LOG" 2>&1 || true
    if systemctl cat chronyd.service >/dev/null 2>&1; then
        unit=chronyd
    elif systemctl cat chrony.service >/dev/null 2>&1; then
        unit=chrony
    fi
    if [[ -n "$unit" ]]; then
        if systemctl enable --now "$unit" >>"$LOG" 2>&1; then
            ok "chrony: сервер $NTP_SERVER, служба $unit"
            return 0
        fi
        fail "Не удалось включить службу $unit"
        return 1
    fi
    warn "Служба chrony не найдена. Конфиг $conf записан, но демон не запущен"
    return 0
}

urldecode() {
    # Декодирует %XX. python3 не путает обратные слэши в пути 1С, в отличие от printf '%b'.
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1]), end="")' "$1"
        return 0
    fi
    local s="$1"
    s="${s//+/ }"
    s="${s//%5C/\\}"
    s="${s//%5c/\\}"
    s="${s//%2F//}"
    s="${s//%2f//}"
    s="${s//%20/ }"
    printf '%s' "$s"
}

onec_login() {
    log "---- Вход на releases.1c.ru"
    COOKIE="$(mktemp /tmp/onec-cookies.XXXXXX)"
    chmod 600 "$COOKIE"
    local src action execution
    src="$(curl -sS -L -c "$COOKIE" -b "$COOKIE" https://releases.1c.ru 2>>"$LOG" || true)"
    action="$(printf '%s' "$src" | grep -oP '(?<=form method="post" id="loginForm" action=")[^"]+(?=")' | head -n1 || true)"
    execution="$(printf '%s' "$src" | grep -oP '(?<=input type="hidden" name="execution" value=")[^"]+(?=")' | head -n1 || true)"
    if [[ -z "$action" || -z "$execution" ]]; then
        action="$(printf '%s' "$src" | grep -oP 'id="loginForm"[^>]*action="\K[^"]+' | head -n1 || true)"
        execution="$(printf '%s' "$src" | grep -oP 'name="execution"[^>]*value="\K[^"]+' | head -n1 || true)"
    fi
    if [[ -z "$action" || -z "$execution" ]]; then
        fail "Не удалось разобрать форму входа releases.1c.ru"
        return 1
    fi
    curl -sS -L -o /dev/null \
        -b "$COOKIE" -c "$COOKIE" \
        --data-urlencode "inviteCode=" \
        --data-urlencode "execution=$execution" \
        --data-urlencode "_eventId=submit" \
        --data-urlencode "username=$ONEC_USER" \
        --data-urlencode "password=$ONEC_PASSWORD" \
        "https://login.1c.ru${action}" >>"$LOG" 2>&1 || true
    unset ONEC_PASSWORD || true
    if ! grep -q "TGC" "$COOKIE"; then
        fail "Аутентификация на releases.1c.ru не удалась"
        return 1
    fi
    ok "Вход на releases.1c.ru ($ONEC_USER)"
    return 0
}

fetch_version_paths() {
    # $1 nick $2 version. Prints decoded path values, one per line.
    local nick="$1" ver="$2" html line encoded path
    html="$(curl -sS -L -b "$COOKIE" -c "$COOKIE" \
        --get \
        --data-urlencode "nick=$nick" \
        --data-urlencode "ver=$ver" \
        "https://releases.1c.ru/version_files" 2>>"$LOG" || true)"
    html="$(printf '%s' "$html" | sed "s/$(printf '\046amp;')/$(printf '\046')/g")"
    printf '%s' "$html" | grep -oE 'version_file\?[^"'\'' <>]+' | while IFS= read -r line; do
        encoded="$(printf '%s' "$line" | sed -n 's/.*[?&]path=\([^&]*\).*/\1/p')"
        [[ -z "$encoded" ]] && continue
        path="$(urldecode "$encoded")"
        printf '%s\n' "$path"
    done | awk '!seen[$0]++'
}

resolve_download_url() {
    # $1 nick $2 ver $3 path. Prints direct URL.
    local nick="$1" ver="$2" path="$3" page link
    page="$(curl -sS -L -b "$COOKIE" -c "$COOKIE" -G \
        --data-urlencode "nick=$nick" \
        --data-urlencode "ver=$ver" \
        --data-urlencode "path=$path" \
        "https://releases.1c.ru/version_file" 2>>"$LOG" || true)"
    link="$(printf '%s' "$page" | grep -oP '(?<=a href=")[^"]+(?=">Скачать дистрибутив<)' | head -n1 || true)"
    if [[ -z "$link" ]]; then
        link="$(printf '%s' "$page" | grep -oE 'https://dl[0-9]*\.1c\.ru/public/file/get/[^"'\'' <>]+' | head -n1 || true)"
    fi
    printf '%s' "$link"
}

download_file() {
    # $1 url $2 dest
    local url="$1" dest="$2"
    if [[ -z "$url" ]]; then
        return 1
    fi
    mkdir -p "$(dirname "$dest")"
    curl --fail --location --retry 2 --progress-bar \
        -b "$COOKIE" -c "$COOKIE" \
        -o "$dest" "$url" >/dev/tty
}

platform_pkg_kind() {
    # ALT и другие RPM-системы. С 8.3.27 в deb64_*.zip лежат .deb без setup.run.
    if [[ -f /etc/altlinux-release ]]; then
        printf 'rpm'
    elif [[ -f /etc/debian_version ]]; then
        printf 'deb'
    elif command -v rpm >/dev/null 2>&1; then
        printf 'rpm'
    else
        printf 'deb'
    fi
}

archive_base() {
    local lower="${1,,}"
    lower="${lower##*\\}"
    lower="${lower##*/}"
    printf '%s' "$lower"
}

is_platform_archive() {
    case "$(archive_base "$1")" in
        *.zip|*.tar.gz|*.tgz) ;;
        *) return 1 ;;
    esac
    case "$(archive_base "$1")" in
        *arm*|*e2k*|*macos*|*windows*|*demo*|*checksum*|*addin*|*collation*) return 1 ;;
    esac
    return 0
}

select_platform_paths() {
    # Печатает один или несколько путей: сервер, толстый клиент, тонкий клиент.
    local kind path base server="" client="" thin="" legacy=""
    kind="$(platform_pkg_kind)"
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        is_platform_archive "$path" || continue
        base="$(archive_base "$path")"
        if [[ "$kind" == "rpm" ]]; then
            case "$base" in
                rpm64_*.zip|rpm64_*.tar.gz|rpm64.zip|rpm64.tar.gz) server="$path" ;;
                client_*.rpm64.zip|client_*.rpm64.tar.gz|client.rpm64.zip|client.rpm64.tar.gz) client="$path" ;;
                thin.client_*.rpm64.zip|thin.client_*.rpm64.tar.gz|thin.client.rpm64.zip|thin.client.rpm64.tar.gz) thin="$path" ;;
                deb64_*.tar.gz|deb64.tar.gz) legacy="$path" ;;
            esac
        else
            case "$base" in
                deb64_*.zip|deb64_*.tar.gz|deb64.zip|deb64.tar.gz) server="$path" ;;
                client_*.deb64.zip|client_*.deb64.tar.gz|client.deb64.zip|client.deb64.tar.gz) client="$path" ;;
                thin.client_*.deb64.zip|thin.client_*.deb64.tar.gz|thin.client.deb64.zip|thin.client.deb64.tar.gz) thin="$path" ;;
            esac
        fi
    done
    if [[ -n "$server" || -n "$client" || -n "$thin" ]]; then
        if [[ "$INSTALL_MODE" != "client" && -n "$server" ]]; then
            printf '%s\n' "$server"
        fi
        [[ -n "$client" ]] && printf '%s\n' "$client"
        [[ -n "$thin" ]] && printf '%s\n' "$thin"
        # Клиенту тоже нужен common, он лежит в полном rpm64/deb64.
        if [[ "$INSTALL_MODE" == "client" && -n "$server" ]]; then
            printf '%s\n' "$server"
        fi
        return 0
    fi
    [[ -n "$legacy" ]] && printf '%s\n' "$legacy"
}

fallback_platform_paths() {
    local ver_u="${PLATFORM_VER//./_}" kind
    kind="$(platform_pkg_kind)"
    if [[ "$kind" == "rpm" ]]; then
        printf '%s\n' \
            "Platform\\${ver_u}\\rpm64_${ver_u}.zip" \
            "Platform\\${ver_u}\\client_${ver_u}.rpm64.zip" \
            "Platform\\${ver_u}\\thin.client_${ver_u}.rpm64.zip" \
            "Platform\\${ver_u}\\deb64_${ver_u}.tar.gz" \
            "Platform\\${ver_u}\\deb64.tar.gz"
    else
        printf '%s\n' \
            "Platform\\${ver_u}\\deb64_${ver_u}.zip" \
            "Platform\\${ver_u}\\client_${ver_u}.deb64.zip" \
            "Platform\\${ver_u}\\thin.client_${ver_u}.deb64.zip" \
            "Platform\\${ver_u}\\deb64_${ver_u}.tar.gz" \
            "Platform\\${ver_u}\\deb64.tar.gz"
    fi
}

pick_upp_path() {
    local path lower full="" update="" other=""
    while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        lower="${path,,}"
        case "$lower" in
            *.zip|*.rar|*.7z|*.tar|*.tar.gz|*.tgz) ;;
            *) continue ;;
        esac
        if [[ "$lower" == *updsetup* || "$lower" == *update* || "$lower" == *_upd* ]]; then
            [[ -z "$update" ]] && update="$path"
        elif [[ "$lower" == *setup1c* || "$lower" == *setup* ]]; then
            [[ -z "$full" ]] && full="$path"
        elif [[ -z "$other" ]]; then
            other="$path"
        fi
    done
    if [[ "$UPP_KIND" == "update" ]]; then
        printf '%s' "${update:-${full:-$other}}"
    else
        # Свежие релизы УПП часто публикуют только updsetup, без полного setup1c.
        printf '%s' "${full:-${update:-$other}}"
    fi
}

archive_extract() {
    # $1 archive $2 dest dir
    local archive="$1" dest="$2"
    mkdir -p "$dest"
    case "${archive,,}" in
        *.tar.gz|*.tgz)
            tar -xzf "$archive" -C "$dest"
            ;;
        *.tar)
            tar -xf "$archive" -C "$dest"
            ;;
        *.zip)
            unzip -q -o "$archive" -d "$dest"
            ;;
        *.rar|*.7z)
            if command -v 7z >/dev/null 2>&1; then
                7z x -y "-o$dest" "$archive" >/dev/null
            elif command -v 7za >/dev/null 2>&1; then
                7za x -y "-o$dest" "$archive" >/dev/null
            else
                return 1
            fi
            ;;
        *)
            return 1
            ;;
    esac
}

install_platform_run() {
    local root="$1" run help args=() rc
    run="$(find "$root" -type f -name 'setup-full-*.run' | head -n1 || true)"
    if [[ -z "$run" ]]; then
        run="$(find "$root" -type f -name 'setup*.run' | head -n1 || true)"
    fi
    if [[ -z "$run" ]]; then
        return 1
    fi
    chmod +x "$run"
    help="$("$run" --help 2>&1 || true)"
    args=(--mode unattended)
    if grep -q -- '--enable-components' <<< "$help"; then
        args+=(--enable-components "$PLATFORM_COMPONENTS")
    else
        warn "Инсталлятор не сообщил --enable-components, ставлю набор по умолчанию"
    fi
    if grep -q -- '--installer-language' <<< "$help"; then
        args+=(--installer-language ru)
    fi
    log "Запуск: $run ${args[*]}"
    set +e
    "$run" "${args[@]}" >>"$LOG" 2>&1
    rc=$?
    set -e
    if (( rc != 0 )); then
        warn "Установка с --enable-components завершилась с кодом $rc, повтор с набором по умолчанию"
        set +e
        "$run" --mode unattended >>"$LOG" 2>&1
        rc=$?
        set -e
    fi
    if (( rc != 0 )); then
        fail "Инсталлятор платформы завершился с кодом $rc"
        return 1
    fi
    if [[ ! -x "/opt/1cv8/x86_64/${PLATFORM_VER}/1cv8" && ! -d /opt/1cv8/x86_64 ]]; then
        warn "Платформа отработала без ошибки, но /opt/1cv8/x86_64/$PLATFORM_VER не найден"
    fi
    ok "Платформа $PLATFORM_VER установлена ($INSTALL_MODE)"
    if [[ "$INSTALL_MODE" == "client+server" ]]; then
        if systemctl list-unit-files 'srv1cv8*.service' >/dev/null 2>&1; then
            local unit
            unit="$(systemctl list-unit-files 'srv1cv8*.service' --no-legend 2>/dev/null | awk '{print $1}' | head -n1 || true)"
            if [[ -n "$unit" ]]; then
                systemctl enable --now "$unit" >>"$LOG" 2>&1 || warn "Не удалось включить $unit"
            fi
        fi
    fi
    return 0
}

rpm_rank() {
    local b="${1,,}"
    if [[ "$b" == *common-nls* || "$b" == *common_nls* ]]; then
        echo 11
    elif [[ "$b" == *common* ]]; then
        echo 10
    elif [[ "$b" == *server-nls* || "$b" == *server_nls* ]]; then
        echo 21
    elif [[ "$b" == *server* ]]; then
        echo 20
    elif [[ "$b" == *ws-nls* || "$b" == *ws_nls* ]]; then
        echo 31
    elif [[ "$b" == *ws* ]]; then
        echo 30
    elif [[ "$b" == *thin*nls* ]]; then
        echo 41
    elif [[ "$b" == *thin* ]]; then
        echo 40
    elif [[ "$b" == *client-nls* || "$b" == *client_nls* ]]; then
        echo 51
    elif [[ "$b" == *client* ]]; then
        echo 50
    elif [[ "$b" == *crs* ]]; then
        echo 60
    else
        echo 90
    fi
}

want_platform_rpm() {
    # Толстый клиент 8.3.27 зависит от пакета server, даже если служба сервера не нужна.
    # ws и хранилище конфигурации ставятся только в режиме «клиент и сервер».
    local b="${1,,}"
    if [[ "$INSTALL_MODE" == "client" ]]; then
        [[ "$b" == *ws* || "$b" == *crs* ]] && return 1
    fi
    return 0
}

install_platform_rpms() {
    local root="$1" rpm rank rc
    local -a files=() chosen=() ordered=()
    while IFS= read -r rpm; do
        [[ -n "$rpm" ]] && files+=("$rpm")
    done < <(find "$root" -type f -name '*.rpm')
    if ((${#files[@]} == 0)); then
        return 1
    fi
    for rpm in "${files[@]}"; do
        want_platform_rpm "$rpm" || continue
        chosen+=("$rpm")
    done
    if ((${#chosen[@]} == 0)); then
        fail "В архивах нет подходящих RPM платформы"
        return 1
    fi
    while IFS= read -r rpm; do
        [[ -n "$rpm" ]] && ordered+=("$rpm")
    done < <(
        for rpm in "${chosen[@]}"; do
            printf '%s\t%s\n' "$(rpm_rank "$rpm")" "$rpm"
        done | sort -n | cut -f2-
    )
    log "Установка RPM ($(printf '%s\n' "${ordered[@]}" | wc -l) шт.)"
    printf '  %s\n' "${ordered[@]}" >>"$LOG"
    if [[ "$INSTALL_MODE" == "client" ]]; then
        warn "Пакет толстого клиента требует 1c-enterprise-server, поэтому пакет сервера ставится тоже. Служба сервера не включается"
    fi
    # --replacefiles: толстый и тонкий клиент кладут одни и те же иконки.
    # --nodeps: библиотеки вроде libicu.so.46 лежат внутри /opt/1cv8, а не в системе.
    set +e
    rpm -Uvh --replacefiles "${ordered[@]}" >>"$LOG" 2>&1
    rc=$?
    set -e
    if (( rc != 0 )); then
        warn "rpm --replacefiles завершился с кодом $rc, повтор с --nodeps"
        set +e
        rpm -Uvh --replacefiles --nodeps "${ordered[@]}" >>"$LOG" 2>&1
        rc=$?
        set -e
    fi
    if (( rc != 0 )); then
        fail "Не удалось установить RPM платформы (код $rc)"
        return 1
    fi
    if [[ ! -d /opt/1cv8/x86_64 ]]; then
        warn "RPM установлены, но каталог /opt/1cv8/x86_64 не появился"
    fi
    ok "Платформа $PLATFORM_VER установлена из RPM ($INSTALL_MODE)"
    local unit
    unit="$(systemctl list-unit-files 'srv1cv8*.service' --no-legend 2>/dev/null | awk '{print $1}' | head -n1 || true)"
    if [[ "$INSTALL_MODE" == "client+server" ]]; then
        if [[ -n "$unit" ]]; then
            systemctl enable --now "$unit" >>"$LOG" 2>&1 || warn "Не удалось включить $unit"
        fi
    elif [[ -n "$unit" ]]; then
        systemctl disable --now "$unit" >>"$LOG" 2>&1 || true
    fi
    return 0
}

install_platform() {
    log "---- Платформа $PLATFORM_VER ($(platform_pkg_kind))"
    local paths path url dest extract candidates=() seen="|" c downloaded=0
    paths="$(fetch_version_paths "$PLATFORM_NICK" "$PLATFORM_VER" || true)"
    while IFS= read -r path; do
        [[ -n "$path" ]] && candidates+=("$path")
    done < <(printf '%s\n' "$paths" | select_platform_paths)
    if ((${#candidates[@]} == 0)); then
        while IFS= read -r path; do
            [[ -n "$path" ]] && candidates+=("$path")
        done < <(fallback_platform_paths)
        warn "Список файлов версии не разобран, пробую стандартные имена RPM/DEB"
    fi

    extract="$DIST/platform-${PLATFORM_VER}"
    rm -rf "$extract"
    mkdir -p "$extract"
    for c in "${candidates[@]}"; do
        [[ "$seen" == *"|$c|"* ]] && continue
        seen+="$c|"
        url="$(resolve_download_url "$PLATFORM_NICK" "$PLATFORM_VER" "$c")"
        if [[ -z "$url" ]]; then
            log "Нет ссылки на $c"
            continue
        fi
        log "Архив платформы: $c"
        dest="$DIST/platform-$(basename "${c//\\//}")"
        if [[ -s "$dest" ]]; then
            log "Уже скачан: $dest"
        elif ! download_file "$url" "$dest"; then
            fail "Не удалось скачать $dest"
            continue
        else
            ok "Скачан архив платформы: $dest"
        fi
        if archive_extract "$dest" "$extract" >>"$LOG" 2>&1; then
            downloaded=1
        else
            fail "Не удалось распаковать $dest"
        fi
    done
    if (( downloaded == 0 )); then
        fail "Нет скачанных архивов платформы $PLATFORM_VER (проверьте версию и подписку ИТС)"
        printf '%s\n' "$paths" >>"$LOG"
        return 1
    fi
    if ! find "$extract" -type f -name 'setup*.run' | grep -q .; then
        local inner
        while IFS= read -r inner; do
            archive_extract "$inner" "$extract" >>"$LOG" 2>&1 || true
        done < <(find "$extract" -type f \( -name '*.tar.gz' -o -name '*.tgz' -o -name '*.zip' \))
    fi
    if find "$extract" -type f -name 'setup*.run' | grep -q .; then
        install_platform_run "$extract"
        return $?
    fi
    if find "$extract" -type f -name '*.rpm' | grep -q .; then
        install_platform_rpms "$extract"
        return $?
    fi
    if find "$extract" -type f -name '*.deb' | grep -q .; then
        if [[ "$(platform_pkg_kind)" == "rpm" ]]; then
            fail "Скачаны только deb-пакеты. На ALT нужен архив rpm64, эти deb не ставятся"
            find "$extract" -type f -name '*.deb' -printf '  %f\n' >>"$LOG"
            return 1
        fi
        if command -v dpkg >/dev/null 2>&1; then
            if dpkg -i "$extract"/*.deb >>"$LOG" 2>&1; then
                ok "Платформа $PLATFORM_VER установлена из deb"
                return 0
            fi
        fi
    fi
    fail "В архиве платформы нет ни setup.run, ни rpm"
    find "$extract" -maxdepth 2 -type f -printf '  %f\n' >>"$LOG"
    return 1
}

ensure_alt_pkg() {
    # apt 0.5 на p10 иногда молча пропускает 1c-preinstall* (в транзакции 0 пакетов).
    local pkg="$1" fn url base
    if rpm -q "$pkg" >/dev/null 2>&1; then
        ok "$pkg уже установлен"
        return 0
    fi
    apt-get install -y "$pkg" >>"$LOG" 2>&1 || true
    if rpm -q "$pkg" >/dev/null 2>&1; then
        ok "$pkg установлен"
        return 0
    fi
    fn="$(apt-cache show "$pkg" 2>/dev/null | awk '/^Filename:/{print $2; exit}')"
    if [[ -z "$fn" ]]; then
        fail "Пакет $pkg не найден в репозитории ALT"
        return 1
    fi
    local dep token
    dep="$(apt-cache show "$pkg" 2>/dev/null | awk -F': ' '/^Depends:/{print $2; exit}')"
    if [[ -n "$dep" ]]; then
        local deps=()
        for token in ${dep//,/}; do
            case "$token" in
                rpmlib*|/*|*\(*|*=*) continue ;;
            esac
            deps+=("$token")
        done
        if ((${#deps[@]})); then
            apt-get install -y "${deps[@]}" >>"$LOG" 2>&1 || true
        fi
    fi
    base="http://ftp.altlinux.org/pub/distributions/ALTLinux/p10/branch"
    for url in \
        "$base/noarch/RPMS.classic/$fn" \
        "$base/x86_64/RPMS.classic/$fn" \
        "$base/x86_64-i586/RPMS.classic/$fn"
    do
        if curl --fail --location --retry 2 --silent --show-error -o "/tmp/$fn" "$url" >>"$LOG" 2>&1; then
            if rpm -Uvh "/tmp/$fn" >>"$LOG" 2>&1; then
                ok "$pkg установлен из RPM ($fn)"
                return 0
            fi
        fi
    done
    fail "Не удалось установить $pkg"
    return 1
}

register_templates_dir() {
    local conf dir
    install -d -m 755 "$TMPLTS"
    chmod a+rX "$TMPLTS" || true
    shopt -s nullglob
    for dir in /opt/1cv8/x86_64/*/conf /opt/1cv8/conf; do
        [[ -d "$dir" ]] || continue
        conf="$dir/conf.cfg"
        touch "$conf"
        if ! grep -q '^ConfigurationTemplatesLocation=' "$conf"; then
            printf '\nConfigurationTemplatesLocation=%s\n' "$TMPLTS" >> "$conf"
        fi
    done
    shopt -u nullglob
}

install_upp_templates() {
    log "---- Конфигурация УПП $UPP_VER"
    local paths path url base dest extract parent target found=0 cf=""
    paths="$(fetch_version_paths "$UPP_NICK" "$UPP_VER" || true)"
    if [[ -z "$paths" ]]; then
        fail "Страница версии $UPP_NICK $UPP_VER пустая или недоступна (нужна подписка 1С:КП УПП)"
        return 1
    fi
    path="$(printf '%s\n' "$paths" | pick_upp_path)"
    if [[ -z "$path" ]]; then
        fail "На странице $UPP_VER нет подходящего архива"
        printf '%s\n' "$paths" >>"$LOG"
        return 1
    fi
    log "Архив УПП: $path"
    case "${path,,}" in
        *updsetup*|*update*|*_upd*)
            if [[ "$UPP_KIND" == "full" ]]; then
                warn "Полного дистрибутива УПП $UPP_VER на releases.1c.ru нет, скачивается обновление. Новую базу из cfu создать нельзя"
            fi
            ;;
    esac
    url="$(resolve_download_url "$UPP_NICK" "$UPP_VER" "$path")"
    if [[ -z "$url" ]]; then
        fail "Нет ссылки на дистрибутив УПП $UPP_VER"
        printf '%s\n' "$paths" >>"$LOG"
        return 1
    fi
    base="$(basename "${path//\\//}")"
    dest="$DIST/upp-$base"
    if [[ -s "$dest" ]]; then
        log "Уже скачан: $dest"
    elif ! download_file "$url" "$dest"; then
        fail "Не удалось скачать УПП в $dest"
        return 1
    else
        ok "Скачан дистрибутив УПП: $dest"
    fi
    extract="$DIST/upp-${UPP_VER}"
    rm -rf "$extract"
    if ! archive_extract "$dest" "$extract" >>"$LOG" 2>&1; then
        fail "Не удалось распаковать $dest (для rar/7z нужен пакет p7zip)"
        return 1
    fi

    if [[ "$UPP_KIND" == "update" ]] && ! find "$extract" -type f -iname '1cv8.efd' | grep -q .; then
        ok "Обновление УПП распаковано в $extract (в базу не загружалось)"
        warn "Файла шаблона 1cv8.efd нет, только обновление. В существующую базу этот скрипт его не загружает"
        return 0
    fi
    if [[ "$UPP_KIND" == "update" ]]; then
        warn "Архив назван обновлением, но внутри есть шаблон 1cv8.efd — регистрирую его"
    fi

    local run
    run="$(find "$extract" -type f -name '*.run' | head -n1 || true)"
    if [[ -n "$run" ]]; then
        chmod +x "$run"
        if "$run" --mode unattended >>"$LOG" 2>&1; then
            ok "Шаблон УПП установлен инсталлятором $run"
            register_templates_dir
            return 0
        fi
        warn "Инсталлятор шаблона завершился с ошибкой, копирую файлы шаблона вручную"
    fi

    register_templates_dir
    while IFS= read -r efd; do
        parent="$(dirname "$efd")"
        target="$TMPLTS/1c/Enterprise/${UPP_VER}"
        mkdir -p "$target"
        cp -a "$parent"/. "$target"/
        found=1
    done < <(find "$extract" -type f -iname '1cv8.efd')

    if (( found == 0 )); then
        fail "В дистрибутиве УПП нет 1cv8.efd и linux-инсталлятора. Содержимое: $extract"
        return 1
    fi
    chmod -R a+rX "$TMPLTS" || true
    ok "Шаблон УПП скопирован в $TMPLTS/1c/Enterprise/${UPP_VER}"

    cf="$(find "$extract" "$TMPLTS/1c/Enterprise/${UPP_VER}" -type f -iname '1cv8.cf' 2>/dev/null | head -n1 || true)"
    if [[ "$DO_FILEBASE" == "yes" ]]; then
        if [[ -z "$cf" ]]; then
            warn "Файловая база не создана: в дистрибутиве нет 1cv8.cf, только шаблон 1cv8.efd. Базу нужно создать из шаблона в окне запуска 1С"
        elif [[ -e "$FILEBASE/1Cv8.1CD" ]]; then
            warn "Файловая база уже есть: $FILEBASE (не перезаписываю)"
        else
            create_filebase "$cf"
        fi
    fi
    return 0
}

create_filebase() {
    local cf="$1" bin="/opt/1cv8/x86_64/${PLATFORM_VER}/1cv8"
    if [[ ! -x "$bin" ]]; then
        bin="$(find /opt/1cv8/x86_64 -type f -name 1cv8 -perm -111 2>/dev/null | sort -V | tail -n1 || true)"
    fi
    if [[ -z "$bin" || ! -x "$bin" ]]; then
        fail "Не найден бинарник 1cv8 для создания файловой базы"
        return 1
    fi
    mkdir -p "$(dirname "$FILEBASE")"
    log "CREATEINFOBASE File=$FILEBASE"
    if ! "$bin" CREATEINFOBASE "File=$FILEBASE" >>"$LOG" 2>&1; then
        fail "CREATEINFOBASE не выполнен"
        return 1
    fi
    log "Загрузка конфигурации $cf"
    if ! "$bin" DESIGNER /F "$FILEBASE" /DisableStartupDialogs /DisableStartupMessages \
        /LoadCfg "$cf" /UpdateDBCfg >>"$LOG" 2>&1; then
        fail "Не удалось загрузить 1cv8.cf в $FILEBASE"
        return 1
    fi
    ok "Файловая база УПП: $FILEBASE"
}

user_desktop_dir() {
    # $1 — домашний каталог. Печатает путь рабочего стола.
    local home="$1" conf="$1/.config/user-dirs.dirs" line dir
    if [[ -f "$conf" ]]; then
        line="$(grep -E '^XDG_DESKTOP_DIR=' "$conf" | head -n1 || true)"
        dir="${line#XDG_DESKTOP_DIR=}"
        dir="${dir%\"}"
        dir="${dir#\"}"
        dir="${dir//\$HOME/$home}"
        if [[ -n "$dir" ]]; then
            printf '%s' "$dir"
            return 0
        fi
    fi
    if [[ -d "$home/Desktop" && ! -d "$home/Рабочий стол" ]]; then
        printf '%s' "$home/Desktop"
    else
        printf '%s' "$home/Рабочий стол"
    fi
}

install_desktop_shortcuts() {
    # Ярлыки 1С на столе каждого пользователя и в /etc/skel для новых учётных записей.
    log "---- Ярлыки 1С на рабочих столах"
    shopt -s nullglob
    local -a sources=()
    local f
    [[ -f /usr/share/applications/1cestart.desktop ]] && sources+=("/usr/share/applications/1cestart.desktop")
    for f in /usr/share/applications/1cv8-*.desktop; do
        sources+=("$f")
    done
    for f in /usr/share/applications/1cv8c-*.desktop; do
        sources+=("$f")
    done
    shopt -u nullglob
    if ((${#sources[@]} == 0)); then
        warn "Файлы запуска 1С в меню не найдены, ярлыки на столе не созданы"
        return 0
    fi

    local user uid home shell dest owner n=0
    local -a homes=()
    while IFS=: read -r user _ uid _ _ home shell; do
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        (( uid == 0 || uid >= 500 )) || continue
        case "$shell" in
            */nologin|*/false) continue ;;
        esac
        [[ -d "$home" && "$home" != "/" ]] || continue
        homes+=("$home")
    done < /etc/passwd

    for home in /etc/skel "${homes[@]}"; do
        if [[ "$home" == /etc/skel ]]; then
            dest="/etc/skel/Рабочий стол"
            owner=""
        else
            dest="$(user_desktop_dir "$home")"
            owner="$(stat -c '%U:%G' "$home" 2>/dev/null || true)"
        fi
        install -d -m 755 "$dest"
        for f in "${sources[@]}"; do
            cp -a "$f" "$dest/$(basename "$f")"
            chmod 755 "$dest/$(basename "$f")"
            if [[ -n "$owner" ]]; then
                chown "$owner" "$dest/$(basename "$f")" || true
            fi
        done
        if [[ -n "$owner" ]]; then
            chown "$owner" "$dest" || true
        fi
        n=$((n + 1))
        log "Ярлыки 1С: $dest"
    done
    ok "Ярлыки 1С (Предприятие, толстый и тонкий клиент) на рабочих столах: $n каталогов, включая новых пользователей"
}

print_report() {
    prompt_line ""
    prompt_line "==================== ОТЧЁТ ===================="
    log "==================== ОТЧЁТ ===================="
    if ((${#REPORT_OK[@]})); then
        prompt_line "Сделано:"
        log "Сделано:"
        local item
        for item in "${REPORT_OK[@]}"; do
            prompt_line "  + $item"
            log "  + $item"
        done
    else
        prompt_line "Сделано: ничего."
        log "Сделано: ничего."
    fi
    if ((${#REPORT_WARN[@]})); then
        prompt_line "Предупреждения:"
        log "Предупреждения:"
        local item
        for item in "${REPORT_WARN[@]}"; do
            prompt_line "  ! $item"
            log "  ! $item"
        done
    fi
    if ((${#REPORT_FAIL[@]})); then
        prompt_line "Ошибки:"
        log "Ошибки:"
        local item
        for item in "${REPORT_FAIL[@]}"; do
            prompt_line "  - $item"
            log "  - $item"
        done
    else
        prompt_line "Ошибки: нет."
        log "Ошибки: нет."
    fi
    prompt_line "Полный лог: $LOG"
    log "Полный лог: $LOG"
    prompt_line "==============================================="
}

confirm_reboot() {
    prompt_line ""
    if ((${#REPORT_FAIL[@]})); then
        prompt_line "Были ошибки. Перезагрузка не обязательна и не исправит сбой скачивания 1С."
        if ! yes_no "Всё равно перезагрузить компьютер?" n; then
            prompt_line "Перезагрузка отменена."
            return 0
        fi
    else
        if ! yes_no "Перезагрузить компьютер сейчас?" y; then
            prompt_line "Перезагрузка отменена. Изменения уже применены."
            return 0
        fi
    fi
    log "Перезагрузка подтверждена."
    sync
    shutdown -r now
}

main() {
    require_root
    touch "$LOG"
    chmod 600 "$LOG" || true
    log "===== $(date '+%F %T') preinstall-upp.sh ====="

    ask_parameters
    confirm_parameters

    log "Старт работы."
    mkdir -p "$DIST"

    if ! run_logged "apt-get update" apt-get update -y; then
        warn "Список пакетов не обновлён, установка продолжится"
    fi

    if [[ "$DO_UPGRADE" == "yes" ]]; then
        log "Обновление системы может занять несколько минут."
        run_logged "apt-get dist-upgrade" apt-get dist-upgrade -y || true
        if command -v update-kernel >/dev/null 2>&1; then
            run_logged "update-kernel" update-kernel || true
        else
            fail "Команда update-kernel не найдена"
        fi
    fi

    if run_logged "Программы скачивания" \
        apt-get install -y curl ca-certificates tar gzip unzip; then
        :
    else
        warn "curl/tar/unzip не установились"
    fi
    ensure_alt_pkg 1c-preinstall || true
    ensure_alt_pkg 1c-preinstall-full || true
    run_logged "VNC и chrony" apt-get install -y x11vnc chrony || true
    if apt-get install -y system-config-printer htop nano \
        barcode GraphicsMagick GraphicsMagick-ImageMagick-compat >>"$LOG" 2>&1; then
        ok "Пакеты рабочего места: принтеры, штрихкоды, GraphicsMagick, htop, nano"
    else
        warn "Не все вспомогательные пакеты (barcode, GraphicsMagick, system-config-printer) установились"
    fi
    if apt-get install -y p7zip >>"$LOG" 2>&1; then
        ok "p7zip"
    else
        warn "p7zip не установлен, архивы rar/7z распаковать не получится"
    fi

    if [[ "$DO_JAVA" == "yes" ]]; then
        run_logged "OpenJDK 21" apt-get install -y java-21-openjdk || true
    fi

    configure_vnc || true
    configure_chrony || true

    if onec_login; then
        install_platform || true
        install_upp_templates || true
    else
        fail "Скачивание платформы и УПП пропущено: нет входа на releases.1c.ru"
    fi

    install_desktop_shortcuts || true

    print_report
    confirm_reboot
}

set -e
main "$@"
