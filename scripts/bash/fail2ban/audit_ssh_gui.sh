#!/bin/bash
# ==============================================================================
# PVE-SENTINEL: Audit & Protection Script
# Retroactive Enforcement + Threat Intelligence Reporting per Proxmox VE
# ==============================================================================

# ------------------------------------------------------------------------------
# CONFIGURAZIONE (valori predefiniti)
# ------------------------------------------------------------------------------
# I valori reali, in particolare i destinatari email, NON vanno scritti qui ma
# nel file di configurazione esterno (vedi README.md), cercato in quest'ordine:
#   1. /etc/fail2ban/sentinel.conf
#   2. sentinel.conf nella cartella dello script

# Destinatari del report (separati da spazio): ognuno riceve un'email singola
# con il proprio indirizzo nel campo To:
EMAILS=""

# Soglia di tentativi falliti (totale storico SSH + GUI) oltre la quale lo script
# forza il ban retroattivo. Vuoto = usa la "maxretry" delle jail Fail2Ban (3).
BAN_THRESHOLD=""

# Jail di Fail2Ban (devono corrispondere a quelle definite in jail.local)
SSH_JAIL="sshd"
GUI_JAIL="proxmox"

# Unit systemd del server SSH (su Debian / Proxmox VE e' ssh.service)
SSH_UNIT="ssh.service"

# ------------------------------------------------------------------------------
# PERCORSI E FUNZIONI DI SUPPORTO
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_PATHS=("/etc/fail2ban/sentinel.conf" "$SCRIPT_DIR/sentinel.conf")
JSON_HISTORY="$SCRIPT_DIR/attack_history.json"
WHITELIST_PRIMARY="/etc/fail2ban/whitelist.txt"
WHITELIST_FALLBACK="$SCRIPT_DIR/whitelist.txt"
LOCK_FILE="/run/pve-sentinel.lock"

# Storico e report contengono dati di sicurezza: leggibili solo da root
umask 077

# Colori solo su terminale: nel journal di systemd (avvio dal timer) i codici
# ANSI comparirebbero come testo
if [ -t 1 ] && [ -t 2 ]; then
    C_OK=$'\e[32m'; C_WARN=$'\e[33m'; C_ERR=$'\e[31m'; C_END=$'\e[0m'
else
    C_OK=""; C_WARN=""; C_ERR=""; C_END=""
fi
msg_ok()   { printf '%s[+] %s%s\n' "$C_OK" "$*" "$C_END"; }
msg_warn() { printf '%s[!] %s%s\n' "$C_WARN" "$*" "$C_END" >&2; }
msg_err()  { printf '%s[-] %s%s\n' "$C_ERR" "$*" "$C_END" >&2; }

# ------------------------------------------------------------------------------
# CONTROLLI PRELIMINARI: PRIVILEGI DI ROOT E ISTANZA UNICA
# ------------------------------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
    msg_err "Lo script richiede i privilegi di root (journalctl, fail2ban-client, apt)."
    exit 1
fi

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    msg_err "Un'altra istanza di PVE Sentinel e' gia' in esecuzione."
    exit 1
fi

# ------------------------------------------------------------------------------
# CARICAMENTO DEL FILE DI CONFIGURAZIONE ESTERNO
# ------------------------------------------------------------------------------
CONFIG_FILE=""
for f in "${CONFIG_PATHS[@]}"; do
    if [ -f "$f" ]; then CONFIG_FILE="$f"; break; fi
done

if [ -z "$CONFIG_FILE" ]; then
    msg_warn "Nessun file di configurazione trovato (${CONFIG_PATHS[*]}): uso i valori predefiniti, nessuna email verra' inviata."
else
    # Il file viene eseguito come root: deve appartenere a root e non essere
    # scrivibile da gruppo/altri, altrimenti chiunque potrebbe iniettare comandi
    if [ "$(stat -c '%u' "$CONFIG_FILE")" != "0" ] || [ -n "$(find "$CONFIG_FILE" -perm /022)" ]; then
        msg_err "$CONFIG_FILE deve appartenere a root e non essere scrivibile da gruppo/altri (chown root:root; chmod 600)."
        exit 1
    fi
    # shellcheck source=/dev/null
    . "$CONFIG_FILE"
    # Tollera file modificati su Windows (fine riga CRLF)
    for var in EMAILS BAN_THRESHOLD SSH_JAIL GUI_JAIL SSH_UNIT; do
        printf -v "$var" '%s' "${!var//$'\r'/}"
    done
    msg_ok "Configurazione caricata da $CONFIG_FILE"
fi

# ------------------------------------------------------------------------------
# VERIFICA E INSTALLAZIONE AUTOMATICA DELLE DIPENDENZE (DEBIAN / PROXMOX VE)
# ------------------------------------------------------------------------------
REQUIRED_PACKAGES=("python3" "geoip-bin" "mutt" "fail2ban" "postfix")
# Database GeoIP: senza di esso le nazioni restano "Unknown" (non blocca lo script)
OPTIONAL_PACKAGES=("geoip-database")

is_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "ok installed"
}

MISSING_REQUIRED=()
MISSING_OPTIONAL=()
for pkg in "${REQUIRED_PACKAGES[@]}"; do
    is_installed "$pkg" || MISSING_REQUIRED+=("$pkg")
done
for pkg in "${OPTIONAL_PACKAGES[@]}"; do
    is_installed "$pkg" || MISSING_OPTIONAL+=("$pkg")
done

if [ ${#MISSING_REQUIRED[@]} -ne 0 ] || [ ${#MISSING_OPTIONAL[@]} -ne 0 ]; then
    ALL_MISSING=("${MISSING_REQUIRED[@]}" "${MISSING_OPTIONAL[@]}")
    msg_warn "Pacchetti mancanti: ${ALL_MISSING[*]} - installazione automatica in corso..."
    export DEBIAN_FRONTEND=noninteractive
    # Su Proxmox senza sottoscrizione il repository enterprise fa fallire "update":
    # non e' bloccante, i pacchetti arrivano dai repository Debian.
    apt-get update -qq || msg_warn "apt-get update ha segnalato errori: provo comunque l'installazione"

    if [ ${#MISSING_REQUIRED[@]} -ne 0 ]; then
        if ! apt-get install -y -qq "${MISSING_REQUIRED[@]}" >/dev/null; then
            msg_err "Installazione non riuscita. Esegui manualmente: apt update && apt install -y ${MISSING_REQUIRED[*]}"
            exit 1
        fi
        msg_ok "Pacchetti installati: ${MISSING_REQUIRED[*]}"
    fi

    if [ ${#MISSING_OPTIONAL[@]} -ne 0 ]; then
        if apt-get install -y -qq "${MISSING_OPTIONAL[@]}" >/dev/null; then
            msg_ok "Pacchetti installati: ${MISSING_OPTIONAL[*]}"
        else
            msg_warn "Pacchetti opzionali non installati: ${MISSING_OPTIONAL[*]} (geolocalizzazione non disponibile)"
        fi
    fi
fi

if ! fail2ban-client ping >/dev/null 2>&1; then
    msg_warn "Fail2Ban non risponde: il report verra' generato ma non potra' essere applicato alcun ban (verifica con: systemctl status fail2ban)."
fi

# ------------------------------------------------------------------------------
# 1-5. ANALISI INCREMENTALE, WHITELIST, GEOIP, BAN RETROATTIVO E REPORT HTML
# ------------------------------------------------------------------------------
REPORT_DIR="$(mktemp -d /tmp/pve_sentinel.XXXXXX)" || { msg_err "Impossibile creare la cartella temporanea del report."; exit 1; }
REPORT_HTML="$REPORT_DIR/pve_sentinel_$(date +"%d%m%Y-%H%M").html"

SENTINEL_HISTORY="$JSON_HISTORY" \
SENTINEL_REPORT="$REPORT_HTML" \
SENTINEL_WHITELIST="$WHITELIST_PRIMARY" \
SENTINEL_WHITELIST_FALLBACK="$WHITELIST_FALLBACK" \
SENTINEL_SSH_JAIL="$SSH_JAIL" \
SENTINEL_GUI_JAIL="$GUI_JAIL" \
SENTINEL_SSH_UNIT="$SSH_UNIT" \
SENTINEL_BAN_THRESHOLD="$BAN_THRESHOLD" \
python3 - <<'PYEOF'
import html
import ipaddress
import json
import os
import re
import shutil
import socket
import string
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timedelta

# ---------------------------------------------------------------------------
# Parametri (passati dallo script bash tramite variabili d'ambiente)
# ---------------------------------------------------------------------------
ENV = os.environ
HISTORY_PATH = ENV["SENTINEL_HISTORY"]
REPORT_PATH = ENV["SENTINEL_REPORT"]
WHITELIST_CANDIDATES = [p for p in (ENV.get("SENTINEL_WHITELIST"), ENV.get("SENTINEL_WHITELIST_FALLBACK")) if p]
SSH_JAIL = ENV.get("SENTINEL_SSH_JAIL") or "sshd"
GUI_JAIL = ENV.get("SENTINEL_GUI_JAIL") or "proxmox"
SSH_UNIT = ENV.get("SENTINEL_SSH_UNIT") or "ssh.service"
GUI_UNITS = ("pvedaemon.service", "pveproxy.service")
BAN_THRESHOLD_CFG = (ENV.get("SENTINEL_BAN_THRESHOLD") or "").strip()

GEO_MAX_PER_RUN = 5000  # lookup GeoIP per esecuzione: gli IP restanti alla successiva
USERS_KEEP = 500        # nomi utente conservati nello storico per ciascun servizio
BAN_CHUNK = 100         # IP per singola chiamata "fail2ban-client set <jail> banip"
LOOPBACK = [ipaddress.ip_network("127.0.0.0/8"), ipaddress.ip_network("::1/128")]

# sshd:      "Failed password for [invalid user ]<utente> from <ip> port <n> ssh2"
# pvedaemon: "authentication failure; rhost=::ffff:<ip> user=<utente> msg=..."
#            "<root@pam> successful auth for user '<utente>'"
# Il nome utente e' scelto da chi tenta l'accesso: IP ed esito vengono letti solo da
# posizioni che non puo' controllare (inizio del messaggio, ultimo " from <ip> port")
SSH_FAIL_RE = re.compile(r"^Failed (?:password|keyboard-interactive/pam) for (?:invalid user )?(?P<user>.*) from (?P<ip>\S+) port \d+")
SSH_OK_RE = re.compile(r"^Accepted \S+ for ")
GUI_FAIL_RE = re.compile(r"^authentication failure; rhost=(?P<ip>\S+) user=(?P<user>.*?)(?: msg=|$)")
GUI_OK_MARK = "successful auth for user"

NOW = datetime.now()
TODAY = NOW.strftime("%Y-%m-%d")


def log(message):
    print(message, file=sys.stderr, flush=True)


def run(cmd, timeout=600):
    """Esegue un comando e restituisce (returncode, stdout, stderr) senza sollevare eccezioni."""
    try:
        res = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, "", str(exc)
    return res.returncode, res.stdout, res.stderr


def norm_ip(text):
    """IP normalizzato (IPv4-mapped ::ffff:a.b.c.d -> a.b.c.d) oppure None se non valido."""
    try:
        ip = ipaddress.ip_address(str(text).strip().strip("[]"))
    except ValueError:
        return None
    if ip.version == 6 and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return ip


def ip_key(text):
    ip = norm_ip(text)
    return str(ip) if ip is not None else str(text).strip()


def esc(value):
    return html.escape(str(value), quote=True)


# ---------------------------------------------------------------------------
# Fail2Ban
# ---------------------------------------------------------------------------
def f2b(*args):
    return run(["fail2ban-client", *args])


def jail_banned(jail):
    """IP attualmente bannati nella jail, None se la jail non e' disponibile."""
    rc, out, _ = f2b("status", jail)
    if rc != 0:
        return None
    for line in out.splitlines():
        if "Banned IP list:" in line:
            return {ip_key(item) for item in line.split("Banned IP list:", 1)[1].split()}
    return set()


def jail_value(jail, key):
    rc, out, _ = f2b("get", jail, key)
    return out.strip() if rc == 0 else ""


def jail_ignoreip(jail):
    rc, out, _ = f2b("get", jail, "ignoreip")
    if rc != 0:
        return []
    return [line.strip()[2:].strip() for line in out.splitlines() if line.strip().startswith(("|-", "`-"))]


def fmt_duration(value):
    try:
        seconds = int(float(value))
    except (TypeError, ValueError):
        return "n/d"
    if seconds < 0:
        return "permanente"
    if seconds and seconds % 3600 == 0:
        return f"{seconds // 3600}h"
    if seconds and seconds % 60 == 0:
        return f"{seconds // 60}m"
    return f"{seconds}s"


# ---------------------------------------------------------------------------
# Storico persistente (attack_history.json)
# ---------------------------------------------------------------------------
def empty_history():
    return {"version": 2, "last_timestamp": "", "journal_cursor": "", "daily": {}, "ips": {},
            "users": {"ssh": {}, "gui": {}}, "ssh_ok": 0, "gui_ok": 0}


def load_history():
    """Carica lo storico, compatibile con il formato delle versioni precedenti."""
    if not os.path.exists(HISTORY_PATH):
        return empty_history()
    try:
        with open(HISTORY_PATH, encoding="utf-8") as fh:
            data = json.load(fh)
        if not isinstance(data, dict):
            raise ValueError("struttura JSON inattesa")
    except (OSError, ValueError) as exc:
        backup = f"{HISTORY_PATH}.corrupted-{NOW:%Y%m%d%H%M%S}"
        try:
            shutil.move(HISTORY_PATH, backup)
        except OSError:
            backup = "non salvata"
        log(f"[!] Storico {HISTORY_PATH} illeggibile ({exc}): riparto da zero (copia: {backup})")
        return empty_history()
    for key, default in empty_history().items():
        if not isinstance(data.get(key), type(default)):
            data[key] = default
    for service in ("ssh", "gui"):
        if not isinstance(data["users"].get(service), dict):
            data["users"][service] = {}
    for ip in list(data["ips"]):
        info = data["ips"][ip]
        if not isinstance(info, dict):
            del data["ips"][ip]
            continue
        for key, default in (("count", 0), ("ssh", 0), ("gui", 0), ("country", "Unknown")):
            info.setdefault(key, default)
        info.setdefault("geo_done", info["country"] != "Unknown")
    data["version"] = 2
    return data


def save_history(data):
    data["last_timestamp"] = NOW.strftime("%Y-%m-%d %H:%M:%S")
    tmp_path = HISTORY_PATH + ".tmp"
    with open(tmp_path, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2, ensure_ascii=False)
    os.replace(tmp_path, HISTORY_PATH)


# ---------------------------------------------------------------------------
# Whitelist
# ---------------------------------------------------------------------------
def load_whitelist():
    """Cerca prima /etc/fail2ban/whitelist.txt, poi whitelist.txt nella cartella dello script."""
    path = next((p for p in WHITELIST_CANDIDATES if os.path.isfile(p)), None)
    entries = []
    if path is None:
        log(f"[WHITELIST] Nessun file whitelist trovato ({', '.join(WHITELIST_CANDIDATES)}): ban abilitati normalmente")
        return None, entries
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for lineno, raw in enumerate(fh, 1):
                value = raw.split("#", 1)[0].strip()  # commenti interi o a fine riga
                if not value:
                    continue
                try:
                    entries.append((value, ipaddress.ip_network(value, strict=False)))
                except ValueError:
                    log(f"[WHITELIST] ⚠️  Riga {lineno} non valida, ignorata: {value}")
    except OSError as exc:
        log(f"[WHITELIST] ⚠️  Impossibile leggere {path}: {exc}")
    log(f"[WHITELIST] {len(entries)} voci caricate da {path}")
    return path, entries


# ---------------------------------------------------------------------------
# Journal (lettura incrementale tramite cursore)
# ---------------------------------------------------------------------------
def read_journal(handler, after_cursor="", since=""):
    """Legge in streaming il journal di SSH e Web GUI: (rc, righe, ultimo cursore, errori)."""
    cmd = ["journalctl", "--no-pager", "--quiet", "--output=json", "--output-fields=MESSAGE,_SYSTEMD_UNIT"]
    if after_cursor:
        cmd.append("--after-cursor=" + after_cursor)
    elif since:
        cmd += ["--since", since]
    cmd += ["_SYSTEMD_UNIT=" + SSH_UNIT] + ["_SYSTEMD_UNIT=" + unit for unit in GUI_UNITS]
    processed, last_cursor = 0, ""
    with tempfile.TemporaryFile(mode="w+", encoding="utf-8", errors="replace") as err:
        try:
            proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=err,
                                    text=True, encoding="utf-8", errors="replace")
        except OSError as exc:
            return 1, 0, "", str(exc)
        with proc.stdout:
            for line in proc.stdout:
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                last_cursor = entry.get("__CURSOR") or last_cursor
                handler(entry)
                processed += 1
        rc = proc.wait()
        err.seek(0)
        return rc, processed, last_cursor, err.read().strip()


data = load_history()
new_hits = {}                      # IP -> nuovi tentativi falliti in questa esecuzione
new_counts = {"ssh": 0, "gui": 0}  # nuovi tentativi falliti per servizio
whitelist_hits = {}                # IP in whitelist -> tentativi ignorati
whitelist_networks = []
_wl_cache = {}


def is_whitelisted(ip):
    key = str(ip)
    if key not in _wl_cache:
        _wl_cache[key] = any(ip in net for net in whitelist_networks)
    return _wl_cache[key]


def handle_entry(entry):
    unit = entry.get("_SYSTEMD_UNIT")
    if unit == SSH_UNIT:
        service = "ssh"
    elif unit in GUI_UNITS:
        service = "gui"
    else:
        return
    message = entry.get("MESSAGE")
    if isinstance(message, list):  # messaggio binario serializzato come lista di byte
        try:
            message = bytes(message).decode("utf-8", "replace")
        except (TypeError, ValueError):
            return
    if not isinstance(message, str):
        return

    if service == "ssh":
        if SSH_OK_RE.match(message):
            data["ssh_ok"] += 1
            return
        match = SSH_FAIL_RE.match(message)
    else:
        # Prima il fallimento: un nome utente che contiene il testo del login
        # riuscito non deve far passare un tentativo fallito per un accesso
        match = GUI_FAIL_RE.match(message)
        if not match:
            if GUI_OK_MARK in message:
                data["gui_ok"] += 1
            return
    if not match:
        return

    ip = norm_ip(match.group("ip"))
    if ip is None:
        return
    key = str(ip)
    if is_whitelisted(ip):  # bypass totale: non conteggiato e mai bannato
        whitelist_hits[key] = whitelist_hits.get(key, 0) + 1
        return

    try:
        day = datetime.fromtimestamp(int(entry["__REALTIME_TIMESTAMP"]) / 1e6).strftime("%Y-%m-%d")
    except (KeyError, TypeError, ValueError, OverflowError, OSError):
        day = TODAY
    daily = data["daily"].setdefault(day, {"ssh": 0, "gui": 0})
    daily[service] = daily.get(service, 0) + 1

    info = data["ips"].setdefault(key, {"count": 0, "ssh": 0, "gui": 0, "country": "Unknown", "geo_done": False})
    info["count"] += 1
    info[service] += 1

    user = match.group("user").strip() or "(vuoto)"
    users = data["users"][service]
    users[user] = users.get(user, 0) + 1

    new_hits[key] = new_hits.get(key, 0) + 1
    new_counts[service] += 1


# ---------------------------------------------------------------------------
# 1. Fail2Ban: jail disponibili, ban attivi, policy e ignoreip
# ---------------------------------------------------------------------------
jails = {}
f2b_ignoreip = []
for jail in dict.fromkeys((SSH_JAIL, GUI_JAIL)):
    banned = jail_banned(jail)
    if banned is None:
        log(f"[!] Jail '{jail}' non disponibile (Fail2Ban spento o jail non configurata): nessun ban su questa jail")
        continue
    jails[jail] = {"banned": banned,
                   "maxretry": jail_value(jail, "maxretry"),
                   "findtime": jail_value(jail, "findtime"),
                   "bantime": jail_value(jail, "bantime")}
    for entry in jail_ignoreip(jail):
        if entry not in f2b_ignoreip:
            f2b_ignoreip.append(entry)

# ---------------------------------------------------------------------------
# 2. Whitelist effettiva: whitelist.txt + ignoreip di Fail2Ban + loopback
# ---------------------------------------------------------------------------
wl_path, wl_entries = load_whitelist()
whitelist_networks.extend(net for _, net in wl_entries)
whitelist_networks.extend(LOOPBACK)
for entry in f2b_ignoreip:
    try:
        whitelist_networks.append(ipaddress.ip_network(entry, strict=False))
    except ValueError:
        pass  # nomi DNS negli ignoreip: li gestisce direttamente Fail2Ban

# ---------------------------------------------------------------------------
# 3. Analisi incrementale del journal (completa al primo avvio)
# ---------------------------------------------------------------------------
cursor = data.get("journal_cursor", "")
since = "" if cursor else data.get("last_timestamp", "")
if not cursor and not since:
    log("[*] Primo avvio: analisi completa dello storico del journal (Deep History)...")
rc, processed, last_cursor, err = read_journal(handle_entry, after_cursor=cursor, since=since)
if rc != 0 and processed == 0 and cursor:
    log(f"[!] Cursore del journal non utilizzabile ({err or 'rc=' + str(rc)}): riprendo dalla data dell'ultima analisi")
    rc, processed, last_cursor, err = read_journal(handle_entry, since=data.get("last_timestamp", ""))
if rc != 0 and processed == 0:
    log(f"[-] Lettura del journal non riuscita: {err or 'rc=' + str(rc)}")
    sys.exit(1)
if rc != 0:
    log(f"[!] journalctl ha segnalato errori (righe lette comunque: {processed}): {err}")
if last_cursor:
    data["journal_cursor"] = last_cursor
log(f"[*] Journal: {processed} nuove righe analizzate, tentativi falliti SSH={new_counts['ssh']} GUI={new_counts['gui']}")

for service in ("ssh", "gui"):
    users = data["users"][service]
    if len(users) > USERS_KEEP:
        data["users"][service] = dict(sorted(users.items(), key=lambda kv: kv[1], reverse=True)[:USERS_KEEP])

# ---------------------------------------------------------------------------
# 4. GeoIP con cache nello storico: ogni IP viene risolto una sola volta
# ---------------------------------------------------------------------------
def geolocate(ip):
    """Nazione dell'IP, "Unknown" se non presente nel database, None se il lookup non e' riuscito."""
    tool = "geoiplookup6" if ":" in ip else "geoiplookup"
    _, out, _ = run([tool, ip], timeout=15)
    for line in out.splitlines():
        label, sep, value = line.partition(":")
        if not sep or "Country" not in label:
            continue
        value = value.strip()
        if "," not in value:  # es. "IP Address not found"
            return "Unknown"
        return value.split(",", 1)[1].strip() or "Unknown"  # "IT, Italy" -> "Italy"
    return None


pending = []
for ip, info in data["ips"].items():
    if info.get("geo_done"):
        continue
    if norm_ip(ip) is None:
        info["geo_done"] = True
        continue
    pending.append(ip)
pending.sort(key=lambda ip: data["ips"][ip]["count"], reverse=True)

resolved = failures = 0
for ip in pending[:GEO_MAX_PER_RUN]:
    country = geolocate(ip)
    if country is None:
        failures += 1
        if failures >= 10 and resolved == 0:
            log("[!] geoiplookup non restituisce risultati (database GeoIP assente? apt install geoip-database): geolocalizzazione rimandata")
            break
        continue
    data["ips"][ip]["country"] = country
    data["ips"][ip]["geo_done"] = True
    resolved += 1
if len(pending) > GEO_MAX_PER_RUN:
    log(f"[*] GeoIP: {len(pending) - GEO_MAX_PER_RUN} IP verranno geolocalizzati nelle prossime esecuzioni")

save_history(data)

# ---------------------------------------------------------------------------
# 5. Whitelist: rimozione dei ban esistenti e log dei tentativi ignorati
# ---------------------------------------------------------------------------
unbanned = []
for jail, info in jails.items():
    for ip in sorted(info["banned"]):
        ip_obj = norm_ip(ip)
        if ip_obj is None or not is_whitelisted(ip_obj):
            continue
        rc, _, err = f2b("set", jail, "unbanip", ip)
        if rc == 0:
            info["banned"].discard(ip)
            unbanned.append((ip, jail))
            log(f"[WHITELIST] ✓ Rimosso il ban di {ip} dalla jail {jail} (IP in whitelist)")
        else:
            log(f"[WHITELIST] ✗ Impossibile rimuovere il ban di {ip} dalla jail {jail}: {err.strip()}")

for ip, hits in sorted(whitelist_hits.items(), key=lambda kv: kv[1], reverse=True):
    log(f"[WHITELIST] ⚠️  {ip}: {hits} tentativi falliti ignorati (IP in whitelist, mai bannato)")

# ---------------------------------------------------------------------------
# 6. Ban retroattivo (Cross-Service): IP oltre soglia e con nuovi tentativi
# ---------------------------------------------------------------------------
def resolve_threshold():
    if BAN_THRESHOLD_CFG:
        if BAN_THRESHOLD_CFG.isdigit() and int(BAN_THRESHOLD_CFG) > 0:
            return int(BAN_THRESHOLD_CFG), "BAN_THRESHOLD"
        log(f"[!] BAN_THRESHOLD non valido ({BAN_THRESHOLD_CFG!r}): uso la maxretry delle jail")
    values = [int(info["maxretry"]) for info in jails.values() if info["maxretry"].isdigit()]
    if values:
        return min(values), "maxretry di Fail2Ban"
    return 3, "valore predefinito"


threshold, threshold_source = resolve_threshold()

to_ban = {jail: [] for jail in jails}
for ip in new_hits:
    info = data["ips"][ip]
    if info["count"] < threshold:
        continue
    targets = []
    if info["ssh"] > 0:
        targets.append(SSH_JAIL)
    if info["gui"] > 0:
        targets.append(GUI_JAIL)
    for jail in dict.fromkeys(targets):  # BOTH -> entrambe le jail
        if jail in jails and ip not in jails[jail]["banned"]:
            to_ban[jail].append(ip)

auto_banned = {}  # IP -> jail in cui e' stato bannato in questa esecuzione
for jail, ips in to_ban.items():
    if not ips:
        continue
    for start in range(0, len(ips), BAN_CHUNK):
        chunk = ips[start:start + BAN_CHUNK]
        rc, _, _ = f2b("set", jail, "banip", *chunk)
        if rc != 0:  # fallback: un IP alla volta
            for ip in chunk:
                rc1, _, err1 = f2b("set", jail, "banip", ip)
                if rc1 != 0:
                    log(f"[-] Ban di {ip} nella jail {jail} non riuscito: {err1.strip()}")
    refreshed = jail_banned(jail)
    if refreshed is not None:
        jails[jail]["banned"] = refreshed
    done = [ip for ip in ips if ip in jails[jail]["banned"]]
    for ip in done:
        auto_banned.setdefault(ip, []).append(jail)
    log(f"[+] Jail {jail}: {len(done)} IP bannati retroattivamente (soglia {threshold} tentativi)")

# ---------------------------------------------------------------------------
# 7. Report HTML
# ---------------------------------------------------------------------------
def target_of(info):
    if info["ssh"] > 0 and info["gui"] > 0:
        return "BOTH"
    return "GUI" if info["gui"] > 0 else "SSH"


def ban_status(ip):
    ip_obj = norm_ip(ip)
    if ip_obj is not None and is_whitelisted(ip_obj):
        return "WHITELIST", "wl-label"
    if ip in auto_banned:
        return f"AUTO-BANNED ({', '.join(auto_banned[ip])})", "autoband-label"
    active = [jail for jail, info in jails.items() if ip in info["banned"]]
    if active:
        return f"BANNED ({', '.join(active)})", "banned-label"
    return "NOT BANNED", "idle-label"


def top_users(service):
    items = sorted(data["users"][service].items(), key=lambda kv: kv[1], reverse=True)[:5]
    return ", ".join(f"{esc(user)} ({count})" for user, count in items) or "Nessuna"


def parse_day(value):
    try:
        return datetime.strptime(value, "%Y-%m-%d").date()
    except (TypeError, ValueError):
        return None


ips_sorted = sorted(data["ips"].items(), key=lambda kv: kv[1]["count"], reverse=True)
total_fails = sum(info["count"] for info in data["ips"].values())

countries = {}
for info in data["ips"].values():
    countries[info["country"]] = countries.get(info["country"], 0) + 1
countries_html = "".join(
    f"<li><b>{esc(country)}</b>: {count} IP unici coinvolti</li>"
    for country, count in sorted(countries.items(), key=lambda kv: kv[1], reverse=True)[:5]
) or "<li>Nessun dato</li>"

top10_rows = []
for ip, info in ips_sorted[:10]:
    label, css = ban_status(ip)
    top10_rows.append(f"<tr><td><b>{info['count']}</b></td><td>{esc(ip)}</td><td>{esc(info['country'])}</td>"
                      f"<td>{target_of(info)}</td><td><span class='{css}'>{esc(label)}</span></td></tr>")
top10_html = "\n    ".join(top10_rows) or "<tr><td colspan='5'>Nessun tentativo registrato</td></tr>"

targets_count = {"SSH": 0, "GUI": 0, "BOTH": 0}
for info in data["ips"].values():
    targets_count[target_of(info)] += 1

jails_rows = []
for jail in dict.fromkeys((SSH_JAIL, GUI_JAIL)):
    if jail not in jails:
        jails_rows.append(f"<li>Jail <b>{esc(jail)}</b>: <span class='red'>non disponibile</span></li>")
        continue
    info = jails[jail]
    jails_rows.append(f"<li>Jail <b>{esc(jail)}</b>: <span class='green'>{len(info['banned'])}</span> IP in blacklist"
                      f" &middot; ban di {fmt_duration(info['bantime'])} dopo {esc(info['maxretry'] or 'n/d')}"
                      f" tentativi falliti in {fmt_duration(info['findtime'])}</li>")
jails_html = "\n    ".join(jails_rows)

if wl_path is None:
    whitelist_html = f"<p class='muted'>Nessun file whitelist trovato ({esc(' / '.join(WHITELIST_CANDIDATES))}).</p>"
else:
    items = "".join(f"<li>{esc(value)}</li>" for value, _ in wl_entries) or "<li>(nessuna voce valida)</li>"
    whitelist_html = (f"<p><b>IP/Subnet esentati dai ban</b> (file <code>{esc(wl_path)}</code>):</p>"
                      f"<ul class='wl-list'>{items}</ul>")
if f2b_ignoreip:
    whitelist_html += f"<p class='muted'>Rispettati anche gli <code>ignoreip</code> di Fail2Ban: {esc(', '.join(f2b_ignoreip))}</p>"
if unbanned:
    whitelist_html += f"<p>Ban rimossi in questa esecuzione: {esc(', '.join(f'{ip} ({jail})' for ip, jail in unbanned))}</p>"
if whitelist_hits:
    whitelist_html += f"<p class='muted'>Tentativi falliti ignorati da IP in whitelist: {sum(whitelist_hits.values())}</p>"

days = sorted(d for d in (parse_day(k) for k in data["daily"]) if d is not None)
labels, data_ssh, data_gui = [], [], []
if days:
    end = max(NOW.date(), days[-1])
    label_fmt = "%d/%m/%y" if (end - days[0]).days > 365 else "%d/%m"
    curr = days[0]
    while curr <= end:
        values = data["daily"].get(curr.strftime("%Y-%m-%d"), {})
        labels.append(curr.strftime(label_fmt))
        data_ssh.append(values.get("ssh", 0))
        data_gui.append(values.get("gui", 0))
        curr += timedelta(days=1)
first_date = (days[0] if days else NOW.date()).strftime("%d/%m/%Y")

REPORT_TEMPLATE = string.Template("""<!DOCTYPE html>
<html lang="it">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>PVE Sentinel Security Audit - $hostname</title>
<style>
    body { font-family: 'Segoe UI', Tahoma, Geneva, Verdana, sans-serif; background-color: #121212; color: #e0e0e0; line-height: 1.6; padding: 30px; }
    .container { max-width: 900px; margin: auto; background: #1e1e1e; padding: 20px; border-radius: 10px; box-shadow: 0 4px 15px rgba(0,0,0,0.5); }
    h1 { color: #00e5ff; border-bottom: 2px solid #00e5ff; padding-bottom: 10px; }
    h2 { color: #ffab40; margin-top: 30px; border-left: 4px solid #ffab40; padding-left: 10px; }
    .stat-grid { display: flex; flex-wrap: wrap; gap: 20px; margin: 20px 0; }
    .stat-card { background: #252525; padding: 15px; border-radius: 8px; flex: 1; min-width: 180px; text-align: center; border: 1px solid #333; }
    .stat-val { font-size: 24px; font-weight: bold; display: block; }
    .red { color: #ff5252; } .green { color: #69f0ae; } .orange { color: #ffd740; }
    .muted { color: #9e9e9e; font-size: 13px; }
    code { color: #00e5ff; }
    table { width: 100%; border-collapse: collapse; margin-top: 15px; background: #252525; }
    th, td { text-align: left; padding: 12px; border-bottom: 1px solid #333; font-family: 'Courier New', monospace; }
    th { background-color: #333; color: #00e5ff; }
    .banned-label { background: #1b5e20; color: #fff; padding: 2px 8px; border-radius: 4px; font-size: 12px; }
    .autoband-label { background: #e65100; color: #fff; padding: 2px 8px; border-radius: 4px; font-size: 12px; }
    .wl-label { background: #01579b; color: #fff; padding: 2px 8px; border-radius: 4px; font-size: 12px; }
    .idle-label { background: #424242; color: #fff; padding: 2px 8px; border-radius: 4px; font-size: 12px; }
    .wl-list { list-style: none; padding: 0; }
    .wl-list li { color: #69f0ae; font-family: 'Courier New', monospace; font-size: 13px; }
    .chart-box { width: 100%; box-sizing: border-box; background: #252525; padding: 15px; border-radius: 8px; border: 1px solid #333; margin-top: 15px; }
</style>
</head>
<body>
<div class="container">
  <h1>🛡️ PVE Sentinel Security Audit</h1>
  <p>Report generato il: <b>$date</b> su <b>$hostname</b></p>
  <div class="stat-grid">
    <div class="stat-card"><span class="stat-val red">$total_fails</span>Attacchi Respinti</div>
    <div class="stat-card"><span class="stat-val green">$ssh_ok</span>SSH Login OK</div>
    <div class="stat-card"><span class="stat-val green">$gui_ok</span>GUI Login OK</div>
    <div class="stat-card"><span class="stat-val orange">$auto_banned</span>Ban Retroattivi (questa esecuzione)</div>
  </div>
  <p class="muted">Nuovi tentativi falliti dall'ultima analisi: <b>$new_fails</b> (SSH $new_ssh, GUI $new_gui) &middot; soglia di ban retroattivo: <b>$threshold</b> tentativi ($threshold_source)</p>

  <h2>🌍 Analisi Geografica (Top 5)</h2>
  <ul>
    $countries
  </ul>

  <h2>📊 Top 10 Attaccanti e Azioni</h2>
  <table>
    <tr><th>Prove</th><th>IP Address</th><th>Nazione</th><th>Target</th><th>Azione</th></tr>
    $top10
  </table>

  <h2>🎯 Target Intelligence</h2>
  <p><b>IP attaccanti per servizio:</b> solo SSH <span class="orange">$only_ssh</span> &middot; solo GUI <span class="orange">$only_gui</span> &middot; entrambi (BOTH) <span class="red">$both</span></p>
  <p><b>Utenze SSH più colpite:</b> <span class="orange">$top_ssh_users</span></p>
  <p><b>Utenze GUI più colpite:</b> <span class="orange">$top_gui_users</span></p>

  <h2>🛡️ Stato Difese Attive</h2>
  <ul>
    $jails
  </ul>

  <h2>📜 IP/Network Whitelist (Non Bannabili)</h2>
  $whitelist

  <h2>📈 Distribuzione Temporale (Storico Completo: da $first_date a oggi)</h2>
  <div class="chart-box">
    <canvas id="attackTimelineChart" height="120"></canvas>
  </div>
  <p class="muted">Grafico interattivo: se il client di posta non lo mostra, apri l'allegato HTML nel browser.</p>
</div>
<script src="https://cdn.jsdelivr.net/npm/chart.js@4"></script>
<script>
document.addEventListener("DOMContentLoaded", function() {
    if (typeof Chart === "undefined") { return; }
    const ctx = document.getElementById("attackTimelineChart").getContext("2d");
    new Chart(ctx, {
        type: "line",
        data: {
            labels: $labels,
            datasets: [
                {
                    label: "Attacchi SSH",
                    data: $data_ssh,
                    borderColor: "#ff5252",
                    backgroundColor: "rgba(255, 82, 82, 0.1)",
                    borderWidth: 2,
                    pointRadius: 2,
                    tension: 0.2,
                    fill: true
                },
                {
                    label: "Attacchi Web GUI",
                    data: $data_gui,
                    borderColor: "#ffd740",
                    backgroundColor: "rgba(255, 215, 64, 0.1)",
                    borderWidth: 2,
                    pointRadius: 2,
                    tension: 0.2,
                    fill: true
                }
            ]
        },
        options: {
            responsive: true,
            maintainAspectRatio: true,
            plugins: {
                legend: { labels: { color: "#e0e0e0", font: { family: "Segoe UI", size: 12 } } }
            },
            scales: {
                x: { ticks: { color: "#a6adc8", maxRotation: 45, maxTicksLimit: 12 }, grid: { color: "#333" } },
                y: { beginAtZero: true, ticks: { color: "#a6adc8", precision: 0 }, grid: { color: "#333" } }
            }
        }
    });
});
</script>
</body>
</html>
""")

report = REPORT_TEMPLATE.substitute(
    hostname=esc(socket.gethostname()),
    date=esc(NOW.strftime("%d/%m/%Y %H:%M:%S ") + time.strftime("%Z")),
    total_fails=total_fails,
    ssh_ok=data["ssh_ok"],
    gui_ok=data["gui_ok"],
    auto_banned=len(auto_banned),
    new_fails=new_counts["ssh"] + new_counts["gui"],
    new_ssh=new_counts["ssh"],
    new_gui=new_counts["gui"],
    threshold=threshold,
    threshold_source=esc(threshold_source),
    countries=countries_html,
    top10=top10_html,
    only_ssh=targets_count["SSH"],
    only_gui=targets_count["GUI"],
    both=targets_count["BOTH"],
    top_ssh_users=top_users("ssh"),
    top_gui_users=top_users("gui"),
    jails=jails_html,
    whitelist=whitelist_html,
    first_date=first_date,
    labels=json.dumps(labels),
    data_ssh=json.dumps(data_ssh),
    data_gui=json.dumps(data_gui),
)
with open(REPORT_PATH, "w", encoding="utf-8") as fh:
    fh.write(report)

log(f"[+] Report generato: {REPORT_PATH} (ban retroattivi: {len(auto_banned)}, ban rimossi per whitelist: {len(unbanned)})")
PYEOF
PY_STATUS=$?

if [ $PY_STATUS -ne 0 ] || [ ! -s "$REPORT_HTML" ]; then
    msg_err "Analisi non riuscita: report non generato."
    rm -rf "$REPORT_DIR"
    exit 1
fi

# ------------------------------------------------------------------------------
# 6. INVIO E-MAIL MULTIPLE (SINGOLE IN "TO:") CON ALLEGATO RINOMINATO
# ------------------------------------------------------------------------------
EMAIL_REGEX='^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
SUBJECT="Sentinel Security Audit - $(hostname)"
SENT_COUNT=0
FAILED_COUNT=0

if [ -z "${EMAILS//[[:space:]]/}" ]; then
    msg_err "Nessun destinatario email configurato (EMAILS in /etc/fail2ban/sentinel.conf). Report disponibile in: $REPORT_HTML"
    exit 1
fi

set -f  # gli indirizzi vengono separati sugli spazi, senza espandere * e ? come nomi di file
for DEST in $EMAILS; do
    if [[ ! "$DEST" =~ $EMAIL_REGEX ]]; then
        msg_warn "Formato email invalido, saltato: $DEST"
        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    fi
    if [[ "${DEST,,}" == *@example.com ]]; then
        msg_warn "Indirizzo di esempio non configurato, saltato: $DEST (modifica EMAILS in $CONFIG_FILE)"
        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    fi
    # Corpo dell'email = report HTML (letto da stdin: mutt non apre l'editor interattivo)
    # Allegato = stesso report, da aprire nel browser per il grafico interattivo
    # (mutt legge il file due volte e non lo modifica: l'avviso SC2094 non si applica)
    # shellcheck disable=SC2094
    if mutt -e "set content_type=text/html" -e "set charset=utf-8" -e "set send_charset=utf-8" -e "set copy=no" \
            -s "$SUBJECT" -a "$REPORT_HTML" -- "$DEST" < "$REPORT_HTML"; then
        msg_ok "Email inviata a: $DEST"
        SENT_COUNT=$((SENT_COUNT + 1))
    else
        msg_err "FALLITO invio email a: $DEST"
        FAILED_COUNT=$((FAILED_COUNT + 1))
    fi
done

if [ $FAILED_COUNT -eq 0 ]; then
    msg_ok "Report inviato correttamente a tutti i destinatari ($SENT_COUNT totali)"
    rm -rf "$REPORT_DIR"
else
    msg_warn "Report inviato a $SENT_COUNT destinatari, $FAILED_COUNT non riusciti. Copia locale: $REPORT_HTML"
    exit 1
fi
