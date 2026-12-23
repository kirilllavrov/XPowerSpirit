#!/bin/bash
# XPowerSpirit — nftables TProxy для Linux-клиента
#
# Настраивает прозрачное проксирование только для локальной машины
# (OUTPUT-цепочка, не PREROUTING).
#
# Использование:
#   ./update-nft-linux.sh           Применить правила
#   ./update-nft-linux.sh --cleanup Удалить правила
#   ./update-nft-linux.sh --check   Проверить статус

set -euo pipefail

# Кастомные пути (если не стандартная установка)
CONFIG_DIR="${XPOWER_CONFIG_DIR:-/etc/xpower}"
CONFIG_JSON="${CONFIG_DIR}/config.json"
TABLE="inet xpower"

# Порт TProxy. Приоритет: переменная окружения TPROXY_PORT → порт инбаунда
# tproxy-in из config.json → 12345. Так порт, заданный в settings.json
# (tproxy.port) и попавший в config.json, не может разъехаться с nftables.
TPROXY_PORT="${TPROXY_PORT:-}"

tproxy_port() {
    if [ -n "$TPROXY_PORT" ]; then
        echo "$TPROXY_PORT"
        return 0
    fi

    local port
    port=$(python3 -c "
import json
try:
    with open('$CONFIG_JSON') as f:
        cfg = json.load(f)
    for ib in cfg.get('inbounds', []):
        if ib.get('tag') == 'tproxy-in':
            print(ib.get('port', 12345))
            break
    else:
        print(12345)
except Exception:
    print(12345)
" 2>/dev/null || true)
    [ -n "$port" ] || port=12345
    echo "$port"
}

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

# ============================================
#   ИЗВЛЕЧЕНИЕ IP ПРОКСИ-СЕРВЕРОВ
# ============================================

extract_proxy_ips() {
    [ -f "$CONFIG_JSON" ] || return 0
    python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        cfg = json.load(f)
    addrs = set()
    for ob in cfg.get("outbounds", []):
        s = ob.get("settings") or {}
        candidates = []
        if isinstance(s.get("address"), str):
            candidates.append(s["address"])
        for key in ("vnext", "servers"):
            for item in s.get(key, []) or []:
                if isinstance(item, dict) and isinstance(item.get("address"), str):
                    candidates.append(item["address"])
        for addr in candidates:
            if "." in addr and addr not in ("hole","0.0.0.0","127.0.0.1"):
                addrs.add(addr)
    for a in sorted(addrs):
        print(a)
except Exception as e:
    print(f"# Error: {e}", file=sys.stderr)
' "$CONFIG_JSON" 2>/dev/null
}

# ============================================
#   ПРИМЕНЕНИЕ ПРАВИЛ
# ============================================

setup_tproxy() {
    local PORT
    PORT=$(tproxy_port)

    echo -n "Настройка nftables TProxy... "

    # --- Policy routing (идемпотентно: сначала снимаем старые правила) ---
    while ip rule del fwmark 1 table 100 2>/dev/null; do :; done
    ip route flush table 100 2>/dev/null || true
    ip rule add fwmark 1 table 100
    ip route add local 0.0.0.0/0 dev lo table 100

    # ========================================
    # Правила применяются ОДНИМ батчем (одна транзакция ядра):
    #   - окна без правил нет;
    #   - `add chain` идемпотентен (на существующей цепочке возвращает 0),
    #     поэтому перед добавлением правил обязательно `flush chain` —
    #     иначе правила накапливались бы при каждом запуске
    #     (ExecStartPre сервиса + ежедневный таймер).
    # OUTPUT chain: type route (не filter!) — ядро делает повторный route lookup
    # после цепочки, иначе fwmark 1 не подхватывается policy routing для ухода на lo.
    # priority mangle (-150) — до conntrack.
    # PREROUTING: priority mangle (-150) — ДО conntrack, иначе TPROXY не сработает.
    # ========================================
    if ! {
        echo "table $TABLE"

        echo "add chain $TABLE output { type route hook output priority mangle; }"
        echo "flush chain $TABLE output"

        # Loop prevention: пакеты от Xray (mark 2) — НЕ трогаем
        echo "add rule $TABLE output meta mark 2 return"

        # Локальные/частные сети — bypass
        echo "add rule $TABLE output ip daddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } return"

        # DNS-серверы — bypass
        echo "add rule $TABLE output ip daddr { 77.88.8.8, 77.88.8.1, 1.1.1.1, 1.0.0.1, 45.90.28.0, 45.90.30.0 } return"

        # DHCP — не трогаем
        echo "add rule $TABLE output udp dport { 67, 68 } return"

        # Bypass IP прокси-серверов
        while read -r ip; do
            [ -n "$ip" ] || continue
            echo "$ip" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || continue
            echo "add rule $TABLE output ip daddr $ip return"
        done < <(extract_proxy_ips)

        # Маркируем TCP/UDP → пакет уходит через policy routing на lo
        echo "add rule $TABLE output meta l4proto { tcp, udp } meta mark set 0x1"

        echo "add chain $TABLE prerouting { type filter hook prerouting priority mangle; }"
        echo "flush chain $TABLE prerouting"

        # Только маркированные пакеты (пришли с lo после policy routing)
        echo "add rule $TABLE prerouting meta mark 0x1 meta l4proto tcp tproxy ip to 127.0.0.1:${PORT} meta mark set 0x1 accept"
        echo "add rule $TABLE prerouting meta mark 0x1 meta l4proto udp tproxy ip to 127.0.0.1:${PORT} meta mark set 0x1 accept"
    } | nft -f - ; then
        echo -e "${RED}ОШИБКА${NC}"
        logger -t xpower-nft "Failed to apply Xray TProxy rules" 2>/dev/null || true
        return 1
    fi

    echo -e "${GREEN}OK${NC}"
    echo "  ✓ TProxy порт: ${PORT}"
    echo "  ✓ Policy routing: fwmark 1 → table 100 → lo"

    # Выводим IP прокси-серверов
    local proxy_count=0
    for ip in $(extract_proxy_ips); do
        proxy_count=$((proxy_count + 1))
    done
    echo "  ✓ Прокси-серверов в bypass: $proxy_count"

    # `|| true` обязательно: без /dev/log (контейнеры, минимальные системы)
    # logger возвращает ошибку, а с set -e это обрывало всю установку/апдейт
    logger -t xpower-nft "Xray TProxy rules applied" 2>/dev/null || true
}

# ============================================
#   УДАЛЕНИЕ ПРАВИЛ
# ============================================

cleanup() {
    echo -n "Удаление nftables правил... "

    # Удаляем таблицу xpower целиком
    nft delete table "$TABLE" 2>/dev/null || true

    # Policy routing
    while ip rule del fwmark 1 table 100 2>/dev/null; do :; done
    ip route flush table 100 2>/dev/null || true

    echo -e "${GREEN}OK${NC}"
    logger -t xpower-nft "Xray TProxy rules removed" 2>/dev/null || true
}

# ============================================
#   ПРОВЕРКА СТАТУСА
# ============================================

check_status() {
    local PORT
    PORT=$(tproxy_port)

    echo "=== XPowerSpirit nftables Status ==="
    echo ""

    # Таблица xpower
    if nft list table "$TABLE" >/dev/null 2>&1; then
        echo -e "Таблица xpower:     ${GREEN}существует${NC}"
        echo ""
        nft list table "$TABLE" 2>/dev/null
    else
        echo -e "Таблица xpower:     ${RED}отсутствует${NC}"
    fi

    echo ""

    # Policy routing
    if ip rule show | grep -q 'fwmark 0x1 lookup 100'; then
        echo -e "Policy routing:     ${GREEN}настроен${NC}"
        echo "  $(ip rule show | grep 'fwmark 0x1')"
    else
        echo -e "Policy routing:     ${RED}не настроен${NC}"
    fi

    echo ""

    # Xray порт
    if ss -tlnp 2>/dev/null | grep -q ":${PORT}"; then
        echo -e "Xray TProxy (:${PORT}): ${GREEN}слушает${NC}"
    else
        echo -e "Xray TProxy (:${PORT}): ${RED}не слушает${NC}"
    fi
}

# ============================================
#   ТОЧКА ВХОДА
# ============================================

case "${1:-}" in
    --cleanup)
        cleanup
        ;;
    --check|--status|status)
        check_status
        ;;
    --help|-h)
        echo "XPowerSpirit nftables TProxy для Linux-клиента"
        echo ""
        echo "Проксируется трафик ТОЛЬКО этой машины (OUTPUT-цепочка)."
        echo "Трафик LAN/шлюза не проксируется — см. XPowerSpirit-Linux-Gateway."
        echo ""
        echo "Использование:"
        echo "  $0             Применить TProxy правила"
        echo "  $0 --cleanup   Удалить все правила"
        echo "  $0 --check     Проверить статус"
        echo ""
        echo "Переменные окружения:"
        echo "  XPOWER_CONFIG_DIR  Путь к конфигам (по умолчанию: /etc/xpower)"
        echo "  TPROXY_PORT        Порт TProxy (по умолчанию: из config.json, иначе 12345)"
        ;;
    *)
        setup_tproxy
        ;;
esac
