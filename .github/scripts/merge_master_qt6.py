#!/usr/bin/env python3
"""Merge master into qt6-port and port upstream's qmake file lists to CMake.

qt6-port builds with CMake. Its CMakeLists.txt files carry the file lists of
upstream's vesc_tool.pro and .pri files, so every upstream change to one of
them has to be ported. This script ports the mechanical ones -- files added
to or removed from unconditional SOURCES/HEADERS/FORMS/RESOURCES lists, and
version number changes -- by editing the matching CMakeLists.txt, and stops
with a report for everything else.

Since 2026-12-12 qt6-port keeps upstream's .pro/.pri files unchanged, so
their changes merge as they are. Until then it had deleted them, and every
upstream change to one was a modify/delete conflict; such merges (of older
history) are still handled: the file is ported and stays deleted.

Design: docs/superpowers/specs/2026-12-07-auto-merge-master-qt6-design.md in
the tag qt6-port-history-2026-12-12 (qt6-port itself no longer carries docs/).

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

# Their file lists are ported to these CMake files (the qmake files stay
# upstream's on qt6-port; until 2026-12-12 they were deleted there).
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
    # The library's own qmarkdowntextedit/CMakeLists.txt stays upstream's and
    # is not used (as by qmake); the top-level file lists qmarkdowntextedit/...
    "qmarkdowntextedit/qmarkdowntextedit.pri": "CMakeLists.txt",
    "qmarkdowntextedit/qmarkdowntextedit-headers.pri": "CMakeLists.txt",
    "qmarkdowntextedit/qmarkdowntextedit-sources.pri": "CMakeLists.txt",
}
# Kept on qt6-port, but CMakeLists.txt copies their content by hand.
MIRRORED = {"lispBM/lispbm.pri", "lispBM/lbmc.pri", "ios/live_activity.pri"}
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


def to_cmake_path(qmake: str, cmake: str, path: str) -> str:
    """A path of a qmake file's lists (relative to its directory) as the CMake
    file lists it (relative to the CMake file's directory)."""
    qdir, cdir = posixpath.dirname(qmake), posixpath.dirname(cmake)
    if qdir == cdir:
        return path
    return posixpath.relpath(posixpath.join(qdir, path), cdir or ".")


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

    # As the CMake file lists them.
    rel = lambda p: to_cmake_path(qmake, change.cmake, p)
    change.added = [(v, rel(p)) for v, p in change.added]
    change.removed = [(v, rel(p)) for v, p in change.removed]
    change.lists = {v: [rel(p) for p in ps] for v, ps in change.lists.items()}
    return change


# --- Editing CMakeLists.txt ---------------------------------------------------

_LIST_RE = re.compile(r"^\s*(qt_add_executable|target_sources|vt_add_qrc)\s*\(")
_NEST_OPEN_RE = re.compile(r"^\s*(if|foreach|while|function|macro|block)\s*\(", re.I)
_NEST_CLOSE_RE = re.compile(
    r"^\s*(endif|endforeach|endwhile|endfunction|endmacro|endblock)\s*\(", re.I)
_KEYWORDS = {"vesc_tool", "PRIVATE", "PUBLIC", "INTERFACE"}
_EXT_RANK = {".c": 0, ".cc": 0, ".cpp": 0, ".cxx": 0, ".m": 0, ".mm": 0,
             ".h": 1, ".hh": 1, ".hpp": 1, ".ui": 2}


def stem(path: str) -> str:
    return posixpath.splitext(path)[0]


def group_order(paths: list) -> list:
    """.cpp before .h before .ui, like the existing CMake lists."""
    return sorted(paths, key=lambda p: _EXT_RANK.get(posixpath.splitext(p)[1], 3))


def _code(line: str) -> str:
    return line.split("#", 1)[0]


def _split_comment(line: str) -> tuple:
    """(code, comment); the comment keeps the blanks before its '#'."""
    code = _code(line)
    if len(code) == len(line):
        return line, ""
    code = code.rstrip()
    return code, line[len(code):]


def _indent(line: str) -> str:
    return line[:len(line) - len(line.lstrip())]


def _sub_token(token: str, new: str, code: str) -> str:
    """Replace the whitespace-separated token in a line's code."""
    out, n = re.subn(r"(?<=[\s(])" + re.escape(token) + r"(?=[\s)]|$)", new, code, count=1)
    if n != 1:
        raise RuntimeError(f"cannot find '{token}' in: {code}")
    return out


@dataclass(frozen=True)
class Block:
    kind: str   # "sources" or "qrc"
    start: int  # line of the command
    end: int    # line of its closing parenthesis
    top: bool   # not inside if()/foreach()/...


class CMakeLists:
    def __init__(self, text: str):
        # A byte order mark (qmarkdowntextedit/CMakeLists.txt has one) would
        # hide a list command on the first line.
        self.bom = text.startswith("\ufeff")
        self.lines = text[1 if self.bom else 0:].split("\n")

    def text(self) -> str:
        return ("\ufeff" if self.bom else "") + "\n".join(self.lines)

    def blocks(self) -> list:
        out, depth, i = [], 0, 0
        while i < len(self.lines):
            code = _code(self.lines[i])
            if _NEST_CLOSE_RE.match(code):
                depth -= 1
            elif _NEST_OPEN_RE.match(code):
                depth += 1
            m = _LIST_RE.match(code)
            if m:
                kind = "qrc" if m.group(1) == "vt_add_qrc" else "sources"
                j = i
                rest = code[code.index("(") + 1:]
                while ")" not in rest and j + 1 < len(self.lines):
                    j += 1
                    rest = _code(self.lines[j])
                args = " ".join(_code(l) for l in self.lines[i:j + 1])
                args = args[args.index("(") + 1:].split()
                # Only lists of the vesc_tool target (vt_add_qrc has no target).
                if kind == "qrc" or args[:1] == ["vesc_tool"]:
                    out.append(Block(kind, i, j, depth == 0))
                i = j
            i += 1
        return out

    def tokens(self, block: Block, idx: int) -> list:
        code = _code(self.lines[idx])
        if idx == block.start:
            code = code[code.index("(") + 1:]
        if idx == block.end and ")" in code:
            code = code[:code.rindex(")")]
        toks = code.split()
        if idx == block.start and block.kind == "sources":
            while toks and toks[0] in _KEYWORDS:
                toks.pop(0)
        return toks

    def _is_token_line(self, block: Block, idx: int) -> bool:
        return block.start < idx < block.end

    def find(self, path: str, kind: str, top: bool = True):
        """(block, line) listing path, in top-level lists or (top=False) in
        lists inside if() and friends."""
        for b in self.blocks():
            if b.kind == kind and b.top == top:
                for idx in range(b.start, b.end + 1):
                    if path in self.tokens(b, idx):
                        return b, idx
        return None

    def find_stem(self, s: str, kind: str):
        """The last top-level token with this stem, or None."""
        found = None
        for b in self.blocks():
            if b.kind == kind and b.top:
                for idx in range(b.start, b.end + 1):
                    for t in self.tokens(b, idx):
                        if stem(t) == s:
                            found = t
        return found

    def remove(self, path: str, kind: str) -> bool:
        """Remove path from every top-level list; False if none lists it."""
        removed = False
        while self._remove_once(path, kind):
            removed = True
        return removed

    def _remove_once(self, path: str, kind: str) -> bool:
        hit = self.find(path, kind)
        if not hit:
            return False
        b, idx = hit
        code, comment = _split_comment(self.lines[idx])
        if self._is_token_line(b, idx):
            toks = self.tokens(b, idx)
            toks.remove(path)
            if toks:
                self.lines[idx] = _indent(code) + " ".join(toks) + comment
            elif comment:
                self.lines[idx] = _indent(code) + comment.lstrip()
            else:
                del self.lines[idx]
            return True
        new = _sub_token(path, "", code)
        new = re.sub(r"(?<=\S)  +", " ", _indent(code) + new.lstrip())
        self.lines[idx] = re.sub(r"\s+\)", ")", new) + comment
        return True

    def insert(self, files: list, kind: str, anchor=None, same_group=False) -> bool:
        """Insert files after the line listing anchor (after the whole run of
        one-per-line entries with the anchor's stem), or at the end of the
        first top-level list without an anchor. same_group: the anchor shares
        the files' stem, so a grouped line gets the files appended."""
        hit = self.find(anchor, kind) if anchor else None
        if hit:
            b, idx = hit
            code, comment = _split_comment(self.lines[idx])
            if not self._is_token_line(b, idx):
                self.lines[idx] = _sub_token(anchor, anchor + " " + " ".join(files),
                                             code) + comment
                return True
            ind = _indent(code)
            if len(self.tokens(b, idx)) > 1:
                if same_group:
                    self.lines[idx] = code + " " + " ".join(files) + comment
                else:
                    self.lines.insert(idx + 1, ind + " ".join(files))
                return True
            s = stem(anchor)
            while (idx + 1 < b.end and len(self.tokens(b, idx + 1)) == 1
                   and stem(self.tokens(b, idx + 1)[0]) == s):
                idx += 1
            for k, f in enumerate(files):
                self.lines.insert(idx + 1 + k, ind + f)
            return True
        blocks = [b for b in self.blocks() if b.kind == kind and b.top]
        if not blocks:
            return False
        b = blocks[0]
        if b.start == b.end or self.tokens(b, b.end):
            code, comment = _split_comment(self.lines[b.end])
            pos = code.rindex(")")
            self.lines[b.end] = (code[:pos].rstrip() + " " + " ".join(files)
                                 + code[pos:] + comment)
            return True
        prev = b.end - 1
        grouped = prev == b.start or len(self.tokens(b, prev)) > 1
        ind = _indent(self.lines[prev]) if prev > b.start else "    "
        new = [ind + " ".join(files)] if grouped else [ind + f for f in files]
        self.lines[b.end:b.end] = new
        return True


def _mentioned(cm: CMakeLists, path: str) -> bool:
    """Whether path appears anywhere in the CMake code (outside comments)."""
    pat = re.compile(r"(?:(?<![\w./+-])|(?<=\}/))" + re.escape(path) + r"(?![\w./+-])")
    return any(pat.search(_code(line)) for line in cm.lines)


def port_change(change: FileChange, cm: CMakeLists, still_listed=frozenset()) -> list:
    """Apply a FileChange to the CMake file; returns report lines. Problems
    are appended to change.manual. still_listed: paths that another qmake
    file of the same CMake file still lists, which therefore stay."""
    notes, removed = [], collections.OrderedDict()
    for var, path in change.removed:
        kind = "qrc" if var == "RESOURCES" else "sources"
        if path in still_listed:
            notes.append(f"- {path} (kept: another file for {change.cmake} lists it)")
        elif cm.remove(path, kind):
            removed.setdefault(stem(path), []).append(path)
        elif cm.find(path, kind, top=False):
            change.manual.append(f"{change.qmake}: {path} was removed upstream; "
                                 f"{change.cmake} lists it inside if(), remove it by hand")
        elif _mentioned(cm, path):
            change.manual.append(f"{change.qmake}: {path} was removed upstream; "
                                 f"{change.cmake} mentions it outside the lists this "
                                 f"script edits, remove it by hand")
        else:
            notes.append(f"- {path} (not listed in CMake, nothing to remove)")
    notes = [f"- {' '.join(group_order(ps))}" for ps in removed.values()] + notes

    groups = collections.OrderedDict()
    for var, path in change.added:
        kind = "qrc" if var == "RESOURCES" else "sources"
        groups.setdefault((kind, stem(path)), []).append((var, path))
    for (kind, s), members in groups.items():
        paths = [p for _, p in members]
        if any(cm.find(p, kind, top=False) for p in paths):
            change.manual.append(f"{change.qmake}: {' '.join(paths)} added upstream; "
                                 f"{change.cmake} lists it inside if(), add it by hand")
            continue
        missing = group_order([p for p in paths if not cm.find(p, kind)])
        if not missing:
            continue
        existing = cm.find_stem(s, kind)
        if existing:
            ok = cm.insert(missing, kind, existing, same_group=True)
        else:
            var, first = min(members, key=lambda m: FILE_VARS.index(m[0]))
            order = change.lists.get(var, [])
            pos = order.index(first) if first in order else len(order)
            anchor = next((p for p in reversed(order[:pos]) if cm.find(p, kind)), None)
            ok = cm.insert(missing, kind, anchor)
        if ok:
            notes.append("+ " + " ".join(missing))
        else:
            change.manual.append(f"{change.qmake}: {' '.join(missing)} added upstream; "
                                 f"{change.cmake} has no top-level list to add it to")

    for var, old, new in change.versions:
        pat = re.compile(r"set\(\s*" + var + r"\s+" + re.escape(old) + r"\s*\)")
        hits = [i for i, l in enumerate(cm.lines) if pat.search(_code(l))]
        if len(hits) != 1:
            change.manual.append(f"{change.qmake}: {var} {old} -> {new}, but "
                                 f"set({var} {old}) matches {len(hits)} times in {change.cmake}")
            continue
        cm.lines[hits[0]] = pat.sub(f"set({var} {new})", cm.lines[hits[0]], count=1)
        notes.append(f"{var} {old} -> {new}")
    return notes


# --- Git ------------------------------------------------------------------------

class GitError(Exception):
    pass


class Repo:
    def __init__(self, path: str):
        self.path = path

    def run(self, *args, check=True) -> subprocess.CompletedProcess:
        p = subprocess.run(["git", "-C", self.path, *args], capture_output=True,
                           text=True, encoding="utf-8", errors="replace")
        if check and p.returncode != 0:
            raise GitError(f"git {' '.join(args)}: {p.stderr.strip() or p.stdout.strip()}")
        return p

    def out(self, *args) -> str:
        return self.run(*args).stdout.strip()

    def ok(self, *args) -> bool:
        return self.run(*args, check=False).returncode == 0

    def show(self, rev: str, path: str) -> str:
        return self.run("show", f"{rev}:{path}").stdout

    def unmerged(self) -> dict:
        """path -> set of index stages (1 base, 2 ours, 3 theirs)."""
        stages = collections.defaultdict(set)
        for entry in self.run("ls-files", "-u", "-z").stdout.split("\0"):
            if entry:
                meta, path = entry.split("\t", 1)
                stages[path].add(int(meta.split()[2]))
        return dict(stages)


def _describe_stages(stages: set, branch: str) -> str:
    return {
        frozenset({1, 2, 3}): "both modified",
        frozenset({2, 3}): "both added",
        frozenset({1, 3}): f"deleted on {branch}, modified upstream",
        frozenset({1, 2}): f"modified on {branch}, deleted upstream",
    }.get(frozenset(stages), f"index stages {sorted(stages)}")


# --- Report ---------------------------------------------------------------------

@dataclass
class Report:
    header: str = ""
    ported: dict = field(default_factory=dict)  # "a.pri -> b/CMakeLists.txt" -> lines
    manual: list = field(default_factory=list)
    footer: list = field(default_factory=list)

    def ported_text(self) -> str:
        out = []
        for key, lines in self.ported.items():
            out.append(f"  {key}")
            out += [f"    {l}" for l in lines] or ["    (nothing to port)"]
        return "\n".join(out)

    def text(self) -> str:
        out = [self.header]
        if self.ported:
            out += ["Ported to CMake:", self.ported_text()]
        if self.manual:
            out.append("Manual work needed:")
            for item in self.manual:
                first, *more = item.split("\n")
                out.append(f"  - {first}")
                out += [f"  {l}" for l in more]
        out += self.footer
        return "\n".join(out)

    def emit(self) -> None:
        text = self.text()
        print(text)
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a", encoding="utf-8") as f:
                f.write(f"### merge_master_qt6.py\n\n```text\n{text}\n```\n")


# --- Main -----------------------------------------------------------------------

# The daily run only releases merges it made itself.
_HAND_MERGE_RELEASE = [
    "After building and pushing a merge finished by hand, start the release yourself:",
    "  gh workflow run createRelease.yml --repo darwinbeing/vesc_tool --ref ci"]


def merge(repo: Repo, ref: str, dry_run: bool, keep: bool) -> int:
    branch = repo.out("rev-parse", "--abbrev-ref", "HEAD")
    if branch == "HEAD":
        raise GitError("HEAD is detached; check out the branch to merge into")
    if repo.ok("rev-parse", "-q", "--verify", "MERGE_HEAD"):
        raise GitError("a merge is already in progress")
    if repo.out("status", "--porcelain", "--untracked-files=no"):
        raise GitError("there are uncommitted changes to tracked files")
    ref_sha = repo.out("rev-parse", "--verify", f"{ref}^{{commit}}")
    head_sha = repo.out("rev-parse", "HEAD")
    report = Report(header=f"Merging {ref} ({ref_sha[:8]}) into {branch} ({head_sha[:8]})")
    if repo.ok("merge-base", "--is-ancestor", ref_sha, head_sha):
        report.header += ": nothing to merge"
        report.emit()
        return 0
    base = repo.out("merge-base", head_sha, ref_sha)
    count = repo.out("rev-list", "--count", f"{base}..{ref_sha}")
    report.header += f"\nIncoming commits: {base[:8]}..{ref_sha[:8]} ({count})"
    fields = repo.run("diff", "--no-renames", "--name-status", "-z", base, ref_sha,
                      "--", "*.pro", "*.pri").stdout.split("\0")
    changed = [(fields[i][0], fields[i + 1]) for i in range(0, len(fields) - 1, 2)]

    p = repo.run("merge", "--no-ff", "--no-commit", ref_sha, check=False)
    if not repo.ok("rev-parse", "-q", "--verify", "MERGE_HEAD"):
        raise GitError(f"git merge failed: {p.stderr.strip() or p.stdout.strip()}")
    try:
        return _resolve(repo, report, ref, branch, base, ref_sha, changed, dry_run, keep)
    except Exception:
        # Never leave a half-done merge behind, unless --keep asked for one.
        if not keep and repo.ok("rev-parse", "-q", "--verify", "MERGE_HEAD"):
            repo.run("merge", "--abort", check=False)
        raise


def _resolve(repo: Repo, report: Report, ref: str, branch: str, base: str,
             ref_sha: str, changed: list, dry_run: bool, keep: bool) -> int:
    """Classify the merge in progress, port what can be ported, and finish:
    commit (0), or abort or keep it and report the manual work (1)."""
    ported_conflicts = set()
    for path, stages in sorted(repo.unmerged().items()):
        if path in PORTED and stages == {1, 3}:
            ported_conflicts.add(path)
        else:
            report.manual.append(
                f"code conflict ({_describe_stages(stages, branch)}): {path}")

    cmakes, changes = {}, []
    for status, path in changed:
        if path in IGNORED:
            continue
        if path in MIRRORED:
            report.manual.append(f"{path} changed upstream; CMakeLists.txt mirrors "
                                 f"it by hand, port the change yourself")
        elif path not in PORTED:
            report.manual.append(f"{path}: a .pro/.pri file that is not in the "
                                 f"file table was {'added' if status == 'A' else 'changed'} upstream")
        elif status != "M":
            how = {"D": "deleted", "A": "added"}.get(status, f"changed (git status {status})")
            report.manual.append(f"{path} was {how} upstream")
        elif path not in ported_conflicts and not repo.ok("cat-file", "-e", f"HEAD:{path}"):
            report.manual.append(f"{path} changed upstream but did not conflict; "
                                 f"is it still on {branch}?")
        else:
            change = compare_qmake(path, repo.show(base, path), repo.show(ref_sha, path))
            if change.cmake not in cmakes:
                with open(os.path.join(repo.path, change.cmake), encoding="utf-8",
                          newline="") as f:
                    text = f.read()
                cmakes[change.cmake] = (text, CMakeLists(text))
            still = set()
            for other, cmake in PORTED.items():
                if (cmake == change.cmake and other != path
                        and repo.ok("cat-file", "-e", f"{ref_sha}:{other}")):
                    still |= {to_cmake_path(other, cmake, p)
                              for p in listed_paths(other, repo.show(ref_sha, other))}
            notes = port_change(change, cmakes[change.cmake][1], still)
            report.ported[f"{path} -> {change.cmake}"] = notes
            report.manual += change.manual
            # A file deleted on the branch (modify/delete conflict) stays deleted;
            # a kept one has merged as it is.
            changes.append((change, path in ported_conflicts))

    def apply() -> None:
        unmerged = repo.unmerged()
        for path, (old, cm) in cmakes.items():
            if cm.text() != old and path not in unmerged:
                with open(os.path.join(repo.path, path), "w", encoding="utf-8",
                          newline="") as f:
                    f.write(cm.text())
                repo.run("add", "--", path)
        for change, deleted in changes:
            if deleted and not change.manual:
                repo.run("rm", "-q", "--", change.qmake)

    if report.manual:
        if keep and not dry_run:
            apply()
            report.footer.append("The merge is left in progress with the portable "
                                 "changes applied; resolve the rest and commit.")
            report.footer += _HAND_MERGE_RELEASE
        else:
            repo.run("merge", "--abort")
            report.footer += [
                f"The merge was aborted. To finish it by hand in a checkout of {branch}:",
                f"  git fetch origin && git checkout {branch} && git pull --ff-only",
                f"  python3 ../vesc_tool-ci/.github/scripts/merge_master_qt6.py --keep --ref {ref}",
                "  (resolve what is listed above, then git commit)"] + _HAND_MERGE_RELEASE
        report.emit()
        return 1
    if dry_run:
        repo.run("merge", "--abort")
        report.footer.append("Dry run: the merge was aborted.")
        report.emit()
        return 0

    apply()
    left = repo.unmerged()
    if left:
        raise GitError(f"still unmerged: {', '.join(sorted(left))}")
    files = repo.run("diff", "--cached", "--name-only", "-z", "HEAD").stdout.split("\0")
    files = [f for f in files if f]
    if files:
        g = repo.run("--literal-pathspecs", "grep", "--cached", "-l", "-I", "-E",
                     "^(<<<<<<<|>>>>>>>) ", "--", *files, check=False)
        if g.returncode not in (0, 1):
            raise GitError(f"git grep failed: {g.stderr.strip()}")
        if g.stdout.strip():
            raise GitError(f"conflict markers in: {g.stdout.split()}")
    name = ref[len("origin/"):] if ref.startswith("origin/") else ref
    message = f"Merge branch '{name}' into {branch}\n"
    if report.ported:
        message += "\nPorted to CMake by merge_master_qt6.py:\n" + report.ported_text() + "\n"
    repo.run("commit", "-q", "--cleanup=verbatim", "-m", message)
    report.footer.append(f"Committed {repo.out('rev-parse', '--short', 'HEAD')}.")
    report.emit()
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("-C", dest="repo", default=".", help="repository (default: .)")
    ap.add_argument("--ref", default="master", help="what to merge (default: master)")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true",
                      help="print the plan and abort the merge")
    mode.add_argument("--keep", action="store_true",
                      help="on manual work, keep the merge in progress with the "
                           "portable changes applied")
    args = ap.parse_args(argv)
    try:
        top = Repo(args.repo).out("rev-parse", "--show-toplevel")
        return merge(Repo(top), args.ref, args.dry_run, args.keep)
    except GitError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    except Exception:  # exit code 2 for every unexpected failure, see the docstring
        traceback.print_exc()
        return 2


if __name__ == "__main__":
    sys.exit(main())
