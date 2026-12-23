#!/usr/bin/env python3
"""
Xray Subscription Parser for Linux/OpenWrt
Поддерживает два входных формата:
  1. Base64 VLESS (традиционный)
  2. JSON (Happ/Sing-box/Karing/XPower)

Формат определяется автоматически по содержимому подписки, а не по User-Agent
(--ua используется только для запроса подписки и пробрасывается в заголовки).

Унифицированный режим (с --ua):
  Определяет формат по User-Agent, парсит, проверяет hole,
  выводит {"hole": bool, "outbounds": [...]}

Совместимость:
  Без --ua — поведение не меняется (Base64 VLESS, вывод JSON-массива outbounds).
"""
import sys
import base64
import json
import urllib.parse as urlparse
import urllib.request
import re
import argparse


# -----------------------------
# ЛОГИРОВАНИЕ ОШИБОК
# -----------------------------
def log_error(msg: str) -> None:
    """Выводит сообщение об ошибке в stderr"""
    print(msg, file=sys.stderr)


# -----------------------------
# НОРМАЛИЗАЦИЯ ТЕГОВ
# -----------------------------
def normalize_tag(tag: str) -> str:
    tag = urlparse.unquote(tag)
    tag = tag.replace(" ", "_")
    tag = tag.replace("(", "").replace(")", "")
    # Только буквы, цифры, дефис, подчёркивание (без эмодзи во избежание re.error)
    tag = re.sub(r"[^0-9A-Za-zА-Яа-яЁё_\-]", "", tag)
    return tag or "proxy"


# -----------------------------
# ЗАГРУЗКА URL
# -----------------------------
def try_download(data: str) -> tuple[str, bool]:
    """
    Загружает данные по URL, если передан HTTP/HTTPS URL.
    Возвращает (содержимое, успех).
    """
    if not (data.startswith("http://") or data.startswith("https://")):
        return data, True

    try:
        with urllib.request.urlopen(data, timeout=10) as r:
            content = r.read()

            # Проверяем, что это не HTML ошибка
            content_lower = content.lower()
            if b"<html" in content_lower or b"<!doctype" in content_lower:
                log_error(f"Subscription returned HTML, not VLESS: {data}")
                return "", False

            return content.decode("utf-8", errors="replace"), True
    except Exception as e:
        log_error(f"Failed to download subscription: {e}")
        return "", False


# -----------------------------
# УМНОЕ BASE64 (с поддержкой URL-safe)
# -----------------------------
def try_base64_decode(data: str) -> tuple[str, bool]:
    """Декодирует Base64, если это возможно. Возвращает (результат, успех)."""
    data = data.strip()

    # Если уже содержит vless:// — не трогаем
    if "vless://" in data:
        return data, True

    # Конвертируем URL-safe → стандартный Base64
    b64 = data.replace('-', '+').replace('_', '/')

    # Пробуем с padding и без
    for s in (b64, b64 + '=' * (-len(b64) % 4)):
        try:
            decoded = base64.b64decode(s).decode("utf-8", errors="replace")
            if "vless://" in decoded:
                return decoded, True
        except Exception:
            continue

    return data, False


# -----------------------------
# SAFE JSON PARSER FOR extra=
# -----------------------------
def parse_extra_json(extra_raw: str):
    if not extra_raw:
        return None
    try:
        decoded = urlparse.unquote(extra_raw)
        return json.loads(decoded)
    except Exception:
        return None


# -----------------------------
# ПАРСЕР VLESS
# -----------------------------
def parse_vless_uri(uri: str, idx: int):
    parsed = urlparse.urlparse(uri)

    if parsed.scheme.lower() != "vless":
        return None

    user = parsed.username or ""
    host = parsed.hostname or ""
    port = parsed.port or 443

    # ТЕГ
    fragment = parsed.fragment or ""
    tag = normalize_tag(fragment) if fragment else f"proxy-vless-{idx}"

    # QUERY
    q = urlparse.parse_qs(parsed.query)

    def get_param(key, default=None):
        v = q.get(key)
        return v[0] if v else default

    # БАЗОВЫЕ ПОЛЯ
    uuid = user
    encryption = get_param("encryption", "none")
    flow = get_param("flow", None)

    # ТРАНСПОРТ
    network = get_param("type", "tcp").lower()
    if network in ("h2", "http2"):
        network = "http"
    if network not in ("tcp", "ws", "grpc", "http", "xhttp"):
        network = "tcp"

    # SECURITY
    security = get_param("security", "none").lower()
    if security in ("tls", "xtls"):
        security_mode = "tls"
    elif security == "reality":
        security_mode = "reality"
    else:
        security_mode = "none"

    sni = get_param("sni", None)
    fp = get_param("fp", None)
    alpn_raw = get_param("alpn", None)
    alpn = [x.strip() for x in alpn_raw.split(",")] if alpn_raw else None
    allow_insecure = get_param("allowInsecure", "0") in ("1", "true", "yes")

    # REALITY
    pbk = get_param("pbk", None)
    sid = get_param("sid", None)
    spx = get_param("spx", None)

    # WS / HTTP / XHTTP / gRPC
    path = get_param("path", "/")
    host_header = get_param("host", None)
    grpc_service = get_param("serviceName", None) or get_param("grpc-service-name", None)
    xhttp_mode = get_param("mode", None)
    extra_raw = get_param("extra", None)

    # SETTINGS
    user_obj = {"id": uuid, "encryption": encryption}
    if flow:
        user_obj["flow"] = flow

    # Xray 26.12.22+ removed settings.vnext/servers: outbound settings are flat.
    settings = {
        "address": host,
        "port": port,
        "id": user_obj["id"],
        "encryption": user_obj.get("encryption", "none"),
    }
    if flow:
        settings["flow"] = flow

    # STREAM SETTINGS
    stream = {"network": network}

    # TLS / REALITY
    if security_mode == "tls":
        stream["security"] = "tls"
        tls = {}
        if sni:
            tls["serverName"] = sni
        if alpn:
            tls["alpn"] = alpn
        if fp:
            tls["fingerprint"] = fp
        if allow_insecure:
            tls["allowInsecure"] = True
        if tls:
            stream["tlsSettings"] = tls

    elif security_mode == "reality":
        stream["security"] = "reality"
        reality = {}
        if sni:
            reality["serverName"] = sni
        if pbk:
            reality["publicKey"] = pbk
        if sid:
            reality["shortId"] = sid
        if spx:
            reality["spiderX"] = spx
        if fp:
            reality["fingerprint"] = fp
        stream["realitySettings"] = reality

    # NETWORK-SPECIFIC
    if network == "ws":
        ws = {"path": path}
        if host_header:
            ws["headers"] = {"Host": host_header}
        stream["wsSettings"] = ws

    elif network == "grpc":
        grpc = {}
        if grpc_service:
            grpc["serviceName"] = grpc_service
        stream["grpcSettings"] = grpc

    elif network == "http":
        http = {"path": path}
        if host_header:
            http["host"] = [host_header]
        stream["httpSettings"] = http

    elif network == "xhttp":
        xhttp = {"path": path}
        if host_header:
            xhttp["host"] = [host_header]
        if xhttp_mode:
            xhttp["mode"] = xhttp_mode

        extra_obj = parse_extra_json(extra_raw)
        if extra_obj:
            xhttp["extra"] = extra_obj

        stream["xhttpSettings"] = xhttp

    return {
        "tag": tag,
        "protocol": "vless",
        "settings": settings,
        "streamSettings": stream
    }


# ============================================
#   УНИФИЦИРОВАННЫЙ РЕЖИМ (--ua)
# ============================================

def outbound_address(ob: dict) -> str:
    """Адрес outbound'а в новом (плоском) и старом (vnext/servers) формате."""
    try:
        settings = ob.get("settings", {})
        addr = settings.get("address")
        if isinstance(addr, str) and addr:
            return addr
        for key in ("vnext", "servers"):
            items = settings.get(key)
            if isinstance(items, list) and items:
                return str(items[0].get("address", "") or "")
    except Exception:
        pass
    return ""


def flatten_outbound_settings(protocol: str, settings: dict) -> dict:
    """
    Переводит старый формат outbound'ов Xray (VLESS/VMess settings.vnext,
    Trojan/Shadowsocks settings.servers) в плоский settings.
    Начиная с Xray 26.12.22 старый формат удалён и отвергается при загрузке.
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
        # Сохраняем прочие поля settings, если панель их добавила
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


def is_hole(ob: dict) -> bool:
    """Проверяет, является ли outbound сигналом hole (окончание подписки)"""
    return outbound_address(ob) == "hole"


def is_placeholder(ob: dict) -> bool:
    """
    Проверяет, является ли outbound заглушкой.
    Критерии: address=0.0.0.0/127.0.0.1/hole, port=1, UUID=000...
    """
    try:
        settings = flatten_outbound_settings(
            (ob.get("protocol") or "").lower(), ob.get("settings", {}))
        addr = settings.get("address", "")
        if addr in ("0.0.0.0", "127.0.0.1", "hole"):
            return True
        if str(settings.get("port", 0)) == "1":
            return True
        uid = settings.get("id") or settings.get("uuid") or ""
        if uid == "00000000-0000-0000-0000-000000000000":
            return True
    except Exception:
        pass
    return False


def to_xray_outbound(ob: dict):
    """
    Приводит outbound к формату Xray 26.12.22+ (плоский settings).

    Панели (Happ/sing-box-совместимые) уже отдают плоский settings:
        {"id": ..., "flow": ..., "address": ..., "port": ...}
    а старые Xray-подписки — вложенный:
        {"vnext": [{"address": ..., "port": ..., "users": [...]}]}
    Второй вариант с 26.12.22 отвергается загрузчиком конфигурации.

    Возвращает None, если адреса нет вовсе (нерабочий outbound).
    """
    protocol = (ob.get("protocol") or "").lower()
    settings = ob.get("settings")
    if not isinstance(settings, dict):
        return ob

    if "vnext" in settings or "servers" in settings:
        ob["settings"] = flatten_outbound_settings(protocol, settings)
        return ob

    addr = settings.get("address")
    if not addr:
        return None

    try:
        port = int(settings.get("port") or 0)
    except (TypeError, ValueError):
        port = 0

    if protocol in ("vless", "vmess"):
        if not (settings.get("id") or settings.get("uuid")):
            return None
        ob["settings"] = flatten_outbound_settings(protocol, settings)
        flat = ob["settings"]
        if not flat.get("port"):
            flat["port"] = port or 443
        if not flat.get("uuid") and not flat.get("id"):
            return None
        if "uuid" in flat and "id" not in flat:
            flat["id"] = flat.pop("uuid")
        if protocol == "vless":
            flat.setdefault("encryption", "none")
        return ob

    if protocol == "trojan":
        ob["settings"] = flatten_outbound_settings(protocol, settings)
        flat = ob["settings"]
        if not flat.get("port"):
            flat["port"] = port or 443
        flat.setdefault("password", "")
        return ob

    if protocol == "shadowsocks":
        ob["settings"] = flatten_outbound_settings(protocol, settings)
        flat = ob["settings"]
        if not flat.get("port"):
            flat["port"] = port or 8388
        flat.setdefault("method", "aes-256-gcm")
        flat.setdefault("password", "")
        return ob

    return ob


def parse_json_subscription(raw_data: str, remarks_filter: str = '') -> dict:
    """
    Парсит JSON-подписку (Happ/Sing-box/XPower формат).
    Возвращает {"hole": bool, "reason": str, "outbounds": [...]}.

    reason заполняется, когда рабочих серверов нет: панели сообщают причину
    (лимит устройств, окончание подписки и т.п.) в remarks профилей-заглушек —
    без этого пользователь видит только «нет прокси — DIRECT».
    """
    try:
        data = json.loads(raw_data)
    except Exception as e:
        log_error(f"Failed to parse JSON subscription: {e}")
        return {"hole": False, "reason": "не удалось разобрать JSON подписки", "outbounds": []}

    if isinstance(data, dict):
        data = [data]
    if not isinstance(data, list):
        log_error("Unexpected JSON structure (expected list or dict)")
        return {"hole": False, "reason": "неожиданная структура JSON подписки", "outbounds": []}

    # Один проход: hole, фильтрация, извлечение
    hole = False
    all_outbounds = []
    seen_tags = set()
    found_profile = False
    # remarks профилей, в которых не оказалось ни одного рабочего сервера
    stub_remarks = []

    for config in data:
        config_remarks = config.get("remarks", "")

        if remarks_filter:
            if remarks_filter.lower() not in config_remarks.lower():
                print(f"  → Пропускаем профиль: {config_remarks}", file=sys.stderr)
                continue

        found_profile = True
        print(f"  → Используем профиль: {config_remarks}", file=sys.stderr)

        used_before = len(all_outbounds)

        for ob in config.get("outbounds", []):
            # Проверка hole (сигнал окончания подписки)
            if is_hole(ob):
                hole = True
                continue

            # Пропускаем служебные outbounds.
            # loopback — тестовый выход провайдера (трафик заворачивается назад),
            # в балансировщике он гарантированно ломает соединения.
            protocol = ob.get("protocol", "")
            if protocol in ("freedom", "blackhole", "dns", "loopback"):
                continue

            # Пропускаем заглушки (невалидные серверы)
            if is_placeholder(ob):
                print(f"  → Пропускаем заглушку: {outbound_address(ob)}", file=sys.stderr)
                continue

            # "Плоский" (sing-box/Happ) settings → формат Xray
            raw_tag = ob.get("tag", "") or "proxy"
            ob = to_xray_outbound(ob)
            if ob is None:
                print(f"  → Пропускаем outbound без адреса: {raw_tag}", file=sys.stderr)
                continue

            # Нормализуем тег
            tag = ob.get("tag", "") or "proxy"
            tag = normalize_tag(tag)
            counter = 2
            base_tag = tag
            while tag in seen_tags:
                tag = normalize_tag(f"{base_tag}-{counter}")
                counter += 1
            ob["tag"] = tag
            seen_tags.add(tag)

            all_outbounds.append(ob)

        # В профиле не оказалось ни одного рабочего сервера — значит это
        # сообщение панели (например, «Достигнут лимит устройств»)
        if len(all_outbounds) == used_before and str(config_remarks).strip():
            stub_remarks.append(str(config_remarks).strip())

    if remarks_filter and not found_profile:
        print(f"  [X] Профиль с remarks '{remarks_filter}' не найден!", file=sys.stderr)
        print(f"  → Доступные профили:", file=sys.stderr)
        for config in data:
            print(f"      - {config.get('remarks', '')}", file=sys.stderr)

    # Причина DIRECT-режима (показывается в `xpower-client status`)
    reason = ""
    if not all_outbounds:
        parts = []
        if hole:
            parts.append("срок подписки истёк (сервер 'hole')")
        if stub_remarks:
            unique = list(dict.fromkeys(stub_remarks))
            parts.append("панель вернула профили-сообщения: " + "; ".join(unique))
        reason = "; ".join(parts) if parts else "в подписке нет рабочих серверов"

    return {"hole": hole, "reason": reason, "outbounds": all_outbounds}


def detect_format(data: str) -> str:
    """
    Автоопределение формата подписки по содержимому (не по User-Agent).
    Возвращает 'json' или 'vless'.
    """
    # Пробуем JSON — если структура похожа на подписку
    try:
        parsed = json.loads(data)
        # Happ/Sing-box: [{"outbounds": [...]}, ...]
        if isinstance(parsed, list) and len(parsed) > 0:
            for item in parsed:
                if isinstance(item, dict) and "outbounds" in item:
                    return "json"
        # Одиночный объект с outbounds
        if isinstance(parsed, dict) and "outbounds" in parsed:
            return "json"
    except (json.JSONDecodeError, ValueError):
        pass

    # Не JSON → Base64 VLESS (или уже vless://)
    return "vless"


def unified_main():
    """
    Унифицированный режим: автоопределяет формат по содержимому, парсит подписку,
    выводит {"hole": bool, "outbounds": [...]}.
    """
    parser = argparse.ArgumentParser(description='Xray subscription parser (unified)')
    parser.add_argument('--ua', required=True, help='User-Agent used for subscription request')
    parser.add_argument('--remarks', default='', help='Filter by tag/remarks')
    args = parser.parse_args()

    raw = sys.stdin.read().strip()
    if not raw:
        log_error("Empty input")
        print(json.dumps({"hole": False, "reason": "пустой ответ подписки", "outbounds": []}))
        sys.exit(1)

    # Загружаем по URL, если нужно
    data, success = try_download(raw)
    if not success or not data:
        log_error("Failed to download subscription")
        print(json.dumps({"hole": False, "reason": "не удалось скачать подписку", "outbounds": []}))
        sys.exit(1)

    fmt = detect_format(data)

    if fmt == "json":
        # --- JSON формат (Happ/Sing-box/XPower) ---
        print(f"  → Определён JSON формат подписки", file=sys.stderr)
        result = parse_json_subscription(data, args.remarks)
    else:
        # --- Base64 VLESS формат ---
        print("  → Определён Base64 VLESS формат подписки", file=sys.stderr)

        data, decoded = try_base64_decode(data)
        if not decoded:
            # Не ошибка: отдаём DIRECT-режим с причиной, чтобы пользователь
            # видел её в `xpower-client status`, а не «Error парсера»
            log_error("Failed to decode Base64 (no vless:// found)")
            print(json.dumps({"hole": False,
                              "reason": "подписка не распознана: ни JSON, ни Base64 с vless",
                              "outbounds": []}))
            sys.exit(0)

        if "vless://" not in data:
            log_error("No vless:// URIs found in subscription")
            print(json.dumps({"hole": False,
                              "reason": "в подписке нет vless-серверов",
                              "outbounds": []}))
            sys.exit(0)

        lines = [l.strip() for l in data.splitlines() if l.strip()]
        outbounds = []
        hole = False
        idx = 0

        for line in lines:
            if line.startswith("vless://"):
                ob = parse_vless_uri(line, idx)
                if ob:
                    if is_hole(ob):
                        hole = True
                        continue
                    if is_placeholder(ob):
                        print(f"  → Пропускаем заглушку: {outbound_address(ob)}", file=sys.stderr)
                        continue
                    outbounds.append(ob)
                    idx += 1

        # Фильтрация по remarks (для VLESS — по тегу)
        if args.remarks:
            filtered = [ob for ob in outbounds
                        if args.remarks.lower() in ob.get("tag", "").lower()]
            if filtered:
                print(f"  → Фильтр '{args.remarks}': {len(filtered)} из {len(outbounds)} прокси", file=sys.stderr)
                outbounds = filtered
            else:
                print(f"  [!] Фильтр '{args.remarks}' не совпал ни с одним прокси", file=sys.stderr)
                print(f"  → Доступные теги:", file=sys.stderr)
                for ob in outbounds:
                    print(f"      - {ob.get('tag', '?')}", file=sys.stderr)

        if not outbounds:
            log_error("No valid vless:// URIs parsed")

        # Причина DIRECT-режима для `xpower-client status`
        reason = ""
        if not outbounds:
            reason = ("срок подписки истёк (сервер 'hole')" if hole
                      else "все серверы в подписке — заглушки (лимит устройств или неактивная подписка)")

        result = {"hole": hole, "reason": reason, "outbounds": outbounds}

    print(json.dumps(result, indent=2, ensure_ascii=False))


# ================================================
#   СТАРЫЙ РЕЖИМ (без --ua) — обратная совместимость
# ================================================
def main():
    raw = sys.stdin.read().strip()
    if not raw:
        log_error("Empty input")
        print("[]")
        sys.exit(1)

    # Загружаем по URL, если нужно
    data, success = try_download(raw)
    if not success or not data:
        log_error("Failed to download subscription")
        print("[]")
        sys.exit(1)

    # Пробуем декодировать Base64
    data, decoded = try_base64_decode(data)
    if not decoded:
        log_error("Failed to decode Base64 (no vless:// found after decoding)")
        print("[]")
        sys.exit(1)

    # Проверяем, что в данных есть vless://
    if "vless://" not in data:
        log_error("No vless:// URIs found in subscription")
        print("[]")
        sys.exit(1)

    lines = [l.strip() for l in data.splitlines() if l.strip()]

    outbounds = []
    idx = 0

    for line in lines:
        if line.startswith("vless://"):
            ob = parse_vless_uri(line, idx)
            if ob:
                outbounds.append(ob)
                idx += 1

    if not outbounds:
        log_error("No valid vless:// URIs parsed")
        print("[]")
        sys.exit(1)

    print(json.dumps(outbounds, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    # Если передан --ua → унифицированный режим
    if "--ua" in sys.argv:
        unified_main()
    else:
        main()