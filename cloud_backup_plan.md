# Piano di Implementazione — Rotazione Backup Locali e Sync su Cloud

## 1. Brief (Contesto e Obiettivi)

Attualmente il sistema gestisce backup locali cifrati con Restic (via Docker, `--network none`), un repository per stack sotto `REPOSITORIES_DIR/<stack>`, password comune in `RESTIC_PASSWORD_FILE` e coordinamento tramite lock esclusivo `flock` (`REPOSITORIES_DIR/.stacks-backup.lock`).

L'obiettivo è estendere il sistema con due nuovi script specialistici indipendenti e componibili, coerenti con il pattern di [stacks-restore.sh](file:///workspace/restics/stacks-restore.sh) e [run-restic.sh](file:///workspace/restics/run-restic.sh):

1. **Rotazione dei backup locali (`stacks-prune.sh`)**: applica la politica di retention (`restic forget --prune`) sui repository locali, con politica globale in `backup.env` e override opzionale per stack nel file `.backup`.
2. **Sync dei backup su cloud (`stacks-sync.sh`)**: sincronizza i repository locali già cifrati verso una destinazione cloud tramite binario `rclone` sull'host, iniziando con **Google Drive** come target di test, usando `rclone.conf.example` (versionato) come libreria riutilizzabile dei provider e `rclone.conf` (non versionato, mode `600`) per le credenziali reali.

### Punti definiti
- **Script separati**: uno per la rotazione (`stacks-prune.sh`) e uno per il sync cloud (`stacks-sync.sh`), entrambi coordinati dallo stesso `flock` usato da [stacks-backup.sh](file:///workspace/restics/stacks-backup.sh).
- **Motore di rotazione**: `stacks-prune.sh` fa `source` di `stacks-backup.sh` e usa `run_engine` (timeout, cleanup container su `INT`/`TERM`, redazione password nei log, eventi JSONL e `flock`), anziché invocare `run-restic.sh`.
- **Retention locale di default** (in [backup.env](file:///workspace/restics/backup.env)): `RETENTION_KEEP_LAST=1`, `RETENTION_KEEP_DAILY=7`, `RETENTION_KEEP_WEEKLY=4`, `RETENTION_KEEP_MONTHLY=3`, con override opzionale per singolo stack nel file `.backup` (e `retention=off`).
- **Grouping Restic**: `--group-by host` così cambi futuri nei percorsi di `.backup` non spezzano la finestra di retention dello stack.
- **Metodo sync cloud**: `rclone sync` eseguito tramite **binario `rclone` sull'host** sui repository locali già cifrati (Restic resta isolato con `--network none`).
- **Propagazione cancellazioni**: modello **mirror** (propaga le rimozioni post-prune), affidandosi al Cestino su Google Drive (test) e a versioning / Object Lock lato bucket quando si passerà a S3/B2/R2/Hetzner.
- **Esclusioni sync**: esclusione esplicita di `locks/**` (`--exclude '/locks/**'`), perché i lock Restic sono effimeri e locali.
- **Libreria provider e segreti**:
  - `rclone.conf.example` versionato nel repo come libreria pronta dei provider (Google Drive, S3/Hetzner, Backblaze B2, Cloudflare R2, SFTP) con segreti vuoti/placeholder;
  - `rclone.conf` reale nella root del progetto (`$SCRIPT_DIR/rclone.conf`, permessi `600`, aggiunto a `.gitignore` per restare fuori da git), comunque sovrascrivibile tramite `RCLONE_CONFIG_FILE` in `backup.env`;
  - `backup.env` versionato senza segreti: definisce solo `RCLONE_CONFIG_FILE`, `CLOUD_REMOTE`, `CLOUD_PATH`, `CLOUD_MODE` e i limiti di trasferimento.
- **Primo target di test**: Google Drive (`[gdrive]`).

---

## 2. Punti aperti / Rimandati

> [!NOTE]
> - **Comportamento di `run-restic.sh` per `forget` e `prune`**: rimandato. In questa fase [run-restic.sh](file:///workspace/restics/run-restic.sh) non viene modificato (`forget` e `prune` restano invocabili manualmente).
> - **Automazione e notifiche**: timer systemd, rotazione dei log in `BACKUP_LOG_DIR` e integrazione Uptime Kuma restano nella fase successiva (come tracciato in [TODO.md](file:///workspace/restics/TODO.md#L127-L128)).

---

## 3. Models (Configurazione, Schemi Dati e Interfacce)

### 3.1 Nuove chiavi in `backup.env`
Tutte opzionali con valori di default coerenti e validati in `read_config` (nessun `source`/`eval`, solo valori letterali):

```dotenv
# --- Rotazione backup locali (stacks-prune.sh) ---
# Politica globale di retention (0 o omesso = disabilitato; almeno una regola > 0 richiesta)
RETENTION_KEEP_LAST=1
RETENTION_KEEP_DAILY=7
RETENTION_KEEP_WEEKLY=4
RETENTION_KEEP_MONTHLY=3
# RETENTION_KEEP_YEARLY=0

# Tempo massimo per forget --prune per singolo repository (default 3600 s).
RESTIC_PRUNE_TIMEOUT=3600

# --- Sync su cloud (stacks-sync.sh) ---
# File di configurazione rclone con i segreti reali (fuori da git, mode 600).
# Default: rclone.conf nella root accanto agli script (partire da rclone.conf.example).
# RCLONE_CONFIG_FILE=/workspace/restics/rclone.conf

# Nome della sezione [remote] definita in RCLONE_CONFIG_FILE (es. gdrive, hetzner-s3, b2).
# CLOUD_REMOTE=gdrive

# Percorso o bucket/prefisso remoto base; ogni stack viene sincronizzato in <CLOUD_REMOTE>:<CLOUD_PATH>/<stack>.
# CLOUD_PATH=restic-backups

# Modalità di sync: mirror (rclone sync, propaga cancellazioni) oppure copy (rclone copy, solo aggiunte).
# CLOUD_MODE=mirror

# Limiti opzionali di trasferimento (utili per non saturare banda o API rate-limit di Google Drive).
# CLOUD_BWLIMIT=10M
# CLOUD_TRANSFERS=2
# CLOUD_TPSLIMIT=4

# Tempo massimo per il sync di un singolo repository (default 3600 s).
SYNC_TIMEOUT=3600
```

### 3.2 Override per stack nel descrittore `.backup`
Direttive opzionali aggiuntive (validate sia in `inspect_stack` / `collect_backup_paths` sia in `stacks-prune.sh`):
- `retention=off` — salta la rotazione automatica per questo stack (mutualmente esclusiva con `keep-*`).
- `keep-last=N`, `keep-daily=N`, `keep-weekly=N`, `keep-monthly=N`, `keep-yearly=N` — interi `>= 0`. Se almeno una direttiva `keep-*` è presente nello stack, sostituisce la politica globale per quel repository (evitando mescolanze inattese tra globale e locale).

### 3.3 Libreria provider `rclone.conf.example` (versionata, senza segreti reali)
Esempio di struttura INI compatibile con `rclone`:

```ini
# Copiare in rclone.conf nella root del progetto (chmod 600, ignorato da git)
# oppure nel percorso indicato da RCLONE_CONFIG_FILE in backup.env, e compilare
# solo la sezione del provider scelto in CLOUD_REMOTE.
# NON committare mai il file rclone.conf con credenziali reali.

[gdrive]
type = drive
scope = drive.file
use_trash = true
# Compilare via `rclone config` (OAuth2) oppure inserire client_id/client_secret/token:
client_id =
client_secret =
token =

[hetzner-s3]
type = s3
provider = Other
endpoint = fsn1.your-objectstorage.com
region = fsn1
access_key_id =
secret_access_key =
acl = private

[b2]
type = b2
account =
key =

[r2]
type = s3
provider = Cloudflare
endpoint = https://<ACCOUNT_ID>.r2.cloudflarestorage.com
access_key_id =
secret_access_key =
acl = private

[sftp]
type = sftp
host =
user =
port = 22
key_file =
```

### 3.4 Interfaccia CLI

```text
# Rotazione locale
sudo bash stacks-prune.sh [-c FILE | --config FILE] [--stack NAME] [--dry-run] [--no-prune]
bash stacks-prune.sh --help

# Sync su cloud
sudo bash stacks-sync.sh [-c FILE | --config FILE] [--stack NAME] [--remote NAME] [--dry-run]
bash stacks-sync.sh --help
```

*(Nota: `--remote NAME` permette di sovrascrivere `CLOUD_REMOTE` da CLI per test o sync verso un secondo provider presente in `rclone.conf`.)*

### 3.5 Eventi JSONL (stdout) ed Exit Codes
Coerenti con [stacks-backup.sh](file:///workspace/restics/stacks-backup.sh) (`run_id`, `timestamp`, `event`, `stack`, `status`, `detail`):
- **Prune**: `prune_started`, `prune_skipped` (`retention=off` o repo non inizializzato), `prune_complete` (`kept=...; removed=...; dry_run=0|1; duration_s=...`), `prune_summary`.
- **Sync**: `sync_started` (`remote=...; path=...; mode=...`), `sync_complete` (`remote=...; dry_run=0|1; duration_s=...`), `sync_summary`.
- **Exit codes**: `0` successo, `1` errore operativo su uno o più stack, `2` errore CLI/configurazione/prerequisiti, `130`/`143` interruzione `INT`/`TERM`.

---

## 4. Ordine di esecuzione (Step-by-step)

1. **Step 1 — Setup `rclone` e configurazione provider** *(primo step)*:
   - Aggiornare `.gitignore` (aggiungere `rclone.conf`) e creare `rclone.conf.example` nella root del progetto.
   - Installare `rclone` sull'host (a cura dell'utente, fuori dal repo), creare `rclone.conf` nella root (`chmod 600`), autorizzare `[gdrive]` via OAuth2 e verificare la connessione con `rclone --config rclone.conf about gdrive:`.
2. **Step 2 — Configurazione condivisa (`backup.env` e `stacks-backup.sh`)**:
   - Estendere `backup.env` e il parser/validatore in `stacks-backup.sh` (chiavi retention + cloud e direttive `.backup`).
3. **Step 3 — Rotazione backup locali (`stacks-prune.sh` + `tests/prune.sh`)**:
   - Implementare `stacks-prune.sh` riusando `run_engine` e `acquire_run_lock`, verificare con test simulati e regressione.
4. **Step 4 — Sync su cloud (`stacks-sync.sh` + `tests/sync.sh`)**:
   - Implementare `stacks-sync.sh` usando `rclone` sull'host, `--exclude '/locks/**'`, `flock` e redazione segreti nei log; verificare con test simulati.
5. **Step 5 — Documentazione, `TODO.md` e collaudo reale**:
   - Aggiornare `README.md` e `TODO.md`, poi collaudare `stacks-prune.sh --dry-run` e `stacks-sync.sh --dry-run` (e reali) su Google Drive.

---

## 5. Architecture & Proposed Changes

```mermaid
flowchart TD
    ENV["backup.env (versionato, no segreti)"] --> BACKUP["stacks-backup.sh"]
    ENV --> PRUNE["stacks-prune.sh"]
    ENV --> SYNC["stacks-sync.sh"]
    RCONF["rclone.conf (mode 600, fuori da git)"] --> SYNC
    PASS["restic.password (secret)"] --> BACKUP
    PASS --> PRUNE

    LOCK[("flock: .stacks-backup.lock")]
    BACKUP -. "lock esclusivo" .-> LOCK
    PRUNE -. "lock esclusivo" .-> LOCK
    SYNC -. "lock esclusivo" .-> LOCK

    BACKUP -->|"Docker restic (--network none)"| REPO[("REPOSITORIES_DIR/&lt;stack&gt;")]
    PRUNE -->|"Docker restic forget --prune (--network none)"| REPO
    REPO -->|"host rclone sync (--exclude /locks/**)"| SYNC
    SYNC -->|"HTTPS/TLS"| CLOUD[("Google Drive / S3 / B2 / SFTP")]
```

---

### Componente 1 — Configurazione, Gitignore e Parser Condiviso

#### [MODIFY] [.gitignore](file:///workspace/restics/.gitignore)
- Aggiungere `rclone.conf` per impedire commit accidentali di credenziali cloud.

#### [MODIFY] [backup.env](file:///workspace/restics/backup.env)
- Aggiungere le chiavi di retention (`RETENTION_KEEP_LAST=1`, `RETENTION_KEEP_DAILY=7`, `RETENTION_KEEP_WEEKLY=4`, `RETENTION_KEEP_MONTHLY=3`, `RESTIC_PRUNE_TIMEOUT=3600`) e le chiavi cloud commentate/pronte per il test (`RCLONE_CONFIG_FILE`, `CLOUD_REMOTE`, `CLOUD_PATH`, `CLOUD_MODE`, `CLOUD_BWLIMIT`, `CLOUD_TRANSFERS`, `CLOUD_TPSLIMIT`, `SYNC_TIMEOUT`).

#### [MODIFY] [stacks-backup.sh](file:///workspace/restics/stacks-backup.sh)
- Estendere `read_config`, `initialize_config` e `check_requirements` per accettare e validare le nuove chiavi:
  - `RETENTION_KEEP_LAST`, `RETENTION_KEEP_DAILY`, `RETENTION_KEEP_WEEKLY`, `RETENTION_KEEP_MONTHLY`, `RETENTION_KEEP_YEARLY` (`^[0-9]+$`)
  - `RESTIC_PRUNE_TIMEOUT`, `SYNC_TIMEOUT` (durate positive)
  - `RCLONE_CONFIG_FILE` (percorso assoluto; default `$SCRIPT_DIR/rclone.conf`)
  - `CLOUD_REMOTE` (`^[A-Za-z0-9._-]+$`, mai inizia con `-`)
  - `CLOUD_PATH` (percorso relativo pulito senza `..`, caratteri di controllo o prefisso `-`)
  - `CLOUD_MODE` (`mirror` | `copy`, default `mirror`)
  - `CLOUD_BWLIMIT` (es. `^[0-9]+([.][0-9]+)?[KMGkmg]?$`), `CLOUD_TRANSFERS` (`^[1-9][0-9]*$`), `CLOUD_TPSLIMIT` (`^[0-9]+([.][0-9]+)?$`)
- Estendere `inspect_stack` e `collect_backup_paths` per riconoscere le direttive opzionali di retention nel file `.backup` (`retention=off`, `keep-last=N`, `keep-daily=N`, `keep-weekly=N`, `keep-monthly=N`, `keep-yearly=N`), continuando a rifiutare ogni direttiva sconosciuta o combinazione invalida (`retention=off` insieme a `keep-*`).

---

### Componente 2 — Rotazione Backup Locali

#### [NEW] `stacks-prune.sh`
Script specialistico che fa `source "$SCRIPT_DIR/stacks-backup.sh"` e orchestra:
1. Parsing CLI: `-c/--config`, `--stack NAME`, `--dry-run`, `--no-prune`, `-h/--help`.
2. Controlli prerequisiti: `EUID == 0`, `check_requirements`, `detect_restic`, `safe_password`, `acquire_run_lock`.
3. Risoluzione target: tutti gli stack con `.backup` (o singolo `--stack NAME`), verifica che il repository esista e sia `ready` (`check_repository`).
4. Calcolo politica effettiva per stack:
   - legge eventuali override nel `.backup`;
   - se `retention=off`, salta con `prune_skipped`;
   - verifica che esista almeno una regola `keep-* > 0` (rifiuta di eseguire `forget` senza regole, per evitare cancellazioni accidentali).
5. Invocazione Restic tramite `run_engine "$name" prune "$RESTIC_PRUNE_TIMEOUT"`:
   - `forget --json --group-by host --keep-last ... --keep-daily ... [--prune]`
   - con `--dry-run`: aggiunge `--dry-run` ed esclude `--prune`.
   - con `--no-prune`: esegue solo `forget` senza compattare i pack.
6. Parsing JSON dell'output `forget` con `jq` per loggare snapshot mantenuti vs rimossi ed emettere `prune_complete` e `prune_summary`.

---

### Componente 3 — Sync su Cloud (`rclone` sull'host)

#### [NEW] `rclone.conf.example`
Libreria versionabile dei provider (`gdrive`, `hetzner-s3`, `b2`, `r2`, `sftp`) con credenziali vuote/placeholder e istruzioni brevi in testa.

#### [NEW] `stacks-sync.sh`
Script specialistico che fa `source "$SCRIPT_DIR/stacks-backup.sh"` e orchestra:
1. Parsing CLI: `-c/--config`, `--stack NAME`, `--remote NAME`, `--dry-run`, `-h/--help`.
2. Verifica prerequisiti: `EUID == 0`, `command -v rclone`, `timeout`, `jq`, `flock`, `stat`, `mktemp`.
3. Controlli sicurezza su `RCLONE_CONFIG_FILE`:
   - `no_symlink_components`, file regolare e leggibile;
   - permessi restrittivi (`stat -c %a` = `600` o `400`, rifiuta se leggibile da gruppo/altri);
   - verifica che la sezione `[<CLOUD_REMOTE>]` esista in `RCLONE_CONFIG_FILE` (tramite `rclone --config "$RCLONE_CONFIG_FILE" listremotes`).
4. Acquisizione `acquire_run_lock` (stesso lock di backup e prune).
5. Selezione repository locali validi (`REPOSITORIES_DIR/<stack>` con file `config`, oppure singolo `--stack NAME`).
6. Esecuzione `rclone` sull'host con `timeout --kill-after=5s "${SYNC_TIMEOUT}s"`:
   - subcomando `sync` per `CLOUD_MODE=mirror`, `copy` per `CLOUD_MODE=copy`
   - `--config "$RCLONE_CONFIG_FILE"`
   - `--exclude '/locks/**'`
   - destinazione per stack: `<remote>:<path>/<stack>` (o `<remote>:<stack>` se `CLOUD_PATH` è vuoto)
   - flag opzionali sicuri da `backup.env` (`--bwlimit`, `--transfers`, `--tpslimit`, `--dry-run`)
   - cattura stderr/stdout in `RUN_TEMP` e salvataggio diagnostica privata in `BACKUP_LOG_DIR` con redazione dei valori sensibili estratti da `RCLONE_CONFIG_FILE` (`token`, `client_secret`, `secret_access_key`, `key`, `pass`).
7. Emissione eventi `sync_started`, `sync_complete`, `sync_summary`.

---

### Componente 4 — Documentazione e Tracking

#### [MODIFY] [README.md](file:///workspace/restics/README.md)
- Documentare `stacks-prune.sh`, `stacks-sync.sh`, le nuove chiavi di `backup.env`, le direttive di retention in `.backup`, l'uso di `rclone.conf.example` e la procedura di setup iniziale di `rclone.conf` per Google Drive.

#### [MODIFY] [TODO.md](file:///workspace/restics/TODO.md)
- Aggiungere la sezione dedicata a rotazione locale e sync cloud e spuntare i passi completati in ordine durante l'implementazione.

---

## 6. Verification Plan

### Automated Tests (simulati senza Docker reale né rete, coerenti con `tests/`)

#### [NEW] `tests/prune.sh`
- Validazione sintassi `bash -n stacks-prune.sh stacks-backup.sh`.
- Parsing CLI (`--help`, `-c`, `--stack`, `--dry-run`, `--no-prune`, opzioni invalide).
- Risoluzione politica globale vs override `.backup` vs `retention=off`.
- Rifiuto se nessuna regola `keep-* > 0` è configurata o se `.backup` combina `retention=off` con `keep-*`.
- Verifica argomenti passati al Docker mock (`forget --json --group-by host ... --prune`, assenza `--prune` con `--dry-run` o `--no-prune`).
- Verifica rispetto del `flock` (rifiuto se lock già acquisito).
- Regressione dei test esistenti in `tests/` (`tests/backup-lifecycle.sh`, `tests/json-handling.sh`, `tests/skip-policy.sh`, `tests/stack-selection.sh`, `tests/run-restic.sh`).

#### [NEW] `tests/sync.sh`
- Validazione sintassi `bash -n stacks-sync.sh`.
- Controllo sicurezza `RCLONE_CONFIG_FILE` (rifiuto se symlink, mancante o permessi troppo aperti `644`).
- Verifica controllo remote inesistente (`listremotes`).
- Verifica redazione credenziali `rclone.conf` nei log diagnostici in caso di errore simulato.
- Verifica argomenti passati al mock `rclone` (`--exclude /locks/**`, `sync` per `mirror`, `copy` per `copy`, `--dry-run`, `--stack NAME`, `--remote NAME`, `--bwlimit`/`--transfers`/`--tpslimit`).
- Verifica rispetto del `flock`.

### Manual Verification (collaudo sul campo a cura dell'utente)
1. **Rotazione locale**:
   - Eseguire `sudo bash stacks-prune.sh -c backup.env --stack <stack-di-prova> --dry-run` e verificare l'elenco snapshot da mantenere/rimuovere.
   - Eseguire senza `--dry-run` su uno stack di prova e verificare integrità con `sudo bash run-restic.sh --stack <stack-di-prova> check`.
2. **Sync Google Drive**:
   - Installare `rclone` sull'host, copiare `rclone.conf.example` in `rclone.conf` nella root del progetto (`chmod 600`) e autorizzare `[gdrive]` con `rclone --config rclone.conf config`.
   - Eseguire `sudo bash stacks-sync.sh -c backup.env --stack <stack-di-prova> --dry-run`.
   - Eseguire il sync reale e verificare su Google Drive la presenza di `restic-backups/<stack-di-prova>/` (e l'assenza di `locks/`).
   - Verificare che un secondo passaggio senza modifiche sia quasi istantaneo e che, dopo un `prune`, i file eliminati finiscano nel Cestino di Google Drive.
