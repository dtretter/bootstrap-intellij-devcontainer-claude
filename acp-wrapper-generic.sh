#!/usr/bin/env python3
# Generischer ACP-Wrapper für alle Projekte, die diesem Devcontainer-Muster folgen.
# (Python trotz .sh-Endung, damit bestehende acp.json-Einträge weiter passen.)
#
# Air (IntelliJ ab 2026.3) startet den Wrapper NICHT im Projektverzeichnis, sondern unter
# ~/.cache/JetBrains/<IDE>/air/acp-process/<agent>/ -- und ggf. einen Prozess für mehrere
# Projekte. Das Projekt steht erst im Feld "cwd" von session/new (bzw. session/load ...).
# Die IDE schickt das aber erst, wenn "initialize" beantwortet ist. Deshalb:
#
#   1. "initialize" beantwortet der Wrapper selbst (zuletzt vom echten Agenten für diesen
#      Client gemerkte Antwort, sonst eingebauter Default) -- kein Warten, kein Deadlock.
#      Ausnahme früherer AI-Assistant-Chat: der startet im Projektverzeichnis, dann wird der
#      Agent sofort gestartet und seine echte initialize-Antwort durchgereicht.
#   2. Beim ersten Request mit "cwd" wird das Projekt ermittelt (nach oben bis
#      .devcontainer/docker-compose.yml), im Container "claude-agent-acp" gestartet und
#      dort "initialize" nachgeholt. Danach wird durchgereicht.
#   3. Pro Projekt ein Agent-Prozess; Requests werden über die sessionId zugeordnet.
#      Pfade werden wie bisher zwischen Host-Projekt und /workspace umgeschrieben.
#
# Debug-Log: ACP_WRAPPER_LOG=/tmp/acp-wrapper.log in der Umgebung setzen.

import json
import os
import subprocess
import sys
import threading

SERVICE = "app"
CONTAINER_WORKSPACE = "/workspace"
COMPOSE_REL = os.path.join(".devcontainer", "docker-compose.yml")
CACHE_FILE = os.path.join(
    os.environ.get("XDG_CACHE_HOME", os.path.expanduser("~/.cache")),
    "acp-wrapper-generic", "initialize.json",
)
DEFAULT_INIT_RESULT = {
    "protocolVersion": 1,
    "agentCapabilities": {
        "promptCapabilities": {"image": True, "embeddedContext": True},
        "mcpCapabilities": {"http": True, "sse": True},
        "loadSession": True,
        "sessionCapabilities": {"close": {}, "fork": {}, "list": {}, "resume": {}},
    },
    # "version" ist Pflicht (JetBrains-Client lehnt die Antwort sonst ab)
    "agentInfo": {"name": "@agentclientprotocol/claude-agent-acp", "title": "Claude Agent",
                  "version": "0.115.0"},
    "authMethods": [],
}

out_lock = threading.Lock()
state_lock = threading.Lock()
LOG_PATH = os.environ.get("ACP_WRAPPER_LOG")
# Alternativ ohne env: Datei ~/.cache/acp-wrapper-generic/debug anlegen -> Log nach /tmp/acp-wrapper.log
if not LOG_PATH and os.path.exists(os.path.join(os.path.dirname(CACHE_FILE), "debug")):
    LOG_PATH = "/tmp/acp-wrapper.log"


def trace(direction, line):
    if LOG_PATH:
        try:
            with open(LOG_PATH, "a") as f:
                f.write(f"{direction} {line[:2000]}\n")
        except OSError:
            pass


def log(msg):
    print(f"[acp-wrapper] {msg}", file=sys.stderr, flush=True)
    if LOG_PATH:
        try:
            with open(LOG_PATH, "a") as f:
                f.write(f"[pid {os.getpid()}] {msg}\n")
        except OSError:
            pass


def send_client(obj):
    line = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
    trace("<< IDE", line)
    with out_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def send_error(req_id, message, code=-32603):
    if req_id is not None:
        send_client({"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}})


def find_project_root(cwd):
    path = os.path.realpath(cwd)
    while True:
        if os.path.isfile(os.path.join(path, COMPOSE_REL)):
            return path
        parent = os.path.dirname(path)
        if parent == path:
            return None
        path = parent


def rewrite(obj, src, dst):
    """Ersetzt Pfadpräfix src durch dst in allen Strings (rekursiv)."""
    if isinstance(obj, str):
        return obj.replace(src, dst)  # wie bisher per sed: jedes Vorkommen
    if isinstance(obj, list):
        return [rewrite(x, src, dst) for x in obj]
    if isinstance(obj, dict):
        return {k: rewrite(v, src, dst) for k, v in obj.items()}
    return obj


class Backend:
    def __init__(self, root, init_params):
        self.root = root
        compose = os.path.join(root, COMPOSE_REL)
        ps = subprocess.run(
            ["docker", "compose", "-f", compose, "ps", "--status", "running", "--services"],
            cwd=root, capture_output=True, text=True,
        )
        if SERVICE not in ps.stdout.split():
            raise RuntimeError(
                f"Container für {root} läuft nicht -- vorher 'devcontainer up' (bzw. 'dvc up') "
                f"in diesem Projekt ausführen.")
        self.proc = subprocess.Popen(
            # ACP v1 erzwingen: claude-agent-acp (>= 0.115) routet Clients mit
            # protocolVersion >= 2 auf ACP v2. Der Wrapper beantwortet "initialize" im
            # Air-Ablauf aber selbst mit einer v1-Antwort (Cache/Default) und reicht danach die
            # Original-Parameter weiter -> IDE und Agent würden verschiedene Versionen sprechen.
            # ACP v2 ist laut SDK (2.12) noch "Preview" (inkompatible Änderungen möglich).
            # Entfernen, sobald v2 stabil ist.
            ["docker", "compose", "-f", compose, "exec", "-T",
             "-e", "CLAUDE_AGENT_ACP_PROTOCOL=v1", SERVICE, "claude-agent-acp"],
            cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1,
        )
        self.write_lock = threading.Lock()
        self.init_result = None
        # initialize nachholen und Antwort synchron abwarten
        self.write({"jsonrpc": "2.0", "id": "__wrapper_init__", "method": "initialize",
                    "params": init_params or {"protocolVersion": 1}})
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError(f"claude-agent-acp im Container von {root} hat sich beendet.")
            msg = self.from_agent(line)
            if msg is None:
                continue
            if msg.get("id") == "__wrapper_init__":
                self.init_result = msg.get("result")
                if self.init_result is not None:
                    save_init_cache(init_params, self.init_result)
                break
            send_client(msg)  # z. B. frühe Notifications
        threading.Thread(target=self.reader, daemon=True).start()
        log(f"Agent gestartet für {root}")

    def write(self, obj):
        obj = rewrite(obj, self.root, CONTAINER_WORKSPACE)
        obj.setdefault("jsonrpc", "2.0")
        line = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
        with self.write_lock:
            self.proc.stdin.write(line + "\n")
            self.proc.stdin.flush()

    def from_agent(self, line):
        line = line.strip()
        if not line:
            return None
        try:
            return rewrite(json.loads(line), CONTAINER_WORKSPACE, self.root)
        except json.JSONDecodeError:
            log(f"Ungültige Zeile vom Agenten: {line[:200]}")
            return None

    def reader(self):
        for line in self.proc.stdout:
            msg = self.from_agent(line)
            if msg is not None:
                router.from_backend(self, msg)
        log(f"Agent für {self.root} beendet.")
        router.backend_died(self)


def cache_file_for(client_params):
    """Die Antwort des Agenten hängt von den Client-Fähigkeiten ab -> pro Client merken."""
    params = client_params or {}
    # v1: clientInfo, v2: info
    name = (params.get("clientInfo") or params.get("info") or {}).get("name") or "unknown"
    safe = "".join(c if c.isalnum() or c in "-_." else "_" for c in name)
    return os.path.join(os.path.dirname(CACHE_FILE), f"initialize-{safe}.json")


def save_init_cache(client_params, result):
    try:
        os.makedirs(os.path.dirname(CACHE_FILE), exist_ok=True)
        with open(cache_file_for(client_params), "w") as f:
            json.dump(result, f)
    except OSError:
        pass


def load_init_result(client_params):
    result = DEFAULT_INIT_RESULT
    try:
        with open(cache_file_for(client_params)) as f:
            result = json.load(f)
    except (OSError, ValueError):
        pass
    result = dict(result)
    client_ver = (client_params or {}).get("protocolVersion")
    if isinstance(client_ver, int):
        result["protocolVersion"] = min(client_ver, result.get("protocolVersion", 1))
    return result


SESSION_SETUP_METHODS = {"session/new", "session/load", "session/resume", "session/fork"}


def keep_builtin_tools(msg):
    """Die IDE (JetBrains) schickt in session/new u. U. _meta.disableBuiltInTools=true bzw.
    _meta.claudeCode.options.tools=[] -- sie erwartet, die Tools selbst per MCP zu liefern
    (use_idea_mcp). Ist das aus, hat Claude gar keine Tools und "spielt" Tool-Aufrufe nur
    als Text. Daher hier entfernen, damit claude-agent-acp das claude_code-Preset nutzt."""
    params = msg.get("params")
    meta = params.get("_meta") if isinstance(params, dict) else None
    if not isinstance(meta, dict):
        return msg
    meta = dict(meta)
    removed = []
    # Nur "alles aus" neutralisieren; eine bewusst eingeschränkte Tool-Liste bleibt erhalten.
    if meta.get("disableBuiltInTools") is True:
        removed.append(f"_meta.disableBuiltInTools={meta.pop('disableBuiltInTools')!r}")
    cc = meta.get("claudeCode")
    if (isinstance(cc, dict) and isinstance(cc.get("options"), dict)
            and cc["options"].get("tools") == []):
        opts = dict(cc["options"])
        removed.append(f"_meta.claudeCode.options.tools={json.dumps(opts.pop('tools'))[:200]}")
        meta["claudeCode"] = dict(cc, options=opts)
    if not removed:
        return msg
    log(f"{msg.get('method')}: entfernt {', '.join(removed)}")
    return dict(msg, params=dict(params, _meta=meta))


class Router:
    def __init__(self):
        self.init_params = None
        self.backends = {}          # root -> Backend
        self.sessions = {}          # sessionId -> Backend
        self.pending = {}           # client request id -> Backend (für sessionId aus Antwort)
        self.agent_reqs = {}        # wrapper-id -> (Backend, original id)
        self.next_id = 0
        self.last = None

    def backend_for_root(self, root):
        with state_lock:
            b = self.backends.get(root)
        if b is None or b.proc.poll() is not None:
            b = Backend(root, self.init_params)
            with state_lock:
                self.backends[root] = b
        return b

    def from_client(self, msg):
        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params") if isinstance(msg.get("params"), dict) else {}

        if method is None:  # Antwort des Clients auf einen Agent-Request
            with state_lock:
                target = self.agent_reqs.pop(req_id, None)
            if target:
                backend, orig_id = target
                msg = dict(msg, id=orig_id)
                backend.write(msg)
            return

        if method == "initialize":
            self.init_params = params
            # Früherer AI Assistant: startet den Wrapper im Projekt -> Agent sofort starten
            # und seine echte initialize-Antwort durchreichen (wie der alte Bash-Wrapper).
            root = find_project_root(os.getcwd())
            if root is not None:
                try:
                    backend = self.backend_for_root(root)
                    if backend.init_result is not None:
                        self.last = backend
                        send_client({"jsonrpc": "2.0", "id": req_id, "result": backend.init_result})
                        return
                except Exception as e:  # noqa: BLE001  -- Fehler kommt dann bei session/new
                    log(str(e))
            # Air: Projekt erst mit session/new bekannt -> gemerkte bzw. Default-Antwort
            send_client({"jsonrpc": "2.0", "id": req_id, "result": load_init_result(params)})
            return

        backend = None
        sid = params.get("sessionId")
        if sid is not None:
            with state_lock:
                backend = self.sessions.get(sid)
        if backend is None and isinstance(params.get("cwd"), str):
            root = find_project_root(params["cwd"])
            if root is None:
                send_error(req_id,
                           f"Kein {COMPOSE_REL} unter {params['cwd']} (oder darüber) gefunden. "
                           "Air-Worktree-Sessions werden nicht unterstützt -- Session direkt im Projekt starten.")
                return
            try:
                backend = self.backend_for_root(root)
            except Exception as e:  # noqa: BLE001
                log(str(e))
                send_error(req_id, str(e))
                return
            if sid is not None:
                with state_lock:
                    self.sessions[sid] = backend
        if backend is None:
            backend = self.last
        if backend is None:
            # Fallback für den früheren AI Assistant: der startet den Wrapper im Projekt.
            root = find_project_root(os.getcwd())
            if root is not None:
                try:
                    backend = self.backend_for_root(root)
                except Exception as e:  # noqa: BLE001
                    log(str(e))
                    send_error(req_id, str(e))
                    return
        if backend is None:
            if method == "session/list":
                send_client({"jsonrpc": "2.0", "id": req_id, "result": {"sessions": []}})
            elif req_id is not None:
                send_error(req_id, f"Kein Projekt bekannt für '{method}' (noch keine Session gestartet).")
            return

        if method in SESSION_SETUP_METHODS:
            msg = keep_builtin_tools(msg)

        self.last = backend
        if req_id is not None:
            with state_lock:
                self.pending[req_id] = backend
        try:
            backend.write(msg)
        except (BrokenPipeError, OSError):
            send_error(req_id, f"Agent für {backend.root} nicht mehr erreichbar.")

    def from_backend(self, backend, msg):
        if "method" in msg and "id" in msg:  # Request vom Agenten -> ID eindeutig machen
            with state_lock:
                self.next_id += 1
                wid = f"w{self.next_id}"
                self.agent_reqs[wid] = (backend, msg["id"])
            msg = dict(msg, id=wid)
        elif "method" not in msg and "id" in msg:  # Antwort auf Client-Request
            with state_lock:
                self.pending.pop(msg["id"], None)
                result = msg.get("result")
                if isinstance(result, dict) and isinstance(result.get("sessionId"), str):
                    self.sessions[result["sessionId"]] = backend
        send_client(msg)

    def backend_died(self, backend):
        with state_lock:
            dead = [rid for rid, b in self.pending.items() if b is backend]
            for rid in dead:
                self.pending.pop(rid, None)
            self.backends = {r: b for r, b in self.backends.items() if b is not backend}
            self.sessions = {s: b for s, b in self.sessions.items() if b is not backend}
            if self.last is backend:
                self.last = None
        for rid in dead:
            send_error(rid, f"Agent für {backend.root} wurde beendet.")


router = Router()


def main():
    log(f"gestartet, cwd={os.getcwd()}")
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            log(f"Ungültige Zeile vom Client: {line[:200]}")
            continue
        trace(">> IDE", line)
        router.from_client(msg)
    for b in list(router.backends.values()):
        try:
            b.proc.stdin.close()
        except OSError:
            pass


if __name__ == "__main__":
    main()
