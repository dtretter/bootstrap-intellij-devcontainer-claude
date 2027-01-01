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
- **setup.sh** — kopiert das Template in ein Projekt und setzt den Compose-Namen
  (`./setup.sh <zielverzeichnis>`); bricht ab, wenn dort schon `.devcontainer/` existiert.
- **dvc** — Host-Wrapper für die `devcontainer`-CLI. Einmalig nach `~/.local/bin/` legen;
  steuert danach in jedem Projekt den Container im aktuellen Verzeichnis (`dvc up`,
  `dvc sh`, `dvc re`, …). Muss – anders als die übrigen Skripte – *nicht* pro Projekt
  kopiert werden.

## Voraussetzungen

Docker und die `devcontainer` CLI (`npm install -g @devcontainers/cli`). Einmalig `USER_UID`/`USER_GID` exportieren, damit Dateien
im gemounteten Workspace dem Host-User gehören:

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

Empfohlen: das mitgelieferte `dvc`-Skript einmalig nach `~/.local/bin/` legen (muss in
`$PATH` sein). Es kürzt die `devcontainer`-Aufrufe ab und steuert immer den Container im
aktuellen Verzeichnis:

```bash
install -m755 dvc ~/.local/bin/dvc
```

| Befehl | Wirkung |
|---|---|
| `dvc up` | Container starten (`devcontainer up --workspace-folder .`) |
| `dvc sh` | Bash-Shell im laufenden Container öffnen |
| `dvc re` | Container neu bauen (`--remove-existing-container`) |
| `dvc stop` | Alle Container (inkl. weiterer Compose-Services) zum aktuellen Verzeichnis stoppen |
| `dvc rm` | Alle Container stoppen und entfernen (mit Rückfrage; Volumes bleiben erhalten) |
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
   in die vier Konfigurationsdateien ein und legt in der `CLAUDE.md` Hinweise zu Firewall
   und `WebFetch` an — ohne selbst zu bauen oder zu installieren.

6. **Neu bauen** (auf dem Host):
   ```bash
   dvc up --build-no-cache
   ```
   Jetzt werden die Runtimes installiert und via `postCreateCommand` die Projekt-Abhängig-
   keiten geladen. Der Container ist danach vollständig einsatzbereit.

Die Detailschritte, das Einbinden in ein bestehendes Projekt und die IntelliJ/ACP-Anbindung
stehen in **[SETUP.md](SETUP.md)**.

## Neue Abhängigkeiten nachträglich hinzufügen

Die Firewall blockiert Paket-Registries zur Laufzeit. Vom Host aus `./add-dependency.sh`
ausführen — es öffnet die Firewall kurzzeitig und schließt sie danach wieder. Das Skript
läuft ausschließlich auf dem Host, damit ein Agent im Container das Öffnen nicht selbst
auslösen kann.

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
