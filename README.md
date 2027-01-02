# Devcontainer Bootstrap

Minimales Devcontainer-Template mit Claude Code und optionaler IntelliJ-Anbindung per ACP.
Claude analysiert das Projekt im laufenden Container, trägt die benötigten Runtimes und
Services in die Konfiguration ein — danach einmal neu bauen, fertig.

## Welche Datei wofür

- **README.md** (diese Datei) — Überblick und Kurzablauf.
- **[SETUP.md](SETUP.md)** — ausführliche Anleitung: Einbinden in ein *bestehendes* Projekt,
  Details zu jeder Konfigurationsdatei und Anbindung von IntelliJ IDEA per ACP.
- **BOOTSTRAP.md** — Anweisungen für Claude selbst; wird ins Zielprojekt kopiert und dort
  von Claude abgearbeitet.
- **install.sh** — richtet den Host ein bzw. bringt ihn auf den Stand der Vorlage; beliebig
  oft ausführbar.
- **migrate.py** — stellt bestehende Projekte auf die gemeinsamen Claude-Werkzeuge um und
  entfernt auf Wunsch fest gebundene Ports.
- **setup.sh** — kopiert das Template in ein Projekt und setzt den Compose-Namen
  (`./setup.sh <zielverzeichnis>`); bricht ab, wenn dort schon `.devcontainer/` existiert.
- **dvc** — Host-Wrapper für die `devcontainer`-CLI, von `install.sh` nach `~/.local/bin/`
  kopiert; steuert in jedem Projekt den Container im aktuellen Verzeichnis (`dvc up`,
  `dvc sh`, `dvc re`, …). Muss – anders als die übrigen Skripte – *nicht* pro Projekt
  kopiert werden. Für `dvc port` ruft es **dvc-port** auf, das `install.sh` daneben legt.

## Voraussetzungen

Docker, Python 3 und die `devcontainer` CLI (`npm install -g @devcontainers/cli`). Den Rest
richtet `install.sh` ein:

```bash
git clone <diese-vorlage> ~/bootstrap
~/bootstrap/install.sh
```

Es kopiert `dvc`, `dvc-port` und den ACP-Wrapper nach `~/.local/bin/`, trägt `USER_UID`/`USER_GID` ins
Shell-Profil und den Agenten in `~/.jetbrains/acp.json` ein und installiert Claude Code und
den ACP-Agenten für alle Container (siehe [unten](#claude-code-und-acp-agent-für-alle-container)).
Jeder Schritt ändert nur, was noch fehlt; Probleme stehen gesammelt am Ende. Ersetzte Dateien
bleiben als `.bak` liegen. Die folgenden Abschnitte beschreiben dieselben Schritte von Hand.

`USER_UID`/`USER_GID` exportieren, damit Dateien im gemounteten Workspace dem Host-User gehören:

```bash
echo 'export USER_UID=$(id -u)' >> ~/.bashrc
echo 'export USER_GID=$(id -g)' >> ~/.bashrc
source ~/.bashrc
```

Alternativ (zsh: `~/.zshrc`) oder ohne Shell-Profil in `.devcontainer/.env` eintragen —
Details in [SETUP.md](SETUP.md#voraussetzungen). Fehlen die Variablen, wird **still**
UID/GID 1000 verwendet.

Optional für HTTPS mit echtem Zertifikat (`https://<projekt>.<domain>`, auch aus anderen
Containern): [traefik-local-https](https://github.com/dtretter/traefik-local-https) auf dem
Host einrichten (Traefik + Wildcard-DNS, nur Linux mit Docker Engine). Projekte bekommen
dann zusätzlich eine zuschaltbare HTTPS-Variante — Details in
[SETUP.md](SETUP.md#voraussetzungen).

Die Skripte `dvc` und `dvc-port` nach `~/.local/bin/` legen (muss in `$PATH` sein). `dvc` kürzt die `devcontainer`-Aufrufe ab und steuert immer den Container im
aktuellen Verzeichnis:

```bash
install -m755 dvc dvc-port ~/.local/bin/
```

| Befehl | Wirkung |
|---|---|
| `dvc up` | Container starten (`devcontainer up --workspace-folder .`) |
| `dvc sh` | Bash-Shell im laufenden Container öffnen |
| `dvc re` | Container neu bauen (`--remove-existing-container`) |
| `dvc stop` | Alle Container (inkl. weiterer Compose-Services) zum aktuellen Verzeichnis stoppen |
| `dvc rm` | Alle Container stoppen und entfernen (mit Rückfrage; Volumes bleiben erhalten) |
| `dvc tools …` | Claude Code und ACP-Agent für alle Container: `update`, `rollback`, `status` |
| `dvc port …` | Ports des Containers auf `localhost` öffnen, siehe [unten](#ports-öffnen) |
| `dvc help` | Hilfe anzeigen |

Weitere Argumente werden an `devcontainer` durchgereicht, `--workspace-folder .` wird
automatisch ergänzt (z. B. `dvc up --build-no-cache`).

Gibt es im Projekt weitere Konfigurationen unter `.devcontainer/<name>/devcontainer.json`,
wählt `dvc -c <name> …` sie aus; `dvc -c default …` erzwingt die Standardkonfiguration.
Ohne `-c` gilt `DVC_CONFIG`, sonst `https`, falls vorhanden (zuschaltbare HTTPS-Variante
über [traefik-local-https](https://github.com/dtretter/traefik-local-https), siehe SETUP.md).

## Kurzablauf

1. **Template ins Projekt kopieren** — `setup.sh` kopiert `.devcontainer/` (ohne `.env`),
   `BOOTSTRAP.md` und `add-dependency.sh` ins Projekt-Wurzelverzeichnis und bricht ab,
   falls dort schon `.devcontainer/` existiert:
   ```bash
   /pfad/zu/bootstrap/setup.sh mein-projekt
   ```
   (`dvc` liegt bereits global in `~/.local/bin/` und wird nicht mitkopiert.)

2. **Compose-Namen setzen:** erledigt `setup.sh` (Vorgabe `<verzeichnisname>-devcontainer`,
   abweichend per `setup.sh mein-projekt <name>`). Der Name muss eindeutig sein — sonst
   kollidieren mehrere Projekte in Containern und Volumes.

3. **Container starten:**
   ```bash
   cd mein-projekt && dvc up
   ```

4. **Authentifizieren (empfohlen: Setup-Token vom Host):** Einmalig auf dem Host
   `claude setup-token` ausführen (öffnet den Browser, setzt Pro/Max/Team/Enterprise
   voraus) und den ausgegebenen Token in `.devcontainer/.env` eintragen
   (Vorlage: `.devcontainer/.env.example`, ist gitignored). Compose reicht ihn als
   `CLAUDE_CODE_OAUTH_TOKEN` in den Container — kein In-Container-Login, kein
   unzuverlässiger OAuth-Refresh (das Onboarding der interaktiven CLI wird dabei per
   `postCreateCommand` automatisch übersprungen). Alternativ der klassische Weg: im Container `claude`
   starten und den Browser-Login durchführen.

5. **Claude beauftragen:** Shell im Container per `dvc sh`, darin `claude`. Claude Code
   lädt `BOOTSTRAP.md` **nicht** automatisch — weise es deshalb explizit an:
   > Analysiere das Projekt wie in BOOTSTRAP.md beschrieben und passe die Devcontainer-Konfiguration an.

   Claude trägt Runtimes, Services, `postCreateCommand`, `forwardPorts` und Firewall-Regeln
   in die vier Konfigurationsdateien ein, legt in der `CLAUDE.md` Hinweise zu Firewall
   und `WebFetch` an und beschreibt in der `README.md` die Ports — ohne selbst zu bauen oder zu installieren.

6. **Neu bauen** (auf dem Host):
   ```bash
   dvc up --build-no-cache
   ```
   Jetzt werden die Runtimes installiert und via `postCreateCommand` die Projekt-Abhängig-
   keiten geladen. Der Container ist danach vollständig einsatzbereit.

Die Detailschritte, das Einbinden in ein bestehendes Projekt und die IntelliJ/ACP-Anbindung
stehen in **[SETUP.md](SETUP.md)**.

## Ports öffnen

Die Devcontainer binden keine Ports fest an den Host, so können mehrere Projekte mit demselben
Port gleichzeitig laufen. Bei Bedarf im Projektordner auf dem Host, ohne Neubau:

```bash
dvc port 8080            # localhost:8080 -> Devcontainer, bis Strg+C
dvc port -d 8080 5173    # im Hintergrund
dvc port 9090:8080       # auf dem Host Port 9090
dvc port postgres:5432   # anderer Compose-Service
dvc port ls              # alle offenen Ports, auch die anderer Projekte
dvc port --close 8080    # schließen; ohne Port alle des aktuellen Projekts
```

- Ports im Hintergrund überstehen `dvc re`. `dvc stop` und `dvc rm` schließen sie, ein
  Neustart des Rechners ebenfalls.
- Erreichbar nur vom eigenen Rechner (`127.0.0.1`), nicht aus dem Netzwerk.
- Die Firewall im Container bleibt unverändert, der Server darf dort auch nur auf `localhost`
  lauschen. Das Image braucht `socat` (in der Vorlage enthalten).
- Über die HTTPS-Variante ist kein offener Port nötig.

**Bestehende Projekte mit `ports:`:** `./migrate.py` zeigt sie an, entfernt werden sie nur auf
Wunsch. Danach je Projekt einmal `dvc re`:

```bash
./migrate.py --remove-ports app PROJEKT...            # nur der Service app
./migrate.py --remove-ports app,postgres PROJEKT...   # mehrere, oder: alle
```

Soll ein Port dauerhaft gebunden bleiben, am besten nur lokal und änderbar:
`"127.0.0.1:${APP_PORT:-8080}:8080"`.

## Neue Abhängigkeiten nachträglich hinzufügen

Die Firewall blockiert Paket-Registries zur Laufzeit. Vom Host aus `./add-dependency.sh`
ausführen — es öffnet die Firewall kurzzeitig und schließt sie danach wieder. Das Skript
läuft ausschließlich auf dem Host, damit ein Agent im Container das Öffnen nicht selbst
auslösen kann.

## Claude Code und ACP-Agent für alle Container

Beide liegen einmal auf dem Host in `~/.local/share/claude-tools` und sind in jedem Container
nur lesbar unter `/opt/claude-tools` eingehängt. Ein Update gilt damit sofort für alle
Container, ohne Neubau:

```bash
cd ~/bootstrap && git pull && ./install.sh   # oder nur die Werkzeuge: dvc tools update
```

- Installiert werden die Versionen aus `.devcontainer/Dockerfile` der Vorlage. Offene Chats
  wechseln erst, wenn ihr Agent neu startet.
- `dvc tools rollback` aktiviert die vorher aktive Version. `dvc tools update` und `install.sh`
  lassen die zurückgenommene dann aus, bis es eine neuere gibt (oder mit `--force`).
- Die letzten drei Versionen bleiben liegen (`DVC_TOOLS_KEEP`), ältere nur, solange ein
  Container sie benutzt.
- Der ACP-Agent bringt sein eigenes Node mit, das Node des Projekts ist egal. Voraussetzung
  ist ein Image mit glibc (Ubuntu, Debian), nicht Alpine.
- Fehlt das Verzeichnis, gelten die ins Image eingebauten Versionen.

**Bestehende Projekte umstellen:**

```bash
./migrate.py                # bekannte Projekte und ihren Stand anzeigen
./migrate.py -n PROJEKT...  # Änderungen nur anzeigen
./migrate.py PROJEKT...     # umstellen, danach je Projekt einmal: dvc re
```

Projekte mit nicht committeten Änderungen in `.devcontainer/` werden übersprungen (`--force`
stellt sie trotzdem um, mit `.bak`). Passt eine Datei nicht zum Muster der Vorlage, bleibt das Projekt unverändert und wird gemeldet.
Dann von Hand: die Volume-Zeile mit `/opt/claude-tools` aus `docker-compose.yml` und die beiden
`claude-tools`-Zeilen (`ENV PATH`, `profile.d`) aus dem `Dockerfile` der Vorlage übernehmen (im
Dockerfile als root, also vor `USER dev`).

## Toolchain aktuell halten (Renovate)

Renovate läuft selbst gehostet als GitHub Action (`.github/workflows/renovate.yml`, täglich
und manuell über *Actions → Renovate → Run workflow*). Es öffnet PRs für Claude Code und
Claude Agent ACP (gebündelt, montags), Node und das Ubuntu-Basisimage (jeweils nur LTS) sowie
die Action selbst. Regeln: `renovate.json`. Kein Automerge — vor dem Merge neu bauen und die
IDE-Anbindung testen.

Einmalig einrichten: einen **fine-grained Personal Access Token** nur für dieses Repo anlegen
(GitHub → *Settings → Developer settings → Fine-grained tokens*) mit Lese-/Schreibrechten auf
*Contents*, *Pull requests*, *Issues*, *Workflows* und *Commit statuses* sowie Leserechten auf
*Dependabot alerts*. Ihn im Repo als Actions-Secret `RENOVATE_TOKEN` hinterlegen
(*Settings → Secrets and variables → Actions*). Für das Dependency-Dashboard müssen Issues im
Repo aktiviert sein.
