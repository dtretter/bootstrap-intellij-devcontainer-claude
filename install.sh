#!/usr/bin/env bash
# Richtet den Host ein bzw. bringt ihn auf den Stand dieser Vorlage. Beliebig oft ausführbar:
# Jeder Schritt ändert nur, was noch fehlt, und ein Problem in einem Schritt hält die
# übrigen nicht auf. Bewusst kein "set -e"; Probleme werden gesammelt und am Ende gemeldet.
set -u

src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
bin="$HOME/.local/bin"
problems=()

ok()      { echo "  ok       $*"; }
changed() { echo "  geändert $*"; }
problem() { echo "  PROBLEM  $*" >&2; problems+=("$*"); }

case "${1-}" in
  "") ;;
  -h|--help)
    echo "Verwendung: $0"
    echo "Installiert dvc, ACP-Wrapper und Claude-Werkzeuge für den aktuellen User. Mehrfach ausführbar."
    exit 0 ;;
  *) echo "install: unbekannte Option '$1'" >&2; exit 1 ;;
esac
if [ "$(id -u)" -eq 0 ]; then
  echo "install: bitte als normaler User ausführen, nicht als root." >&2
  exit 1
fi

echo "Voraussetzungen"
docker_ok=1
if ! command -v docker >/dev/null; then
  docker_ok=0; problem "docker fehlt: https://docs.docker.com/engine/install/"
elif ! docker info >/dev/null 2>&1; then
  docker_ok=0; problem "docker antwortet nicht (Dienst gestartet? User in der Gruppe 'docker'?)"
elif ! docker compose version >/dev/null 2>&1; then
  problem "docker compose fehlt (Paket docker-compose-plugin)"
else
  ok "docker"
fi
if command -v devcontainer >/dev/null; then ok "devcontainer-CLI"
else problem "devcontainer-CLI fehlt: npm install -g @devcontainers/cli"; fi
python_ok=1
if command -v python3 >/dev/null; then ok "python3"
else python_ok=0; problem "python3 fehlt (für den ACP-Wrapper und dvc port)"; fi

echo "Skripte in $bin"
# Kopien statt Symlinks: Ist die Vorlage selbst in einem Devcontainer geöffnet, könnte ein
# Agent dort sonst Skripte ändern, die der Host direkt ausführt.
install_script() {
  local from="$src/$1" to="$bin/$1" had=0
  if [ ! -L "$to" ] && cmp -s "$from" "$to" && [ -x "$to" ]; then ok "$1"; return; fi
  if [ -d "$to" ]; then problem "$to ist ein Verzeichnis"; return; fi
  if [ -e "$to" ] && ! cmp -s "$from" "$to"; then
    cp -p "$to" "$to.bak" || { problem "$to konnte nicht gesichert werden"; return; }
    had=1
  fi
  # Erst daneben schreiben, dann umbenennen: laufende Skripte bleiben unberührt.
  if cp "$from" "$to.new" && chmod 755 "$to.new" && mv -f "$to.new" "$to"; then
    if [ "$had" -eq 1 ]; then changed "$1 (vorige Fassung: $to.bak)"; else changed "$1"; fi
    [ "$1" != acp-wrapper-generic.sh ] || wrapper_changed=1
  else
    rm -f "$to.new"; problem "$1 konnte nicht nach $bin kopiert werden"
  fi
}
wrapper_changed=0
if mkdir -p "$bin"; then
  install_script dvc
  install_script dvc-port
  install_script acp-wrapper-generic.sh
else
  problem "$bin konnte nicht angelegt werden"
fi
case ":$PATH:" in
  *":$bin:"*) ok "$bin im PATH" ;;
  *) problem "$bin ist nicht im PATH (neu anmelden oder im Shell-Profil ergänzen)" ;;
esac

config="${XDG_CONFIG_HOME:-$HOME/.config}/dvc"
if [ "$(cat "$config/template" 2>/dev/null)" = "$src" ]; then ok "Ort der Vorlage"
elif mkdir -p "$config" && printf '%s\n' "$src" > "$config/template"; then changed "Ort der Vorlage: $src"
else problem "$config/template konnte nicht geschrieben werden"; fi

echo "USER_UID/USER_GID"
case "$(basename "${SHELL:-}")" in
  bash) rc="$HOME/.bashrc" ;;
  zsh)  rc="${ZDOTDIR:-$HOME}/.zshrc" ;;
  *)    rc="" ;;
esac
if [ -z "$rc" ]; then
  if [ -n "${USER_UID-}" ] && [ -n "${USER_GID-}" ]; then ok "in der Umgebung gesetzt"
  else problem "USER_UID/USER_GID im Profil von '${SHELL:-?}' selbst setzen (siehe SETUP.md)"; fi
else
  for var in USER_UID USER_GID; do
    if [ "$var" = USER_UID ]; then flag=-u; else flag=-g; fi
    if grep -Eqs "^[[:space:]]*(export[[:space:]]+)?$var=" "$rc"; then ok "$var in $rc"
    # Führender Zeilenumbruch: Die Datei kann ohne Zeilenende aufhören.
    elif printf '\nexport %s=$(id %s)\n' "$var" "$flag" >> "$rc"; then changed "$var in $rc"
    else problem "$var konnte nicht in $rc eingetragen werden"; fi
  done
fi

echo "Claude Code und ACP-Agent"
if [ "$docker_ok" -eq 0 ]; then
  problem "Claude-Werkzeuge nicht installiert, weil docker fehlt"
elif ! DVC_TEMPLATE="$src" bash "$src/dvc" tools update 2>&1 | sed 's/^/  /'; [ "${PIPESTATUS[0]}" -ne 0 ]; then
  problem "Claude-Werkzeuge nicht aktualisiert (Meldung oben), später: dvc tools update"
fi

echo "ACP-Agent in der IDE"
if [ "$python_ok" -eq 1 ]; then
  message="$(python3 - "$HOME/.jetbrains/acp.json" "$bin/acp-wrapper-generic.sh" 2>&1 <<'PY'
import json, os, sys
path, wrapper = os.path.realpath(sys.argv[1]), sys.argv[2]
try:
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except FileNotFoundError:
        text = ""
    data = json.loads(text) if text.strip() else {}
    servers = data.setdefault("agent_servers", {})
    if any(os.path.basename(str(s.get("command"))) == os.path.basename(wrapper) for s in servers.values()):
        print(f"Eintrag in {path}")
        sys.exit(0)
    servers["Claude Code (Devcontainer)"] = {
        "command": wrapper, "args": [], "use_idea_mcp": False, "use_custom_mcp": False}
    os.makedirs(os.path.dirname(path), exist_ok=True)
    mode = os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o600
    if text:
        with open(os.open(path + ".bak", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode), "w", encoding="utf-8") as f:
            f.write(text)
    with open(os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode), "w", encoding="utf-8") as f:
        f.write(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
    os.replace(path + ".new", path)
    print(f"Eintrag in {path} ergänzt")
    sys.exit(10)
except (OSError, ValueError, AttributeError, TypeError) as e:
    print(f"{path} nicht geändert ({e}). Eintrag aus acp.json der Vorlage von Hand ergänzen.")
    sys.exit(1)
PY
)"
  case $? in
    0)  ok "$message" ;;
    10) changed "$message" ;;
    *)  problem "$message" ;;
  esac
else
  problem "acp.json nicht geprüft, weil python3 fehlt"
fi

echo
[ "$wrapper_changed" -eq 0 ] || echo "Der ACP-Wrapper ist neu: IntelliJ einmal ganz beenden und neu starten."
if [ "${#problems[@]}" -eq 0 ]; then
  echo "Fertig."
  exit 0
fi
echo "Noch offen (${#problems[@]}), danach install.sh einfach erneut ausführen:" >&2
printf '  - %s\n' "${problems[@]}" >&2
exit 1
