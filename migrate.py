#!/usr/bin/env python3
"""Stellt bestehende Projekte auf die gemeinsamen Claude-Werkzeuge um (dvc tools).

  ./migrate.py                     bekannte Devcontainer-Projekte und ihren Stand anzeigen
  ./migrate.py -n PROJEKT...       Änderungen nur anzeigen
  ./migrate.py PROJEKT...          umstellen
  ./migrate.py --remove-ports SERVICE[,SERVICE...]|alle PROJEKT...
                                   außerdem fest gebundene Ports entfernen (statt dessen: dvc port)

Ergänzt .devcontainer/Dockerfile und .devcontainer/docker-compose.yml, committet und baut
nichts. Mehrfach ausführbar. Passt eine Datei nicht zum Muster der Vorlage oder gibt es in
.devcontainer/ nicht committete Änderungen, bleibt das ganze Projekt unverändert und wird
gemeldet.
"""
import argparse
import difflib
import glob
import os
import re
import shlex
import shutil
import subprocess
import sys

COMPOSE = os.path.join(".devcontainer", "docker-compose.yml")
DOCKERFILE = os.path.join(".devcontainer", "Dockerfile")

VOLUME = """\
# Claude Code und ACP-Agent vom Host, für alle Container gemeinsam (dvc tools update).
# Nur lesbar, damit kein Container die Werkzeuge der anderen verändern kann.
- ${CLAUDE_TOOLS_DIR:-${HOME}/.local/share/claude-tools}:/opt/claude-tools:ro
"""
PATH_BLOCK = """\
# Gemeinsame Werkzeuge vom Host (dvc tools update) haben Vorrang vor den oben installierten
# Versionen; fehlen sie, gelten diese. profile.d: Login-Shells setzen PATH neu.
ENV PATH=/opt/claude-tools/current/bin:$PATH
RUN echo 'PATH=/opt/claude-tools/current/bin:$PATH' > /etc/profile.d/claude-tools.sh

"""


class Mismatch(Exception):
    """Datei passt nicht zum erwarteten Muster."""


class Dirty(Exception):
    """Nicht committete Änderungen in .devcontainer/."""


def is_content(line):
    return line.strip() != "" and not line.lstrip().startswith("#")


def indent(line):
    return len(line) - len(line.lstrip(" "))


def find_key(lines, start, end, key, level=None):
    """Zeile von 'key:' auf der obersten Ebene des Blocks und das Ende ihres Inhalts."""
    content = [i for i in range(start, end) if is_content(lines[i])]
    if not content:
        return None
    level = indent(lines[content[0]]) if level is None else level
    for n, i in enumerate(content):
        if indent(lines[i]) == level and re.match(rf"""\s*["']?{re.escape(key)}["']?\s*:""", lines[i]):
            stop = next((j for j in content[n + 1:]
                         if indent(lines[j]) < level
                         or (indent(lines[j]) == level and not lines[j].lstrip().startswith("- "))), end)
            return i, stop
    return None


def migrate_compose(text):
    lines = text.splitlines(keepends=True)
    if any(is_content(l) and "/opt/claude-tools" in l for l in lines):
        return text
    if any("\t" in l[:len(l) - len(l.lstrip())] for l in lines):
        raise Mismatch("Einrückung mit Tabs")
    services = find_key(lines, 0, len(lines), "services", 0)
    app = services and find_key(lines, services[0] + 1, services[1], "app")
    if not app:
        raise Mismatch("Service 'app' nicht gefunden")
    build = find_key(lines, app[0] + 1, app[1], "build")
    if build and find_key(lines, build[0] + 1, build[1], "target"):
        raise Mismatch("'build.target' gesetzt, Ziel-Stage nicht eindeutig")
    volumes = find_key(lines, app[0] + 1, app[1], "volumes")
    if not volumes:
        raise Mismatch("Service 'app' hat keine 'volumes'")
    if re.sub(r"\s+#.*", "", lines[volumes[0]]).split(":", 1)[1].strip():
        raise Mismatch("'volumes' von 'app' ist keine mehrzeilige Liste")
    items = [i for i in range(volumes[0] + 1, volumes[1]) if is_content(lines[i])]
    if not items or not lines[items[0]].lstrip().startswith("- "):
        raise Mismatch("'volumes' von 'app' ist keine mehrzeilige Liste")
    pad, last = " " * indent(lines[items[0]]), items[-1]
    eol = "\r\n" if lines[last].endswith("\r\n") else "\n"
    if not lines[last].endswith("\n"):
        lines[last] += eol
    lines.insert(last + 1, "".join(pad + l + eol for l in VOLUME.splitlines()))
    return "".join(lines)


def service_ports(text):
    """Je Service mit 'ports:' (Name, Zeile, Ende, Einträge als Text)."""
    lines = text.splitlines(keepends=True)
    services = find_key(lines, 0, len(lines), "services", 0)
    if not services:
        return []
    found, body = [], [i for i in range(services[0] + 1, services[1]) if is_content(lines[i])]
    for i in body:
        if indent(lines[i]) != indent(lines[body[0]]):
            continue
        name = lines[i].split(":", 1)[0].strip().strip("\"'")
        start, stop = find_key(lines, i, services[1], name)
        ports = find_key(lines, start + 1, stop, "ports")
        if not ports:
            continue
        content = [j for j in range(ports[0] + 1, ports[1]) if is_content(lines[j])]
        end = content[-1] + 1 if content else ports[0] + 1
        # Auskommentierte Einträge am Ende der Liste gehören dazu.
        while end < ports[1] and lines[end].lstrip().startswith("#") and (
                indent(lines[end]) > indent(lines[ports[0]])):
            end += 1
        value = re.sub(r"\s+#.*", "", lines[ports[0]]).split(":", 1)[1].strip()
        items = [value] if value else []
        for j in content:
            item = re.sub(r"\s+#.*", "", lines[j]).strip()
            if item.startswith("- ") or not items:
                items.append(item.removeprefix("- ").strip("\"' "))
            else:
                items[-1] += ", " + item
        found.append((name, ports[0], end, items))
    return found


def remove_ports(text, services):
    lines = text.splitlines(keepends=True)
    for name, start, end, items in reversed(service_ports(text)):
        if services != ["alle"] and name not in services:
            continue
        value = lines[start].split(":", 1)[1].strip()
        if value.startswith("!"):  # z. B. "!reset []" in einer Override-Datei
            continue
        if value.startswith(("&", "*")) or value.startswith("[") and "]" not in value:
            raise Mismatch(f"'ports' von '{name}' nicht automatisch entfernbar: {value}")
        del lines[start:end]
        services_at = find_key(lines, 0, len(lines), "services", 0)
        at, stop = find_key(lines, services_at[0] + 1, services_at[1], name)
        if not any(is_content(l) for l in lines[at + 1:stop]):
            raise Mismatch(f"'{name}' enthält nur 'ports', Eintrag von Hand entfernen")
    return "".join(lines)


def compose_files(project):
    main = os.path.join(project, COMPOSE)
    others = sorted(glob.glob(os.path.join(glob.escape(project), ".devcontainer", "docker-compose*.yml")))
    return [main] + [p for p in others if p != main]


def fixed_ports(project):
    """Fest gebundene Ports als Text, leer wenn keine."""
    found = []
    for path in compose_files(project):
        try:
            found += [f"{name} {item}" for name, _, _, items in service_ports(read(path))
                      for item in items if not item.startswith("!")]
        except (OSError, UnicodeDecodeError):
            pass
    return "; ".join(dict.fromkeys(found))


def migrate_dockerfile(text):
    lines = text.splitlines(keepends=True)
    if any(re.match(r"\s*ENV\s+PATH[= ].*/opt/claude-tools/current/bin", l, re.I) for l in lines):
        return text
    stages = [i for i, l in enumerate(lines) if re.match(r"\s*FROM\s", l, re.I)]
    if not stages:
        raise Mismatch("kein FROM gefunden")
    if re.search(r"alpine", lines[stages[-1]], re.I):
        raise Mismatch("Alpine-Image, Claude braucht glibc")
    users = [i for i in range(stages[-1], len(lines)) if re.match(r"\s*USER\s", lines[i], re.I)]
    dev = next((i for i in users if re.match(r"\s*USER\s+dev\s*$", lines[i], re.I)), None)
    if dev is None:
        raise Mismatch("keine Zeile 'USER dev' in der letzten Stage")
    before = [i for i in users if i < dev]
    if before and not re.match(r"\s*USER\s+(root|0)\b", lines[before[-1]], re.I):
        raise Mismatch(f"vor 'USER dev' ist ein anderer User aktiv: {lines[before[-1]].strip()}")
    for l in lines[dev:]:
        if re.match(r"\s*ENV\s+PATH[= ]", l, re.I) and not re.search(r"\$\{?PATH\b", l):
            raise Mismatch(f"PATH wird später ersetzt: {l.strip()}")
    eol = "\r\n" if lines[dev].endswith("\r\n") else "\n"
    lines.insert(dev, PATH_BLOCK.replace("\n", eol))
    return "".join(lines)


def read(path):
    with open(path, encoding="utf-8", newline="") as f:
        return f.read()


def compose_valid(path):
    """None, wenn nicht prüfbar."""
    if not shutil.which("docker"):
        return None
    r = subprocess.run(["docker", "compose", "-f", path, "config", "-q"], capture_output=True, text=True)
    return r.returncode == 0


def git_status(folder, *args):
    """Zeilen von 'git status --porcelain', None außerhalb von Git."""
    try:
        r = subprocess.run(["git", "-C", folder, "status", "--porcelain", *args], capture_output=True,
                           text=True, env=dict(os.environ, LC_ALL="C", GIT_OPTIONAL_LOCKS="0"))
    except FileNotFoundError:  # git nicht installiert
        return None
    if r.returncode != 0:
        if "not a git repository" in r.stderr:
            return None
        raise Mismatch(f"git status: {r.stderr.strip()}")
    return r.stdout.splitlines()


def clean_in_git(path):
    return git_status(os.path.dirname(path), "--ignored", "--", os.path.basename(path)) == []


def check_git(project, force):
    """Hinweis auf offene Änderungen oder None. Dirty, wenn sie sich mit der Umstellung
    vermischen würden; nicht versionierte Dateien tun das nicht."""
    inside = git_status(project, "--", ".devcontainer")
    if any(not l.startswith("??") for l in inside or []):
        text = "nicht committete Änderungen in .devcontainer/"
        if not force:
            raise Dirty(text)
        return text
    if git_status(project, "--", ".", ":(exclude).devcontainer"):
        return "nicht committete Änderungen außerhalb von .devcontainer/, nicht betroffen"
    return None


def plan(project, ports=()):
    """Liste (Pfad, alt, neu) der nötigen Änderungen. 'ports': Services, deren Ports entfallen."""
    changes = []
    steps = [(DOCKERFILE, migrate_dockerfile), (COMPOSE, lambda text: remove_ports(migrate_compose(text), ports))]
    if ports:
        steps += [(os.path.relpath(p, project), lambda text: remove_ports(text, ports))
                  for p in compose_files(project)[1:]]
    for rel, convert in steps:
        path = os.path.realpath(os.path.join(project, rel))
        try:
            old = read(path)
            new = convert(old)
        except FileNotFoundError:
            raise Mismatch(f"{rel} fehlt") from None
        except (Mismatch, OSError, UnicodeDecodeError) as e:
            raise Mismatch(f"{rel}: {e}") from None
        if new != old:
            changes.append((path, old, new))
    return changes


def write(changes):
    temps, backups = [], []
    try:
        for path, _, new in changes:
            temp = path + ".migrate-tmp"
            temps.append(temp)
            with open(temp, "w", encoding="utf-8", newline="") as f:
                f.write(new)
            shutil.copymode(path, temp)
            # Nur werten, wenn die alte Datei für sich gültig war.
            if path.endswith(".yml") and compose_valid(temp) is False and compose_valid(path):
                raise Mismatch(f"{os.path.basename(path)}: docker compose lehnt das Ergebnis ab")
        for path, _, _ in changes:
            if not clean_in_git(path):
                shutil.copy2(path, path + ".bak")
                backups.append(path + ".bak")
        for (path, _, _), temp in zip(changes, temps):
            os.replace(temp, path)
    finally:
        for temp in temps:
            if os.path.exists(temp):
                os.remove(temp)
    return backups


def known_projects():
    r = subprocess.run(["docker", "ps", "-a", "--filter", "label=devcontainer.local_folder",
                        "--format", '{{.Label "devcontainer.local_folder"}}'],
                       capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"migrate: docker antwortet nicht: {r.stderr.strip()}")
    return sorted({l for l in r.stdout.splitlines() if l})


def show_known():
    projects = known_projects()
    if not projects:
        print("Keine Devcontainer gefunden.")
    for project in projects:
        if not os.path.isdir(project):
            state = "Ordner fehlt"
        else:
            try:
                state = "umgestellt"
                if plan(project):
                    state = "offen"
                    check_git(project, force=False)
            except Dirty as e:
                state = f"offen, zuerst committen: {e}"
            except Mismatch as e:
                state = f"von Hand: {e}"
        print(f"{project}\n    {state}")
        ports = fixed_ports(project)
        if ports:
            print(f"    feste Ports: {ports}")
    print("\nUmstellen: ./migrate.py PROJEKT...   (nur anzeigen: -n)")
    print("Feste Ports entfernen: ./migrate.py --remove-ports SERVICE[,SERVICE...]|alle PROJEKT...")


def show_ports(project, removed):
    """Nach dem Umstellen noch fest gebundene Ports nennen."""
    left = fixed_ports(project)
    if left:
        print(f"    weiterhin feste Ports: {left}" + ("" if removed else "  (entfernen: --remove-ports)"))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-n", "--dry-run", action="store_true", help="Änderungen nur anzeigen")
    parser.add_argument("--force", action="store_true",
                        help="auch bei nicht committeten Änderungen in .devcontainer/ umstellen (mit .bak)")
    parser.add_argument("--remove-ports", metavar="SERVICE[,SERVICE...]|alle", default="",
                        help="'ports:' dieser Services entfernen, damit nichts fest am Host gebunden ist")
    parser.add_argument("projects", nargs="*", metavar="PROJEKT")
    args = parser.parse_args()
    ports = [p for p in args.remove_ports.split(",") if p]
    if not args.projects:
        if ports:
            parser.error("--remove-ports braucht mindestens ein PROJEKT")
        show_known()
        return 0
    todo, failed, dirty = [], 0, 0
    for project in args.projects:
        project = os.path.abspath(project)
        print(project)
        try:
            changes = plan(project, ports)
            if not changes:
                print("    bereits umgestellt")
                show_ports(project, ports)
                continue
            note = check_git(project, args.force or args.dry_run)
            if note:
                print(f"    Hinweis: {note}")
            if args.dry_run:
                for path, old, new in changes:
                    rel = os.path.relpath(path, os.path.realpath(project))
                    sys.stdout.writelines(difflib.unified_diff(
                        [l.rstrip("\r\n") + "\n" for l in old.splitlines()],
                        [l.rstrip("\r\n") + "\n" for l in new.splitlines()], rel, rel, n=2))
                continue
            backups = write(changes)
            for path, _, _ in changes:
                print(f"    geändert {os.path.basename(path)}")
            for backup in backups:
                print(f"    Sicherung {backup}  (Datei war nicht committet)")
            show_ports(project, ports)
            todo.append(project)
        except Dirty as e:
            dirty += 1
            print(f"    ÜBERSPRUNGEN: {e}")
        except (Mismatch, OSError) as e:
            failed += 1
            print(f"    NICHT GEÄNDERT: {e}")
    if todo:
        print("\nJetzt je Projekt Änderungen prüfen und neu bauen:")
        for project in todo:
            print(f"    cd {shlex.quote(project)} && git diff .devcontainer && dvc re")
    if dirty:
        print(f"\n{dirty} Projekt(e) übersprungen: .devcontainer/ zuerst committen, oder --force.")
    if failed:
        print(f"\n{failed} Projekt(e) von Hand umstellen, siehe README.md "
              "(Claude Code und ACP-Agent für alle Container).")
    return 1 if failed or dirty else 0


if __name__ == "__main__":
    sys.exit(main())
