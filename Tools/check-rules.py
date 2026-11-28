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

if problems:
    print("\n".join(problems))
    print(f"\n{len(problems)} rule violation(s)")
    sys.exit(1)
print(f"rules hold: {len(everything)} files checked")
