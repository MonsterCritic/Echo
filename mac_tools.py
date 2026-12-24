#!/usr/bin/env python3
"""
What Claude may do on this Mac during a spoken conversation: a small MCP server
over stdio, started by the `claude` command (see talk.py).

A fixed list on purpose. No shell, no files, no clicking. Some actions reach further,
typing, sending and messages to Claude Code chats, so they are refused in a turn in which web pages were read: a page must not get to speak
in the user's name. Return is pressed only when the user said "send" in that very
question (talk.py checks the words, not Claude), and once. And every action waits until the question is surely over, since
Claude starts answering while the user may still go on talking.
"""
from __future__ import annotations
import difflib
import glob
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime
from urllib.parse import quote, urlencode, urlparse

HERE    = os.path.dirname(os.path.abspath(__file__))
SUPPORT = os.path.expanduser("~/Library/Application Support/Echo")
TURN    = os.path.join(SUPPORT, "talk_turn.json")
HELPER  = os.path.join(HERE, "paste_helper")
CHATS   = os.path.expanduser("~/Library/Application Support/Claude/claude-code-sessions")
DRY     = bool(os.environ.get("ECHO_DRY"))        # tests: say what would be run
APP_DIRS = ["/Applications", "/Applications/Utilities", "/System/Applications",
            "/System/Applications/Utilities", os.path.expanduser("~/Applications"),
            "/System/Library/CoreServices"]


class Refused(Exception):
    pass


def run(cmd: list[str], timeout: float = 15) -> subprocess.CompletedProcess:
    if DRY:
        return subprocess.CompletedProcess(cmd, 0, "DRY " + json.dumps(cmd, ensure_ascii=False), "")
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


def opened(cmd: list[str], what: str) -> str:
    r = run(cmd)
    if r.returncode:
        raise Refused(f"could not open {what}: {r.stderr.strip()[:200]}")
    return f"Opened {what}." + (" " + r.stdout if DRY else "")


# ── The turn ──────────────────────────────────────────────────────────────────

def turn() -> dict:
    try:
        with open(TURN) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def wait_for_turn(reaches_out: bool):
    t = turn()
    if not t:
        raise Refused("no question is being answered")
    until = max(t.get("not_before", 0), t.get("asked", 0) + (2.0 if reaches_out else 0.8))
    while time.time() < until:
        time.sleep(0.05)
    now = turn()
    if now.get("id") != t.get("id") or now.get("cancelled"):
        raise Refused("the user went on talking or stopped this; do nothing")
    if reaches_out and now.get("web"):
        raise Refused("web pages were read for this question, so typing and messages are off "
                      "until the user's next one. Ask them to repeat what to write")


# ── Apps and pages ────────────────────────────────────────────────────────────

def apps() -> dict[str, str]:
    found: dict[str, str] = {}
    for d in APP_DIRS:
        for p in glob.glob(d + "/*.app") + glob.glob(d + "/*/*.app"):
            found.setdefault(os.path.basename(p)[:-4], p)
    return found


def find_app(name: str) -> tuple[str, str]:
    have = apps()
    low = {k.lower(): k for k in have}
    want = name.strip().lower().removesuffix(".app")
    if want in low:
        k = low[want]
        return k, have[k]
    part = sorted((k for k in low if re.search(r"\b" + re.escape(want), k)), key=len)
    close = part or difflib.get_close_matches(want, low, 1, 0.75)
    if not close:
        raise Refused(f"there is no app called {name!r}")
    k = low[close[0]]
    return k, have[k]


def open_app(name: str) -> str:
    wait_for_turn(False)
    k, path = find_app(name)
    return opened(["/usr/bin/open", "-a", path], k)


def browser(url: str, what: str) -> str:
    chrome = "/Applications/Google Chrome.app"
    return opened(["/usr/bin/open"] + (["-a", chrome] if os.path.exists(chrome) else []) + [url], what)


def google_search(query: str) -> str:
    wait_for_turn(False)
    return browser("https://www.google.com/search?q=" + quote(query[:300]), f"Google results for {query!r}")


def open_page(url: str) -> str:
    wait_for_turn(False)
    if "://" not in url:
        url = "https://" + url
    u = urlparse(url)
    # Long addresses are how a page would get data carried out.
    if u.scheme not in ("https", "http") or not u.hostname or u.username or len(url) > 250 or re.search(r"[\s\x00-\x1f]", url):
        raise Refused("only an ordinary, short web address can be opened")
    return browser(url, url)


def helper(args: list[str], text: str, timeout: float = 15) -> subprocess.CompletedProcess:
    """paste_helper with `text` on the clipboard, which is put back afterwards."""
    if DRY:
        return run([HELPER] + args)
    old = subprocess.run(["/usr/bin/pbpaste"], capture_output=True).stdout
    env = {**os.environ, "LANG": "en_US.UTF-8"}
    subprocess.run(["/usr/bin/pbcopy"], input=text.encode(), env=env)
    try:
        return run([HELPER] + args, timeout)
    finally:
        time.sleep(0.4)                           # let the app read it first
        subprocess.run(["/usr/bin/pbcopy"], input=old, env=env)


inserted: dict = {}                               # what was put where in this turn, for press_send


def press_send() -> str:
    t = turn()
    if not t.get("send"):
        raise Refused("the user did not say to send it in this request. The text stays where it is; "
                      "they can say 'send'")
    if inserted.get("pressed") == t.get("id"):
        raise Refused("it was already pressed once for this request")
    wait_for_turn(True)
    args = ["--press-return"]
    if inserted.get("turn") == t.get("id"):
        args += ["--contains", inserted["text"][:200]]
    r = run([HELPER] + args)
    if r.returncode:
        raise Refused("nothing was sent: " + r.stderr.strip()[:120].replace("_", " ").lower())
    inserted["pressed"] = t.get("id")
    app, _, how = r.stdout.strip().rpartition("|")
    if how == "UNCHANGED":
        return f"Pressed Return in {app}, but the text is still in the field, so it was probably NOT sent."
    return f"Pressed Return in {app}; the text left the field." + (" " + r.stdout if DRY else "")


def type_text(text: str) -> str:
    wait_for_turn(True)
    r = helper([""], text)
    if r.returncode:
        raise Refused("typing failed: " + (r.stderr.strip()[:120] or "unknown reason"))
    inserted.update(turn=turn().get("id"), text=text)
    return f"Inserted into the front app ({r.stdout.strip()}), not sent."


# ── Claude Code chats ─────────────────────────────────────────────────────────

def chats() -> list[dict]:
    out = []
    for p in glob.glob(CHATS + "/**/local_*.json", recursive=True):
        try:
            with open(p) as f:
                d = json.load(f)
        except (OSError, ValueError):
            continue
        sid = str(d.get("sessionId", ""))
        folder = d.get("originCwd") or d.get("cwd") or ""
        if d.get("isArchived") or not re.fullmatch(r"local_[A-Za-z0-9-]{1,64}", sid) or not folder:
            continue
        out.append({"id": sid, "title": d.get("title") or "untitled", "folder": folder,
                    "at": (d.get("lastActivityAt") or 0) / 1000})
    return sorted(out, key=lambda c: -c["at"])


def project(folder: str) -> str:
    n = os.path.basename(folder.rstrip("/"))
    return "Echo (context-helper)" if n == "context-helper" else n


def claude_chats(query: str = "") -> str:
    words = re.findall(r"\w+", query.lower())
    every = chats()
    hit = [c for c in every if all(w in (project(c["folder"]) + " " + c["title"]).lower() for w in words)]
    note = "" if hit or not words else f"Nothing matches {query!r}; the latest ones:\n"
    return note + "\n".join(
        f'{c["id"]} | {project(c["folder"])} | {c["title"]} | {datetime.fromtimestamp(c["at"]):%Y-%m-%d %H:%M}'
        for c in (hit or every)[:15])


def the_chat(chat_id: str) -> dict:
    for c in chats():
        if c["id"] == chat_id:
            return c
    raise Refused("no such chat; get the id from claude_chats")


def show_chat(c: dict) -> str:
    return opened(["/usr/bin/open", f'claude://code/continue?session={c["id"]}'], f'the chat "{c["title"]}"')


def open_claude_chat(chat_id: str) -> str:
    wait_for_turn(False)
    return show_chat(the_chat(chat_id))


def message_claude_chat(chat_id: str, message: str) -> str:
    wait_for_turn(True)
    c = the_chat(chat_id)
    show_chat(c)
    why = ""
    for _ in range(12):                           # it takes a moment to appear
        if not DRY:
            time.sleep(0.6)
        r = helper(["--send-to-chat", c["id"]], message, 25)
        if r.returncode == 0:
            return f'Sent to "{c["title"]}" in {project(c["folder"])}.' + (" " + r.stdout if DRY else "")
        why = r.stderr.strip()
        if "NOT_ON_SCREEN" not in why and "NOT_RUNNING" not in why:
            break
    raise Refused(f"the chat is open but the message was NOT sent ({why[:120]})")


def new_claude_chat(project_name: str, message: str) -> str:
    wait_for_turn(True)
    want = re.sub(r"\W", "", project_name.lower())
    folders = list(dict.fromkeys(c["folder"] for c in chats()))
    names = {re.sub(r"\W", "", project(f).lower()): f for f in reversed(folders)}
    k = next((n for n in names if n == want), None) or next((n for n in names if want and want in n), None)
    if not k:
        raise Refused(f"no project called {project_name!r}. Known: " + ", ".join(project(f) for f in folders[:20]))
    opened(["/usr/bin/open", "claude://code/new?" + urlencode({"folder": names[k], "q": message[:4000]}, quote_via=quote)], "a new chat")
    inserted.update(turn=turn().get("id"), text=message)
    return f"A new chat in {project(names[k])} is open with the text filled in, NOT sent."


# ── MCP ───────────────────────────────────────────────────────────────────────

def tool(f, what: str, **args: str):
    return f.__name__, (f, {"name": f.__name__, "description": what, "inputSchema": {
        "type": "object", "properties": {k: {"type": "string", "description": d} for k, d in args.items()},
        "required": [k for k in args if k != "query" or f is google_search]}})


TOOLS = dict([
    tool(open_app, "Open or bring forward an app on the user's Mac.", name="The app's name in English, like Google Chrome or Telegram"),
    tool(google_search, "Open Google results for a query in Chrome, on the user's screen.", query="What to search for"),
    tool(open_page, "Open a web page in Chrome, on the user's screen.", url="The address"),
    tool(type_text, "Insert text where the cursor is in the front app. Does not send it.", text="The exact text"),
    tool(press_send, "Send what is in the focused text field of the front app by pressing Return. "
                     "Only when the user says to send it."),
    tool(claude_chats, "List the user's Claude Code chats, latest first: id | project | title | last activity.",
         query="Optional English words from the project or title"),
    tool(open_claude_chat, "Show one of those chats on screen.", chat_id="Its id"),
    tool(message_claude_chat, "Send a message to one of those chats; the Claude there acts on it.",
         chat_id="Its id", message="The user's request, in English, complete and faithful, nothing added"),
    tool(new_claude_chat, "Open a new Claude Code chat in a project with the text filled in, unsent.",
         project_name="The project", message="The user's request, in English"),
])


def main():
    for line in sys.stdin:
        try:
            m = json.loads(line)
        except ValueError:
            continue
        if "id" not in m:
            continue
        kind, p = m.get("method"), m.get("params") or {}
        if kind == "initialize":
            res = {"protocolVersion": p.get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}},
                   "serverInfo": {"name": "mac", "version": "1"}}
        elif kind == "tools/list":
            res = {"tools": [d for _, d in TOOLS.values()]}
        elif kind == "tools/call":
            f, d = TOOLS.get(p.get("name"), (None, None))
            try:
                if not f:
                    raise Refused("no such tool")
                given = {k: str(v) for k, v in (p.get("arguments") or {}).items() if k in d["inputSchema"]["properties"]}
                text, bad = f(**given), False
            except Refused as e:
                text, bad = f"Not done: {e}.", True
            except Exception as e:
                text, bad = f"Not done: {type(e).__name__}: {str(e)[:150]}", True
            res = {"content": [{"type": "text", "text": text}], "isError": bad}
        elif kind == "ping":
            res = {}
        else:
            print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32601, "message": "unknown method"}}), flush=True)
            continue
        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": res}, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
