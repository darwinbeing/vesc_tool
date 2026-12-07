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


def norm_path(value: str):
    """A qmake list value as a path relative to its file, or None if it uses
    a variable other than a leading $$PWD, or quotes (values are split on
    whitespace here, so a quoted path with a space would be torn apart)."""
    for prefix in ("$$PWD/", "$${PWD}/"):
        if value.startswith(prefix):
            value = value[len(prefix):]
            break
    if any(c in value for c in "$\"'"):
        return None
    return posixpath.normpath(value)


# --- Comparing two versions of a qmake file -----------------------------------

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
    # moving between them is no change; RESOURCES go to vt_add_qrc().
    for group in (SOURCE_VARS, ("RESOURCES",)):
        base_vals = [x for _, x in _flat(base, group)]
        ref_vals = [x for _, x in _flat(ref, group)]
        var_of = {x: v for v, x in _flat(ref, group)}
        var_of_base = {x: v for v, x in _flat(base, group)}
        for value in _multiset_diff(ref_vals, base_vals):
            path = norm_path(value)
            if path is None:
                change.manual.append(f"{qmake}: added '{value}' uses a variable or quotes")
            else:
                change.added.append((var_of[value], path))
        for value in _multiset_diff(base_vals, ref_vals):
            path = norm_path(value)
            if path is None:
                change.manual.append(f"{qmake}: removed '{value}' uses a variable or quotes")
            else:
                change.removed.append((var_of_base[value], path))
    for v in FILE_VARS:
        change.lists[v] = [p for p in map(norm_path, ref.files[v]) if p]

    for var in sorted(set(base.versions) | set(ref.versions)):
        old, new = base.versions.get(var), ref.versions.get(var)
        if old is None or new is None:
            change.manual.append(f"{qmake}: version variable {var} was "
                                 f"{'added' if old is None else 'removed'}")
        elif old != new:
            change.versions.append((var, old, new))
    return change
