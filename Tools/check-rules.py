#!/usr/bin/env python3
"""Checks the rules of this codebase that no compiler enforces. Exit code 1 lists what broke.

    python3 Tools/check-rules.py

No dependencies: the project has none, and a linter would not know these rules anyway.
"""
import glob
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
problems = []


def sources(pattern):
    return sorted(glob.glob(os.path.join(ROOT, pattern), recursive=True))


def relative(path):
    return os.path.relpath(path, ROOT)


def code_lines(path):
    """(number, text) for every line, comments stripped so that prose may mention anything."""
    for number, line in enumerate(open(path, encoding="utf-8").read().split("\n"), 1):
        yield number, re.sub(r"//.*$", "", line)


def forbid(pattern, files, why):
    regex = re.compile(pattern)
    for path in files:
        for number, line in code_lines(path):
            if regex.search(line):
                problems.append(f"{relative(path)}:{number}: {why}")


ui = sources("Sources/LxPilot/UI/*.swift")
app = sources("Sources/LxPilot/**/*.swift")
core = sources("Sources/LxPilotCore/**/*.swift")
everything = app + core

# Connections to LxWrt must use its dedicated read-only HTTPS API, including lab tools.
router_files = [p for p in everything if "VPNOnly" in p] + [
    p for p in sources("Tools/Guard*/**/*") if p.endswith((".py", ".sh", ".swift"))
]
forbid(r"(?i)\b(?:ssh|scp|sftp|sshpass|paramiko|asyncssh|lxwrt_session)\b|/api/guard\b",
       router_files, "router access must use the dedicated LxPilot token API")
forbid(r"/(?:usr/)?(?:local/)?bin/(?:ssh|scp|sftp)\b", everything, "no remote shell commands")

# The library must build without a window and without macOS services (it builds for iOS too).
forbid(r"^\s*import (SwiftUI|AppKit|CoreWLAN|SystemConfiguration)\b", core, "the library imports Foundation-level frameworks only")

# Views show state and call commands. They do not parse the config, read profile files or build system panels.
forbid(r"\bConfigBuilder\.|as\? JSON\b|as\? \[JSON\]", ui, "a view must not parse the config: ask the store (ProfileSnapshot)")
forbid(r"\bNSWorkspace\.|\bNSOpenPanel\b|\bNSSavePanel\b|\bNSPasteboard\.", ui, "system panels and the pasteboard go through Desktop")
forbid(r"\bCoreManager\b|\bClashAPI\(|\bLxdClient\(|\bURLSession\b", ui, "a view must not reach the core or the network: call a command of the store")

# Observation, not ObservableObject (see the notes on why and how).
forbid(r"\bObservableObject\b|@Published\b|@EnvironmentObject\b|@StateObject\b|@ObservedObject\b|^\s*import Combine\b", everything,
       "state is @Observable, read with @Environment")

forbid(r"(?<![\w.])print\(", everything, "no print: errors are state (AppState.report), diagnostics go to NSLog in debug code")
forbid(r"@State\s+(?!private\b)", ui, "@State is private")

# A view body reads top to bottom on one screen.
BODY_LIMIT = 40
for path in ui:
    lines = open(path, encoding="utf-8").read().split("\n")
    for index, line in enumerate(lines):
        if "var body: some View {" not in line:
            continue
        indent = len(line) - len(line.lstrip())
        end = index + 1
        while end < len(lines) and not (lines[end].startswith(" " * indent + "}") and len(lines[end]) - len(lines[end].lstrip()) == indent):
            end += 1
        length = end - index - 1
        if length > BODY_LIMIT:
            problems.append(f"{relative(path)}:{index + 1}: body is {length} lines, the limit is {BODY_LIMIT}: cut it into named pieces")

# The store's main file holds the state and the command queue; areas live in AppState+*.swift.
STORE_LIMIT = 560
store = os.path.join(ROOT, "Sources/LxPilot/AppState.swift")
store_lines = len(open(store, encoding="utf-8").read().split("\n"))
if store_lines > STORE_LIMIT:
    problems.append(f"Sources/LxPilot/AppState.swift: {store_lines} lines, the limit is {STORE_LIMIT}: a new area goes to its own AppState+*.swift")

# --- Translations -------------------------------------------------------------------------
# Russian is written in the code inside tr("…") and plural(…); English and French live in the
# table under Sources/LxPilotCore/L10n. A string outside tr() would stay Russian in every
# language, a string missing from the table would too, and an unused entry is dead weight.

CYRILLIC = re.compile(r"[А-Яа-яЁё]")
ESCAPES = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "'": "'", "\\": "\\", "0": "\0"}


class Literal:
    def __init__(self, start, end, segments, call, depth):
        self.start, self.end = start, end          # offsets of the opening and past the closing quote
        self.segments = segments                   # literal text between interpolations, unescaped
        self.call = call                           # name of the innermost enclosing call, "" if none
        self.depth = depth                         # 0 = not inside another literal's interpolation

    @property
    def key(self):
        return "%@".join(self.segments)

    @property
    def own_text(self):
        return "".join(self.segments)


def literals(text):
    found = []
    _scan(text, 0, len(text), found, [], 0, False)
    return sorted(found, key=lambda item: item.start)


def _scan(text, i, end, found, calls, depth, in_interpolation):
    """Scans code from i; returns the offset after the `)` closing an interpolation, or end."""
    parens = 0
    while i < end:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            i = end if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = end if j < 0 else j + 2
        elif c == '"' or (c == "#" and re.match(r'#+"', text[i:i + 8])):
            i = _literal(text, i, end, found, calls, depth)
        elif c == "(":
            name = re.search(r"([A-Za-z_][A-Za-z0-9_.]*)\s*$", text[max(0, i - 80):i])
            calls.append(name.group(1).split(".")[-1] if name else "")
            parens += 1
            i += 1
        elif c == ")":
            if in_interpolation and parens == 0:
                return i + 1
            if calls:
                calls.pop()
            parens -= 1
            i += 1
        else:
            i += 1
    return end


def _literal(text, i, end, found, calls, depth):
    start = i
    hashes = 0
    while text[i] == "#":
        hashes += 1
        i += 1
    multiline = text.startswith('"""', i)
    quote = '"""' if multiline else '"'
    i += len(quote)
    closing = quote + "#" * hashes
    escape = "\\" + "#" * hashes
    segments, current = [], []
    while i < end:
        if text.startswith(closing, i):
            i += len(closing)
            break
        if text.startswith(escape, i):
            i += len(escape)
            c = text[i]
            if c == "(":
                segments.append("".join(current))
                current = []
                i = _scan(text, i + 1, end, found, calls + [""], depth + 1, True)
            elif c == "u":
                close = text.index("}", i)
                current.append(chr(int(text[i + 2:close], 16)))
                i = close + 1
            elif c == "\n":
                i += 1
            else:
                current.append(ESCAPES.get(c, c))
                i += 1
        else:
            current.append(text[i])
            i += 1
    segments.append("".join(current))
    found.append(Literal(start, i, segments, calls[-1] if calls else "", depth))
    return i


def line_of(text, offset):
    return text.count("\n", 0, offset) + 1


L10N_DIR = os.path.join(ROOT, "Sources/LxPilotCore/L10n") + os.sep
FIXED = "l10n: fixed"          # on the line of a Russian string that is data, not interface
used = {}
for path in everything:
    if path.startswith(L10N_DIR) or path.endswith("SelfTest.swift"):
        continue                # the table itself; sample data of the debug snapshots
    text = open(path, encoding="utf-8").read()
    for literal in literals(text):
        where = f"{relative(path)}:{line_of(text, literal.start)}"
        if literal.call == "tr":
            used.setdefault(literal.key, where)
        elif literal.call != "plural" and CYRILLIC.search(literal.own_text):
            line = text[text.rfind("\n", 0, literal.start) + 1:text.find("\n", literal.start)]
            if FIXED not in line:
                problems.append(f"{where}: a Russian string outside tr(): it would not be translated")

table, plural_table = {}, set()
for path in sources("Sources/LxPilotCore/L10n/*.swift"):
    text = open(path, encoding="utf-8").read()
    found = literals(text)
    index = 0
    while index < len(found):
        first = found[index]
        if text[first.start - 6:first.start] != ".init(":
            index += 1
            continue
        where = f"{relative(path)}:{line_of(text, first.start)}"
        if re.match(r",\s*en:\s*\(", text[first.end:first.end + 12]):
            plural_table.add(first.key)
            index += 5
            continue
        ru, en, fr = first.key, found[index + 1].key, found[index + 2].key
        index += 3
        if ru in table:
            problems.append(f"{where}: the table has this string twice: {ru!r}")
        table[ru] = where
        for language, translation in (("en", en), ("fr", fr)):
            if not translation.strip() and ru.strip():
                problems.append(f"{where}: empty {language} translation")
            if CYRILLIC.search(translation):
                problems.append(f"{where}: Cyrillic in the {language} translation")
            wanted = ru.count("%@")
            plain = translation.count("%@")
            numbered = [int(n) for n in re.findall(r"%(\d)\$@", translation)]
            if (plain and numbered) or (plain and plain != wanted) or (numbered and max(numbered) > wanted) or (wanted and not plain and not numbered):
                problems.append(f"{where}: the {language} translation takes other values than the Russian string ({wanted})")

for key, where in used.items():
    if key not in table:
        problems.append(f"{where}: no translation in the table for {key!r}")
for key, where in table.items():
    if key not in used:
        problems.append(f"{where}: the table entry {key!r} is not used in the code")
plural_firsts = set()
for path in everything:
    if path.startswith(L10N_DIR):
        continue
    text = open(path, encoding="utf-8").read()
    group = [item for item in literals(text) if item.call == "plural"]
    for position in range(0, len(group) - 2, 3):
        first = group[position]
        plural_firsts.add(first.key)
        if first.key not in plural_table:
            problems.append(f"{relative(path)}:{line_of(text, first.start)}: no plural forms in the table for {first.key!r}")
for key in sorted(plural_table - plural_firsts):
    problems.append(f"Sources/LxPilotCore/L10n/L10nTable.swift: the plural entry {key!r} is not used in the code")

if problems:
    print("\n".join(problems))
    print(f"\n{len(problems)} rule violation(s)")
    sys.exit(1)
print(f"rules hold: {len(everything)} files checked, {len(table)} strings translated")
