# Setup Rotazione Locale e Sync Cloud sulla VPS

Guida compatta per replicare sulla VPS (`/opt/restic-manager`, `/opt/.backup`) la configurazione di `stacks-prune.sh` e `stacks-sync.sh` con `rclone` (esempio iniziale: Google Drive).

---

## 1. Aggiorna gli script sulla VPS

```bash
cd /opt/restic-manager
git pull
chmod +x stacks-prune.sh stacks-sync.sh
```

Assicurati che la directory dei log privati appartenga a `root` con permessi `700`:

```bash
sudo chown root:root /opt/.backup/backup-logs
sudo chmod 700 /opt/.backup/backup-logs
```

---

## 2. Installa `rclone` sull'host VPS

```bash
sudo apt update && sudo apt install -y rclone
rclone version
```

---

## 3. Porta o crea `rclone.conf` sulla VPS

> **Nota Google Cloud OAuth**: se l'app su Google Cloud Console è ancora in stato **Testing**, il token scade dopo 7 giorni. Prima di usarla in produzione sulla VPS, apri **Google Auth Platform → Pubblico (Audience)** e clicca **Pubblica app** (non serve verifica Google per uso personale).

### Opzione A — Rapida: copia il `rclone.conf` già autorizzato dal tuo PC/WSL

Dal tuo PC/WSL:
```bash
scp -P 2222 /workspace/restics/rclone.conf USER@VPS_HOST:/tmp/rclone.conf
```

Sulla VPS:
```bash
sudo mv /tmp/rclone.conf /opt/restic-manager/rclone.conf
sudo chown root:root /opt/restic-manager/rclone.conf
sudo chmod 600 /opt/restic-manager/rclone.conf
```

### Opzione B — Configurazione da zero su server headless (senza browser)

Sulla VPS:
```bash
cd /opt/restic-manager
cp rclone.conf.example rclone.conf
chmod 600 rclone.conf
# Inserisci client_id e client_secret nella sezione [gdrive] di rclone.conf, poi:
rclone --config rclone.conf config reconnect gdrive:
```
Alla domanda `Use web browser to automatically authenticate rclone with remote?` rispondi **`n`**, esegui il comando `rclone authorize "drive" ...` mostrato sul tuo PC locale e incolla il token risultante nel terminale della VPS. Alla domanda `Shared Drive` rispondi **`n`**.

---

## 4. Verifica connessione Google Drive dalla VPS

```bash
sudo rclone --config /opt/restic-manager/rclone.conf listremotes
sudo rclone --config /opt/restic-manager/rclone.conf about gdrive:
```

---

## 5. Configura `backup.env` della VPS

Se `backup.env` non esiste ancora sulla VPS, crealo dal template `backup.env.example` (e proteggilo con `chmod 600`, visto che `backup.env` è ignorato da git e può contenere `NOTIFY_PUSH_URL`):

```bash
cd /opt/restic-manager
cp -n backup.env.example backup.env
chmod 600 backup.env
```

Aggiungi (o verifica) nel file `backup.env` usato sulla VPS:

```dotenv
# Rotazione locale (stacks-prune.sh)
RETENTION_KEEP_LAST=1
RETENTION_KEEP_DAILY=7
RETENTION_KEEP_WEEKLY=4
RETENTION_KEEP_MONTHLY=3
RESTIC_PRUNE_TIMEOUT=3600

# Sync su cloud (stacks-sync.sh)
# RCLONE_CONFIG_FILE=/opt/restic-manager/rclone.conf
CLOUD_REMOTE=gdrive
CLOUD_PATH=restic-backups-vps
CLOUD_MODE=mirror
# CLOUD_BWLIMIT=10M
# CLOUD_TRANSFERS=2
# CLOUD_TPSLIMIT=4
SYNC_TIMEOUT=3600
```

*(Usa un `CLOUD_PATH` dedicato per la VPS, es. `restic-backups-vps`, per non mescolare i backup della VPS con quelli di prova da WSL.)*

---

## 6. Collaudo operativo sulla VPS

```bash
cd /opt/restic-manager

# 1. Anteprima rotazione locale
sudo bash stacks-prune.sh -c backup.env --dry-run

# 2. Rotazione reale + verifica integrità di uno stack
sudo bash stacks-prune.sh -c backup.env
sudo bash run-restic.sh -c backup.env --stack <nome-stack> check

# 3. Anteprima sync su cloud
sudo bash stacks-sync.sh -c backup.env --dry-run

# 4. Sync reale (prima su uno stack piccolo, poi su tutti)
sudo bash stacks-sync.sh -c backup.env --stack <nome-stack>
sudo bash stacks-sync.sh -c backup.env
```

---

## 7. Sequenza completa manuale (o futura automazione systemd)

Tutti e tre gli script condividono lo stesso `flock` (`REPOSITORIES_DIR/.stacks-backup.lock`), quindi vanno eseguiti in sequenza:

```bash
sudo bash /opt/restic-manager/stacks-backup.sh -c /opt/restic-manager/backup.env --backup \
  && sudo bash /opt/restic-manager/stacks-prune.sh -c /opt/restic-manager/backup.env \
  && sudo bash /opt/restic-manager/stacks-sync.sh -c /opt/restic-manager/backup.env
```

---

## 8. Monitoraggio backup con Uptime Kuma (Docker + Traefik)

### 8.1 Stack Docker Compose (`louislam/uptime-kuma:2`)

Crea la cartella dello stack (es. `/opt/stacks/uptime-kuma`) con `docker-compose.yml`:

```yaml
services:
  uptime-kuma:
    image: louislam/uptime-kuma:2
    container_name: uptime-kuma
    restart: unless-stopped
    volumes:
      - ./data:/app/data
    networks:
      - web-proxy
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.uptime-kuma.rule=Host(`kuma.tuodominio.it`)"
      - "traefik.http.routers.uptime-kuma.entrypoints=websecure"
      - "traefik.http.routers.uptime-kuma.tls=true"
      - "traefik.http.routers.uptime-kuma.tls.certresolver=letsencrypt"
      - "traefik.http.services.uptime-kuma.loadbalancer.server.port=3001"
      - "traefik.docker.network=web-proxy"

networks:
  web-proxy:
    external: true
```

Avvio:
```bash
docker compose up -d
```

Per includere Uptime Kuma nei backup Restic (consigliato: `data/kuma.db` è SQLite, quindi serve cold backup), crea `.backup` nella stessa cartella:

```text
docker-stop=true
docker-compose.yml
data
```

### 8.2 Configurazione del Push Monitor nella web UI

1. Apri Uptime Kuma (es. `https://kuma.tuodominio.it` o `http://localhost:3001` in locale) e crea l'utente admin.
2. Vai in **Impostazioni → Notifiche**, configura il canale desiderato (es. Email SMTP o Telegram) e premi **Test**.
3. Clicca **+ Aggiungi nuovo monitor**:
   - **Tipo di monitor**: `Push`
   - **Nome amichevole**: `Backup Restic - VPS`
   - **Intervallo di heartbeat**: `90000` secondi (25 ore; per prove rapide in locale usa `60` secondi)
   - **Notifiche**: abilita il canale configurato sopra
4. Salva e copia il **Push URL** base (fino al token, senza query string, es. `https://kuma.tuodominio.it/api/push/XXXXXXXXXX`).

Test manuale del ping:
```bash
curl -fsS --retry 3 --retry-delay 5 "https://kuma.tuodominio.it/api/push/IL_TUO_TOKEN?status=up&msg=Backup+OK&ping=42"
```

---

## 9. Automazione giornaliera (`stacks-run-all.sh` + `systemd`)

### 9.1 Imposta il Push URL di Uptime Kuma in `backup.env`

Aggiungi in `/opt/restic-manager/backup.env` (assicurati che abbia `chmod 600`, è ignorato da git):

```dotenv
NOTIFY_PUSH_URL=https://kuma.tuodominio.it/api/push/IL_TUO_TOKEN
NOTIFY_TIMEOUT=15
LOG_RETENTION_DAYS=30
```
*(Puoi incollare anche l'URL intero con `?status=up&msg=OK&ping=`: `stacks-run-all.sh` rimuove automaticamente la query string e imposta `status=up`/`down` e durata reali.)*

### 9.2 Prova manuale della pipeline completa

```bash
cd /opt/restic-manager
# Dry-run (non modifica nulla, non invia notifiche)
sudo bash stacks-run-all.sh -c backup.env --dry-run

# Esecuzione reale completa (backup -> prune -> sync -> pulizia log -> push Kuma)
sudo bash stacks-run-all.sh -c backup.env
```

### 9.3 Installa e abilita il timer `systemd` (ogni notte alle 03:00 ora italiana)

```bash
sudo cp /opt/restic-manager/deploy/systemd/restic-stacks-backup.service /etc/systemd/system/
sudo cp /opt/restic-manager/deploy/systemd/restic-stacks-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now restic-stacks-backup.timer
```

Verifica timer e log:
```bash
systemctl list-timers restic-stacks-backup.timer
journalctl -u restic-stacks-backup.service -n 100 --no-pager
```
