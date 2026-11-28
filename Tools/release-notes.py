#!/usr/bin/env python3
"""The text of a GitHub release, taken from CHANGELOG.md.

    python3 Tools/release-notes.py 0.2.0                      the section of a version
    python3 Tools/release-notes.py 0.2.0 --repo owner/name    ...with a link to the full diff
    python3 Tools/release-notes.py --check                    the file is well-formed

A version without a section is an error: a release must not go out with empty notes. A
pre-release (0.3.0-rc.1) that has no section of its own takes the unreleased one, which is
what it is a preview of; `--released-only` turns that off.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHANGELOG = os.path.join(ROOT, "CHANGELOG.md")
UNRELEASED = "Не выпущено"
HEADING = re.compile(r"^## \[(?P<name>[^\]]+)\](?:\s+[—–-]\s+(?P<date>\d{4}-\d{2}-\d{2}))?\s*$")


def sections():
    """[(name, date or None, body)] in the order of the file, newest first."""
    result = []
    name = date = None
    body = []
    for line in open(CHANGELOG, encoding="utf-8").read().split("\n"):
        match = HEADING.match(line)
        if match:
            if name is not None:
                result.append((name, date, "\n".join(body).strip()))
            name, date, body = match.group("name"), match.group("date"), []
        elif line.startswith("## "):
            sys.exit(f"CHANGELOG.md: a section heading must read '## [version] — YYYY-MM-DD', got: {line}")
        elif name is not None:
            body.append(line)
    if name is not None:
        result.append((name, date, "\n".join(body).strip()))
    return result


def check():
    found = sections()
    problems = []
    names = [name for name, _, _ in found]
    if not found or names[0] != UNRELEASED:
        problems.append(f"the first section must be [{UNRELEASED}]")
    for name in set(names):
        if names.count(name) > 1:
            problems.append(f"[{name}] appears more than once")
    previous = None
    for name, date, body in found:
        if name == UNRELEASED:
            continue
        if not re.fullmatch(r"\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?", name):
            problems.append(f"[{name}] is not a version")
        if date is None:
            problems.append(f"[{name}] has no date")
        elif previous is not None and date > previous:
            problems.append(f"[{name}] is dated {date}, later than the section above it: newest first")
        if not body:
            problems.append(f"[{name}] is empty")
        previous = date or previous
    if problems:
        sys.exit("CHANGELOG.md: " + "; ".join(problems))
    print(f"changelog holds: {len(found) - 1} released version(s)")


def notes(version, repo, released_only):
    found = sections()
    released = [(name, body) for name, _, body in found if name != UNRELEASED]
    body = dict(released).get(version)
    if body is None and "-" in version and not released_only:
        body = dict((name, text) for name, _, text in found).get(UNRELEASED)
    if not body:
        sys.exit(f"CHANGELOG.md has no section for {version}: write it before tagging")
    if repo:
        versions = [name for name, _ in released]
        older = versions[versions.index(version) + 1:] if version in versions else versions
        if older:
            body += f"\n\n**Все изменения:** https://github.com/{repo}/compare/v{older[0]}...v{version}"
    print(body)


def main():
    arguments = sys.argv[1:]
    if arguments == ["--check"]:
        return check()
    repo = None
    if "--repo" in arguments:
        index = arguments.index("--repo")
        repo = arguments[index + 1]
        del arguments[index:index + 2]
    released_only = "--released-only" in arguments
    arguments = [a for a in arguments if a != "--released-only"]
    if len(arguments) != 1:
        sys.exit(__doc__)
    notes(arguments[0], repo, released_only)


if __name__ == "__main__":
    main()
