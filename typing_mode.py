#!/usr/bin/env python3
"""
Echo Talk — typing mode: during a spoken conversation, everything said is inserted
into the text field that was active when the mode was turned on, and sent each time
if that was asked for. Claude takes no part, so it is quick and silent.

    "typing mode"                         on, insert only, translated into English
    "режим печати"                        on, inserted in Russian, as spoken
    "typing mode, and send each time"     on, and press Return after each piece
    "send it"                             press Return now
    "stop typing mode"                    off (the end of the conversation too)

The field is held by one `paste_helper --type-mode` process for as long as the mode is
on. It inserts nothing anywhere else: see there.
"""
from __future__ import annotations
import json
import os
import re
import subprocess
import threading

HELPER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "paste_helper")

# The language it is named in is the language it types. Said in English, it usually
# comes from the recognizer in Cyrillic.
RUSSIAN = r"режим\w*\s+(?:печат\w*|набор\w*|диктовк\w*)"
TYPING = r"(?:typing|т[аыи]й?пинг\w*)"
MODE = rf"(?:{RUSSIAN}|(?:{TYPING}|dictation)[\s-]+(?:mode?|м[оу]у?[дт]\w*)\b)"
OFF = (r"(?:выключ\w*|отключ\w*|останов\w*|стоп|законч\w*|заканчива\w*|заверш\w*|вый[дт]\w*|выход\w*|хватит|прекра\w*|конец"
       r"|stop|end|exit|quit|leave|finish|disable|turn\s+off|switch\s+off)")
STOP_RE = re.compile(rf"\b{OFF}\W+(?:\w+\W+){{0,2}}?{MODE}|{MODE}\W+(?:\w+\W+)?(?:{OFF}|off)\b|^\W*(?:stop|стоп)\s+{TYPING}\W*$", re.I)
MODE_RE = re.compile(MODE, re.I)
QUESTION_RE = re.compile(r"^\W*(?:а\s+|и\s+)?(?:как|что\s+так|почему|зачем|можно|можешь\s+ли|есть\s+ли|когда|how|what|why|when|is|does|can\s+we)\b", re.I)
NOT_RE = re.compile(rf"(?:\bне|don'?t|don’t|\bnot|never)\s+(?:\w+\s+){{0,3}}{MODE}", re.I)
FILLER = r"(?:(?:ну|а|и|так|теперь|всё|все|ок|окей|хорошо|пожалуйста|давай|сейчас|and|now|ok|okay|please)\W+)*"
SEND_NOW_RE = re.compile(rf"^\W*{FILLER}(?:отправь|отправляй|отправить|(?:нажми|жми)\s+(?:на\s+)?(?:энтер|интер|ввод|enter|return)"
                         r"|send|(?:press|hit)\s+(?:enter|return))(?:\W+(?:это|его|сообщение|пожалуйста|it|this|that|the|message|now|please))*\W*$", re.I)
# During the mode, only a phrase that is nothing but the command switches it.
SWITCH_RE = re.compile(rf"^\W*{FILLER}(?:(?:включи|перейди\s+(?:в|на)|turn\s+on|switch\s+to)\W+)?{MODE}"
                       r"(?:\W+(?:(?:и|но|а|and|but)\s+)?(?:(?:сразу|каждый\s+раз|пока)\s+)?(?:не\s+|don'?t\s+)?(?:отправля\w*|send)(?:\W+\w+){0,2})?\W*$", re.I)
EACH_RE = re.compile(rf"^\W*{FILLER}(?:(?:сразу|каждый\s+раз|always)\s+)?(?:отправля\w*|send)\W+(?:it\s+|them\s+)?"
                     r"(?:(?:каждый|всякий)\s+раз|каждое(?:\s+сообщение)?|сразу|вс[её]|each(?:\s+time)?|every(?:\s+time|thing)?)\W*$", re.I)
BYE_RE = re.compile(rf"^\W*(?:(?:спасибо|thanks|thank\s+you|that'?s\s+all)\W+)*{FILLER}(?:(?:спасибо|thanks)\W+)?(?:(?:можешь|you\s+can)\s+)?"
                    r"(?:отключайся|отключаться|отключись|(?:заканчивай|завершай|заверши|закончи)\s+(?:разговор|беседу)"
                    r"|disconnect|hang\s+up|end\s+the\s+conversation)(?:\s+(?:now|сейчас))?\W*$", re.I)

WHY = {"ACCESSIBILITY_NOT_GRANTED": "Echo has no permission to type.",
       "NO_TEXT_FIELD_IS_FOCUSED": "Click into a text field first, then turn on typing mode.",
       "IT_IS_A_PASSWORD_FIELD": "That is a password field, so typing mode stays off."}


def starts(text: str) -> bool:
    m = MODE_RE.search(text)
    return bool(m and len(text[:m.start()].split()) < 8 and not text.strip().endswith("?")
                and not QUESTION_RE.search(text) and not NOT_RE.search(text) and not STOP_RE.search(text))


def split(text: str) -> tuple[str, str]:
    """What to insert, and the command at the end: "", "send", "each", "mode", "stop"
    or "bye"."""
    parts = re.split(r"(?<=[.!?…])\s+", text.strip())
    last = parts[-1]
    what = ("stop" if STOP_RE.search(last) and len(last.split()) <= 8 else
            "mode" if SWITCH_RE.match(last) else "bye" if BYE_RE.match(last) else "each" if EACH_RE.match(last) else
            "send" if SEND_NOW_RE.match(last) else "")
    return (" ".join(parts[:-1]) if what else text.strip()), what


def in_russian(text: str) -> bool:
    """Which language the mode was named in."""
    return bool(re.match(RUSSIAN, MODE_RE.search(text).group(), re.I))


def to_english(text: str) -> str:
    """The translation Globe dictation uses, tidying included."""
    if not re.search("[а-яё]", text, re.I):
        return text
    import dictate                         # here: it imports talk.py, which imports this
    out = dictate.prettify(text, dictate.load_env("OPENAI_API_KEY") or "", force_english=True).strip()
    if not out or (dictate.looks_untranslated(out) and not dictate.wants_original_language(text)):
        raise RuntimeError("no translation came")
    return out


def bare(s: str) -> list[str]:
    return re.findall(r"\w+", s.lower())


def new_part(text: str, before: str) -> str:
    """`text` without `before` at its start: someone who goes on talking after a
    pause is handed over with the earlier words again."""
    old, new = bare(before), list(re.finditer(r"\w+", text))
    if not old or [m.group().lower() for m in new[:len(old)]] != old:
        return text
    return text[new[len(old) - 1].end():].lstrip(" .,!?…;:—–-") if len(new) > len(old) else ""


class Helper:
    def __init__(self):
        self.p = subprocess.Popen([HELPER, "--type-mode"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True)
        if not self.p.stdout.readline().startswith("READY"):
            raise RuntimeError(self.p.stderr.readline().strip() or "NOT_STARTED")

    def do(self, text: str, send: bool) -> str:
        try:
            self.p.stdin.write(json.dumps({"text": text, "send": send}) + "\n")
            self.p.stdin.flush()
            timer = threading.Timer(15, self.p.kill)
            timer.start()
            answer = self.p.stdout.readline().strip()
            timer.cancel()
            return answer or "GONE"
        except OSError:
            return "GONE"

    def close(self):
        try:
            self.p.stdin.close()
            self.p.terminate()
            self.p.wait(2)
        except (OSError, subprocess.TimeoutExpired):
            pass


class TypingMode:
    def __init__(self, told_to_send, helper=Helper, translate=to_english, log=lambda what: None):
        self.told_to_send, self.make, self.translate, self.log = told_to_send, helper, translate, log
        self.english = True
        self.helper = None
        self.each = False
        self.heard = ""                    # the last words handled, as they came
        self.starting = False              # …were the ones that turned it on
        self.open = False                  # something inserted is waiting unsent

    @property
    def on(self) -> bool:
        return self.helper is not None

    @property
    def state(self) -> str:
        """For the bubble."""
        if not self.on:
            return "off"
        return f"Typing in {'English' if self.english else 'Russian'}" + (", sending each time" if self.each else "")

    def wants(self, text: str) -> bool:
        return self.on or starts(text)

    def off(self):
        if self.helper:
            self.helper.close()
        self.helper, self.heard, self.open, self.each = None, "", False, False

    def take(self, text: str, more: bool = False) -> tuple[str, bool]:
        """Do what was said. With `more`, it was joined to the words before. Returns what to say aloud, if anything, and whether to
        hang up."""
        if not self.on or (more and self.starting and new_part(text, self.heard) != text):
            fresh = not self.on
            if fresh:
                try:
                    self.helper = self.make()
                except (RuntimeError, OSError) as e:
                    self.helper = None
                    return WHY.get(str(e), "Typing mode could not start."), False
            was = self.state if not fresh else ""
            self.each, self.heard, self.starting = self.told_to_send(text), text, True
            self.english = not in_russian(text)
            return ("" if was == self.state else self.state + "."), False
        rest = new_part(text, self.heard) if more else text
        self.heard, self.starting = text, False
        words, command = split(rest)
        problem = ""
        send = (self.each and bool(words)) or command == "send"
        if bare(words) or command == "send":
            problem = self.insert(words if bare(words) else "", send)
        if command == "mode":                  # the other language, or another field
            each = (self.each and not re.search(r"\bне\b|don'?t", rest, re.I)) or self.told_to_send(rest[len(words):])
            self.off()
            try:
                self.helper = self.make()
            except (RuntimeError, OSError) as e:
                self.helper = None
                return problem or WHY.get(str(e), "Typing mode could not start."), False
            self.each, self.english, self.heard, self.starting = each, not in_russian(rest[len(words):]), text, True
            return problem or self.state + ".", False
        if command == "each":
            self.each = True
            return problem or "Sending each time.", False
        if command == "stop":
            self.off()
            return problem or "Typing mode is off.", False
        if command == "bye":
            self.off()
            return problem, not problem
        return problem, False

    def insert(self, words: str, send: bool) -> str:
        if words and self.english:
            try:
                words = self.translate(words)
            except Exception as e:
                self.log(f"typing mode: not translated: {e}")
                return "I could not translate that, so nothing was typed. Please say it again."
        r = self.helper.do((" " if self.open and words else "") + words, send)
        if r in ("TYPED", "SENT"):
            self.open = r == "TYPED"
            return ""
        if r == "MOVED":
            return "Not typed: you are in another field. The text is on the clipboard." if words else "Not sent: you are in another field."
        if r == "GONE":
            self.off()
            return "Typing mode stopped by itself. The last text may be missing."
        self.open = r != "EMPTY"
        return {"EMPTY": "There is nothing to send.", "TERMINAL": "I don't press Enter in a terminal.",
                "NOT_SEEN": "The text may not have arrived, so I didn't send it."}.get(r, "The text is there, but it was probably not sent.")
