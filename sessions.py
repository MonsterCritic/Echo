#!/usr/bin/env python3
"""
Echo Talk — a readable copy of this Mac's Claude Code sessions, for the voice
conversation (talk.py) to look things up in.

The sessions themselves (~/.claude/projects) are gigabytes of tool output. This
keeps only what was said: every message of the user's and the last reply of each
turn, one line each, one text file per session, plus INDEX.md (the sessions),
DAYS.md (what was worked on each day) and LATEST.md (how the newest sessions
end, as finding the end of a long file takes several searches). Things that look
like keys or passwords are blanked. Only what was added since the last run is
read, and a session that is deleted loses its copy too.

    sessions.py     bring the copy up to date
"""
from __future__ import annotations
import fcntl
import glob
import json
import os
import re
import time
from datetime import datetime

PROJECTS = os.path.expanduser("~/.claude/projects")
OUT      = os.path.expanduser("~/Library/Application Support/Echo/talk/sessions")
STATE    = os.path.expanduser("~/Library/Application Support/Echo/talk_sessions.json")

USER_CHARS, REPLY_CHARS = 1500, 2500

SECRET_RE = re.compile(
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|$)"
    r"|\b(?:sk|pk|rk|gsk|csk|ghp|gho|ghs|ghu|glpat|xox[a-z]|github_pat|figd|whsec|npm|hf)[-_][A-Za-z0-9_\-]{12,}"
    r"|\bAKIA[A-Z0-9]{16}\b|\bAIza[\w\-]{30,}"
    r"|\beyJ[\w\-]{10,}\.[\w\-]{10,}\.[\w\-]*"
    r"|\b[0-9a-fA-F]{40,}\b"
    r"|://[^\s:/@]+:[^\s@/]+@", re.S)
LABELED_RE = re.compile(
    r"((?:password|passwd|secret|token|api[_ -]?key|пароль)[\"'`*]*\s*(?:is|[:=]|—)\s*[\"'`*]*)([^\s\"'`]{6,})", re.I)
# What the app adds around the user's words.
NOISE_RE = re.compile(
    r"<(system-reminder|task-notification|local-command-\w+|command-\w+|bash-std\w+|"
    r"side-sessions-event|ci-monitor-event)\b[^>]*>.*?</\1>", re.S)


def clean(text: str, limit: int) -> str:
    text = NOISE_RE.sub(" ", text)
    text = SECRET_RE.sub("[secret removed]", text)
    text = LABELED_RE.sub(r"\1[secret removed]", text)
    text = " ".join(text.split())
    return text if len(text) <= limit else text[:limit] + " […]"


def text_of(content) -> str:
    if isinstance(content, str):
        return content
    return "\n".join(b.get("text", "") for b in content or []
                     if isinstance(b, dict) and b.get("type") == "text")


def stamp(e: dict) -> str:
    try:
        t = datetime.fromisoformat(e["timestamp"].replace("Z", "+00:00"))
        return t.astimezone().strftime("%Y-%m-%d %H:%M")
    except (KeyError, ValueError):
        return ""


def update_one(src: str, dst: str, st: dict):
    """Append what `src` gained since st["offset"]."""
    out = []

    def flush():
        if st.get("reply"):
            out.append(f"[{st['reply_at']}] CLAUDE: {st['reply']}\n")
        st["reply"] = ""

    def user(text: str, at: str):
        text = clean(text, USER_CHARS)
        if text:
            flush()
            out.append(f"[{at}] USER: {text}\n")
            if at:
                st["last"] = at
                day = st.setdefault("days", {}).setdefault(at[:10], [0, text[:160]])
                day[0] += 1

    with open(src, "rb") as f:
        f.seek(st["offset"])
        for line in f:
            if not line.endswith(b"\n"):
                break                             # still being written
            st["offset"] += len(line)
            # Most of the bytes are tool output; skip those without parsing.
            if b'"tool_result"' in line and b'"type":"tool_result"' in line:
                continue
            head = line[:4000]
            if not (b'"text"' in line or b"itle" in head or b"queued_command" in line
                    or b'"type":"user"' in line):
                continue
            try:
                e = json.loads(line)
            except ValueError:
                continue
            kind = e.get("type")
            if kind == "custom-title":
                st["title"], st["named"] = e.get("customTitle") or st.get("title", ""), True
            elif kind == "ai-title" and not st.get("named"):
                st["title"] = e.get("aiTitle") or st.get("title", "")
            elif e.get("isMeta") or e.get("isSidechain") or e.get("isCompactSummary"):
                continue
            elif kind == "user":
                user(text_of(e.get("message", {}).get("content")), stamp(e))
            elif kind == "attachment" and e.get("attachment", {}).get("type") == "queued_command":
                a = e["attachment"]               # a message sent while Claude was working
                if a.get("commandMode", "prompt") == "prompt":
                    user(text_of(a.get("prompt")), stamp(e))
            elif kind == "assistant":
                t = clean(text_of(e.get("message", {}).get("content")), REPLY_CHARS)
                if t:
                    st["reply"], st["reply_at"] = t, stamp(e)
            if e.get("cwd"):
                st["project"] = os.path.basename(e["cwd"].split("/.claude/worktrees/")[0])
    if out:
        with open(dst, "a") as f:
            f.writelines(out)


def update() -> int:
    """Returns how many sessions changed."""
    os.makedirs(OUT, mode=0o700, exist_ok=True)
    os.umask(0o077)
    lock = open(STATE + ".lock", "w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    try:
        with open(STATE) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
        for f in glob.glob(os.path.join(OUT, "*.txt")):
            os.remove(f)

    def save():
        with open(STATE + ".new", "w") as f:
            json.dump(state, f)
        os.replace(STATE + ".new", STATE)

    changed, seen = 0, set()
    sources = glob.glob(os.path.join(PROJECTS, "*", "*.jsonl"))
    for src in sorted(sources, key=lambda p: -os.path.getmtime(p) if os.path.exists(p) else 0):
        sid = os.path.basename(src)[:-6]
        dst = os.path.join(OUT, sid + ".txt")
        try:
            size = os.path.getsize(src)
        except OSError:
            continue
        seen.add(sid)
        st = state.get(sid)
        if st is None or size < st["offset"]:
            st = {"offset": 0}
            if os.path.exists(dst):
                os.remove(dst)
        if size > st["offset"]:
            update_one(src, dst, st)
            state[sid] = st
            changed += 1
            save()
    for sid in set(state) - seen:
        del state[sid]
        changed += 1
        dst = os.path.join(OUT, sid + ".txt")
        if os.path.exists(dst):
            os.remove(dst)
    if changed or not os.path.exists(os.path.join(OUT, "INDEX.md")):
        save()
        for name, rows in (("INDEX.md", index(state)), ("DAYS.md", days(state)),
                           ("LATEST.md", latest(state))):
            with open(os.path.join(OUT, name + ".new"), "w") as f:
                f.write("\n".join(rows) + "\n")
            os.replace(os.path.join(OUT, name + ".new"), os.path.join(OUT, name))
    return changed


def index(state: dict) -> list[str]:
    rows = sorted(((s.get("last", ""), sid, s) for sid, s in state.items() if s.get("last")), reverse=True)
    return [f"{last} | {s.get('project', '?')} | {clean(s.get('title') or 'untitled', 90)} | {sid}.txt"
            for last, sid, s in rows]


def days(state: dict) -> list[str]:
    rows = sorted(((day, count, sid, s, first) for sid, s in state.items()
                   for day, (count, first) in s.get("days", {}).items()),
                  key=lambda r: (r[0], r[1]), reverse=True)
    return [f"{day} | {s.get('project', '?')} | {clean(s.get('title') or 'untitled', 90)} | "
            f"{count} messages | {sid}.txt | first: {first}" for day, count, sid, s, first in rows]


def latest(state: dict, count: int = 14, lines: int = 8, chars: int = 320) -> list[str]:
    out = []
    for row in index(state)[:count]:
        out.append(f"## {row}")
        try:
            with open(os.path.join(OUT, row.rsplit(" | ", 1)[1]), "rb") as f:
                f.seek(0, os.SEEK_END)
                f.seek(max(0, f.tell() - 60_000))
                tail = f.read().decode("utf-8", "replace").splitlines()[-lines:]
        except OSError:
            continue
        out += [t if len(t) <= chars else t[:chars] + " […]" for t in tail]
    return out


def recent(n: int) -> str:
    try:
        with open(os.path.join(OUT, "INDEX.md")) as f:
            return "".join(f.readlines()[:n]).strip()
    except OSError:
        return ""


if __name__ == "__main__":
    t = time.monotonic()
    print(f"{update()} sessions updated in {time.monotonic() - t:.1f}s")
