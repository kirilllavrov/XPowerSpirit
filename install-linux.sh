#!/bin/bash
# XPowerSpirit — Xray TProxy Client for Linux (Ubuntu/Debian/Fedora)
#
# Установка прозрачного прокси-клиента Xray для Linux-десктоп/сервер.
# ВАЖНО: проксируется трафик ТОЛЬКО этой машины (OUTPUT-цепочка nftables).
# Проксирование LAN (режим шлюза, PREROUTING + forward) — это отдельный проект
# XPowerSpirit-Linux-Gateway; см. README, раздел «Клиент и шлюз».
#
# Поддерживает: Ubuntu 20.04+, Debian 11+, Fedora 38+
#
# Использование:
#   sudo ./install-linux.sh --sub=https://your-subscription-url [опции]
#
# Опции:
#   --sub=URL              URL подписки (обязателен)
#   --ua=USER_AGENT        User-Agent для запроса подписки (по умолчанию: XPower/1.1)
#   --remarks=FILTER       Фильтр по remarks (для JSON-подписок)
#   --no-dns               Не настраивать DNS
#   --dry-run              Показать что будет сделано, без реальных изменений
#   --uninstall            Удалить XPowerSpirit

set -euo pipefail

# ============================================
#   КОНФИГУРАЦИЯ
# ============================================

SCRIPT_VERSION="1.0.1"
REPO="https://raw.githubusercontent.com/kirilllavrov/XPowerSpirit/main"

# Пути установки
INSTALL_DIR="/opt/xpower"
CONFIG_DIR="/etc/xpower"
USER_CONFIG_DIR="${HOME}/.xpower"
STATE_DIR="${CONFIG_DIR}/state"
LOG_DIR="/var/log/xpower"
CACHE_DIR="/var/cache/xpower"

# Файлы
SETTINGS_JSON="${CONFIG_DIR}/settings.json"
CONFIG_JSON="${CONFIG_DIR}/config.json"
GENERATOR="${INSTALL_DIR}/xray-generate-config.py"
PARSER="${INSTALL_DIR}/xray-sub-parser.py"
UPDATER="${INSTALL_DIR}/update-xray-linux.sh"
NFT_UPDATER="${INSTALL_DIR}/update-nft-linux.sh"
CLI_TOOL="/usr/local/bin/xpower-client"

# Каталог, из которого запущен установщик: если рядом есть копии файлов —
# берём их, иначе качаем из REPO (работает и при `curl | bash`)
SCRIPT_DIR="$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")"

# Переменные (из CLI или дефолты)
SUB_URL=""
SUB_USER_AGENT="XPower/1.1"
REMARKS_FILTER=""
SETUP_DNS=true
DRY_RUN=false
UNINSTALL=false
# Ставится remove_path(), если что-то не удалось убрать при --uninstall
REMOVE_FAILED=0

# DNS: заполняется в detect_dns_mode() — resolved | dnsmasq | resolvconf | none
# DNS_LOCAL_PORT — порт inбаунда Xray "dns-local" (он же попадает в config.json)
DNS_MODE=""
DNS_LOCAL_PORT=5353

# Цвета
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# ============================================
#   ХЕЛПЕРЫ
# ============================================

log_info()  { echo -e "${GREEN}[+]${NC} $1"; }
log_warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
log_error() { echo -e "${RED}[X]${NC} $1"; }
log_step()  { echo -e "\n${BLUE}==>${NC} $1"; }
log_dry()   { echo -e "${BLUE}[DRY-RUN]${NC} $1"; }

die() {
    log_error "$1"
    exit 1
}

run_cmd() {
    if $DRY_RUN; then
        log_dry "$*"
        return 0
    fi
    "$@"
}

# Удаление пути с игнорированием ошибок.
# Busy mount point (§/opt/xpower в контейнере), immutable-файл или отсутствие
# прав не должны обрывать uninstall — иначе система останется наполовину
# удалённой (сервисы включены, файлы на месте).
remove_path() {
    local path="$1"
    local flag="${2:--rf}"

    if $DRY_RUN; then
        log_dry "rm $flag $path"
        return 0
    fi
    [ -e "$path" ] || return 0
    if ! rm "$flag" "$path" 2>/dev/null; then
        log_warn "Не удалось удалить: $path"
        REMOVE_FAILED=1
    fi
}

detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS_ID="${ID}"
        OS_NAME="${PRETTY_NAME:-$NAME}"
        OS_VERSION="${VERSION_ID:-unknown}"
    elif [ -f /etc/debian_version ]; then
        OS_ID="debian"
        OS_NAME="Debian $(cat /etc/debian_version)"
        OS_VERSION="$(cat /etc/debian_version)"
    elif [ -f /etc/fedora-release ]; then
        OS_ID="fedora"
        OS_NAME="$(cat /etc/fedora-release)"
        OS_VERSION="unknown"
    else
        OS_ID="unknown"
        OS_NAME="Unknown Linux"
        OS_VERSION="unknown"
    fi

    case "$OS_ID" in
        ubuntu|debian|fedora|rhel|centos|rocky|almalinux)
            log_info "Определена ОС: ${OS_NAME}"
            ;;
        *)
            log_warn "Неподдерживаемая ОС: ${OS_NAME} (продолжаем на свой риск)"
            ;;
    esac
}

# Установка пакетов
install_packages() {
    log_step "Установка зависимостей..."

    # Базовый набор
    # e2fsprogs — это chattr, которым установщик защищает /etc/resolv.conf от
    # перезаписи NetworkManager (в минимальных образах его может не быть)
    local pkgs="curl jq python3 unzip nftables e2fsprogs"

    # ss нужен, чтобы выбрать свободный порт для инбаунда dns-local: без него
    # порт 5353 (его держит mDNS/avahi) считался бы свободным и Xray падал бы
    # при старте с "bind: address already in use".
    # Имя пакета различается: Debian/Ubuntu — iproute2, Fedora/RHEL — iproute.
    local iproute_pkg="iproute2"
    case "$OS_ID" in
        fedora|rhel|centos|rocky|almalinux) iproute_pkg="iproute" ;;
    esac

    # Установка не должна ронять всю установку из-за одного недоступного
    # пакета (например, iproute2 отсутствует в репозитории) — ниже проверяем
    # наличие критичных команд отдельно.
    local failed=0
    case "$OS_ID" in
        ubuntu|debian)
            run_cmd apt-get update -qq || true
            run_cmd apt-get install -y -qq $pkgs "$iproute_pkg" || failed=1
            ;;
        fedora)
            run_cmd dnf install -y $pkgs "$iproute_pkg" || failed=1
            ;;
        rhel|centos|rocky|almalinux)
            if command -v dnf &>/dev/null; then
                run_cmd dnf install -y $pkgs "$iproute_pkg" || failed=1
            else
                run_cmd yum install -y $pkgs "$iproute_pkg" || failed=1
            fi
            ;;
        *)
            log_warn "Неизвестный пакетный менеджер. Установите вручную: $pkgs $iproute_pkg"
            ;;
    esac
    if [ "$failed" -eq 1 ]; then
        log_warn "Часть пакетов установить не удалось — продолжаю установку"
    fi

    if ! $DRY_RUN; then
        for cmd in curl jq python3 nft; do
            command -v "$cmd" >/dev/null 2>&1 || die "Не найдена команда '$cmd' — установите её вручную и запустите установку снова"
        done
        command -v ss >/dev/null 2>&1 || \
            log_warn "Команда ss недоступна (пакет ${iproute_pkg}) — свободный порт dns-local определю через python3"
    fi

    log_info "Зависимости установлены"
}

# Загрузка файла
download_file() {
    local url="$1"
    local dst="$2"
    local max_retries=3
    local retry=1

    if $DRY_RUN; then
        log_dry "curl → $dst"
        return 0
    fi

    while [ $retry -le $max_retries ]; do
        if curl -sSL --max-time 30 -o "$dst" "$url"; then
            if [ -s "$dst" ]; then
                # Проверка на HTML / HTTP-ошибки (raw GitHub отдаёт "404: Not Found" текстом)
                if head -n 1 "$dst" 2>/dev/null | grep -qiE "<html|<!DOCTYPE|^[0-9]{3}:"; then
                    rm -f "$dst"
                    log_warn "Сервер вернул ошибку вместо файла (попытка $retry/$max_retries): $url"
                else
                    return 0
                fi
            fi
        else
            log_warn "Не удалось скачать (попытка $retry/$max_retries): $url"
        fi
        [ $retry -lt $max_retries ] && sleep 2
        retry=$((retry + 1))
    done
    log_error "Исчерпаны попытки скачать: $url"
    return 1
}

# Установка файла проекта: сначала локальная копия рядом с install-скриптом,
# иначе — загрузка из репозитория. Единый источник правды, чтобы файлы
# в репозитории и на диске не расходились (см. историю про update-nft.sh).
install_file() {
    local name="$1"
    local dst="$2"
    local mode="${3:-644}"

    if [ -f "${SCRIPT_DIR}/${name}" ]; then
        run_cmd cp "${SCRIPT_DIR}/${name}" "$dst"
        log_info "${name} (локальная копия)"
    else
        download_file "${REPO}/${name}" "$dst" || die "Не удалось скачать ${name}"
    fi
    run_cmd chmod "$mode" "$dst"
}

# jq-хелперы для settings.json
# ВАЖНО: функция никогда не возвращает ошибку — иначе при `set -e` вызов
# $(settings_get ...) обрывал бы весь скрипт
settings_get() {
    local key="$1"
    [ -f "$SETTINGS_JSON" ] || return 0
    jq -r "
        if $key | type == \"boolean\" then
            if $key then \"1\" else \"0\" end
        elif $key | type == \"array\" then
            $key[]
        else
            $key // empty
        end
    " "$SETTINGS_JSON" 2>/dev/null || true
}

settings_set() {
    local key="$1"
    local val="$2"
    if $DRY_RUN; then
        log_dry "settings.json: $key = $val"
        return 0
    fi
    mkdir -p "$(dirname "$SETTINGS_JSON")"
    [ -f "$SETTINGS_JSON" ] || echo '{}' > "$SETTINGS_JSON"
    if echo "$val" | grep -qE '^[0-9]+$'; then
        jq --argjson v "$val" "$key = \$v" "$SETTINGS_JSON" > "${SETTINGS_JSON}.tmp"
    else
        jq --arg v "$val" "$key = \$v" "$SETTINGS_JSON" > "${SETTINGS_JSON}.tmp"
    fi
    mv "${SETTINGS_JSON}.tmp" "$SETTINGS_JSON"
    chmod 600 "$SETTINGS_JSON"
}

# ============================================
#   УСТАНОВКА
# ============================================

do_install() {
    echo ""
    echo "╔══════════════════════════════════════════════╗"
    echo "║   XPowerSpirit Linux Client v${SCRIPT_VERSION}             ║"
    echo "║   Прозрачный прокси-клиент Xray               ║"
    echo "╚══════════════════════════════════════════════╝"
    echo ""

    # 0. Проверка прав
    [ "$(id -u)" = "0" ] || die "Запускайте от root (sudo)"

    # 0a. Определяем ОС
    detect_os

    # 0b. Проверка systemd — без него не установить сервис и таймер.
    # Без этой проверки установка доходила до `systemctl daemon-reload`
    # и падала с невнятной ошибкой уже после создания файлов.
    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        die "systemd не обнаружен (он нужен для сервиса xpower-client и таймера обновления)"
    fi

    # 0b. Проверка --uninstall
    if $UNINSTALL; then
        do_uninstall
        return
    fi

    # 0c. Проверка обязательных параметров
    [ -z "$SUB_URL" ] && die "--sub=URL обязателен"

    # 0d. Переустановка поверх работающего клиента: останавливаем свой сервис.
    # Иначе его собственный инбаунд dns-local займёт порт 53/5353, и
    # detect_dns_mode примет его за чужой резолвер — режим DNS «потеряется»
    # (mode=none, инбаунд уберётся, а resolv.conf останется смотреть на
    # несуществующий порт). Заодно ExecStopPost снимает старые правила nftables.
    if [ -f /etc/systemd/system/xpower-client.service ]; then
        log_info "Останавливаю текущий сервис перед переустановкой"
        run_cmd systemctl stop xpower-client 2>/dev/null || true
        sleep 1
    fi

    # 1. Устанавливаем зависимости
    install_packages

    # 2. Создаём директории
    log_step "Создание директорий..."
    run_cmd mkdir -p "$INSTALL_DIR" "$CONFIG_DIR" "$STATE_DIR" "$LOG_DIR" "$CACHE_DIR"
    run_cmd mkdir -p "$USER_CONFIG_DIR"
    run_cmd chmod 755 "$INSTALL_DIR" "$CONFIG_DIR" "$LOG_DIR" "$CACHE_DIR"
    log_info "Директории созданы"

    # 3. Загружаем скрипты из репозитория (или копируем локальные)
    log_step "Загрузка скриптов..."

    install_file "xray-generate-config.py" "$GENERATOR" 755
    install_file "xray-sub-parser.py"     "$PARSER"    755
    install_file "update-xray-linux.sh"   "$UPDATER"   755
    install_file "update-nft-linux.sh"    "$NFT_UPDATER" 755

    # CLI-утилита
    install_file "xpower-client" "$CLI_TOOL" 755

    # Проверяем, что критичные файлы на месте и не мусор
    # (в dry-run файлы не создаются, поэтому проверки пропускаем)
    if ! $DRY_RUN; then
        for f in "$GENERATOR" "$PARSER" "$UPDATER" "$NFT_UPDATER" "$CLI_TOOL"; do
            [ -s "$f" ] || die "Критичный файл отсутствует: $f"
            head -c 4 "$f" | grep -q '^#!/' || die "Файл повреждён (не скрипт): $f"
        done
    fi

    log_info "Скрипты загружены"

    # 4. Инициализируем settings.json
    log_step "Настройка settings.json..."
    if [ ! -f "$SETTINGS_JSON" ]; then
        install_file "settings.default.json" "$SETTINGS_JSON" 600
        [ -s "$SETTINGS_JSON" ] || die "Не удалось установить settings.json"
    elif ! $DRY_RUN; then
        # Переустановка/апгрейд: дополняем существующий файл недостающими
        # ключами из дефолтов, не перезатирая значения пользователя
        # (в 1.0.1 появились секции dns/tproxy)
        install_file "settings.default.json" "${SETTINGS_JSON}.defaults" 600
        if jq -s '.[0] * .[1]' "${SETTINGS_JSON}.defaults" "$SETTINGS_JSON" > "${SETTINGS_JSON}.tmp" 2>/dev/null; then
            mv "${SETTINGS_JSON}.tmp" "$SETTINGS_JSON"
            chmod 600 "$SETTINGS_JSON"
            log_info "settings.json дополнен новыми ключами из дефолтов"
        else
            rm -f "${SETTINGS_JSON}.tmp"
            log_warn "Не удалось обновить структуру settings.json — оставляю как есть"
        fi
        rm -f "${SETTINGS_JSON}.defaults"
    fi

    # Режим работы: поддерживается только локальный клиент.
    # Явно разведено с режимом шлюза (LAN) — это отдельный проект.
    MODE=$(settings_get ".mode")
    if [ -n "$MODE" ] && [ "$MODE" != "local" ]; then
        die "settings.json: mode=$MODE не поддерживается — эта сборка работает только как локальный клиент (mode=local). Для проксирования LAN см. XPowerSpirit-Linux-Gateway"
    fi

    # Сохраняем параметры
    settings_set ".subscription.url" "$SUB_URL"
    settings_set ".subscription.user_agent" "$SUB_USER_AGENT"
    [ -n "$REMARKS_FILTER" ] && settings_set ".subscription.remarks_filter" "$REMARKS_FILTER"

    # HWID
    if [ -z "$(settings_get '.hwid')" ]; then
        HWID="$(cat /proc/sys/kernel/random/uuid | tr -d '-')"
        settings_set ".hwid" "$HWID"
        log_info "HWID сгенерирован: $HWID"
    fi

    # Информация об ОС
    settings_set ".device_os" "$OS_ID"
    settings_set ".ver_os" "$OS_VERSION"
    [ -f /sys/devices/virtual/dmi/id/product_name ] && \
        settings_set ".device_model" "$(cat /sys/devices/virtual/dmi/id/product_name)"

    log_info "settings.json сохранён: $SETTINGS_JSON"

    # 5. Установка Xray + Geo-файлы
    log_step "Установка Xray..."
    install_xray

    # 5b. Скачиваем geoip.dat и geosite.dat (нужны для валидации config.json)
    log_step "Загрузка geo-файлов..."
    download_geo

    # 5c. Определяем режим DNS ДО генерации конфига:
    #     от этого зависит порт инбаунда dns-local в config.json
    if $SETUP_DNS; then
        log_step "Определение режима DNS..."
        detect_dns_mode
    else
        # --no-dns: системный DNS не трогаем, но инбаунд dns-local в config.json
        # всё равно создаётся. Фиксируем mode=none и ВСЕГДА пересчитываем порт —
        # иначе он унаследуется от прошлой установки (например, 53 из режима
        # resolvconf) или останется 5353, занятый mDNS/avahi, и Xray не стартует.
        #
        # Если предыдущая установка уже перенастроила системный DNS (resolved/
        # dnsmasq/resolv.conf), возвращаем его — иначе настройки останутся
        # указывать на порт, который инбаунд больше не слушает, и DNS сломается.
        log_step "Настройка DNS пропущена (--no-dns)..."
        if dns_touched; then
            log_warn "Найдена прежняя настройка DNS от XPowerSpirit — возвращаю системный резолвер"
            restore_system_dns
        fi
        # Инбаунд dns-local в этом режиме не создаётся (см. генератор): система
        # на него не смотрит, а порт 5353 на десктопах держит mDNS/avahi —
        # незачем его занимать и рисковать падением Xray.
        DNS_MODE="none"
        settings_set ".dns.mode" "$DNS_MODE"
        log_info "Системный DNS не изменяем (systemd-resolved/dnsmasq/resolv.conf не тронуты)"
        log_info "Инбаунд dns-local не создаётся: порт не занимаем, конфликт с mDNS/avahi исключён"
    fi

    # 6. Генерация config.json (до nftables — нужны IP прокси для bypass)
    log_step "Генерация config.json..."
    generate_config

    # 7. Настройка nftables (теперь config.json уже есть)
    log_step "Настройка nftables..."
    # sysctl для TProxy (route_localnet + ip_forward)
    if ! $DRY_RUN; then
        sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null
        sysctl -w net.ipv4.ip_forward=1 >/dev/null
        cat > /etc/sysctl.d/99-xpower.conf <<'SYSCTLEOF'
net.ipv4.conf.all.route_localnet=1
net.ipv4.ip_forward=1
SYSCTLEOF
        sysctl -p /etc/sysctl.d/99-xpower.conf >/dev/null 2>&1
    fi
    run_cmd "$NFT_UPDATER"
    log_info "nftables настроены"

    # 8. Настройка DNS
    if $SETUP_DNS; then
        log_step "Настройка DNS..."
        setup_dns
    fi

    # 9. Создание systemd сервиса
    log_step "Создание systemd сервиса..."
    create_systemd_service

    # 10. Запуск
    log_step "Запуск XPowerSpirit..."
    run_cmd systemctl daemon-reload
    run_cmd systemctl enable xpower-client
    run_cmd systemctl start xpower-client

    # Проверка — только при реальной установке (в dry-run ничего не запускалось)
    if ! $DRY_RUN; then
        sleep 2
        if systemctl is-active --quiet xpower-client; then
            log_info "XPowerSpirit запущен и работает!"
        else
            log_warn "Сервис не запустился. Проверьте: systemctl status xpower-client"
            log_warn "Логи: journalctl -u xpower-client -f"
            # Самая частая причина на десктопах: порты заняты (5353 держит
            # mDNS/avahi, 12345 — другой прокси). Xray в таком случае падает
            # с "bind: address already in use", а без подсказки это неочевидно.
            if [ "$DNS_MODE" != "none" ] && port_busy "$DNS_LOCAL_PORT" \
               && [ "$(port_owner "$DNS_LOCAL_PORT")" != "xray" ]; then
                log_warn "Порт ${DNS_LOCAL_PORT} (dns-local) занят — Xray не может его слушать."
                log_warn "Освободите порт или задайте другой: settings.json → dns.local_port, затем обновите конфиг"
            fi
            local tproxy_port
            tproxy_port="$(settings_get '.tproxy.port')"
            if [ -n "$tproxy_port" ] && port_busy "$tproxy_port" \
               && [ "$(port_owner "$tproxy_port")" != "xray" ]; then
                log_warn "Порт ${tproxy_port} (tproxy-in) занят — Xray не может его слушать."
                log_warn "Освободите порт или задайте другой: settings.json → tproxy.port, затем обновите конфиг"
            fi
        fi
    fi

    # 11. Создаём systemd timer для автообновления
    create_systemd_timer

    echo ""
    echo "╔══════════════════════════════════════════════╗"
    echo "║   Установка завершена!                       ║"
    echo "║                                              ║"
    echo "║   Управление:                                ║"
    echo "║     xpower-client status                     ║"
    echo "║     xpower-client stop                       ║"
    echo "║     xpower-client start                      ║"
    echo "║     xpower-client update                     ║"
    echo "║                                              ║"
    echo "║   Конфигурация: ${CONFIG_DIR}         ║"
    echo "║   Логи:         journalctl -u xpower-client  ║"
    echo "╚══════════════════════════════════════════════╝"
    echo ""
}

# ============================================
#   УДАЛЕНИЕ
# ============================================

do_uninstall() {
    log_step "Удаление XPowerSpirit..."

    run_cmd systemctl stop xpower-client 2>/dev/null || true
    run_cmd systemctl disable xpower-client 2>/dev/null || true
    run_cmd systemctl stop xpower-update.timer 2>/dev/null || true
    run_cmd systemctl disable xpower-update.timer 2>/dev/null || true

    # Очистка nftables
    if ! $DRY_RUN; then
        nft delete table inet xpower 2>/dev/null || true
        while ip rule del fwmark 1 table 100 2>/dev/null; do :; done
        ip route flush table 100 2>/dev/null || true
    fi

    # Восстановление системного DNS (systemd-resolved / resolv.conf / dnsmasq)
    restore_system_dns

    # Удаление файлов (best-effort: ошибка одного rm не должна прерывать остальное)
    for path in "$INSTALL_DIR" "$STATE_DIR" "$LOG_DIR" "$CACHE_DIR" "$CONFIG_DIR" "$USER_CONFIG_DIR"; do
        remove_path "$path" -rf
    done
    for path in "$CLI_TOOL" /usr/local/bin/xpower /usr/local/bin/xray \
                /etc/systemd/system/xpower-client.service \
                /etc/systemd/system/xpower-update.service \
                /etc/systemd/system/xpower-update.timer; do
        remove_path "$path" -f
    done
    run_cmd systemctl daemon-reload

    if [ "${REMOVE_FAILED:-0}" -eq 1 ]; then
        # Типичная причина: каталог — точка монтирования (Docker-стенд) либо
        # файл защищён chattr +i. Сервисы, правила и бинарники уже удалены.
        log_warn "XPowerSpirit удалён, но часть файлов осталась (см. выше)."
        log_warn "Если каталог смонтирован или защищён — удалите его вручную:"
        log_warn "  rm -rf $INSTALL_DIR $STATE_DIR $LOG_DIR $CACHE_DIR $CONFIG_DIR"
    else
        log_info "XPowerSpirit полностью удалён."
    fi
}

# ============================================
#   УСТАНОВКА XRAY
# ============================================

install_xray() {
    local ARCH MACHINE

    # Проверка существующей установки
    if [ -x /usr/local/bin/xray ]; then
        CURRENT_VER=$(/usr/local/bin/xray version 2>/dev/null | head -1 | awk '{print $2}' || echo "unknown")
        log_info "Xray уже установлен (версия: $CURRENT_VER)"
        # < /dev/tty — иначе при установке через `curl | bash` read() съел бы
        # сам скрипт из stdin. Группа + 2>/dev/null глушат и сообщение bash
        # о недоступном /dev/tty.
        ANSWER="y"
        if ! { read -r -p "  Обновить до последней версии? [Y/n] " ANSWER < /dev/tty; } 2>/dev/null; then
            log_info "Нет доступа к терминалу — обновляю Xray без вопросов"
            ANSWER="y"
        fi
        if [[ "$ANSWER" =~ ^[Nn]$ ]]; then
            return 0
        fi
    fi

    # Короткое ожидание GitHub API: он бывает недоступен из-за сети или
    # rate-limit, и ронять из-за этого установку нельзя (см. ниже).
    for i in $(seq 1 3); do
        curl -s --max-time 3 https://api.github.com >/dev/null 2>&1 && break
        sleep 2
    done

    # `|| true` обязательно: при set -o pipefail сбой curl обрывал бы установку
    LATEST_VERSION=$(curl -s --max-time 15 https://api.github.com/repos/XTLS/Xray-core/releases/latest |
        jq -r '.tag_name // empty' 2>/dev/null || true)
    if [ -z "$LATEST_VERSION" ]; then
        # Версию не узнать (нет сети / rate-limit) — но если рабочий Xray уже
        # установлен, установка должна продолжиться: прокси важнее обновления.
        if [ -x /usr/local/bin/xray ]; then
            log_warn "Не удалось узнать последнюю версию Xray (нет доступа к GitHub API) — оставляю установленную"
            return 0
        fi
        die "Не удалось получить версию Xray (нет доступа к GitHub API)"
    fi

    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64|amd64)  MACHINE="64" ;;
        aarch64)       MACHINE="arm64-v8a" ;;
        armv7l)        MACHINE="arm32-v7a" ;;
        *)             MACHINE="64" ;;
    esac

    ZIP_URL="https://github.com/XTLS/Xray-core/releases/download/${LATEST_VERSION}/Xray-linux-${MACHINE}.zip"
    
    log_info "Скачиваю Xray ${LATEST_VERSION} (linux-${MACHINE})..."
    
    if $DRY_RUN; then
        log_dry "Скачивание и распаковка $ZIP_URL"
        return 0
    fi

    local TMP_DIR=$(mktemp -d)
    trap "rm -rf $TMP_DIR" EXIT

    # Скачиваем .dgst
    if ! curl -sSL --max-time 30 "${ZIP_URL}.dgst" -o "$TMP_DIR/xray.dgst"; then
        log_warn "Не удалось скачать .dgst — проверка SHA будет пропущена"
    fi

    # Скачиваем ZIP (300 с — GitHub из РФ бывает очень медленным)
    if ! curl -sSL --max-time 300 "$ZIP_URL" -o "$TMP_DIR/xray.zip"; then
        # Сеть/GitHub подвели — но рабочий бинарник уже есть, не роняем установку
        if [ -x /usr/local/bin/xray ]; then
            log_warn "Не удалось скачать Xray — оставляю установленную версию"
            return 0
        fi
        die "Не удалось скачать Xray"
    fi

    # Проверка SHA (если есть .dgst)
    if [ -f "$TMP_DIR/xray.dgst" ]; then
        REMOTE_SHA=$(grep '^SHA2-256' "$TMP_DIR/xray.dgst" | sed 's/.*= *//' | tr -cd '0-9a-fA-F' | cut -c1-64 || true)
        LOCAL_SHA=$(sha256sum "$TMP_DIR/xray.zip" | awk '{print $1}')
        if [ -n "$REMOTE_SHA" ] && [ "$REMOTE_SHA" != "$LOCAL_SHA" ]; then
            die "SHA не совпадает для Xray!"
        fi
        log_info "SHA проверка пройдена"
    fi

    # Распаковка и установка
    unzip -qo "$TMP_DIR/xray.zip" -d "$TMP_DIR"
    # Атомарная подмена: `cp` поверх работающего бинарника даёт "Text file busy"
    run_cmd cp "$TMP_DIR/xray" /usr/local/bin/xray.new
    run_cmd chmod 755 /usr/local/bin/xray.new
    run_cmd mv -f /usr/local/bin/xray.new /usr/local/bin/xray

    log_info "Xray ${LATEST_VERSION} установлен"
}

# ============================================
#   НАСТРОЙКА DNS
# ============================================

# Занят ли порт каким-нибудь слушателем (tcp или udp).
# Основной путь — `ss` (пакет iproute2), но в минимальных системах его может не
# быть, поэтому есть фолбэк на python3 (он в зависимостях): пробуем забиндиться
# так же, как это делает Xray — 127.0.0.1, TCP и UDP. Без фолбэка порт 5353
# (mDNS/avahi) считался бы свободным и Xray падал бы при старте.
port_busy() {
    local port="$1"

    if command -v ss >/dev/null 2>&1; then
        ss -lnut 2>/dev/null | awk -v pat=":${port}$" 'NR > 1 { for (i = 1; i <= NF; i++) if ($i ~ pat) found = 1 } END { exit found ? 0 : 1 }'
        return $?
    fi

    python3 - "$port" <<'PY'
import socket, sys

port = int(sys.argv[1])
busy = False
for typ in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
    s = socket.socket(socket.AF_INET, typ)
    try:
        s.bind(("127.0.0.1", port))
    except OSError:
        busy = True
    finally:
        s.close()
sys.exit(0 if busy else 1)
PY
}

# Имя процесса, который слушает порт (по ss). Пусто, если узнать не удалось
# (нет прав/ss) — тогда считаем владельца неизвестным.
port_owner() {
    local port="$1"
    ss -lnutp 2>/dev/null | grep -E ":${port} " | grep -oE 'users:\(\("[^"]+"' | head -1 | sed 's/.*(("//; s/"$//'
}

# Свободный порт для инбаунда dns-local: 5353 и далее до 5370.
# 5353 на десктопах занимает mDNS/avahi, поэтому при занятости берём соседний.
# Вызывается и при --no-dns: инбаунд в config.json создаётся всегда, и он не
# должен конфликтовать с занятым портом (иначе Xray не запустится).
pick_free_dns_port() {
    local p=5353
    while port_busy "$p" && [ "$p" -lt 5370 ]; do
        p=$((p + 1))
    done
    echo "$p"
}

# Определяет, КАК система будет отдавать DNS в Xray, и какой порт должен
# слушать инбаунд dns-local. Вызывать ДО generate_config().
#
#   resolved   — systemd-resolved: в resolved.conf.d допустимо "DNS=127.0.0.1#5353"
#   dnsmasq    — dnsmasq: допустимо "server=127.0.0.1#5353"
#   resolvconf — голый /etc/resolv.conf: порт указать нельзя, Xray слушает :53
#   none       — сами не трогаем (--no-dns или неизвестный резолвер)
detect_dns_mode() {
    DNS_MODE="none"
    DNS_LOCAL_PORT=5353

    if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
        DNS_MODE="resolved"
    elif systemctl is-active --quiet dnsmasq 2>/dev/null; then
        DNS_MODE="dnsmasq"
    elif port_busy 53; then
        # Порт 53 может держать наш же Xray (переустановка поверх работающего
        # клиента) — это не чужой резолвер, конфликта не будет.
        if [ "$(port_owner 53)" = "xray" ]; then
            log_info "Порт 53 занят нашим Xray (переустановка) — используем :53"
            DNS_MODE="resolvconf"
            DNS_LOCAL_PORT=53
        else
            log_warn "Порт 53 занят неизвестным резолвером — DNS не перенастраиваем"
        fi
    else
        DNS_MODE="resolvconf"
        DNS_LOCAL_PORT=53
    fi

    # resolved и dnsmasq умеют указывать порт (127.0.0.1#port), поэтому при
    # занятом 5353 (его держит mDNS/avahi) можно взять соседний свободный порт
    case "$DNS_MODE" in
        resolved|dnsmasq)
            DNS_LOCAL_PORT="$(pick_free_dns_port)"
            [ "$DNS_LOCAL_PORT" != 5353 ] && log_warn "Порт 5353 занят (mDNS/avahi) — использую ${DNS_LOCAL_PORT}"
            ;;
    esac

    # Порт нужен генератору config.json (инбаунд dns-local)
    settings_set ".dns.mode" "$DNS_MODE"
    settings_set ".dns.local_port" "$DNS_LOCAL_PORT"

    if $DRY_RUN; then
        log_dry "Режим DNS: ${DNS_MODE}, Xray dns-local слушает 127.0.0.1:${DNS_LOCAL_PORT}"
        return 0
    fi

    case "$DNS_MODE" in
        resolved)   log_info "DNS: systemd-resolved → 127.0.0.1#${DNS_LOCAL_PORT}" ;;
        dnsmasq)    log_info "DNS: dnsmasq → 127.0.0.1#${DNS_LOCAL_PORT}" ;;
        resolvconf) log_info "DNS: /etc/resolv.conf → 127.0.0.1:${DNS_LOCAL_PORT}" ;;
    esac
}

setup_dns() {
    if $DRY_RUN; then
        log_dry "Настройка DNS: режим ${DNS_MODE:-?}, порт Xray ${DNS_LOCAL_PORT}"
        return 0
    fi

    # Прошлая установка могла защитить /etc/resolv.conf от NetworkManager через
    # chattr +i — тогда любая запись падает с "Operation not permitted" и
    # повторная установка обрывается. Бит снимаем всегда (обратно поставим ниже
    # только в режиме resolvconf).
    chattr -i /etc/resolv.conf 2>/dev/null || true

    case "$DNS_MODE" in
        resolved)
            log_info "Настройка systemd-resolved..."
            mkdir -p /etc/systemd/resolved.conf.d
            cat > /etc/systemd/resolved.conf.d/xpower.conf <<EOF
[Resolve]
DNS=127.0.0.1#${DNS_LOCAL_PORT}
FallbackDNS=77.88.8.8 1.1.1.1
Domains=~.
EOF
            systemctl restart systemd-resolved
            log_info "systemd-resolved настроен (DNS → 127.0.0.1#${DNS_LOCAL_PORT})"
            ;;

        dnsmasq)
            log_info "Настройка dnsmasq..."
            mkdir -p /etc/dnsmasq.d
            cat > /etc/dnsmasq.d/xpower.conf <<EOF
# XPowerSpirit: весь DNS уходит в Xray (dns-local)
no-resolv
no-poll
server=127.0.0.1#${DNS_LOCAL_PORT}
EOF
            systemctl restart dnsmasq
            log_info "dnsmasq настроен (upstream → 127.0.0.1#${DNS_LOCAL_PORT})"
            ;;

        resolvconf)
            # glibc НЕ понимает запись вида "nameserver 127.0.0.1#5353" — порт в
            # /etc/resolv.conf указывать нельзя, поэтому Xray слушает :53.
            log_info "Настройка /etc/resolv.conf (Xray слушает 127.0.0.1:${DNS_LOCAL_PORT})..."
            if [ ! -f "${CONFIG_DIR}/resolv.conf.bak" ]; then
                cp /etc/resolv.conf "${CONFIG_DIR}/resolv.conf.bak"
            fi

            # На Fedora и Ubuntu /etc/resolv.conf часто симлинк (NetworkManager,
            # systemd-resolved). Запись «сквозь» симлинк ушла бы в чужой файл,
            # поэтому запоминаем цель и заменяем симлинк обычным файлом.
            if [ -L /etc/resolv.conf ]; then
                readlink /etc/resolv.conf > "${CONFIG_DIR}/resolv.conf.link" 2>/dev/null || true
                log_warn "/etc/resolv.conf — симлинк → $(cat "${CONFIG_DIR}/resolv.conf.link" 2>/dev/null); заменяю обычным файлом (симлинк вернётся при удалении)"
                rm -f /etc/resolv.conf
            fi

            cat > /etc/resolv.conf <<EOF
# XPowerSpirit DNS — обслуживается Xray (inbound dns-local)
nameserver 127.0.0.1
nameserver 77.88.8.8
options edns0 trust-ad
EOF
            # Защита от перезаписи NetworkManager
            chattr +i /etc/resolv.conf 2>/dev/null || \
                log_warn "Не удалось защитить resolv.conf (immutable bit)"
            log_info "/etc/resolv.conf настроен (127.0.0.1:${DNS_LOCAL_PORT})"
            ;;

        *)
            log_warn "DNS не настроен автоматически (резолвер не распознан)"
            # Если резолвер не распознали, а наш прошлый XPowerSpirit уже правил
            # системный DNS — возвращаем его: иначе настройки останутся
            # указывать на инбаунд, которого в этом режиме нет.
            if dns_touched; then
                log_warn "Прежняя настройка DNS от XPowerSpirit неактуальна — возвращаю системный резолвер"
                restore_system_dns
            fi
            ;;
    esac
}

# Меняла ли установка системный DNS (есть ли наши следы)
dns_touched() {
    [ -f "${CONFIG_DIR}/resolv.conf.bak" ] || [ -f "${CONFIG_DIR}/resolv.conf.link" ] || \
    [ -f /etc/systemd/resolved.conf.d/xpower.conf ] || [ -f /etc/dnsmasq.d/xpower.conf ]
}

# Возврат системного DNS в исходное состояние: снимаем нашу настройку
# (systemd-resolved, dnsmasq, /etc/resolv.conf + immutable-бит).
# Вызывается при --uninstall и при установке с --no-dns, чтобы система не
# осталась со ссылкой на порт, который инбаунд Xray больше не слушает.
restore_system_dns() {
    if [ -f /etc/systemd/resolved.conf.d/xpower.conf ]; then
        run_cmd rm -f /etc/systemd/resolved.conf.d/xpower.conf
        if systemctl is-active --quiet systemd-resolved 2>/dev/null; then
            run_cmd systemctl restart systemd-resolved
        fi
        log_info "systemd-resolved восстановлен"
    fi

    if [ -f "${CONFIG_DIR}/resolv.conf.bak" ]; then
        chattr -i /etc/resolv.conf 2>/dev/null || true
        run_cmd cp "${CONFIG_DIR}/resolv.conf.bak" /etc/resolv.conf
        # Файл-след больше не нужен: система вернулась в исходное состояние
        run_cmd rm -f "${CONFIG_DIR}/resolv.conf.bak"
        log_info "/etc/resolv.conf восстановлен"
    fi

    # Если установка заменяла симлинк — возвращаем симлинк
    if [ -f "${CONFIG_DIR}/resolv.conf.link" ]; then
        chattr -i /etc/resolv.conf 2>/dev/null || true
        run_cmd rm -f /etc/resolv.conf
        run_cmd ln -sf "$(cat "${CONFIG_DIR}/resolv.conf.link")" /etc/resolv.conf
        log_info "resolv.conf снова симлинк → $(cat "${CONFIG_DIR}/resolv.conf.link")"
        run_cmd rm -f "${CONFIG_DIR}/resolv.conf.link"
    fi

    if [ -f /etc/dnsmasq.d/xpower.conf ]; then
        run_cmd rm -f /etc/dnsmasq.d/xpower.conf
        if systemctl is-active --quiet dnsmasq 2>/dev/null; then
            run_cmd systemctl restart dnsmasq
        fi
        log_info "dnsmasq восстановлен"
    fi

    return 0
}

# ============================================
#   ЗАГРУЗКА GEO-ФАЙЛОВ
# ============================================

download_geo() {
    local GEOIP_URL GEOSITE_URL
    GEOIP_URL=$(settings_get ".geo.geoip_url")
    GEOSITE_URL=$(settings_get ".geo.geosite_url")
    [ -z "$GEOIP_URL" ] && GEOIP_URL="https://raw.githubusercontent.com/kirilllavrov/geoip-builder/release/geoip.dat"
    [ -z "$GEOSITE_URL" ] && GEOSITE_URL="https://raw.githubusercontent.com/kirilllavrov/geosite-builder/release/geosite.dat"

    for ITEM in "$GEOIP_URL|geoip.dat" "$GEOSITE_URL|geosite.dat"; do
        URL="${ITEM%%|*}"
        NAME="${ITEM##*|}"
        DST="${INSTALL_DIR}/${NAME}"

        if [ -f "$DST" ]; then
            log_info "$NAME уже загружен"
            continue
        fi

        if $DRY_RUN; then
            log_dry "curl → $DST"
            continue
        fi

        log_info "Скачиваю $NAME..."
        if download_file "$URL" "$DST"; then
            log_info "$NAME загружен ($(stat -c%s "$DST" 2>/dev/null || echo '?') байт)"
        else
            log_warn "Не удалось скачать $NAME — geo-правила не будут работать"
        fi
    done
}

# ============================================
#   ГЕНЕРАЦИЯ КОНФИГА
# ============================================

generate_config() {
    if $DRY_RUN; then
        log_dry "Пайплайн: подписка → парсер → генератор → config.json"
        return 0
    fi

    local HWID
    HWID=$(settings_get ".hwid")

    # Скачиваем подписку
    local SUB_TMP="${CACHE_DIR}/subscription.txt"
    local PARSED_TMP="${CACHE_DIR}/parsed.json"

    if ! curl -sSL --max-time 30 \
        -H "User-Agent: ${SUB_USER_AGENT}" \
        -H "x-hwid: ${HWID}" \
        -o "$SUB_TMP" "$SUB_URL"; then
        log_error "Не удалось скачать подписку"
        # Если уже есть config.json — оставляем старый
        if [ -f "$CONFIG_JSON" ]; then
            log_warn "Использую существующий config.json"
            return 0
        fi
        die "Нет config.json и не удалось скачать подписку"
    fi

    # Проверка на HTML
    if head -n 1 "$SUB_TMP" 2>/dev/null | grep -qi "<html\|<!DOCTYPE"; then
        rm -f "$SUB_TMP"
        die "Подписка вернула HTML, а не данные"
    fi

    # Парсинг
    if ! python3 "$PARSER" --ua "$SUB_USER_AGENT" --remarks "$REMARKS_FILTER" < "$SUB_TMP" > "$PARSED_TMP" 2>"${LOG_DIR}/parser.log"; then
        rm -f "$SUB_TMP"
        die "Ошибка парсера подписки (см. ${LOG_DIR}/parser.log)"
    fi

    # Генерация
    if ! python3 "$GENERATOR" --output "$CONFIG_JSON" < "$PARSED_TMP" 2>"${LOG_DIR}/generator.log"; then
        rm -f "$SUB_TMP" "$PARSED_TMP"
        die "Ошибка генератора конфига (см. ${LOG_DIR}/generator.log)"
    fi

    # Валидация (Xray ищет geo-файлы в XRAY_LOCATION_ASSET или рядом с бинарником)
    export XRAY_LOCATION_ASSET="$INSTALL_DIR"
    if ! /usr/local/bin/xray run -test -config "$CONFIG_JSON" > "${LOG_DIR}/validate.log" 2>&1; then
        log_error "config.json не прошёл валидацию Xray (см. ${LOG_DIR}/validate.log)"
        rm -f "$SUB_TMP" "$PARSED_TMP"
        die "Некорректный config.json"
    fi

    rm -f "$SUB_TMP" "$PARSED_TMP"
    log_info "config.json сгенерирован и проверен"
}

# ============================================
#   SYSTEMD СЕРВИС И ТАЙМЕР
# ============================================

create_systemd_service() {
    install_file "xpower-client.service" "/etc/systemd/system/xpower-client.service" 644
    log_info "systemd сервис установлен"
}

create_systemd_timer() {
    install_file "xpower-update.service" "/etc/systemd/system/xpower-update.service" 644
    install_file "xpower-update.timer"   "/etc/systemd/system/xpower-update.timer"   644

    run_cmd systemctl daemon-reload
    run_cmd systemctl enable xpower-update.timer
    run_cmd systemctl start xpower-update.timer

    log_info "systemd timer для автообновления установлен (ежедневно)"
}

# ============================================
#   ПАРСЕР АРГУМЕНТОВ
# ============================================

for arg in "$@"; do
    case $arg in
        --sub=*)       SUB_URL="${arg#*=}" ;;
        --ua=*)        SUB_USER_AGENT="${arg#*=}" ;;
        --remarks=*)   REMARKS_FILTER="${arg#*=}" ;;
        --no-dns)      SETUP_DNS=false ;;
        --dry-run)     DRY_RUN=true ;;
        --uninstall)   UNINSTALL=true ;;
        --help|-h)
            echo "XPowerSpirit Linux Client v${SCRIPT_VERSION}"
            echo ""
            echo "Использование: sudo ./install-linux.sh --sub=URL [опции]"
            echo ""
            echo "Опции:"
            echo "  --sub=URL          URL подписки (обязателен)"
            echo "  --ua=USER_AGENT    User-Agent (по умолчанию: XPower/1.1)"
            echo "  --remarks=FILTER   Фильтр по remarks"
            echo "  --no-dns           Не настраивать DNS"
            echo "  --dry-run          Показать план без выполнения"
            echo "  --uninstall        Удалить XPowerSpirit"
            echo "  --help             Эта справка"
            echo ""
            echo "Режим работы: проксируется трафик только этой машины (локальный клиент)."
            echo "Проксирование LAN/шлюза — отдельный проект XPowerSpirit-Linux-Gateway."
            exit 0
            ;;
        *)
            echo "Неизвестный аргумент: $arg"
            echo "Используйте --help для справки"
            exit 1
            ;;
    esac
done

# ============================================
#   ЗАПУСК
# ============================================

do_install