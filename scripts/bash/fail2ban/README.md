# 🛡️ PVE & SSH Sentinel: Active Defense System

[![Bash Script](https://img.shields.io/badge/language-Bash-4EAA25.svg?style=flat-square)](https://www.gnu.org/software/bash/)
[![Proxmox VE](https://img.shields.io/badge/platform-Proxmox%20VE-E67E22.svg?style=flat-square)](https://www.proxmox.com)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue.svg?style=flat-square)](https://www.gnu.org/licenses/gpl-3.0.html)

**PVE Sentinel** è un motore di **Retroactive Enforcement** e **Threat Intelligence Reporting** per Proxmox Virtual Environment.

> 💡 **Perché questo script è fondamentale?**  
> Fail2Ban blocca gli attacchi *in tempo reale*, ma all'avvio rilegge i log solo fino a `findtime` indietro: gli attacchi più vecchi, avvenuti *prima* della sua attivazione o durante un lungo fermo del servizio, vengono ignorati.  
> **PVE Sentinel colma questo buco di sicurezza**: analizza lo storico dei log di sistema (`journalctl`), individua gli IP che hanno superato la soglia di tentativi falliti e **forza Fail2Ban ad applicare il ban retroattivo**, generando contestualmente un report visuale avanzato.

---

### ⚡ PVE Sentinel vs Fail2Ban Standalone

| Funzionalità | Fail2Ban Standard | PVE Sentinel + Fail2Ban |
| :--- | :---: | :---: |
| **Protezione In Tempo Reale** | ✅ | ✅ |
| **Ban Retroattivo** *(intero storico dei log, Deep History)* | ⚠️ solo l'ultima finestra `findtime` | ✅ |
| **Analisi Incrementale** *(riparte dal punto esatto dopo riavvii o fermi)* | ⚠️ dopo un fermo perde gli eventi più vecchi di `findtime` | ✅ |
| **Storico Persistente** *(statistiche oltre la rotazione del journal)* | ❌ il database conserva solo i ban | ✅ |
| **Auto-Ban Intelligente** *(anche i bot "lenti" che restano sotto soglia)* | ❌ conta solo i tentativi entro `findtime` | ✅ |
| **Cross-Service Intelligence** *(Incrocio SSH + Web GUI)* | ❌ ogni jail conta per conto suo | ✅ |
| **Geolocalizzazione IP (GeoIP)** *(nazione di ogni IP, Top 5 Nations)* | ❌ | ✅ |
| **Analisi dei Target** *(Utenti presi di mira)* | ❌ | ✅ |
| **Supporto IPv6** | ✅ | ✅ |
| **Whitelist IP/Subnet** *(IPv4 e IPv6, notazione CIDR)* | ✅ `ignoreip` | ✅ `whitelist.txt` + `ignoreip` |
| **Auto-Unban della Whitelist** *(rimuove i ban già attivi degli IP in whitelist)* | ⚠️ solo al riavvio di Fail2Ban | ✅ a ogni esecuzione |
| **Report Grafico Email (Dark Dashboard)** | ⚠️ solo un'email di testo per ogni ban (`action_mw`, `action_mwl`) | ✅ |
| **Top 10 Offenders** *(tentativi, nazione, target e stato del ban)* | ❌ | ✅ |
| **Login Riusciti** *(conteggio SSH e Web GUI)* | ❌ | ✅ |
| **Statistiche e Grafico Giornaliero** *(attacchi, ban attivi, policy, andamento)* | ⚠️ solo contatori dall'avvio (`fail2ban-client status`) | ✅ |
| **Configurazione Esterna** *(dati personali fuori dallo script)* | ✅ `jail.local` | ✅ `sentinel.conf` |
| **Zero Dipendenze Manuali** *(installa da solo i pacchetti mancanti)* | ❌ | ✅ |

✅ disponibile · ⚠️ solo in parte · ❌ non disponibile

---

## ✨ Caratteristiche principali

* **Analisi Retroattiva (Deep History)**: al primo avvio scansiona l'intero journal di `systemd` (SSH, `pvedaemon`, `pveproxy`) per intercettare gli attacchi avvenuti prima dell'attivazione di Fail2Ban.
* **Analisi Incrementale**: dalle esecuzioni successive legge solo le nuove righe del journal, ripartendo dal punto esatto in cui si era fermato (cursore di `journalctl`). Nessun evento viene perso o contato due volte, anche se Fail2Ban è rimasto spento o è stato riavviato.
* **Storico Persistente**: tentativi per IP e per giorno, nazioni, utenti presi di mira e login riusciti vengono accumulati in `attack_history.json`. Statistiche e grafico coprono così l'intero periodo, anche quando il journal viene ruotato.
* **Auto-Ban Intelligente**: forza il ban degli IP che hanno raggiunto la soglia di tentativi falliti (di default la `maxretry` delle jail, cioè 3) e che hanno attaccato di nuovo dall'ultima esecuzione. Colpisce sia i bot che hanno accumulato centinaia o migliaia di tentativi, sia quelli "lenti" che restano sotto la finestra di Fail2Ban. Il ban dura quanto il `bantime` della jail (24 ore).
* **Cross-Service Intelligence**: incrocia i dati SSH e Web GUI e classifica ogni attaccante come `SSH`, `GUI` o `BOTH`. La soglia vale sul totale dei tentativi, e chi attacca entrambi i servizi viene bannato in entrambe le jail (`sshd` e `proxmox`).
* **Geolocalizzazione**: identifica la nazione di ogni IP attaccante (IPv4 e IPv6) con `geoiplookup`. Il risultato viene salvato nello storico, quindi ogni IP viene risolto una sola volta.
* **Target Intelligence**: classifica dei nomi utente più presi di mira su SSH e sulla Web GUI.
* **Supporto IPv6**: analisi, ban, whitelist e geolocalizzazione funzionano con IPv4 e IPv6. Gli indirizzi `::ffff:a.b.c.d` registrati da Proxmox vengono ricondotti all'IPv4.
* **Whitelist IP/Subnet**: IP e reti che lo script non banna mai (vedi la sezione *IP/Network Whitelist*).
* **Report Grafico Email**: report HTML con tema "Dark Dashboard" inviato tramite Mutt e Postfix a ciascun destinatario, nel corpo dell'email e come allegato.
* **Configurazione Esterna**: destinatari e parametri personali stanno in `/etc/fail2ban/sentinel.conf`, fuori dallo script e dal repository.
* **Zero Dipendenze Manuali**: lo script verifica i pacchetti necessari (`python3`, `geoip-bin`, `geoip-database`, `mutt`, `fail2ban`, `postfix`) e installa automaticamente quelli mancanti.

---

## 📊 Anteprima del Report
Il report inviato via email include:
- **Global Stats**: totale attacchi respinti vs login riusciti (SSH e GUI) e numero di ban retroattivi applicati nell'esecuzione, più i nuovi tentativi dall'ultima analisi e la soglia di ban in uso.
- **Top 5 Nations**: classifica dei paesi per numero di IP attaccanti unici.
- **Top 10 Offenders**: IP, numero di tentativi, nazione, target (`SSH`, `GUI`, `BOTH`) e stato del ban:
  - `AUTO-BANNED (jail)`: bannato da PVE Sentinel in questa esecuzione
  - `BANNED (jail)`: già bannato, da Fail2Ban in tempo reale o da un'esecuzione precedente
  - `WHITELIST`: IP in whitelist, mai bannato
  - `NOT BANNED`: sotto soglia, oppure ban scaduto senza nuovi tentativi
- **Target Intelligence**: numero di IP che attaccano solo SSH, solo la GUI o entrambi, e i nomi utente più presi di mira dai botnet.
- **Stato Difese Attive**: IP attualmente bannati per ogni jail, con la policy applicata (tentativi, finestra, durata del ban).
- **Whitelist**: voci attive, `ignoreip` di Fail2Ban rispettati, ban rimossi nell'esecuzione.
- **Distribuzione Temporale**: grafico giornaliero degli attacchi SSH vs Web GUI dall'inizio dello storico.

> 📎 Il report arriva come corpo HTML dell'email e come allegato `pve_sentinel_GGMMAAAA-HHMM.html`. Il grafico usa Chart.js (JavaScript), che i client di posta bloccano: per vederlo apri l'allegato nel browser.

---

## 🚦 Policy di Ban (Fail2Ban)

Il `jail.local` fornito applica la stessa policy alle due jail:

| Parametro | Valore | Effetto |
| :--- | :---: | :--- |
| `maxretry` | `3` | l'IP viene bloccato al 3° tentativo fallito |
| `findtime` | `1d` | i 3 tentativi vengono contati in una finestra di 24 ore |
| `bantime` | `24h` | il blocco dura 24 ore, poi l'IP viene sbloccato automaticamente |

- **`[sshd]`**: legge il journal di `ssh.service` e blocca la porta SSH.
- **`[proxmox]`**: legge il journal di `pvedaemon.service` (dove Proxmox registra i login falliti della Web GUI) e di `pveproxy.service` con il filtro `filter.d/proxmox.conf`, e blocca le porte 80, 443 e 8006.
- **`ignoreip`**: `127.0.0.1/8 ::1 192.168.1.0/24`. Adattalo alla tua rete di gestione per non rischiare di chiuderti fuori.

Anche i **ban retroattivi** di PVE Sentinel seguono questa policy. Vengono applicati con `fail2ban-client set <jail> banip`, quindi durano 24 ore (il `bantime` della jail), e la soglia predefinita dello script è la `maxretry` delle jail (3 tentativi). Un IP viene bannato di nuovo solo se torna ad attaccare: alla scadenza delle 24 ore gli IP inattivi non vengono bloccati un'altra volta.

Per cambiare la policy modifica `maxretry`, `findtime` e `bantime` in `/etc/fail2ban/jail.local` e riavvia Fail2Ban (`systemctl restart fail2ban`): lo script si adegua automaticamente.

---

## 🚀 Installazione Rapida

1. **Scarica lo script e i file di configurazione:**
   ```bash
   cd /root
   wget https://raw.githubusercontent.com/federicolm/proxmox/develop/scripts/bash/fail2ban/audit_ssh_gui.sh
   wget https://raw.githubusercontent.com/federicolm/proxmox/develop/scripts/bash/fail2ban/jail.local
   wget https://raw.githubusercontent.com/federicolm/proxmox/develop/scripts/bash/fail2ban/proxmox.conf
   chmod 740 audit_ssh_gui.sh
   ```

2. **Installa Fail2Ban e le dipendenze.** Lo script installa comunque da solo i pacchetti mancanti, ma Fail2Ban serve subito perché crea la cartella `/etc/fail2ban`, usata nei passi successivi:
   ```bash
   apt update && apt install -y python3 geoip-bin geoip-database mutt fail2ban postfix
   ```

3. **Configura Postfix sul Proxmox** (esempio con relay Gmail e *password per le app* di Google):
   ```bash
   apt install -y libsasl2-modules
   nano /etc/postfix/main.cf
   ```
   Vai in fondo al file e aggiungi:
   ```
   relayhost = [smtp.gmail.com]:587
   smtp_sasl_auth_enable = yes
   smtp_sasl_password_maps = hash:/etc/postfix/sasl_passwd
   smtp_sasl_security_options = noanonymous
   smtp_tls_CAfile = /etc/ssl/certs/ca-certificates.crt
   smtp_tls_security_level = encrypt
   ```
   Attenzione: Proxmox ha già una riga `relayhost =` vuota. Modifica quella invece di aggiungerne una seconda.

   Crea il file delle credenziali, poi riavvia Postfix e svuota la coda:
   ```bash
   echo "[smtp.gmail.com]:587 tuoindirizzo@gmail.com:password-per-le-app" > /etc/postfix/sasl_passwd
   chmod 600 /etc/postfix/sasl_passwd
   postmap hash:/etc/postfix/sasl_passwd
   systemctl restart postfix
   postqueue -f
   ```

4. **Installa la configurazione di Fail2Ban** in `/etc/fail2ban` e `/etc/fail2ban/filter.d/`. Adatta prima `ignoreip` in `jail.local` alla tua rete:
   ```bash
   cp jail.local /etc/fail2ban/jail.local
   cp proxmox.conf /etc/fail2ban/filter.d/proxmox.conf
   ```

5. **Crea il file di configurazione di PVE Sentinel** `/etc/fail2ban/sentinel.conf`. I destinatari e le impostazioni personali non stanno nello script né nel repository, ma in questo file, che va creato sul nodo:
   ```bash
   cat > /etc/fail2ban/sentinel.conf << 'EOF'
   # Configurazione di PVE Sentinel: file personale, da NON pubblicare
   EMAILS="pippo@example.com paperino@example.com"
   #BAN_THRESHOLD=""
   #SSH_JAIL="sshd"
   #GUI_JAIL="proxmox"
   #SSH_UNIT="ssh.service"
   EOF
   chown root:root /etc/fail2ban/sentinel.conf
   chmod 600 /etc/fail2ban/sentinel.conf
   ```

   | Chiave | Default | Descrizione |
   | :--- | :--- | :--- |
   | `EMAILS` | *(vuoto)* | Destinatari separati da spazio: ognuno riceve un'email singola. Obbligatorio per l'invio. Gli indirizzi `@example.com` vengono saltati. |
   | `BAN_THRESHOLD` | *(vuoto)* | Soglia di tentativi per il ban retroattivo. Vuoto = `maxretry` delle jail (3). |
   | `SSH_JAIL` / `GUI_JAIL` | `sshd` / `proxmox` | Nomi delle jail di Fail2Ban. |
   | `SSH_UNIT` | `ssh.service` | Unit systemd del server SSH. |

   - Lo script cerca prima `/etc/fail2ban/sentinel.conf`, poi `sentinel.conf` nella cartella dello script.
   - Fail2Ban non legge questo file: sta in `/etc/fail2ban` solo per tenere insieme a `whitelist.txt` tutta la configurazione di difesa del nodo.
   - Il file usa la sintassi delle variabili bash e viene letto come root: deve appartenere a root e non essere scrivibile da gruppo o altri, altrimenti lo script si ferma.
   - Senza file di configurazione lo script applica comunque i ban e genera il report, ma non invia email.
   - `sentinel.conf`, `whitelist.txt` e `attack_history.json` sono esclusi dal repository tramite `.gitignore`.

6. **Riavvia Fail2Ban e controllane lo stato:**
   ```bash
   systemctl enable fail2ban
   systemctl restart fail2ban
   fail2ban-client status sshd
   fail2ban-client status proxmox
   ```

7. **Esegui lo script:**
   ```bash
   ./audit_ssh_gui.sh
   ```
   Al primo avvio lo script analizza l'intero journal e banna per 24 ore tutti gli IP che superano la soglia. Dalle esecuzioni successive analizza solo i nuovi eventi.

---

## 📅 Automazione (service per systemd)
Per ricevere il report di sicurezza **ogni mattina alle 08:00** crea un service systemd e il relativo timer:

```bash
cat > /etc/systemd/system/pve-sentinel.service << 'EOF'
[Unit]
Description=PVE Sentinel - ban retroattivo e report di sicurezza quotidiano basato su Fail2Ban
After=network-online.target postfix.service fail2ban.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/root/audit_ssh_gui.sh
EOF

cat > /etc/systemd/system/pve-sentinel.timer << 'EOF'
[Unit]
Description=Avvia il report di sicurezza PVE Sentinel ogni giorno alle 08:00

[Timer]
OnCalendar=*-*-* 08:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
```

Al termine esegui:

```bash
systemctl daemon-reload
systemctl enable --now pve-sentinel.timer
```

- Per un'esecuzione immediata: `systemctl start pve-sentinel.service`. Per i log: `journalctl -u pve-sentinel.service`.
- Il service termina con errore (stato `failed`) se l'analisi non riesce o se l'invio a qualche destinatario fallisce.
- L'esecuzione giornaliera è allineata al `bantime` di 24 ore. Per un report settimanale (ogni lunedì) usa `OnCalendar=Mon *-*-* 08:00:00`.

---

## 📜 IP/Network Whitelist

Il sistema supporta un file di whitelist che contiene indirizzi IP e sottoreti (IPv4 e IPv6) **esentati dai ban**. A ogni esecuzione gli IP in whitelist vengono:

- **Automaticamente sbannati** se presenti nelle jail `sshd` e `proxmox` di Fail2Ban
- **Ignorati** durante l'analisi degli attacchi: non vengono conteggiati e non verranno mai bannati dallo script
- **Loggati** con messaggio `[WHITELIST]` per tracciamento
- **Elencati** nella sezione dedicata del report

Oltre al file, lo script non banna mai gli `ignoreip` delle jail di Fail2Ban (es. `192.168.1.0/24` in `jail.local`) né gli indirizzi di loopback.

> ⚠️ La whitelist viene applicata a ogni esecuzione dello script. Tra un'esecuzione e l'altra Fail2Ban può comunque bannare in tempo reale un IP in whitelist, che verrà sbannato all'esecuzione successiva. Per un'esenzione immediata aggiungi le stesse reti anche a `ignoreip` in `/etc/fail2ban/jail.local`.

### Configurazione Whitelist

1. **Crea il file whitelist.** Lo script cerca prima `/etc/fail2ban/whitelist.txt`, poi `whitelist.txt` nella cartella dello script:
   ```bash
   cat > /etc/fail2ban/whitelist.txt << 'EOF'
   # Network interna Proxmox (non bannabile)
   192.168.1.0/24       # Subnet IPv4 intera
   10.0.0.5             # IP singolo IPv4

   # IP di monitoraggio e backup
   fc00::/8             # Subnet IPv6
   fc00:db8::1          # IP singolo IPv6
   EOF
   ```

2. **Esegui lo script**, che applica automaticamente la whitelist:
   ```bash
   ./audit_ssh_gui.sh
   ```

### ✅ Caratteristiche implementate

| Funzionalità | Descrizione |
|-------------|-------------|
| **Parsing Whitelist** | Supporto IPv4 + IPv6, notazione CIDR, commenti `#` (su riga intera o a fine riga) |
| **Auto-unban** | Rimuove automaticamente gli IP in whitelist dai ban esistenti nelle jail `sshd` e `proxmox` |
| **Bypass Totale** | Skip completo durante analisi e auto-ban |
| **ignoreip** | Anche gli `ignoreip` di Fail2Ban e il loopback non vengono mai bannati dallo script |
| **Logging** | Messaggi `[WHITELIST]` per ogni azione: voci caricate, righe non valide, ban rimossi, tentativi ignorati |
| **Report HTML** | Sezione dedicata con lista IP whitelist e ban rimossi |
| **Fallback Path** | Cerca prima `/etc/fail2ban/whitelist.txt`, poi la cartella dello script |
| **Error Handling** | Warning per righe non valide o file illeggibile, messaggio informativo se il file non esiste |

---

## 🗂️ Configurazione, storico e file generati

| File | Descrizione |
| :--- | :--- |
| `/etc/fail2ban/sentinel.conf` | Configurazione personale (destinatari email, soglia, jail): creata a mano, non presente nel repository |
| `attack_history.json` *(cartella dello script)* | Storico cumulativo: tentativi per IP e per giorno, nazioni, utenti presi di mira, login riusciti, cursore del journal |
| `/tmp/pve_sentinel.XXXXXX/pve_sentinel_GGMMAAAA-HHMM.html` | Report: rimosso dopo l'invio riuscito, conservato (con percorso a video) se l'invio fallisce |
| `/run/pve-sentinel.lock` | Lock che impedisce due esecuzioni contemporanee (es. timer + avvio manuale) |

- Per **azzerare le statistiche** cancella `attack_history.json`. Alla successiva esecuzione lo script rianalizza l'intero journal e applica di nuovo i ban retroattivi agli IP oltre soglia.
- Uno storico illeggibile viene salvato come `attack_history.json.corrupted-<data>` e ricreato da zero.
- Lo storico conserva i 500 nomi utente più colpiti per servizio. La geolocalizzazione elabora al massimo 5000 nuovi IP per esecuzione: gli altri vengono risolti nelle esecuzioni successive.

---

## 🛠️ Requisiti
* **Sistema Operativo**: Proxmox VE 7.x, 8.x o 9.x (journal di systemd, Python ≥ 3.9).
* **Servizi di Sicurezza**: Fail2Ban installato e attivo con le jail `sshd` e `proxmox` (vedi `jail.local` e `proxmox.conf`). Se Fail2Ban non è attivo il report viene generato comunque, ma senza ban.
* **Mail Transfer Agent (MTA)**: Postfix configurato correttamente (consigliato l'uso di un Relay SMTP come Gmail).
* **Dipendenze Software** (installate automaticamente se mancanti):
   * **python3**: analisi del journal, gestione dello storico JSON, generazione del report e dei dati del grafico.
   * **mutt**: gestione e invio delle email HTML con allegato.
   * **geoip-bin + geoip-database**: risoluzione geografica degli indirizzi IPv4 e IPv6 tramite `geoiplookup` / `geoiplookup6`. Senza `geoip-database` le nazioni risultano `Unknown`.
   * **fail2ban** e **postfix**.

## 🛡️ Sicurezza
Lo script richiede privilegi di root per leggere i log di sistema (`journalctl`), interagire con `fail2ban-client` per eseguire i ban e installare i pacchetti mancanti. Inoltre:
- il file di configurazione viene letto solo se appartiene a root e non è scrivibile da altri utenti;
- un lock impedisce due esecuzioni contemporanee;
- storico e report sono creati con permessi riservati a root, il report in una cartella temporanea privata;
- i dati provenienti dai log, come i nomi utente scelti dagli attaccanti, vengono sottoposti a escaping HTML nel report;
- il filtro `proxmox.conf` e lo script leggono IP ed esito del login solo da punti del messaggio che l'attaccante non controlla: un nome utente costruito ad arte non può far bannare un altro IP né far passare un tentativo fallito per un accesso riuscito (*log injection*);
- lo script non banna mai gli IP in whitelist, negli `ignoreip` di Fail2Ban o di loopback.

## ⭐ Se questo script ti è stato utile, lascia una stella su GitHub!
