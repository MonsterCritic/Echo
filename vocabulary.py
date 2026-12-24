"""Words added to the vocabulary by voice: "remember the word preloader".

The word being named is the one that gets misheard, so a model works out which one
was meant from what was heard. Saved in the same file as the menubar's list, and
used from the next dictation on. Said wrong or understood wrong: "forget the last word".
"""
from __future__ import annotations
import json
import os
import re

SUPPORT = os.path.expanduser("~/Library/Application Support/Echo")
FILE    = os.path.join(SUPPORT, "vocabulary.json")
LAST    = os.path.join(SUPPORT, "vocabulary_last.json")     # what the last addition changed

_START = r"^\W*(?:(?:эхо|echo|пожалуйста|please|а|и|ещ[её])\W+)*"
_WORD  = r"(?:слов[оа]|термины?|названи[ея]|words?|terms?|names?)"
_LIST  = r"(?:словар\w*|вокабуляр\w*|vocabulary|dictionary|word\s+list)"
_TO    = rf"(?:в|во|to|into)\s+(?:(?:мой|the|my)\s+)?{_LIST}"
_FROM  = rf"(?:из|from)\s+(?:(?:моего|the|my)\s+)?{_LIST}"
_THIS  = r"(?:(?:это|эти|этот|новое|новые|this|these|the|a|new)\s+)*"
ADD_RES = [re.compile(p, re.I | re.S) for p in (
    rf"{_START}(?:запомни(?:те)?|выучи|remember|learn)\s+{_THIS}{_WORD}\b(?!\s+(?:в|for|by)\s+(?:слово|word))(?P<rest>.*)$",
    rf"{_START}(?:добавь(?:те)?|запиши|add|put)\s+{_TO}\b(?P<rest>.*)$",
    rf"{_START}(?:добавь(?:те)?|запиши|add|put)\s+(?P<rest>.*?)\s+{_TO}\W*$")]
FORGET_RES = [re.compile(p, re.I | re.S) for p in (
    rf"{_START}(?:забудь|forget)\s+(?P<last>(?:the\s+)?(?:последн\w+|last)\s+)?{_THIS}{_WORD}\b(?P<rest>.*)$",
    rf"{_START}(?:удали|убери|забудь|remove|delete|forget)\s+{_FROM}\s+(?P<last>(?:the\s+)?(?:последн\w+|last)\b)?(?P<rest>.*)$",
    rf"{_START}(?:удали|убери|забудь|remove|delete|forget)\s+(?P<last>(?:the\s+)?(?:последн\w+|last)\s+)?(?P<rest>.*?)\s+{_FROM}\W*$")]
_ONLY_WORD = re.compile(rf"^\W*{_THIS}{_WORD}?\W*", re.I)
MAX_WORDS = 14              # longer than this it is a dictation, not a command

PROMPT = (
    "The user of a Mac dictation app names words that its speech recognizer keeps getting "
    "wrong, so that it learns them. They speak Russian mixed with English terms and work on "
    "web design and software. You get what the recognizer heard, so the word itself is "
    "probably misspelled, split in two, written in Cyrillic, or replaced by a similar-sounding one.\n"
    'Answer with JSON only: {"words": [{"word": "...", "heard_as": ["..."]}]}\n'
    "word: the term they mean, in its usual spelling. Lowercase, except names and products "
    "(preloader, squircle, but Figma). Whatever comes from English, and every product or "
    "foreign name, goes in LATIN letters even if heard in Cyrillic and common in Russian "
    "speech: прелоадер is preloader, тултип is tooltip, an unknown Кавли is Kavli. Only a "
    "genuinely Russian word stays in Cyrillic. If they spell it out letter by letter, follow "
    "that exactly. An ordinary word named by itself is still the word: take it as it is.\n"
    "heard_as: wrong forms to be replaced by it from now on, exactly as heard. The form in "
    "this very transcript belongs here if it is not a real word. Also what they say it gets "
    "written as, even if that is a real word: in 'A, not B', 'A instead of B' and 'A, but you "
    "write B', the word is A and B goes here. Never "
    "guess others, and never list an ordinary word they did not say is wrong: it would be "
    "replaced everywhere. Empty if there is none.\n"
    "Several words named: one entry each. Remarks such as 'it is often misheard' are not "
    'words. If no word is named at all, only described ("the ones I said yesterday"), answer {"words": []}.'
)
PICK_PROMPT = (
    "The user wants a word removed from this list. What they said comes from speech "
    "recognition, so it may be misspelled or in the other alphabet. Answer with JSON only: "
    '{"word": "<exactly as in the list>"}, or {"word": ""} if none clearly fits.'
)


def parse(text: str):
    """("add" | "forget" | "forget last", what was named) or None. An empty name
    after "add" means the selected text."""
    text = text.strip()
    if len(text.split()) > MAX_WORDS:
        return None
    for r in FORGET_RES:
        if m := r.match(text):
            rest = _ONLY_WORD.sub("", m["rest"], count=1).strip(" .,!?:;—–-\"'«»")
            if m["last"]:
                return ("forget last", "") if not rest else None
            return ("forget", rest) if rest else None
    for r in ADD_RES:
        if m := r.match(text):
            return "add", _ONLY_WORD.sub("", m["rest"], count=1).strip(" .,!?:;—–-")
    return None


def load() -> list[dict]:
    try:
        with open(FILE, encoding="utf-8") as f:
            data = json.load(f)
    except FileNotFoundError:
        return []
    if not isinstance(data, list):          # never write over something unreadable
        raise ValueError("the vocabulary file is not a list")
    return data


def _write(path: str, data):
    os.makedirs(SUPPORT, exist_ok=True)
    with open(path + ".new", "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2, sort_keys=True)
    os.replace(path + ".new", path)


def _find(words: list[dict], name: str):
    name = name.casefold()
    return next((i for i, w in enumerate(words) if str(w.get("word", "")).casefold() == name), None)


def _json(answer: str) -> dict:
    m = re.search(r"\{.*\}", answer or "", re.S)
    try:
        data = json.loads(m[0]) if m else {}
    except ValueError:
        data = {}
    return data if isinstance(data, dict) else {}


def understand(named: str, ask) -> list[dict]:
    """The words meant. `ask(system, user)` puts a question to a model."""
    out = []
    known = ", ".join(str(w.get("word", "")) for w in load())
    listed = _json(ask(PROMPT, (f"Already in their list: {known}. If one of these is meant, use its "
                                "spelling.\n" if known else "")
                       + f"<heard>\n{named}\n</heard>")).get("words")
    for w in listed if isinstance(listed, list) else []:
        word = str(w.get("word", "")).strip() if isinstance(w, dict) else ""
        if not word or len(word) > 60:
            continue
        forms = w.get("heard_as") if isinstance(w.get("heard_as"), list) else []
        heard = [h for h in dict.fromkeys(str(x).strip() for x in forms)
                 if len(h) > 2 and max(map(len, h.split())) > 1 and h.casefold() != word.casefold()
                 and h.casefold() in named.casefold()]            # heard, not guessed
        out.append({"word": word, "heard_as": heard})
    return out[:5]


def add(new: list[dict]):
    words, before = load(), []
    for w in new:
        i = _find(words, w["word"])
        before.append({"word": w["word"], "was": None if i is None else dict(words[i])})
        if i is None:
            words.append(w)
        else:
            old = [str(h) for h in words[i].get("heard_as", [])]
            known = {h.casefold() for h in old}
            words[i]["heard_as"] = old + [h for h in w["heard_as"] if h.casefold() not in known]
    _write(FILE, words)
    _write(LAST, before)


def forget_last() -> list[str]:
    try:
        with open(LAST, encoding="utf-8") as f:
            before = json.load(f)
        os.remove(LAST)
    except (OSError, ValueError):
        return []
    words, gone = load(), []
    for b in before:
        i = _find(words, b["word"])
        if i is None:
            continue
        if b["was"]:
            words[i] = b["was"]
        else:
            del words[i]
        gone.append(b["word"])
    if gone:
        _write(FILE, words)
    return gone


def forget(named: str, ask) -> str:
    words = load()
    i = _find(words, named)
    if i is None and words:
        i = _find(words, str(_json(ask(PICK_PROMPT, "List: " + json.dumps(
            [w.get("word") for w in words], ensure_ascii=False) + f"\nSaid: {named}")).get("word", "")))
    if i is None:
        return ""
    gone = words.pop(i)["word"]
    _write(FILE, words)
    return gone
