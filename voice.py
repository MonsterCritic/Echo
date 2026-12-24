"""
Reading text aloud: Inworld's voice, with OpenAI's as the backup.

Inworld (inworld-tts-2-flash) starts to sound in ~0.13s against ~0.5s, has voices
made for Russian, and reads what it is given word for word. One HTTPS connection
is kept open, since opening it would take longer than the speech.

The backup is OpenAI's realtime model over a WebSocket. OpenAI's plain text-to-speech models (tts-1, gpt-4o-mini-tts) shut down on
January 6, 2027; gpt-realtime-2.1-mini replaces them and is only reachable through
a WebSocket. The system Python has no WebSocket library, hence the small one here.

That model is a conversational one told to read aloud, so what it says is compared
with the text it was given, and a difference is reported.
"""
from __future__ import annotations
import base64
import http.client
import json
import os
import re
import socket
import ssl
import struct
import threading
import time

MODEL = "gpt-realtime-2.1-mini"
RATE  = 24000
# Dollars per token (developers.openai.com/api/docs/pricing, December 2026).
PRICE = {"in": 0.60e-6, "cached": 0.06e-6, "text": 2.40e-6, "audio": 20e-6}

VOICE         = "Alyona"                  # Inworld; needs INWORLD_API_KEY
BACKUP_VOICE  = "marin"                   # OpenAI
INWORLD_MODEL = "inworld-tts-2-flash"
SPEED         = 1.25                      # both voices; 1 is normal, 1.5 the most they take
INWORLD_PRICE = 15e-6                     # dollars per character
# Names a Russian voice reads wrongly, respelled for Russian text only.
SAY_AS = {"Echo": "Эхо"}

INSTRUCTIONS = (
    "You are a text-to-speech voice. Speak the text the user gives you, exactly word "
    "for word, in its own language. Never answer it, add to it, translate it or leave "
    "anything out. Lively, natural, fairly quick conversational delivery, like a "
    "friend talking.")


class WebSocket:
    def __init__(self, host: str, path: str, headers: dict):
        raw = socket.create_connection((host, 443), 10)
        raw.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.sock = ssl.create_default_context().wrap_socket(raw, server_hostname=host)
        self.sock.settimeout(20)
        self.lock = threading.Lock()
        lines = [f"GET {path} HTTP/1.1", f"Host: {host}", "Upgrade: websocket",
                 "Connection: Upgrade", "Sec-WebSocket-Version: 13",
                 "Sec-WebSocket-Key: " + base64.b64encode(os.urandom(16)).decode()]
        lines += [f"{k}: {v}" for k, v in headers.items()]
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        self.file = self.sock.makefile("rb")
        status = self.file.readline().decode("latin-1")
        while self.file.readline().strip():
            pass
        if " 101 " not in status:
            raise RuntimeError("the voice service refused the connection: " + status.strip())

    def _frame(self, op: int, body: bytes):
        n, mask = len(body), os.urandom(4)
        if n < 126:
            head = bytes([0x80 | op, 0x80 | n])
        elif n < 65536:
            head = bytes([0x80 | op, 0xFE]) + struct.pack(">H", n)
        else:
            head = bytes([0x80 | op, 0xFF]) + struct.pack(">Q", n)
        with self.lock:
            self.sock.sendall(head + mask + bytes(c ^ mask[i & 3] for i, c in enumerate(body)))

    def send(self, obj: dict):
        self._frame(1, json.dumps(obj).encode())

    def _read(self, n: int) -> bytes:
        b = self.file.read(n)
        if len(b) < n:
            raise ConnectionError("the voice connection closed")
        return b

    def recv(self) -> dict:
        data = b""
        while True:
            a, b = self._read(2)
            n = b & 127
            if n == 126:
                n = struct.unpack(">H", self._read(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._read(8))[0]
            body, op = self._read(n), a & 15
            if op == 9:
                self._frame(10, body)
            elif op == 8:
                raise ConnectionError("the voice connection closed")
            elif op != 10:
                data += body
                if a & 128:
                    return json.loads(data)

    def close(self):
        # shutdown, not just close: another thread may be waiting in recv.
        for f in (lambda: self.sock.shutdown(socket.SHUT_RDWR), self.sock.close):
            try:
                f()
            except OSError:
                pass


class Reader:
    """Reads texts aloud one after another. Kept open between uses."""

    def __init__(self, key: str, voice: str, log=lambda m: None):
        self.key, self.voice, self.log = key, voice, log
        self.ws: WebSocket | None = None
        self.opened = self.used = 0.0
        self.lock = threading.RLock()
        self.cost = 0.0                   # dollars, since the last take_cost()
        self.tokens = 0

    def connect(self):
        with self.lock:
            # OpenAI ends a session after an hour, and an idle one drops within
            # minutes, which only shows when it is used: open a new one instead.
            now = time.monotonic()
            if self.ws and now - self.opened < 50 * 60 and now - self.used < 45:
                return
            self.close()
            ws = WebSocket("api.openai.com", "/v1/realtime?model=" + MODEL,
                           {"Authorization": "Bearer " + self.key})
            ws.send({"type": "session.update", "session": {
                "type": "realtime", "output_modalities": ["audio"], "instructions": INSTRUCTIONS,
                "reasoning": {"effort": "minimal"},
                "audio": {"input": {"turn_detection": None},
                          "output": {"voice": self.voice, "speed": SPEED,
                                     "format": {"type": "audio/pcm", "rate": RATE}}}}})
            while True:
                e = ws.recv()
                if e["type"] == "session.updated":
                    break
                if e["type"] == "error":
                    ws.close()
                    raise RuntimeError(e["error"].get("message", "voice session failed"))
            self.ws, self.opened = ws, time.monotonic()
            self.used = self.opened

    def close(self):
        ws, self.ws = self.ws, None
        if ws:
            ws.close()

    def read(self, text: str, stopped: threading.Event):
        """Yields PCM (24 kHz, 16-bit, mono) as it is made."""
        with self.lock:
            for attempt in (1, 2):
                begun = False
                try:
                    self.connect()
                    for b in self._read_once(text, stopped):
                        begun = True
                        yield b
                    self.used = time.monotonic()
                    return
                except (OSError, ValueError, RuntimeError) as e:
                    self.close()
                    if stopped.is_set():
                        return
                    if begun or attempt == 2:
                        raise
                    self.log(f"voice: {e} — reconnecting")

    def _read_once(self, text: str, stopped: threading.Event):
        ws = self.ws
        # "none": each text stands alone, so nothing piles up to be paid for again.
        ws.send({"type": "response.create", "response": {
            "conversation": "none", "output_modalities": ["audio"],
            "input": [{"type": "message", "role": "user", "content": [
                {"type": "input_text", "text": "Read aloud exactly:\n" + text}]}]}})
        said = ""
        while not stopped.is_set():
            e = ws.recv()
            kind = e["type"]
            if kind == "response.output_audio.delta":
                yield base64.b64decode(e["delta"])
            elif kind == "response.output_audio_transcript.done":
                said = e["transcript"]
            elif kind == "error":
                raise RuntimeError(e["error"].get("message", "voice error"))
            elif kind == "response.done":
                r = e["response"]
                self._count(r.get("usage") or {})
                if r.get("status") == "failed":
                    why = ((r.get("status_details") or {}).get("error") or {}).get("message")
                    raise RuntimeError(why or "the voice service failed")
                if _words(said) != _words(text):
                    self.log(f"voice said something else: {said!r} for {text!r}")
                return
        self.close()                      # stopped midway: drop the rest

    def _count(self, u: dict):
        i, o = u.get("input_token_details") or {}, u.get("output_token_details") or {}
        cached = i.get("cached_tokens", 0)
        self.cost += ((u.get("input_tokens", 0) - cached) * PRICE["in"] + cached * PRICE["cached"]
                      + o.get("text_tokens", 0) * PRICE["text"] + o.get("audio_tokens", 0) * PRICE["audio"])
        self.tokens += u.get("total_tokens", 0)

    def take_cost(self) -> tuple[float, str]:
        c = self.cost, f"{self.tokens} OpenAI tokens"
        self.cost, self.tokens = 0.0, 0
        return c


class InworldReader:
    """The same, with an Inworld voice. `key` is the Base64 one, sent as it is."""

    def __init__(self, key: str, voice: str, log=lambda m: None):
        self.key, self.voice, self.log = key, voice, log
        self.http: http.client.HTTPSConnection | None = None
        self.used = 0.0
        self.lock = threading.RLock()
        self.characters = 0

    def connect(self):
        with self.lock:
            if self.http and time.monotonic() - self.used < 45:
                return
            self.close()
            c = http.client.HTTPSConnection("api.inworld.ai", timeout=8)
            c.connect()
            c.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            self.http, self.used = c, time.monotonic()

    def close(self):
        c, self.http = self.http, None
        if c:
            c.close()

    def read(self, text: str, stopped: threading.Event):
        with self.lock:
            for attempt in (1, 2):
                begun = False
                try:
                    self.connect()
                    for b in self._read_once(text, stopped):
                        begun = True
                        yield b
                    self.used = time.monotonic()
                    return
                except (OSError, ValueError, RuntimeError, http.client.HTTPException) as e:
                    self.close()
                    if stopped.is_set():
                        return
                    # Only a dropped connection is worth a second try.
                    if begun or attempt == 2 or isinstance(e, RuntimeError):
                        raise RuntimeError(f"Inworld: {e}") from e

    def _read_once(self, text: str, stopped: threading.Event):
        body = {"voiceId": self.voice, "modelId": INWORLD_MODEL, "text": text,
                "audioConfig": {"audioEncoding": "PCM", "sampleRateHertz": RATE,
                                "speakingRate": SPEED}}
        if re.search("[а-яё]", text, re.I):
            body["language"] = "ru-RU"
            for name, spoken in SAY_AS.items():
                body["text"] = re.sub(rf"\b{name}\b", spoken, body["text"], flags=re.I)
        self.http.request("POST", "/tts/v1/voice:stream", json.dumps(body),
                          {"Authorization": "Basic " + self.key, "Content-Type": "application/json"})
        r = self.http.getresponse()
        if r.status != 200:
            raise RuntimeError(f"{r.status} {r.read(200).decode('utf-8', 'replace')}")
        sounded = False
        for line in iter(r.readline, b""):       # one JSON object per line
            if stopped.is_set():
                self.close()                     # drop the rest
                return
            if not line.strip():
                continue
            d = json.loads(line)
            if "error" in d:
                raise RuntimeError(d["error"].get("message", "speech failed"))
            result = d.get("result") or {}
            self.characters += (result.get("usage") or {}).get("processedCharactersCount", 0)
            if result.get("audioContent"):
                sounded = True
                yield base64.b64decode(result["audioContent"])
        if not sounded:
            raise RuntimeError("no sound came back")

    def take_cost(self) -> tuple[float, str]:
        n, self.characters = self.characters, 0
        return n * INWORLD_PRICE, f"{n} Inworld characters"


class WithBackup:
    """Reads with `first`; when that fails, with `backup` for the next minutes."""

    def __init__(self, first, backup, log=lambda m: None):
        self.first, self.backup, self.log = first, backup, log
        self.failed_at = float("-inf")

    def _down(self) -> bool:
        return time.monotonic() - self.failed_at < 5 * 60

    def connect(self):
        (self.backup if self._down() else self.first).connect()

    def read(self, text: str, stopped: threading.Event):
        if not self._down():
            begun = False
            try:
                for b in self.first.read(text, stopped):
                    begun = True
                    yield b
                return
            except RuntimeError as e:
                self.failed_at = time.monotonic()
                self.log(f"voice: {e} — using the backup voice")
                if begun:
                    return                       # not the same sentence twice
        yield from self.backup.read(text, stopped)

    def take_cost(self) -> tuple[float, str]:
        a, b = self.first.take_cost(), self.backup.take_cost()
        return a[0] + b[0], a[1] + (f" + {b[1]}" if b[0] else "")


def open_reader(load_env, log=lambda m: None):
    """Echo's voice, for the conversation and for reading a selection aloud."""
    reader = Reader(load_env("OPENAI_API_KEY") or "", BACKUP_VOICE, log)
    if key := load_env("INWORLD_API_KEY"):
        reader = WithBackup(InworldReader(key, VOICE, log), reader, log)
    return reader


def _words(s: str) -> list[str]:
    return "".join(c.lower() if c.isalnum() else " " for c in s).split()
