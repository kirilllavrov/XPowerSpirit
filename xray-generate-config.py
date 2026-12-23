#!/usr/bin/env python3
"""
Xray Config Generator for Linux/OpenWrt TProxy

Принимает унифицированный JSON из xray-sub-parser.py:
  {"hole": bool, "outbounds": [...]}

Специальная обработка "hole":
  Если в подписке обнаружен outbound с address="hole", генерируется DIRECT-конфиг
  (весь трафик идёт напрямую, прокси отключены). Это сигнал об окончании срока подписки.

Балансировка:
  Используется стратегия leastLoad с burstObservatory для выбора наиболее стабильного прокси.

Настройки:
  Читает settings.json из XPOWER_CONFIG_DIR (по умолчанию /etc/xpower/settings.json).
"""

import json
import sys
import argparse
import os
import time

# ============================================
#   КОНФИГУРАЦИЯ
# ============================================

CONFIG_DIR = os.environ.get("XPOWER_CONFIG_DIR", "/etc/xpower")
SETTINGS_FILE = CONFIG_DIR + "/settings.json"
STATE_DIR = os.environ.get("XPOWER_STATE_DIR", CONFIG_DIR + "/state")
LOG_DIR = os.environ.get("XPOWER_LOG_DIR", "/var/log/xpower")

# Порт локального DNS-инбаунда Xray (dns-local).
# Определяется установщиком в settings.json → dns.local_port:
#   5353 — если DNS отдаётся через systemd-resolved/dnsmasq (они умеют "#порт")
#   53   — если используется голый /etc/resolv.conf (glibc порт не поддерживает)
DNS_LOCAL_PORT = 5353

# Режим настройки системного DNS, как его записал установщик:
#   resolved | dnsmasq | resolvconf | none | "" (установщик не запускался)
# На сам конфиг не влияет — инбаунд dns-local создаётся всегда, чтобы DNS можно
# было направить в Xray вручную. Используется для сообщений и диагностики.
DNS_MODE = ""

# Порт TProxy-инбаунда (tproxy-in). Читается из settings.json → tproxy.port.
TPROXY_PORT = 12345

# DNS-серверы и hosts. Переопределяются из settings.json → dns.servers / dns.hosts.
# Значения ниже — те же, что раньше были жёстко зашиты в base_config().
DNS_SERVERS = [
    {
        "address": "https+local://common.dot.dns.yandex.net/dns-query",
        "domains": ["geosite:category-ru"],
        "expectedIPs": ["geoip:ru"],
        "skipFallback": True
    },
    {
        "address": "https+local://cloudflare-dns.com/dns-query",
        "skipFallback": False
    },
    {
        "address": "https+local://dns.nextdns.io",
        "skipFallback": False
    }
]

DNS_HOSTS = {
    "common.dot.dns.yandex.net": ["77.88.8.1", "77.88.8.8"],
    "cloudflare-dns.com": ["1.0.0.1", "1.1.1.1"],
    "dns.nextdns.io": ["45.90.28.0", "45.90.30.0"]
}

# API и статистика: нужны `xpower-client status` для показа трафика
# и активных нод (settings.json → api.enabled / api.listen_port)
API_ENABLED = True
API_PORT = 10085

# Правила роутинга по умолчанию (переопределяются из settings.json → routing)
ROUTING_CONFIG = {
    "domainStrategy": "IPOnDemand",
    "doh_domains": [
        "common.dot.dns.yandex.net",
        "cloudflare-dns.com",
        "dns.google",
        "dns.quad9.net",
        "doh.opendns.com",
        "dns.nextdns.io"
    ],
    "block_domains": ["geosite:category-ads"],
    "direct_ips": ["geoip:ru", "geoip:private"],
    "direct_domains": [
        "geosite:private",
        "geosite:category-browser",
        "geosite:category-cdn-ru",
        "geosite:category-mobile",
        "geosite:category-ru"
    ],
    "proxy_domains": [
        "geosite:category-streaming",
        "geosite:category-games"
    ]
}


def load_settings():
    """Загружает настройки из /etc/xpower/settings.json"""
    global ROUTING_CONFIG, DNS_LOCAL_PORT, TPROXY_PORT
    global DNS_SERVERS, DNS_HOSTS, API_ENABLED, API_PORT, DNS_MODE
    if os.path.isfile(SETTINGS_FILE):
        try:
            with open(SETTINGS_FILE) as f:
                settings = json.load(f)
            dns_cfg = settings.get("dns", {})
            DNS_MODE = str(dns_cfg.get("mode") or "")
            try:
                DNS_LOCAL_PORT = int(dns_cfg.get("local_port", 5353))
            except (TypeError, ValueError):
                DNS_LOCAL_PORT = 5353
            # DNS-серверы и статические hosts (списки должны быть непустыми)
            if isinstance(dns_cfg.get("hosts"), dict) and dns_cfg["hosts"]:
                DNS_HOSTS = dns_cfg["hosts"]
            if isinstance(dns_cfg.get("servers"), list) and dns_cfg["servers"]:
                DNS_SERVERS = dns_cfg["servers"]
            tproxy_cfg = settings.get("tproxy", {})
            try:
                TPROXY_PORT = int(tproxy_cfg.get("port", 12345))
            except (TypeError, ValueError):
                TPROXY_PORT = 12345
            api_cfg = settings.get("api", {})
            API_ENABLED = bool(api_cfg.get("enabled", True))
            try:
                API_PORT = int(api_cfg.get("listen_port", 10085))
            except (TypeError, ValueError):
                API_PORT = 10085
            # Режим работы: local (только эта машина) — единственный поддерживаемый
            mode = str(settings.get("mode", "local") or "local").lower()
            if mode != "local":
                log_error(f"  [!] settings.json: mode={mode} — этот проект работает "
                          f"только как локальный клиент (mode=local)")
            # Загружаем правила роутинга (мержим с дефолтами — пользователь может переопределить любое поле)
            user_routing = settings.get("routing", {})
            if user_routing:
                for key in ROUTING_CONFIG:
                    if key in user_routing:
                        ROUTING_CONFIG[key] = user_routing[key]
        except Exception:
            pass


# ============================================
#   ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ
# ============================================

def log_error(msg: str) -> None:
    """Выводит сообщение об ошибке в stderr"""
    print(msg, file=sys.stderr)


def flatten_outbound_settings(protocol: str, settings) -> dict:
    """
    Xray 26.12.22+ удалил вложенные settings outbound'ов:
      VLESS/VMess: settings.vnext -> address/port/id/... в settings
      Trojan/Shadowsocks: settings.servers -> address/port/... в settings
    """
    if not isinstance(settings, dict):
        return settings

    if "vnext" in settings and isinstance(settings["vnext"], list) and settings["vnext"]:
        first = settings["vnext"][0] or {}
        users = first.get("users") or [{}]
        user = users[0] if isinstance(users[0], dict) else {}
        flat = {"address": first.get("address", ""), "port": first.get("port", 443)}
        for key, value in user.items():
            if value not in (None, ""):
                flat[key] = value
        for key, value in settings.items():
            if key not in ("vnext", "servers"):
                flat.setdefault(key, value)
        return flat

    if "servers" in settings and isinstance(settings["servers"], list) and settings["servers"]:
        first = settings["servers"][0] or {}
        flat = dict(first)
        for key, value in settings.items():
            if key not in ("vnext", "servers"):
                flat.setdefault(key, value)
        return flat

    return settings


def migrate_stream_settings(stream: dict) -> None:
    """
    Убирает/переводит удалённые и устаревшие поля streamSettings из подписок:
      - tlsSettings.allowInsecure удалён в Xray 26.12.22 (pcs/vcn не выводятся
        из URI, поэтому просто убираем и используем обычную проверку сертификата);
      - wsSettings.headers.Host -> wsSettings.host;
      - xhttpSettings.host должен быть строкой, а не массивом;
      - старый транспорт http/h2 -> xhttp stream-one.
    """
    if not isinstance(stream, dict):
        return

    tls = stream.get("tlsSettings")
    if isinstance(tls, dict):
        tls.pop("allowInsecure", None)

    for key in ("wsSettings", "httpupgradeSettings"):
        ws = stream.get(key)
        if not isinstance(ws, dict):
            continue
        headers = ws.get("headers")
        if isinstance(headers, dict):
            for hkey in list(headers):
                if hkey.lower() == "host":
                    host = headers.pop(hkey)
                    if host and not ws.get("host"):
                        ws["host"] = str(host)
            if not headers:
                ws.pop("headers", None)

    xhttp = stream.get("xhttpSettings")
    if isinstance(xhttp, dict) and isinstance(xhttp.get("host"), list):
        hosts = xhttp["host"]
        xhttp["host"] = str(hosts[0]) if hosts else ""

    net_key = "method" if "method" in stream else "network"
    net = stream.get(net_key)
    if isinstance(net, str) and net.lower() in ("http", "h2", "http2"):
        stream[net_key] = "xhttp"
        old_http = stream.pop("httpSettings", None)
        xhttp = stream.get("xhttpSettings")
        if not isinstance(xhttp, dict):
            xhttp = {}
            stream["xhttpSettings"] = xhttp
        if isinstance(old_http, dict):
            if old_http.get("path") and not xhttp.get("path"):
                xhttp["path"] = old_http["path"]
            old_host = old_http.get("host")
            if isinstance(old_host, list):
                old_host = old_host[0] if old_host else None
            if old_host and not xhttp.get("host"):
                xhttp["host"] = str(old_host)
        xhttp.setdefault("mode", "stream-one")


def normalize_outbound(ob: dict) -> dict:
    """
    Дополняет outbound из подписки недостающими полями.
    Добавляет sockopt (mark, tcpNoDelay, tcpKeepAliveInterval) и отключает mux.
    """
    # Убеждаемся, что streamSettings существует
    if "streamSettings" not in ob:
        ob["streamSettings"] = {}

    migrate_stream_settings(ob["streamSettings"])
    
    # Добавляем sockopt с правильными параметрами
    if "sockopt" not in ob["streamSettings"]:
        ob["streamSettings"]["sockopt"] = {}
    
    ob["streamSettings"]["sockopt"]["mark"] = 2
    ob["streamSettings"]["sockopt"]["tcpNoDelay"] = True
    ob["streamSettings"]["sockopt"]["tcpKeepAliveInterval"] = 30
    ob["streamSettings"]["sockopt"]["tcpFastOpen"] = True
    ob["streamSettings"]["sockopt"]["tcpCongestion"] = "bbr"
    
    # Плоский формат settings (Xray 26.12.22+)
    ob["settings"] = flatten_outbound_settings(
        str(ob.get("protocol", "")).lower(), ob.get("settings", {}))

    # Отключаем mux (не нужен для TProxy). Легаси-поле верхнего уровня
    # больше не поддерживается: настройка живёт в settings.multiplex.
    ob.pop("mux", None)
    if isinstance(ob.get("settings"), dict):
        multiplex = ob["settings"].get("multiplex")
        if isinstance(multiplex, dict):
            multiplex["enabled"] = False
        else:
            ob["settings"]["multiplex"] = {"enabled": False}
    
    return ob


# ============================================
#   БАЗОВАЯ КОНФИГУРАЦИЯ
# ============================================

def base_config() -> dict:
    """Возвращает базовую конфигурацию Xray: TProxy, DNS, (опционально) API/статистика"""
    cfg = {
        "log": {
            "loglevel": "none",
            "access": LOG_DIR + "/xray-access.log",
            "error": LOG_DIR + "/xray-error.log"
        },
        "dns": {
            "tag": "dns-inbuilt",
            "queryStrategy": "UseIPv4",
            "disableCache": False,
            "serveStale": True,
            "serveExpiredTTL": 600,
            "disableFallback": False,
            "disableFallbackIfMatch": True,
            "enableParallelQuery": True,
            # hosts нужны, чтобы DoH-серверы ниже не уходили в собственный DNS
            # (иначе получается петля через dns-local)
            "hosts": dict(DNS_HOSTS),
            "servers": DNS_SERVERS
        },
        "inbounds": [
            {
                "tag": "tproxy-in",
                "listen": "0.0.0.0",
                "port": TPROXY_PORT,
                "protocol": "dokodemo-door",
                "settings": {
                    # ВАЖНО: в Xray 26.3.27 UDP-слушатель создаётся только по полю
                    # "network". Документированное "allowedNetwork" для инбаунда
                    # tunnel/dokodemo-door его НЕ включает (проверено: только TCP).
                    # Без UDP не работают DNS по UDP и TProxy для UDP-трафика.
                    # Держим оба поля: network — рабочее, allowedNetwork — на случай
                    # смены поведения в новых версиях.
                    "network": "tcp,udp",
                    "allowedNetwork": "tcp,udp",
                    "followRedirect": True
                },
                "streamSettings": {
                    "sockopt": {
                        "tproxy": "tproxy"
                    }
                },
                "sniffing": {
                    "enabled": True,
                    "destOverride": ["http", "tls"],
                    "routeOnly": True
                }
            },
            {
                "tag": "dns-local",
                "listen": "127.0.0.1",
                "port": DNS_LOCAL_PORT,
                "protocol": "dokodemo-door",
                "settings": {
                    # См. комментарий у tproxy-in: без "network" UDP не слушается
                    "network": "tcp,udp",
                    "allowedNetwork": "tcp,udp"
                }
            }
        ]
    }

    # Инбаунд dns-local нужен только тогда, когда системный резолвер направлен в
    # Xray (resolved/dnsmasq/resolv.conf). При mode=none (--no-dns) система на
    # него не смотрит, а сам инбаунд занимал бы порт 5353 — на десктопах его
    # держит mDNS/avahi, и Xray падал бы с "bind: address already in use".
    if DNS_MODE == "none":
        cfg["inbounds"] = [ib for ib in cfg["inbounds"] if ib.get("tag") != "dns-local"]

    # Статистика и API: нужны `xpower-client status` (трафик и активные ноды).
    # Упрощённый режим (api.listen) не требует отдельного inbound и правила
    # роутинга; ключи статистики — outbound>>>tag>>>traffic>>>uplink|downlink.
    if API_ENABLED:
        cfg["stats"] = {}
        cfg["api"] = {
            "tag": "api",
            "listen": f"127.0.0.1:{API_PORT}",
            "services": ["StatsService"],
        }
        cfg["policy"] = {
            "system": {
                "statsInboundUplink": True,
                "statsInboundDownlink": True,
                "statsOutboundUplink": True,
                "statsOutboundDownlink": True,
            }
        }

    return cfg


def write_status(mode: str, servers: int, reason: str) -> None:
    """
    Пишет состояние подписки в ${CONFIG_DIR}/state/status.json — его читает
    `xpower-client status`, чтобы показать режим и причину DIRECT-режима
    (лимит устройств, окончание подписки и т.п.).
    """
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        payload = {
            "updated": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "mode": mode,
            "servers": servers,
            "reason": reason,
        }
        with open(os.path.join(STATE_DIR, "status.json"), "w") as f:
            json.dump(payload, f, indent=2, ensure_ascii=False)
    except Exception as e:
        log_error(f"  [!] Не удалось записать status.json: {e}")


def build_direct_config() -> dict:
    """Создаёт DIRECT-конфиг (без прокси) для режима 'hole'"""
    cfg = base_config()
    cfg["outbounds"] = base_outbounds()
    cfg["routing"] = {
        "domainStrategy": ROUTING_CONFIG["domainStrategy"],
        "rules": build_rules([], direct_mode=True)
    }
    return cfg


def build_dns_outbound() -> dict:
    """Создаёт outbound 'dns-out' с hijack во встроенный DNS"""
    return {
        "protocol": "dns",
        "tag": "dns-out",
        "settings": {
            "rules": [
                {
                    "action": "hijack",
                    "qtype": "1,28"
                }
            ]
        }
    }


def base_outbounds() -> list:
    """
    Базовые outbounds: direct + block (+ dns-out, если есть инбаунд dns-local).
    При mode=none dns-out недостижим (нет ни инбаунда, ни правила), поэтому не
    добавляем его — секция cfg['dns'] при этом остаётся: она нужна routing'у
    (domainStrategy IPOnDemand → резолв доменов для direct_ips/geoip:ru).
    """
    outs = [make_direct_outbound(), make_block_outbound()]
    if DNS_MODE != "none":
        outs.append(build_dns_outbound())
    return outs


def make_direct_outbound() -> dict:
    """Стандартный direct (freedom) outbound"""
    # domainStrategy для freedom перенесён в sockopt: в новых версиях Xray
    # freedom.domainStrategy устарел (предупреждение при старте).
    return {
        "protocol": "freedom",
        "tag": "direct",
        "settings": {},
        "streamSettings": {
            "sockopt": {
                "mark": 2,
                "tcpKeepAliveInterval": 30,
                "domainStrategy": "UseIPv4"
            }
        }
    }


def make_block_outbound() -> dict:
    """Стандартный block outbound: freedom + firewall (blackhole устарел)"""
    return {
        "protocol": "freedom",
        "tag": "block",
        "settings": {
            "firewall": [
                {
                    "action": "block",
                    "reply": {"type": "http"}
                }
            ]
        }
    }


def save_config(cfg: dict, output: str) -> None:
    """Сохраняет конфиг в файл"""
    with open(output, "w") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
    print(f"  ✓ Конфиг сохранён: {output}", file=sys.stderr)


def build_proxy_config(proxy_outbounds: list) -> dict:
    """
    Собирает полный конфиг с прокси, burstObservatory, balancer и routing.
    Используется всеми форматами (unified, json, vless).
    """
    cfg = base_config()
    cfg["outbounds"] = proxy_outbounds + base_outbounds()
    cfg.update(build_burst_observatory(proxy_outbounds))
    routing = {
        "domainStrategy": ROUTING_CONFIG["domainStrategy"],
        "rules": build_rules(proxy_outbounds),
        "balancers": [build_balancer(proxy_outbounds)]
    }
    cfg["routing"] = routing
    return cfg


def print_proxy_summary(proxy_outbounds: list) -> None:
    """Выводит сводку о количестве прокси и балансировщике"""
    print(f"  ✓ Сгенерировано {len(proxy_outbounds)} прокси", file=sys.stderr)
    if len(proxy_outbounds) > 1:
        print(f"  ✓ Балансировщик: {len(proxy_outbounds)} серверов (leastLoad)", file=sys.stderr)
    else:
        tag = proxy_outbounds[0].get("tag", "proxy") if proxy_outbounds else "proxy"
        print(f"  ✓ Выбран сервер: {tag}", file=sys.stderr)
        print(f"  ✓ Балансировщик: 1 сервер + fallback DIRECT", file=sys.stderr)


def build_rules(proxy_outbounds: list, direct_mode: bool = False) -> list:
    """
    Строит правила маршрутизации.
    Использует настройки из settings.json → routing (либо дефолты).
    Если несколько прокси, использует балансировщик.
    Если один прокси, использует прямой outboundTag.
    """
    rules = []

    # Клиентский DNS (от resolved/dnsmasq/resolv.conf) → dns-out (hijack →
    # dns-inbuilt). При mode=none инбаунда dns-local нет — правило не нужно.
    if DNS_MODE != "none":
        rules.append({
            "type": "field",
            "inboundTag": ["dns-local"],
            "outboundTag": "dns-out"
        })

    rules += [
        # Ловим DNS через DoH, которые прошли мимо dnsmasq (от браузера)
        {
            "type": "field",
            "domain": ROUTING_CONFIG["doh_domains"],
            "outboundTag": "direct"
        },
        # Блокировка рекламы
        {
            "type": "field",
            "domain": ROUTING_CONFIG["block_domains"],
            "outboundTag": "block"
        },
        # NTP (порт 123) — напрямую
        {
            "type": "field",
            "port": "123",
            "network": "udp",
            "outboundTag": "direct"
        },
        # QUIC (UDP/443) — блокируем на уровне Xray (VLESS+XTLS не поддерживает UDP)
        {
            "type": "field",
            "port": "443",
            "network": "udp",
            "outboundTag": "block"
        },
        # Локальные и российские IP — напрямую
        {
            "type": "field",
            "ip": ROUTING_CONFIG["direct_ips"],
            "outboundTag": "direct"
        },
        # Локальные и российские домены — напрямую
        {
            "type": "field",
            "domain": ROUTING_CONFIG["direct_domains"],
            "outboundTag": "direct"
        },
    ]
    
    if not direct_mode and proxy_outbounds:
        # Всегда через balancer — даже для одного прокси (observatory следит, fallback на direct)
        rules.append({
            "type": "field",
            "domain": ROUTING_CONFIG["proxy_domains"],
            "balancerTag": "balancer"
        })
        
        rules.append({
            "type": "field",
            "network": "tcp,udp",
            "balancerTag": "balancer"
        })
    else:
        rules.append({
            "type": "field",
            "network": "tcp,udp",
            "outboundTag": "direct"
        })
    
    return rules


def build_balancer(proxy_outbounds: list) -> dict:
    """
    Создаёт конфигурацию балансировщика для нескольких прокси (leastLoad).    
    leastLoad выбирает наиболее стабильные серверы на основе данных burstObservatory.    
    Если все серверы не проходят — fallback на direct.
    """
    selector = [ob["tag"] for ob in proxy_outbounds]
    return {
        "tag": "balancer",
        "selector": selector,
        "strategy": {
            "type": "leastLoad",
        },
        "fallbackTag": "direct"
    }


def build_burst_observatory(proxy_outbounds: list) -> dict:
    """
    Создаёт конфигурацию burstObservatory для мониторинга прокси.
    Используется со стратегией leastLoad.
    
    Пингует connectivitycheck.gstatic.com (Google Connectivity Check) —
    более надёжный endpoint, чем google.com, не троттлится.
    GET вместо HEAD — лучше совместимость с прокси-протоколами.
    Таймаут 15s — с запасом на Reality/TLS handshake.
    """
    subject_selector = [ob["tag"] for ob in proxy_outbounds]
    return {
        "burstObservatory": {
            "subjectSelector": subject_selector,
            "pingConfig": {
                "destination": "http://connectivitycheck.gstatic.com/generate_204",
                "interval": "1m",
                "sampling": 10,
                "timeout": "15s",
                "httpMethod": "GET"
            }
        }
    }


# ============================================
#   ОСНОВНАЯ ФУНКЦИЯ
# ============================================

def parse_args():
    parser = argparse.ArgumentParser(description='Xray config generator for OpenWrt TProxy')
    parser.add_argument('--output', required=True, help='Output config file')
    parser.add_argument('--format', default='unified', help=argparse.SUPPRESS)  # обратная совместимость, не используется
    return parser.parse_args()


def main():
    args = parse_args()
    
    # Загружаем настройки из единого JSON-конфига
    load_settings()
    if DNS_MODE == "none":
        # Системный DNS не перенастраивали (--no-dns): инбаунда dns-local нет
        # вовсе, поэтому порт незачем занимать.
        print(f"  → TProxy: 0.0.0.0:{TPROXY_PORT}; инбаунд dns-local не создаётся"
              f" (системный DNS не перенастраивается)", file=sys.stderr)
    elif DNS_MODE:
        print(f"  → TProxy: 0.0.0.0:{TPROXY_PORT}, локальный DNS: 127.0.0.1:{DNS_LOCAL_PORT}"
              f" ({DNS_MODE})", file=sys.stderr)
    else:
        print(f"  → TProxy: 0.0.0.0:{TPROXY_PORT}, локальный DNS: 127.0.0.1:{DNS_LOCAL_PORT}", file=sys.stderr)
    
    print("  → Обработка унифицированной подписки", file=sys.stderr)
    try:
        data = json.load(sys.stdin)
    except Exception as e:
        log_error(f"Failed to parse unified input: {e}")
        sys.exit(1)
    
    if data.get("hole", False):
        reason = str(data.get("reason") or "срок подписки истёк (сервер 'hole')")
        print(f"  [!] DIRECT-режим (трафик напрямую): {reason}", file=sys.stderr)
        save_config(build_direct_config(), args.output)
        write_status("direct", 0, reason)
        return

    raw_outbounds = data.get("outbounds", [])
    if not raw_outbounds:
        reason = str(data.get("reason") or "в подписке нет рабочих серверов")
        log_error(f"  [!] Нет рабочих серверов — DIRECT-режим: {reason}")
        save_config(build_direct_config(), args.output)
        write_status("direct", 0, reason)
        return

    proxy_outbounds = [normalize_outbound(ob) for ob in raw_outbounds]
    cfg = build_proxy_config(proxy_outbounds)
    print_proxy_summary(proxy_outbounds)
    save_config(cfg, args.output)
    write_status("proxy", len(proxy_outbounds), "")


if __name__ == "__main__":
    main()