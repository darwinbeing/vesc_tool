#!/usr/bin/env python3
"""Merge master into qt6-port and port upstream's qmake file lists to CMake.

qt6-port builds with CMake and deleted vesc_tool.pro and most .pri files, so
every upstream change to one of them is a modify/delete conflict. This script
resolves the mechanical ones -- files added to or removed from unconditional
SOURCES/HEADERS/FORMS/RESOURCES lists, and version number changes -- by
editing the matching CMakeLists.txt, and stops with a report for everything
else.

Design: docs/superpowers/specs/2026-12-07-auto-merge-master-qt6-design.md on
the qt6-port branch.

Usage (in a qt6-port checkout):
    merge_master_qt6.py [-C <repo>] [--ref <rev>] [--dry-run | --keep]

Exit codes: 0 merged or nothing to merge, 1 manual work needed, 2 error.
"""
from __future__ import annotations

import argparse
import collections
import difflib
import os
import posixpath
import re
import subprocess
import sys
import traceback
from dataclasses import dataclass, field

# --- File table ---------------------------------------------------------------

# Deleted on qt6-port; their file lists are ported to these CMake files.
PORTED = {
    "vesc_tool.pro": "CMakeLists.txt",
    "widgets/widgets.pri": "widgets/CMakeLists.txt",
    "pages/pages.pri": "pages/CMakeLists.txt",
    "mobile/mobile.pri": "mobile/CMakeLists.txt",
    "map/map.pri": "map/CMakeLists.txt",
    "esp32/esp32.pri": "esp32/CMakeLists.txt",
    "display_tool/display_tool.pri": "display_tool/CMakeLists.txt",
    "heatshrink/heatshrink.pri": "heatshrink/CMakeLists.txt",
    "lzokay/lzokay.pri": "lzokay/CMakeLists.txt",
    "maddy/maddy.pri": "maddy/CMakeLists.txt",
    "minimp3/minimp3.pri": "minimp3/CMakeLists.txt",
    "QCodeEditor/qcodeeditor.pri": "QCodeEditor/CMakeLists.txt",
    "qmarkdowntextedit/qmarkdowntextedit.pri": "qmarkdowntextedit/CMakeLists.txt",
    "qmarkdowntextedit/qmarkdowntextedit-headers.pri": "qmarkdowntextedit/CMakeLists.txt",
    "qmarkdowntextedit/qmarkdowntextedit-sources.pri": "qmarkdowntextedit/CMakeLists.txt",
}
# Kept on qt6-port, but CMakeLists.txt copies their content by hand.
MIRRORED = {"lispBM/lispbm.pri", "ios/live_activity.pri"}
# Not part of the build.
IGNORED = {
    "application/template/application.pro",
    "application/template/application_qml.pro",
    "application/template/widgets.pri",
    "qmarkdowntextedit/qmarkdowntextedit.pro",
    "qmarkdowntextedit/qmarkdowntextedit-app.pro",
    "qmarkdowntextedit/qmarkdowntextedit-lib.pro",
    "lispBM/lispBM/platform/qt5/lispbm_platform.pri",
    "lispBM/lispBM/utils/qt/lispbm_utils_qt.pri",
}
ROOT_PRO = "vesc_tool.pro"
SOURCE_VARS = ("SOURCES", "HEADERS", "FORMS")  # order picks the anchor list
FILE_VARS = SOURCE_VARS + ("RESOURCES",)
VERSION_VARS = ("VT_VERSION", "VT_INTRO_VERSION", "VT_CONFIG_VERSION",
                "VT_IS_TEST_VERSION", "VT_ANDROID_VERSION_ARMV7",
                "VT_ANDROID_VERSION_ARM64")


# --- Reading qmake files ------------------------------------------------------

class QmakeError(Exception):
    pass


@dataclass(frozen=True)
class Statement:
    scope: tuple  # enclosing conditions, outermost first
    text: str     # the statement without its own condition prefixes
    var: str | None = None
    op: str | None = None
    values: tuple = ()

    def describe(self) -> str:
        return f"[{' / '.join(self.scope)}] {self.text}" if self.scope else self.text


_ASSIGN_RE = re.compile(r"^(?P<lhs>[^=]*?)\s*(?P<op>[+\-*~]?=)\s*(?P<rhs>.*)$")
_VAR_RE = re.compile(r"[A-Za-z_][\w.]*")


def _logical_lines(text: str) -> list:
    """Join backslash continuations and drop comments and blank lines."""
    out, buf = [], ""
    for raw in text.splitlines():
        if raw.lstrip().startswith("#"):
            continue  # a comment line does not end a continuation
        line = raw.split("#", 1)[0].rstrip()
        if line.endswith("\\"):
            buf += line[:-1] + " "
            continue
        line = (buf + line).strip()
        buf = ""
        if line:
            out.append(line)
    if buf.strip():
        out.append(buf.strip())
    return out


def _emit(stmts: list, stack: list, buf: str) -> None:
    text = " ".join(buf.split())
    if not text:
        return
    scope = tuple(stack)
    m = _ASSIGN_RE.match(text)
    if m:
        parts = [p.strip() for p in m.group("lhs").split(":")]
        var = parts[-1]
        if _VAR_RE.fullmatch(var):
            conds = tuple(p for p in parts[:-1] if p)
            values = tuple(m.group("rhs").split())
            body = f"{var} {m.group('op')} {' '.join(values)}".rstrip()
            stmts.append(Statement(scope + conds, body, var, m.group("op"), values))
            return
    stmts.append(Statement(scope, text))


def read_qmake(text: str) -> list:
    """Parse a .pro/.pri file into statements with their condition scopes."""
    stmts, stack = [], []
    for line in _logical_lines(text):
        buf, i = "", 0
        while i < len(line):
            ch = line[i]
            if ch == "{" and buf.endswith("$"):  # $${VAR}
                j = line.find("}", i)
                j = len(line) - 1 if j < 0 else j
                buf += line[i:j + 1]
                i = j + 1
                continue
            if ch == "{":
                label = " ".join(buf.split()).rstrip(":").strip() or "{}"
                # Record the opening itself, so that a changed condition is
                # seen even when its block holds no statements.
                stmts.append(Statement(tuple(stack), label + " {"))
                stack.append(label)
                buf = ""
            elif ch == "}":
                _emit(stmts, stack, buf)
                buf = ""
                if not stack:
                    raise QmakeError("unbalanced '}'")
                stack.pop()
            else:
                buf += ch
            i += 1
        _emit(stmts, stack, buf)
    if stack:
        raise QmakeError(f"unclosed scope '{stack[-1]}'")
    return stmts


# --- Comparing two versions of a qmake file -----------------------------------

@dataclass
class QmakeModel:
    files: dict     # var -> raw values of the unconditional lists, in order
    versions: dict  # version var -> value
    rest: list      # every other statement, described with its scope


def split_model(stmts: list, root: bool) -> QmakeModel:
    files = {v: [] for v in FILE_VARS}
    versions, rest = {}, []
    for s in stmts:
        if not s.scope and s.var in FILE_VARS and s.op in ("=", "+="):
            files[s.var].extend(s.values)
        elif root and not s.scope and s.var in VERSION_VARS and s.op == "=":
            versions[s.var] = " ".join(s.values)
        else:
            rest.append(s.describe())
    return QmakeModel(files, versions, rest)


_PLAIN_PATH_RE = re.compile(r"[\w./+-]+")
_PLAIN_VERSION_RE = re.compile(r"[\w.]+")


def norm_path(value: str, root: bool):
    """A qmake list value as a path relative to its file, or None when it is
    not a plain path that can be copied to CMake: in a .pri it must start
    with $$PWD/ (qmake resolves other relative paths from the .pro file), and
    it must not hold variables, quotes or wildcards."""
    for prefix in ("$$PWD/", "$${PWD}/"):
        if value.startswith(prefix):
            value = value[len(prefix):]
            break
    else:
        if not root:
            return None
    if not _PLAIN_PATH_RE.fullmatch(value):
        return None
    return posixpath.normpath(value)


def listed_paths(qmake: str, text: str) -> set:
    """The plain paths in the unconditional file lists of a qmake file."""
    root = qmake == ROOT_PRO
    try:
        model = split_model(read_qmake(text), root)
    except QmakeError:
        return set()
    return {p for v in FILE_VARS for p in (norm_path(x, root) for x in model.files[v]) if p}


@dataclass
class FileChange:
    qmake: str
    cmake: str
    added: list = field(default_factory=list)     # (var, path), --ref order
    removed: list = field(default_factory=list)   # (var, path)
    versions: list = field(default_factory=list)  # (var, old, new)
    lists: dict = field(default_factory=dict)     # var -> paths in --ref
    manual: list = field(default_factory=list)


def _flat(model: QmakeModel, group: tuple) -> list:
    return [(v, x) for v in group for x in model.files[v]]


def _multiset_diff(new: list, old: list) -> list:
    """Items of new that are not matched by an item of old, in new's order."""
    left = collections.Counter(old)
    out = []
    for item in new:
        if left[item]:
            left[item] -= 1
        else:
            out.append(item)
    return out


def _new_paths(flat: list, other: set, root: bool) -> list:
    """(var, path) for each plain path in flat that is not in other, once."""
    out, seen = [], set()
    for var, value in flat:
        path = norm_path(value, root)
        if path and path not in other and path not in seen:
            seen.add(path)
            out.append((var, path))
    return out


def compare_qmake(qmake: str, base_text: str, ref_text: str) -> FileChange:
    change = FileChange(qmake, PORTED[qmake])
    root = qmake == ROOT_PRO
    try:
        base = split_model(read_qmake(base_text), root)
        ref = split_model(read_qmake(ref_text), root)
    except QmakeError as e:
        change.manual.append(f"{qmake}: cannot read it ({e})")
        return change

    if base.rest != ref.rest:
        diff = difflib.unified_diff(base.rest, ref.rest, lineterm="", n=0)
        body = [l for l in diff if not l.startswith(("---", "+++", "@@"))]
        change.manual.append(f"{qmake}: changes that cannot be ported:\n"
                             + "\n".join("    " + l for l in body))

    # SOURCES, HEADERS and FORMS all end up in the same CMake lists, so a file
    # moving between them is no change; RESOURCES go to vt_add_qrc(). CMake
    # lists are sets, so paths are compared as sets: dropping a duplicate
    # entry or respelling $$PWD is no change.
    for group in (SOURCE_VARS, ("RESOURCES",)):
        base_flat, ref_flat = _flat(base, group), _flat(ref, group)
        base_vals, ref_vals = [x for _, x in base_flat], [x for _, x in ref_flat]
        for what, values in (("added", _multiset_diff(ref_vals, base_vals)),
                             ("removed", _multiset_diff(base_vals, ref_vals))):
            for value in values:
                if norm_path(value, root) is None:
                    change.manual.append(
                        f"{qmake}: {what} '{value}' is not a plain path "
                        f"($$PWD/... without variables, quotes or wildcards)")
        base_paths = {p for p in (norm_path(x, root) for x in base_vals) if p}
        ref_paths = {p for p in (norm_path(x, root) for x in ref_vals) if p}
        change.added += _new_paths(ref_flat, base_paths, root)
        change.removed += _new_paths(base_flat, ref_paths, root)
    for v in FILE_VARS:
        change.lists[v] = [p for p in (norm_path(x, root) for x in ref.files[v]) if p]

    for var in sorted(set(base.versions) | set(ref.versions)):
        old, new = base.versions.get(var), ref.versions.get(var)
        if old is None or new is None:
            change.manual.append(f"{qmake}: version variable {var} was "
                                 f"{'added' if old is None else 'removed'}")
        elif old != new and _PLAIN_VERSION_RE.fullmatch(new):
            change.versions.append((var, old, new))
        elif old != new:
            change.manual.append(f"{qmake}: {var} {old} -> {new} is not a plain value")
    return change
