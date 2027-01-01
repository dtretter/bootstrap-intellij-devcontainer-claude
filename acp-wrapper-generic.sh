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
#   4. Endet der Agent (z. B. Container-Neubau mit "dvc re"), kennt der nächste Agent die
#      offenen Chats nicht ("Resource not found"). Der Wrapper merkt sich deshalb ihre
#      Setup-Parameter und lädt einen Chat bei der nächsten Nachricht per session/resume nach.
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


class AgentError(RuntimeError):
    def __init__(self, error):
        self.code = error.get("code")
        super().__init__(error.get("message") or str(error))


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
        self.dead = False
        self.calls = {}  # id eigener Requests -> [Event, Antwort]
        self.call_lock = threading.Lock()
        self.next_call = 0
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

    def alive(self):
        return not self.dead and self.proc.poll() is None

    def call(self, method, params, timeout=90):
        """Eigener Request des Wrappers an den Agenten; die IDE sieht die Antwort nicht.
        Nicht aus dem Reader-Thread aufrufen."""
        entry = [threading.Event(), None]
        with self.call_lock:
            self.next_call += 1
            call_id = f"__wrapper_{self.next_call}__"
            self.calls[call_id] = entry
        try:
            if not self.alive():
                raise RuntimeError(f"Agent für {self.root} wurde beendet.")
            self.write({"jsonrpc": "2.0", "id": call_id, "method": method, "params": params})
            if not entry[0].wait(timeout):
                raise RuntimeError(f"{method}: keine Antwort vom Agenten nach {timeout}s.")
        finally:
            with self.call_lock:
                self.calls.pop(call_id, None)
        msg = entry[1]
        if msg is None:
            raise RuntimeError(f"Agent für {self.root} wurde beendet.")
        if "error" in msg:
            raise AgentError(msg["error"])
        return msg.get("result")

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
            if msg is None:
                continue
            if "method" not in msg:
                with self.call_lock:
                    entry = self.calls.get(msg.get("id"))
                if entry is not None:
                    entry[1] = msg
                    entry[0].set()
                    continue
                if str(msg.get("id")).startswith("__wrapper_"):
                    continue  # verspätete Antwort nach Timeout
            router.from_backend(self, msg)
        self.dead = True
        with self.call_lock:
            waiting = list(self.calls.values())
        for entry in waiting:
            entry[0].set()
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


def resume_params(sid, params):
    """Parameter für session/resume aus denen von session/new, load, resume oder fork."""
    keep = ("cwd", "mcpServers", "additionalDirectories", "systemPrompt", "_meta")
    result = {k: params[k] for k in keep if k in params}
    result["sessionId"] = sid
    result.setdefault("mcpServers", [])
    # Verweise auf eine andere Session gelten nur für das ursprüngliche Anlegen.
    meta = result.get("_meta")
    cc = meta.get("claudeCode") if isinstance(meta, dict) else None
    if isinstance(cc, dict) and isinstance(cc.get("options"), dict):
        opts = {k: v for k, v in cc["options"].items()
                if k not in ("resume", "sessionId", "forkSession", "continue", "resumeSessionAt")}
        result["_meta"] = dict(meta, claudeCode=dict(cc, options=opts))
    return result


class Chat:
    """Was nötig ist, um eine Session in einem neuen Agenten wieder zu laden."""

    def __init__(self, backend, params):
        self.root = backend.root
        self.backend = backend  # Agent, in dem die Session geladen ist
        self.params = params    # für session/resume
        self.settings = {}      # Schlüssel -> (method, params), in Setz-Reihenfolge

    def remember_setting(self, method, params):
        if method == "session/set_mode":
            key = "mode"
        elif method == "session/set_model":
            key = "model"
        elif method == "session/set_config_option":
            key = params.get("configId")
        else:
            return
        self.settings.pop(key, None)
        self.settings[key] = (method, params)

    def sync_options(self, options):
        """Der Agent kann gesetzte Optionen selbst ändern (z. B. Effort bei Modellwechsel)."""
        for opt in options if isinstance(options, list) else []:
            if not isinstance(opt, dict) or "currentValue" not in opt:
                continue
            method, params = self.settings.get(opt.get("id"), (None, None))
            if method == "session/set_config_option":
                self.settings[opt["id"]] = (method, dict(params, value=opt["currentValue"]))


class Router:
    def __init__(self):
        self.chats = {}             # sessionId -> Chat
        self.reviving = {}          # sessionId -> zurückgestellte Client-Nachrichten
        self.start_lock = threading.Lock()
        self.init_params = None
        self.backends = {}          # root -> Backend
        self.sessions = {}          # sessionId -> Backend
        self.pending = {}           # client request id -> (Backend, Request)
        self.agent_reqs = {}        # wrapper-id -> (Backend, original id)
        self.next_id = 0
        self.last = None

    def backend_for_root(self, root):
        with self.start_lock:  # nie zwei Agenten für dasselbe Projekt starten
            with state_lock:
                b = self.backends.get(root)
            if b is None or not b.alive():
                b = Backend(root, self.init_params)
                with state_lock:
                    self.backends[root] = b
            return b

    def handle_lost_chat(self, sid, msg):
        """True, wenn die Session in keinem laufenden Agenten geladen ist und die Nachricht
        deshalb hier behandelt wurde (zurückgestellt, bis die Session wieder geladen ist)."""
        method = msg.get("method")
        with state_lock:
            if sid in self.reviving:
                self.reviving[sid].append(msg)
                return True
            chat = self.chats.get(sid)
            if chat is None or chat.backend.alive() or method == "session/delete":
                return False
            if method == "session/close":
                del self.chats[sid]
            elif method != "session/cancel":
                self.reviving[sid] = [msg]
        if method == "session/close":
            if msg.get("id") is not None:
                send_client({"jsonrpc": "2.0", "id": msg["id"], "result": {}})
        elif method != "session/cancel":  # cancel: es läuft nichts mehr
            # Eigener Thread: Der Agent kann beim Laden Requests an die IDE stellen, deren
            # Antworten die Hauptschleife weiter annehmen muss.
            threading.Thread(target=self.revive, args=(sid, chat), daemon=True).start()
        return True

    def revive(self, sid, chat):
        try:
            backend = self.backend_for_root(chat.root)
            backend.call("session/resume", chat.params)
            for method, params in list(chat.settings.values()):
                try:
                    backend.call(method, params)
                except AgentError as e:
                    log(f"{method} nach Wiederherstellung abgelehnt: {e}")
        except Exception as e:  # noqa: BLE001
            log(f"Session {sid} nicht wiederhergestellt: {e}")
            text = str(e)
            if isinstance(e, AgentError):
                text = ("Der Agent wurde neu gestartet und dieser Chat konnte nicht wieder geladen "
                        f"werden ({e}). Bitte einen neuen Chat öffnen.")
            with state_lock:
                waiting = self.reviving.pop(sid)
            for msg in waiting:
                send_error(msg.get("id"), text)
            return
        log(f"Session {sid} nach Agent-Neustart wiederhergestellt")
        with state_lock:
            chat.backend = backend
            self.sessions[sid] = backend
        while True:
            with state_lock:
                if not self.reviving[sid]:
                    del self.reviving[sid]
                    return
                msg = self.reviving[sid].pop(0)
            self.forward(backend, msg)

    def forward(self, backend, msg):
        req_id = msg.get("id")
        self.last = backend
        if req_id is not None:
            with state_lock:
                self.pending[req_id] = (backend, msg)
        try:
            backend.write(msg)
        except (OSError, ValueError):
            with state_lock:
                open_request = self.pending.pop(req_id, None) is not None
            if open_request:  # sonst hat backend_died schon geantwortet
                send_error(req_id, f"Agent für {backend.root} nicht mehr erreichbar.")

    def from_client(self, msg):
        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params") if isinstance(msg.get("params"), dict) else {}

        if method is None:  # Antwort des Clients auf einen Agent-Request
            with state_lock:
                target = self.agent_reqs.pop(req_id, None)
            if target:
                backend, orig_id = target
                try:
                    backend.write(dict(msg, id=orig_id))
                except (OSError, ValueError):
                    log(f"Antwort verworfen, Agent für {backend.root} ist beendet.")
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
            if method not in SESSION_SETUP_METHODS and self.handle_lost_chat(sid, msg):
                return
            with state_lock:
                backend = self.sessions.get(sid)
            if backend is not None and not backend.alive():
                backend = None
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

        self.forward(backend, msg)

    def from_backend(self, backend, msg):
        if "method" in msg and "id" in msg:  # Request vom Agenten -> ID eindeutig machen
            with state_lock:
                self.next_id += 1
                wid = f"w{self.next_id}"
                self.agent_reqs[wid] = (backend, msg["id"])
            msg = dict(msg, id=wid)
        elif "method" not in msg and "id" in msg:  # Antwort auf Client-Request
            with state_lock:
                _, request = self.pending.pop(msg["id"], (None, None))
                result = msg.get("result")
                if isinstance(result, dict) and isinstance(result.get("sessionId"), str):
                    self.sessions[result["sessionId"]] = backend
                if request is not None and "error" not in msg:
                    self.track_response(backend, request, result)
        elif msg.get("method") == "session/update":
            with state_lock:
                self.track_update(msg.get("params"))
        send_client(msg)

    def track_response(self, backend, request, result):
        """Merkt sich nach erfolgreichen Requests, was revive() braucht (unter state_lock)."""
        method = request.get("method")
        params = request.get("params") if isinstance(request.get("params"), dict) else {}
        result = result if isinstance(result, dict) else {}
        sid = params.get("sessionId")
        if method in SESSION_SETUP_METHODS:
            if method in ("session/new", "session/fork"):
                sid = result.get("sessionId")
            if isinstance(sid, str):
                chat = Chat(backend, resume_params(sid, params))
                if sid in self.chats:
                    chat.settings = self.chats[sid].settings
                self.chats[sid] = chat
        elif method in ("session/close", "session/delete"):
            self.chats.pop(sid, None)
        elif sid in self.chats:
            self.chats[sid].remember_setting(method, params)
            self.chats[sid].sync_options(result.get("configOptions"))

    def track_update(self, params):
        params = params if isinstance(params, dict) else {}
        sid, update = params.get("sessionId"), params.get("update")
        chat = self.chats.get(sid)
        if chat is None or not isinstance(update, dict) or sid in self.reviving:
            return
        if update.get("sessionUpdate") == "current_mode_update":
            chat.remember_setting("session/set_mode",
                                  {"sessionId": sid, "modeId": update.get("currentModeId")})
        elif update.get("sessionUpdate") == "config_option_update":
            chat.sync_options(update.get("configOptions"))

    def backend_died(self, backend):
        with state_lock:
            dead = [rid for rid, (b, _) in self.pending.items() if b is backend]
            for rid in dead:
                self.pending.pop(rid, None)
            self.backends = {r: b for r, b in self.backends.items() if b is not backend}
            self.sessions = {s: b for s, b in self.sessions.items() if b is not backend}
            self.agent_reqs = {w: t for w, t in self.agent_reqs.items() if t[0] is not backend}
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
