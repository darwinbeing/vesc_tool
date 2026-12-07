# Automatic master → qt6-port Merge Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The daily `upstream-sync.yaml` run merges `master` into `qt6-port`, ports upstream's mechanical `.pro`/`.pri` changes to CMake, builds the merge on all platforms and only then fast-forwards `qt6-port` and starts CreateRelease.

**Architecture:** A standard-library Python script, `.github/scripts/merge_master_qt6.py`, does the merge in a `qt6-port` checkout. It parses both versions of each conflicted qmake file into scoped statements, ports file-list and version changes to the matching `CMakeLists.txt`, and aborts with a report on anything else. `upstream-sync.yaml` runs it after the master sync, pushes the merge to a staging branch, calls `build-qt6.yml` (given a `workflow_call` trigger) on the merge SHA, then moves `qt6-port` with a fast-forward-only GitHub API call and dispatches CreateRelease.

**Tech Stack:** Python 3.9+ standard library (`unittest`, `subprocess`, `difflib`), git, GitHub Actions, `gh` CLI, actionlint.

**Spec:** `docs/superpowers/specs/2026-12-07-auto-merge-master-qt6-design.md` (qt6-port branch).

---

## Where the work happens

- All code goes on the **`ci` branch** in the worktree `/Users/litao/Developer/vesc_tool-ci`, which shares its object store with the main checkout `/Users/litao/Developer/vesc_tool` (`qt6-port`). The replay tests therefore find the `qt6-port` history without extra setup.
- Run every command below from `/Users/litao/Developer/vesc_tool-ci` unless a step says otherwise.
- Test command used throughout (no `__pycache__` in the worktree):

  ```bash
  PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v
  ```

- The code below was prototyped and validated before this plan was written: the 46 tests pass, the replays of da8244d1, 0ded2e57 and a00859a3 produce trees identical to the real merges, and mutation checks showed the replay and unit tests catch broken logic. Copy the code exactly.

## File structure

| File (ci branch) | Responsibility |
|---|---|
| `.github/scripts/merge_master_qt6.py` (create) | File table; qmake reader; comparison of two qmake versions; CMake list editor; git merge driver, report and CLI |
| `.github/scripts/tests/test_merge_master_qt6.py` (create) | Unit tests per layer, end-to-end tests on a tiny temporary repository, replays of real merges |
| `.github/workflows/build-qt6.yml` (modify) | Gains a `workflow_call` trigger |
| `.github/workflows/upstream-sync.yaml` (modify) | sync → merge → build → publish chain |

The script stays one file (like `.github/scripts/qml_import_all.py`) so CI and people can run it directly; its sections are separated by `# --- … ---` banners.

---

### Task 1: Prepare the ci worktree

**Files:** none

- [ ] **Step 1: Check the worktree is clean**

Run: `git -C /Users/litao/Developer/vesc_tool-ci status --short --untracked-files=no`
Expected: no output. If there is output, stop and ask the user.

- [ ] **Step 2: Fast-forward ci**

Run: `git -C /Users/litao/Developer/vesc_tool-ci pull --ff-only`
Expected: fast-forward to `origin/ci` (2038418c or newer; the local branch was 286 commits behind, all of them GitHub "sync fork" merges of upstream).

- [ ] **Step 3: Create the test directory**

Run: `mkdir -p /Users/litao/Developer/vesc_tool-ci/.github/scripts/tests`

---

### Task 2: qmake reader

**Files:**
- Create: `.github/scripts/merge_master_qt6.py`
- Create: `.github/scripts/tests/test_merge_master_qt6.py`

- [ ] **Step 1: Write the failing tests**

Create `.github/scripts/tests/test_merge_master_qt6.py` with:

```python
"""Tests for merge_master_qt6.py.

Run: python3 -m unittest discover -s .github/scripts/tests -v
The replay tests need the vesc_tool history: they use $VT_REPO, or else the
repository this file is in, and skip merges that are not in it.
"""
import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import merge_master_qt6 as m  # noqa: E402

os.environ.pop("GITHUB_STEP_SUMMARY", None)  # keep test reports out of CI summaries
for _k, _v in (("GIT_AUTHOR_NAME", "test"), ("GIT_AUTHOR_EMAIL", "test@example.com"),
               ("GIT_COMMITTER_NAME", "test"), ("GIT_COMMITTER_EMAIL", "test@example.com")):
    os.environ.setdefault(_k, _v)


def git(repo, *args, check=True):
    p = subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True)
    if check and p.returncode:
        raise AssertionError(f"git {' '.join(args)}: {p.stderr}")
    return p.stdout.strip()


def run_main(*argv):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        rc = m.main(list(argv))
    return rc, out.getvalue()


def d(text):
    return textwrap.dedent(text).lstrip("\n")


class ReadQmakeTest(unittest.TestCase):
    def test_continuations_and_comments(self):
        stmts = m.read_qmake(d("""
            SOURCES += a.cpp \\
            #    b.cpp \\
                c.cpp # trailing
            """))
        self.assertEqual(len(stmts), 1)
        self.assertEqual(stmts[0].var, "SOURCES")
        self.assertEqual(stmts[0].op, "+=")
        self.assertEqual(stmts[0].values, ("a.cpp", "c.cpp"))

    def test_scopes(self):
        stmts = m.read_qmake(d("""
            ios {
                QT += location
            } else {
                QT += printsupport
            }
            win32: !mingw: LIBS += -lole32
            A = 1
            """))
        self.assertEqual([s.scope for s in stmts],
                         [("ios",), ("else",), ("win32", "!mingw"), ()])
        self.assertEqual(stmts[2].text, "LIBS += -lole32")

    def test_dollar_brace_is_not_a_scope(self):
        (s,) = m.read_qmake("TARGET = $${NAME}_x\n")
        self.assertEqual((s.scope, s.values), ((), ("$${NAME}_x",)))

    def test_value_with_equals_sign(self):
        (s,) = m.read_qmake("DEFINES += VT_VERSION=$$VT_VERSION\n")
        self.assertEqual((s.var, s.op, s.values), ("DEFINES", "+=", ("VT_VERSION=$$VT_VERSION",)))

    def test_function_call_is_not_an_assignment(self):
        (s,) = m.read_qmake("include(lispBM/lispbm.pri)\n")
        self.assertIsNone(s.var)
        self.assertEqual(s.text, "include(lispBM/lispbm.pri)")

    def test_unbalanced_braces(self):
        with self.assertRaises(m.QmakeError):
            m.read_qmake("ios {\nA = 1\n")
        with self.assertRaises(m.QmakeError):
            m.read_qmake("}\n")
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: ERROR, `ModuleNotFoundError: No module named 'merge_master_qt6'`.

- [ ] **Step 3: Write the reader**

Create `.github/scripts/merge_master_qt6.py` with:

```python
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


class QmakeError(Exception):
    pass


# --- Reading qmake files ------------------------------------------------------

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
                stack.append(" ".join(buf.split()).rstrip(":").strip() or "{}")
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
```

Then: `chmod +x .github/scripts/merge_master_qt6.py`

- [ ] **Step 4: Run the tests to verify they pass**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: `Ran 6 tests`, `OK`.

- [ ] **Step 5: Commit**

```bash
git add .github/scripts/merge_master_qt6.py .github/scripts/tests/test_merge_master_qt6.py
git commit -m "merge_master_qt6: read qmake files into scoped statements"
```

---

### Task 3: Compare two versions of a qmake file

**Files:**
- Modify: `.github/scripts/merge_master_qt6.py` (append)
- Modify: `.github/scripts/tests/test_merge_master_qt6.py` (append)

- [ ] **Step 1: Write the failing tests**

Append to the end of `.github/scripts/tests/test_merge_master_qt6.py`:

```python
class CompareQmakeTest(unittest.TestCase):
    PRI = "widgets/widgets.pri"

    def test_added_and_removed_files(self):
        base = "SOURCES += \\\n    $$PWD/a.cpp \\\n    $$PWD/b.cpp\nHEADERS += $$PWD/a.h $$PWD/b.h\n"
        ref = "SOURCES += \\\n    $$PWD/a.cpp \\\n    $$PWD/c.cpp\nHEADERS += $$PWD/a.h $$PWD/c.h\n"
        c = m.compare_qmake(self.PRI, base, ref)
        self.assertEqual(c.manual, [])
        self.assertEqual(c.added, [("SOURCES", "c.cpp"), ("HEADERS", "c.h")])
        self.assertEqual(c.removed, [("SOURCES", "b.cpp"), ("HEADERS", "b.h")])
        self.assertEqual(c.lists["SOURCES"], ["a.cpp", "c.cpp"])

    def test_file_moved_between_source_lists_is_no_change(self):
        c = m.compare_qmake(self.PRI, "SOURCES += a.h\n", "HEADERS += a.h\n")
        self.assertEqual((c.added, c.removed, c.manual), ([], [], []))

    def test_files_in_a_condition_are_manual(self):
        c = m.compare_qmake(self.PRI, "", "ios {\n    SOURCES += $$PWD/x.cpp\n}\n")
        self.assertEqual(c.added, [])
        self.assertEqual(len(c.manual), 1)
        self.assertIn("+[ios] SOURCES += $$PWD/x.cpp", c.manual[0])

    def test_defines_change_is_manual(self):
        c = m.compare_qmake(self.PRI, "DEFINES += A\n", "DEFINES += A B\n")
        self.assertEqual(len(c.manual), 1)
        self.assertIn("-DEFINES += A", c.manual[0])
        self.assertIn("+DEFINES += A B", c.manual[0])

    def test_path_with_a_variable_is_manual(self):
        c = m.compare_qmake(self.PRI, "SOURCES += a.cpp\n", "SOURCES += a.cpp $$L/x.c\n")
        self.assertEqual(c.added, [])
        self.assertIn("uses a variable", c.manual[0])

    def test_version_change_in_the_root_project(self):
        c = m.compare_qmake("vesc_tool.pro", "VT_VERSION = 8.00\n", "VT_VERSION = 8.01\n")
        self.assertEqual((c.versions, c.manual), ([("VT_VERSION", "8.00", "8.01")], []))

    def test_version_change_in_a_pri_is_manual(self):
        c = m.compare_qmake(self.PRI, "VT_VERSION = 8.00\n", "VT_VERSION = 8.01\n")
        self.assertEqual(c.versions, [])
        self.assertEqual(len(c.manual), 1)

    def test_new_version_variable_is_manual(self):
        c = m.compare_qmake("vesc_tool.pro", "", "VT_ANDROID_VERSION_ARMV7 = 5\n")
        self.assertIn("VT_ANDROID_VERSION_ARMV7 was added", c.manual[0])

    def test_comment_and_whitespace_changes_are_ignored(self):
        c = m.compare_qmake(self.PRI, "SOURCES += a.cpp\n", "# hi\nSOURCES  +=   a.cpp  # x\n")
        self.assertEqual((c.added, c.removed, c.manual), ([], [], []))
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: 9 ERRORs, `AttributeError: module 'merge_master_qt6' has no attribute 'compare_qmake'`.

- [ ] **Step 3: Write the comparison**

Append to the end of `.github/scripts/merge_master_qt6.py`:

```python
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
    a variable other than a leading $$PWD."""
    for prefix in ("$$PWD/", "$${PWD}/"):
        if value.startswith(prefix):
            value = value[len(prefix):]
            break
    if "$" in value:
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
                change.manual.append(f"{qmake}: added '{value}' uses a variable")
            else:
                change.added.append((var_of[value], path))
        for value in _multiset_diff(base_vals, ref_vals):
            path = norm_path(value)
            if path is None:
                change.manual.append(f"{qmake}: removed '{value}' uses a variable")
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
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: `Ran 15 tests`, `OK`.

- [ ] **Step 5: Commit**

```bash
git add .github/scripts/merge_master_qt6.py .github/scripts/tests/test_merge_master_qt6.py
git commit -m "merge_master_qt6: find portable and unportable qmake changes"
```

---

### Task 4: CMake list editor

**Files:**
- Modify: `.github/scripts/merge_master_qt6.py` (append)
- Modify: `.github/scripts/tests/test_merge_master_qt6.py` (append)

- [ ] **Step 1: Write the failing tests**

Append to the end of `.github/scripts/tests/test_merge_master_qt6.py`:

```python
GROUPED = d("""
    target_sources(vesc_tool PRIVATE
        a.cpp a.h a.ui
        c.cpp c.h
    )
    target_include_directories(vesc_tool PRIVATE x)
    """)
ROOT = d("""
    qt_add_executable(vesc_tool
        main.cpp
        datatypes.cpp
        datatypes.h
        virtualvesc.cpp
    )
    if(WIN32)
        target_sources(vesc_tool PRIVATE win.cpp win.h)
    endif()
    vt_add_qrc(
        res.qrc
    )
    """)
ONE_LINE = "target_sources(vesc_tool PRIVATE lzokay.cpp lzokay.hpp)\n"


class CMakeListsTest(unittest.TestCase):
    def test_blocks(self):
        self.assertEqual(m.CMakeLists(ROOT).blocks(), [
            m.Block("sources", 0, 5, True), m.Block("sources", 7, 7, False),
            m.Block("qrc", 9, 11, True)])

    def test_insert_grouped_line_after_anchor(self):
        cm = m.CMakeLists(GROUPED)
        self.assertTrue(cm.insert(["b.cpp", "b.h"], "sources", "a.cpp"))
        self.assertEqual(cm.lines[1:4], ["    a.cpp a.h a.ui", "    b.cpp b.h", "    c.cpp c.h"])

    def test_insert_one_per_line_after_the_anchors_run(self):
        cm = m.CMakeLists(ROOT)
        cm.insert(["dbcfile.cpp", "dbcfile.h"], "sources", "datatypes.cpp")
        self.assertEqual(cm.lines[2:7], ["    datatypes.cpp", "    datatypes.h",
                                         "    dbcfile.cpp", "    dbcfile.h",
                                         "    virtualvesc.cpp"])

    def test_insert_into_the_same_group_appends(self):
        cm = m.CMakeLists(GROUPED)
        cm.insert(["c.ui"], "sources", "c.h", same_group=True)
        self.assertEqual(cm.lines[2], "    c.cpp c.h c.ui")

    def test_insert_without_anchor_goes_to_the_end_of_the_first_list(self):
        cm = m.CMakeLists(GROUPED)
        cm.insert(["z.cpp", "z.h"], "sources")
        self.assertEqual(cm.lines[3:5], ["    z.cpp z.h", ")"])

    def test_insert_into_a_one_line_list(self):
        cm = m.CMakeLists(ONE_LINE)
        cm.insert(["x.cpp"], "sources", "lzokay.hpp")
        self.assertEqual(cm.lines[0], "target_sources(vesc_tool PRIVATE lzokay.cpp lzokay.hpp x.cpp)")
        cm = m.CMakeLists(ONE_LINE)
        cm.insert(["x.cpp"], "sources")
        self.assertEqual(cm.lines[0], "target_sources(vesc_tool PRIVATE lzokay.cpp lzokay.hpp x.cpp)")

    def test_insert_qrc(self):
        cm = m.CMakeLists(ROOT)
        cm.insert(["res_x.qrc"], "qrc", "res.qrc")
        self.assertEqual(cm.lines[10:12], ["    res.qrc", "    res_x.qrc"])

    def test_insert_without_a_list_fails(self):
        self.assertFalse(m.CMakeLists("target_include_directories(vesc_tool PRIVATE x)\n")
                         .insert(["x.h"], "sources"))

    def test_remove(self):
        cm = m.CMakeLists(GROUPED)
        self.assertTrue(cm.remove("a.h", "sources"))
        self.assertEqual(cm.lines[1], "    a.cpp a.ui")
        cm.remove("c.cpp", "sources")
        cm.remove("c.h", "sources")
        self.assertEqual(cm.text(), GROUPED.replace("    a.cpp a.h a.ui\n", "    a.cpp a.ui\n")
                         .replace("    c.cpp c.h\n", ""))

    def test_remove_from_a_one_line_list(self):
        cm = m.CMakeLists(ONE_LINE)
        cm.remove("lzokay.cpp", "sources")
        self.assertEqual(cm.lines[0], "target_sources(vesc_tool PRIVATE lzokay.hpp)")
        cm.remove("lzokay.hpp", "sources")
        self.assertEqual(cm.lines[0], "target_sources(vesc_tool PRIVATE)")

    def test_lists_inside_if_are_not_edited(self):
        cm = m.CMakeLists(ROOT)
        self.assertIsNone(cm.find("win.cpp", "sources"))
        self.assertIsNotNone(cm.find("win.cpp", "sources", top=False))
        self.assertFalse(cm.remove("win.cpp", "sources"))
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: 11 ERRORs, `AttributeError: module 'merge_master_qt6' has no attribute 'CMakeLists'` (or `'Block'`).

- [ ] **Step 3: Write the editor**

Append to the end of `.github/scripts/merge_master_qt6.py`:

```python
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


def _indent(line: str) -> str:
    return line[:len(line) - len(line.lstrip())]


@dataclass(frozen=True)
class Block:
    kind: str   # "sources" or "qrc"
    start: int  # line of the command
    end: int    # line of its closing parenthesis
    top: bool   # not inside if()/foreach()/...


class CMakeLists:
    def __init__(self, text: str):
        self.lines = text.split("\n")

    def text(self) -> str:
        return "\n".join(self.lines)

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
        hit = self.find(path, kind)
        if not hit:
            return False
        b, idx = hit
        if self._is_token_line(b, idx):
            toks = self.tokens(b, idx)
            toks.remove(path)
            if toks:
                self.lines[idx] = _indent(self.lines[idx]) + " ".join(toks)
            else:
                del self.lines[idx]
        else:
            line = re.sub(r"(?<=[\s(])" + re.escape(path) + r"(?=[\s)]|$)", "",
                          self.lines[idx], count=1)
            line = re.sub(r"(?<=\S)  +", " ", line)
            self.lines[idx] = re.sub(r"\s+\)", ")", line)
        return True

    def insert(self, files: list, kind: str, anchor=None, same_group=False) -> bool:
        """Insert files after the line listing anchor (after the whole run of
        one-per-line entries with the anchor's stem), or at the end of the
        first top-level list without an anchor. same_group: the anchor shares
        the files' stem, so a grouped line gets the files appended."""
        hit = self.find(anchor, kind) if anchor else None
        if hit:
            b, idx = hit
            if not self._is_token_line(b, idx):
                self.lines[idx] = re.sub(
                    r"(?<=[\s(])" + re.escape(anchor) + r"(?=[\s)]|$)",
                    lambda m: m.group(0) + " " + " ".join(files),
                    self.lines[idx], count=1)
                return True
            ind = _indent(self.lines[idx])
            if len(self.tokens(b, idx)) > 1:
                if same_group:
                    self.lines[idx] = self.lines[idx].rstrip() + " " + " ".join(files)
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
            self.lines[b.end] = re.sub(r"\)(?=[^)]*$)", " " + " ".join(files) + ")",
                                       self.lines[b.end].rstrip(), count=1)
            return True
        prev = b.end - 1
        grouped = prev == b.start or len(self.tokens(b, prev)) > 1
        ind = _indent(self.lines[prev]) if prev > b.start else "    "
        new = [ind + " ".join(files)] if grouped else [ind + f for f in files]
        self.lines[b.end:b.end] = new
        return True
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: `Ran 26 tests`, `OK`.

- [ ] **Step 5: Commit**

```bash
git add .github/scripts/merge_master_qt6.py .github/scripts/tests/test_merge_master_qt6.py
git commit -m "merge_master_qt6: edit top-level CMake source and qrc lists"
```

---

### Task 5: Port a qmake change to CMake

**Files:**
- Modify: `.github/scripts/merge_master_qt6.py` (append)
- Modify: `.github/scripts/tests/test_merge_master_qt6.py` (append)

- [ ] **Step 1: Write the failing tests**

Append to the end of `.github/scripts/tests/test_merge_master_qt6.py`:

```python
class PortChangeTest(unittest.TestCase):
    def test_root_additions_removals_and_version(self):
        base = "VT_VERSION = 8.00\nSOURCES += main.cpp datatypes.cpp virtualvesc.cpp\nHEADERS += datatypes.h\n"
        ref = "VT_VERSION = 8.01\nSOURCES += main.cpp datatypes.cpp dbcfile.cpp\nHEADERS += datatypes.h dbcfile.h\n"
        change = m.compare_qmake("vesc_tool.pro", base, ref)
        cm = m.CMakeLists("set(VT_VERSION 8.00)\n" + ROOT)
        notes = m.port_change(change, cm)
        self.assertEqual(change.manual, [])
        self.assertEqual(notes, ["- virtualvesc.cpp", "+ dbcfile.cpp dbcfile.h",
                                 "VT_VERSION 8.00 -> 8.01"])
        self.assertEqual(cm.text(), "set(VT_VERSION 8.01)\n" + ROOT.replace(
            "    virtualvesc.cpp\n", "").replace(
            "    datatypes.h\n", "    datatypes.h\n    dbcfile.cpp\n    dbcfile.h\n"))

    def test_removing_an_unlisted_file_is_a_note(self):
        change = m.compare_qmake("vesc_tool.pro", "HEADERS += main.h\n", "")
        notes = m.port_change(change, m.CMakeLists(ROOT))
        self.assertEqual((notes, change.manual),
                         (["- main.h (not listed in CMake, nothing to remove)"], []))

    def test_version_set_must_match_once(self):
        change = m.compare_qmake("vesc_tool.pro", "VT_VERSION = 8.00\n", "VT_VERSION = 8.01\n")
        m.port_change(change, m.CMakeLists(ROOT))
        self.assertIn("matches 0 times", change.manual[0])

    def test_file_listed_inside_if_is_manual(self):
        change = m.compare_qmake("vesc_tool.pro", "", "SOURCES += win.cpp\n")
        m.port_change(change, m.CMakeLists(ROOT))
        self.assertIn("inside if()", change.manual[0])

    def test_no_list_to_add_to_is_manual(self):
        change = m.compare_qmake("maddy/maddy.pri", "", "HEADERS += $$PWD/x.h\n")
        m.port_change(change, m.CMakeLists("target_include_directories(vesc_tool PRIVATE x)\n"))
        self.assertIn("no top-level list", change.manual[0])

    def test_group_partly_listed_is_completed_on_its_line(self):
        change = m.compare_qmake("widgets/widgets.pri", "SOURCES += $$PWD/c.cpp\n",
                                 "SOURCES += $$PWD/c.cpp\nFORMS += $$PWD/c.ui\n")
        cm = m.CMakeLists(GROUPED)
        m.port_change(change, cm)
        self.assertEqual(cm.lines[2], "    c.cpp c.h c.ui")
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: 6 ERRORs, `AttributeError: module 'merge_master_qt6' has no attribute 'port_change'`.

- [ ] **Step 3: Write port_change**

Append to the end of `.github/scripts/merge_master_qt6.py`:

```python
def port_change(change: FileChange, cm: CMakeLists) -> list:
    """Apply a FileChange to the CMake file; returns report lines. Problems
    are appended to change.manual."""
    notes, removed = [], collections.OrderedDict()
    for var, path in change.removed:
        kind = "qrc" if var == "RESOURCES" else "sources"
        if cm.remove(path, kind):
            removed.setdefault(stem(path), []).append(path)
        elif cm.find(path, kind, top=False):
            change.manual.append(f"{change.qmake}: {path} was removed upstream; "
                                 f"{change.cmake} lists it inside if(), remove it by hand")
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
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: `Ran 32 tests`, `OK`.

- [ ] **Step 5: Commit**

```bash
git add .github/scripts/merge_master_qt6.py .github/scripts/tests/test_merge_master_qt6.py
git commit -m "merge_master_qt6: port file list and version changes to CMake"
```

---

### Task 6: Git merge driver, report and command line

**Files:**
- Modify: `.github/scripts/merge_master_qt6.py` (append)
- Modify: `.github/scripts/tests/test_merge_master_qt6.py` (append)

- [ ] **Step 1: Write the failing tests**

These build a small repository per test: `master` holds `widgets/widgets.pri`, `qt6-port` replaced it with `widgets/CMakeLists.txt`. Append to the end of `.github/scripts/tests/test_merge_master_qt6.py`:

```python
class MergeTest(unittest.TestCase):
    """End-to-end runs of the script on a small repository: master holds
    widgets/widgets.pri, qt6-port replaced it with widgets/CMakeLists.txt."""

    def setUp(self):
        self.repo = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.repo)
        git(self.repo, "init", "-q", "-b", "master")
        self.write("widgets/widgets.pri", "SOURCES += \\\n    $$PWD/a.cpp\nHEADERS += \\\n    $$PWD/a.h\n")
        self.write("lispBM/lispbm.pri", "SOURCES += $$PWD/vl_node0.c\n")
        self.write("main.cpp", "int main() {}\n")
        self.commit("base")
        git(self.repo, "checkout", "-q", "-b", "qt6-port")
        git(self.repo, "rm", "-q", "widgets/widgets.pri")
        self.write("widgets/CMakeLists.txt", "target_sources(vesc_tool PRIVATE\n    a.cpp a.h\n)\n")
        self.commit("CMake")
        git(self.repo, "checkout", "-q", "master")

    def write(self, path, text):
        full = os.path.join(self.repo, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as f:
            f.write(text)

    def read(self, path):
        with open(os.path.join(self.repo, path)) as f:
            return f.read()

    def commit(self, msg):
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", msg)

    def upstream_adds_b(self):
        self.write("widgets/widgets.pri", "SOURCES += \\\n    $$PWD/a.cpp \\\n    $$PWD/b.cpp\n"
                                          "HEADERS += \\\n    $$PWD/a.h \\\n    $$PWD/b.h\n")
        self.commit("add b")

    def on_qt6_port(self):
        git(self.repo, "checkout", "-q", "qt6-port")
        return git(self.repo, "rev-parse", "HEAD")

    def merge_in_progress(self):
        return git(self.repo, "rev-parse", "-q", "--verify", "MERGE_HEAD", check=False) != ""

    def test_nothing_to_merge(self):
        head = self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 0)
        self.assertIn("nothing to merge", out)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)

    def test_ports_an_added_file_and_commits(self):
        self.upstream_adds_b()
        head = self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.read("widgets/CMakeLists.txt"),
                         "target_sources(vesc_tool PRIVATE\n    a.cpp a.h\n    b.cpp b.h\n)\n")
        self.assertFalse(os.path.exists(os.path.join(self.repo, "widgets/widgets.pri")))
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^1"), head)
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^2"), git(self.repo, "rev-parse", "master"))
        self.assertEqual(git(self.repo, "log", "-1", "--format=%B"), d("""
            Merge branch 'master' into qt6-port

            Ported to CMake by merge_master_qt6.py:
              widgets/widgets.pri -> widgets/CMakeLists.txt
                + b.cpp b.h
            """).rstrip("\n"))
        self.assertEqual(git(self.repo, "status", "--porcelain", "--untracked-files=no"), "")

    def test_code_conflict_aborts(self):
        self.upstream_adds_b()
        self.write("main.cpp", "int main() { return 1; }\n")
        self.commit("upstream main")
        head = self.on_qt6_port()
        self.write("main.cpp", "int main() { return 2; }\n")
        self.commit("qt6 main")
        head = git(self.repo, "rev-parse", "HEAD")
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 1, out)
        self.assertIn("code conflict (both modified): main.cpp", out)
        self.assertIn("+ b.cpp b.h", out)  # the portable part is still reported
        self.assertFalse(self.merge_in_progress())
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertEqual(git(self.repo, "status", "--porcelain", "--untracked-files=no"), "")

    def test_unportable_change_aborts(self):
        self.write("widgets/widgets.pri", self.read("widgets/widgets.pri") + "DEFINES += X\n")
        self.commit("define")
        self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 1, out)
        self.assertIn("+DEFINES += X", out)
        self.assertFalse(self.merge_in_progress())

    def test_mirrored_file_change_is_manual(self):
        self.write("lispBM/lispbm.pri", "SOURCES += $$PWD/vl_node0.c $$PWD/vl_node1.c\n")
        self.commit("lispbm")
        self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 1, out)
        self.assertIn("lispBM/lispbm.pri changed upstream", out)

    def test_keep_leaves_the_merge_with_the_portable_edits(self):
        self.upstream_adds_b()
        self.write("main.cpp", "int main() { return 1; }\n")
        self.commit("upstream main")
        self.on_qt6_port()
        self.write("main.cpp", "int main() { return 2; }\n")
        self.commit("qt6 main")
        rc, out = run_main("-C", self.repo, "--keep")
        self.assertEqual(rc, 1, out)
        self.assertTrue(self.merge_in_progress())
        self.assertIn("b.cpp b.h", self.read("widgets/CMakeLists.txt"))
        self.assertEqual(git(self.repo, "ls-files", "widgets/widgets.pri"), "")
        self.assertEqual(git(self.repo, "diff", "--name-only", "--diff-filter=U"), "main.cpp")

    def test_dry_run(self):
        self.upstream_adds_b()
        head = self.on_qt6_port()
        rc, out = run_main("-C", self.repo, "--dry-run")
        self.assertEqual(rc, 0, out)
        self.assertIn("+ b.cpp b.h", out)
        self.assertFalse(self.merge_in_progress())
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertEqual(self.read("widgets/CMakeLists.txt"),
                         "target_sources(vesc_tool PRIVATE\n    a.cpp a.h\n)\n")

    def test_tracked_changes_are_an_error(self):
        self.upstream_adds_b()
        self.on_qt6_port()
        self.write("main.cpp", "changed\n")
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 2)
        self.assertIn("uncommitted changes", out)

    def test_ref_name_in_the_title_drops_origin(self):
        self.upstream_adds_b()
        git(self.repo, "update-ref", "refs/remotes/origin/master", "master")
        self.on_qt6_port()
        rc, out = run_main("-C", self.repo, "--ref", "origin/master")
        self.assertEqual(rc, 0, out)
        self.assertEqual(git(self.repo, "log", "-1", "--format=%s"),
                         "Merge branch 'master' into qt6-port")
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: 9 ERRORs, `AttributeError: module 'merge_master_qt6' has no attribute 'main'`.

- [ ] **Step 3: Write the driver**

Append to the end of `.github/scripts/merge_master_qt6.py`:

```python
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

def merge(repo: Repo, ref: str, dry_run: bool, keep: bool) -> int:
    branch = repo.out("rev-parse", "--abbrev-ref", "HEAD")
    if branch == "HEAD":
        raise GitError("HEAD is detached; check out the branch to merge into")
    if repo.out("status", "--porcelain", "--untracked-files=no"):
        raise GitError("there are uncommitted changes to tracked files")
    if repo.ok("rev-parse", "-q", "--verify", "MERGE_HEAD"):
        raise GitError("a merge is already in progress")
    ref_sha = repo.out("rev-parse", "--verify", f"{ref}^{{commit}}")
    head_sha = repo.out("rev-parse", "HEAD")
    report = Report(header=f"Merging {ref} ({ref_sha[:8]}) into {branch} ({head_sha[:8]})")
    if repo.ok("merge-base", "--is-ancestor", ref_sha, head_sha):
        report.header += ": nothing to merge"
        report.emit()
        return 0
    base = repo.out("merge-base", head_sha, ref_sha)
    changed = []
    for line in repo.out("diff", "--no-renames", "--name-status", base, ref_sha,
                         "--", "*.pro", "*.pri").splitlines():
        status, path = line.split("\t", 1)
        changed.append((status[0], path))

    p = repo.run("merge", "--no-ff", "--no-commit", ref_sha, check=False)
    if not repo.ok("rev-parse", "-q", "--verify", "MERGE_HEAD"):
        raise GitError(f"git merge failed: {p.stderr.strip() or p.stdout.strip()}")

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
            report.manual.append(f"{path} was {'deleted' if status == 'D' else 'added'} upstream")
        elif path not in ported_conflicts:
            report.manual.append(f"{path} changed upstream but did not conflict; "
                                 f"is it still on {branch}?")
        else:
            change = compare_qmake(path, repo.show(base, path), repo.show(ref_sha, path))
            if change.cmake not in cmakes:
                with open(os.path.join(repo.path, change.cmake), encoding="utf-8") as f:
                    text = f.read()
                cmakes[change.cmake] = (text, CMakeLists(text))
            notes = port_change(change, cmakes[change.cmake][1])
            report.ported[f"{path} -> {change.cmake}"] = notes
            report.manual += change.manual
            changes.append(change)

    def apply() -> None:
        for path, (old, cm) in cmakes.items():
            if cm.text() != old:
                with open(os.path.join(repo.path, path), "w", encoding="utf-8") as f:
                    f.write(cm.text())
                repo.run("add", "--", path)
        for change in changes:
            if not change.manual:
                repo.run("rm", "-q", "--", change.qmake)

    if report.manual:
        if keep and not dry_run:
            apply()
            report.footer.append("The merge is left in progress with the portable "
                                 "changes applied; resolve the rest and commit.")
        else:
            repo.run("merge", "--abort")
            report.footer += [
                "The merge was aborted. To finish it by hand in a qt6-port checkout:",
                "  git checkout qt6-port && git pull --ff-only",
                "  python3 ../vesc_tool-ci/.github/scripts/merge_master_qt6.py --keep",
                "  (resolve what is listed above, then git commit)"]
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
        g = repo.run("grep", "--cached", "-l", "-I", "-E", "^(<<<<<<<|>>>>>>>) ",
                     "--", *files, check=False)
        if g.stdout.strip():
            raise GitError(f"conflict markers in: {g.stdout.split()}")
    name = ref[len("origin/"):] if ref.startswith("origin/") else ref
    message = f"Merge branch '{name}' into {branch}\n"
    if report.ported:
        message += "\nPorted to CMake by merge_master_qt6.py:\n" + report.ported_text() + "\n"
    repo.run("commit", "-q", "-m", message)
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
        return merge(Repo(args.repo), args.ref, args.dry_run, args.keep)
    except GitError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    except Exception:  # exit code 2 for every unexpected failure, see the docstring
        traceback.print_exc()
        return 2


if __name__ == "__main__":
    sys.exit(main())
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: `Ran 41 tests`, `OK`.

- [ ] **Step 5: Check the command line**

Run: `python3 .github/scripts/merge_master_qt6.py --help`
Expected: usage with `-C`, `--ref`, `--dry-run`, `--keep`.

Run: `python3 .github/scripts/merge_master_qt6.py -C /Users/litao/Developer/vesc_tool --dry-run`
Expected (master is already merged into qt6-port by 0ded2e57): `Merging master (…) into qt6-port (…): nothing to merge`, exit 0, nothing changed.

- [ ] **Step 6: Commit**

```bash
git add .github/scripts/merge_master_qt6.py .github/scripts/tests/test_merge_master_qt6.py
git commit -m "merge_master_qt6: merge driver, report and command line"
```

---

### Task 7: Replays of real merges

**Files:**
- Modify: `.github/scripts/tests/test_merge_master_qt6.py` (append)

These are characterization tests on real history: they pass as soon as they are added, so Step 3 proves that they catch a regression.

- [ ] **Step 1: Add the replay tests**

Append to the end of `.github/scripts/tests/test_merge_master_qt6.py`:

```python
def _vt_repo():
    env = os.environ.get("VT_REPO")
    if env:
        return env
    p = subprocess.run(["git", "-C", HERE, "rev-parse", "--show-toplevel"],
                       capture_output=True, text=True)
    return p.stdout.strip() if p.returncode == 0 else None


class ReplayTest(unittest.TestCase):
    """Redo real merges of master into qt6-port and compare with them."""
    repo = _vt_repo()

    def replay(self, merge, expected_rc, mentions=()):
        if not self.repo or subprocess.run(
                ["git", "-C", self.repo, "cat-file", "-e", f"{merge}^{{commit}}"],
                capture_output=True).returncode:
            self.skipTest(f"{merge} is not in {self.repo}")
        tmp = tempfile.mkdtemp()
        wt, branch = os.path.join(tmp, "wt"), f"replay-{merge}-{os.getpid()}"
        git(self.repo, "worktree", "add", "-q", "-b", branch, wt, f"{merge}^1")
        try:
            rc, out = run_main("-C", wt, "--ref", git(self.repo, "rev-parse", f"{merge}^2"))
            self.assertEqual(rc, expected_rc, out)
            if rc == 0:
                self.assertEqual(git(wt, "diff", "--stat", merge, "HEAD"), "", out)
            for text in mentions:
                self.assertIn(text, out)
        finally:
            git(self.repo, "worktree", "remove", "--force", wt, check=False)
            git(self.repo, "branch", "-q", "-D", branch, check=False)
            shutil.rmtree(tmp, ignore_errors=True)

    def test_da8244d1_dbc_editor(self):
        self.replay("da8244d1", 0, ["+ dbcfile.cpp dbcfile.h", "+ dbceditor.cpp dbceditor.h dbceditor.ui"])

    def test_0ded2e57_help_panel(self):
        self.replay("0ded2e57", 0, ["+ helppanel.cpp helppanel.h", "+ knowledgebase.cpp knowledgebase.h"])

    def test_a00859a3_no_qmake_changes(self):
        self.replay("a00859a3", 0)

    def test_6ef048a6_code_conflicts(self):
        self.replay("6ef048a6", 1, ["mainwindow.ui", "preferences.cpp", "preferences.h",
                                    "mobile/CustomGaugeV2.qml"])

    def test_23764ac6_version_800(self):
        self.replay("23764ac6", 1, ["VT_VERSION 7.01 -> 8.00", "preferences.ui",
                                    "+DEFINES += SERIAL_FLASHER_INTERFACE_USB"])
```

- [ ] **Step 2: Run the tests**

Run: `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s .github/scripts/tests -v`
Expected: `Ran 46 tests`, `OK`, no skips (all five merges are in the shared repository). The replays take ~15 s.

- [ ] **Step 3: Prove the replays bite**

In `.github/scripts/merge_master_qt6.py`, method `CMakeLists.insert`, temporarily change the stem-run loop body `idx += 1` to `break`. Run the test command.
Expected: FAIL in `test_insert_one_per_line_after_the_anchors_run`, `test_root_additions_removals_and_version` and `test_da8244d1_dbc_editor`.
Revert the change (`git diff .github/scripts/merge_master_qt6.py` must be empty) and run the tests again: `OK`.

- [ ] **Step 4: Commit**

```bash
git add .github/scripts/tests/test_merge_master_qt6.py
git commit -m "merge_master_qt6: replay real merges of master into qt6-port"
```

---

### Task 8: Let upstream-sync call Build-qt6

**Files:**
- Modify: `.github/workflows/build-qt6.yml:1-27`

- [ ] **Step 1: Update the header comment**

Replace:

```yaml
# Compile check of the Qt6 (CMake) source on all six platforms: Linux,
# Windows (clang-cl preset), Android, macOS arm64 + x86_64 and iOS. Publishes
# nothing. Manual only (a full run takes ~40 minutes and Apple Silicon runners
# are often unavailable); it lives on the default branch because GitHub only
# dispatches workflows from there. Start it from the Actions tab or with
#   gh workflow run build-qt6.yml --ref ci -f vt_ver=qt6-port
```

with:

```yaml
# Compile check of the Qt6 (CMake) source on all six platforms: Linux,
# Windows (clang-cl preset), Android, macOS arm64 + x86_64 and iOS. Publishes
# nothing. Started by hand (a full run takes ~40 minutes and Apple Silicon
# runners are often unavailable) or called by upstream-sync.yaml to verify an
# automatic merge of master into qt6-port before qt6-port is moved to it. It
# lives on the default branch because GitHub only dispatches workflows from
# there. Start it from the Actions tab or with
#   gh workflow run build-qt6.yml --ref ci -f vt_ver=qt6-port
```

- [ ] **Step 2: Add the workflow_call trigger**

Replace:

```yaml
          - macos-26
          - native

# A new run
```

with:

```yaml
          - macos-26
          - native
  workflow_call:
    inputs:
      vt_ver:
        description: "VESC Tool branch, tag or full 40-character SHA to build"
        required: true
        type: string
      mac_runner:
        description: "macos-26-intel (default), macos-26 or native, as for workflow_dispatch"
        required: false
        default: "macos-26-intel"
        type: string

# A new run
```

(`choice` inputs are not allowed for `workflow_call`, hence `string`. The jobs already read `inputs.vt_ver` and `inputs.mac_runner`, which work for both triggers; the `concurrency` group `build-qt6-${{ inputs.vt_ver }}` gets the full SHA and cannot collide with the caller's `upstream-sync` group.)

- [ ] **Step 3: Lint**

Run: `actionlint -shellcheck= .github/workflows/build-qt6.yml`
Expected: no output, exit 0.

- [ ] **Step 4: Commit**

The workflow file name matches upstream's `.gitignore` rule `*build-*`, so it needs `-f`:

```bash
git add -f .github/workflows/build-qt6.yml
git commit -m "Build-qt6: callable from other workflows"
```

---

### Task 9: The sync → merge → build → publish chain

**Files:**
- Modify: `.github/workflows/upstream-sync.yaml` (whole file)

- [ ] **Step 1: Replace the workflow**

Replace the whole content of `.github/workflows/upstream-sync.yaml` with:

```yaml
name: 'Scheduled Jobs: Upstream Sync'

# Daily: sync master from vedderb, merge it into qt6-port with
# .github/scripts/merge_master_qt6.py, build the merge on all platforms with
# Build-qt6 and, when everything is green, fast-forward qt6-port to it and
# start CreateRelease. Whatever needs a person fails the run, and qt6-port is
# only changed by a fully green run. Design (qt6-port branch):
# docs/superpowers/specs/2026-12-07-auto-merge-master-qt6-design.md
on:
  schedule:
    - cron: 0 4 * * *

  workflow_dispatch:  # click the button on Github repo!
    inputs:
      vt_ver:
        description: "VESC Tool Version"
        required: true
        default: "master"
        type: string
      fw_ver:
        description: "Firmware Version"
        required: true
        default: "master"
        type: string
      release_notes:
        description: "Release Notes"
        required: false
        default: ""
        type: string
      prerelease:
        description: "Release as Prerelease"
        required: true
        default: true
        type: boolean
      target:
        description: "Branch to merge master into; anything but qt6-port is a rehearsal and never releases"
        required: true
        default: "qt6-port"
        type: string
env:
  # Version: master or 3.01/6.00/6.02/X.XX
  DEFAULT_VT_VER: ${{ github.event.inputs.vt_ver || 'master' }}
  DEFAULT_FW_VER: ${{ github.event.inputs.fw_ver || 'master' }}
  DEFAULT_PRERELEASE: ${{ github.event.inputs.prerelease || 'true' }}
  DEFAULT_RELEASE_NOTES: ${{ github.event.inputs.release_notes || '' }}
  TARGET: ${{ github.event.inputs.target || 'qt6-port' }}
  # The merge is built from here before the target branch is moved to it.
  STAGING: auto/${{ github.event.inputs.target || 'qt6-port' }}-merge

# A manual run waits for a running one instead of racing it.
concurrency:
  group: upstream-sync
  cancel-in-progress: false

permissions:
  contents: write

jobs:
  sync_latest_from_upstream:
    runs-on: ubuntu-latest
    name: Sync latest commits from upstream repo
    outputs:
      vt_ref: ${{ steps.ref.outputs.vt_ref }}
    steps:
      - name: Version2Ref
        id: ref
        run: |
          if [[ "${{ env.DEFAULT_VT_VER }}" =~ ^([0-9]+)\.([0-9]+)$ ]]; then
            VT_REF="release_${BASH_REMATCH[1]}_${BASH_REMATCH[2]}"
          elif [[ "${{ env.DEFAULT_VT_VER }}" == "master" ]]; then
            VT_REF=master
          else
            VT_REF="${{ env.DEFAULT_VT_VER }}"
          fi
          echo "VT_REF=$VT_REF" >> "$GITHUB_ENV"
          echo "vt_ref=$VT_REF" >> "$GITHUB_OUTPUT"
        shell: bash
      - name: Clone Repository
        uses: actions/checkout@v4
        with:
          ref: ${{ env.VT_REF }}
      - name: Sync upstream changes
        id: sync
        uses: aormsby/Fork-Sync-With-Upstream-action@v3.4.1
        with:
          target_sync_branch: ${{ env.VT_REF }}
          # REQUIRED 'target_repo_token' exactly like this!
          target_repo_token: ${{ secrets.GITHUB_TOKEN }}
          upstream_sync_branch: ${{ env.VT_REF }}
          upstream_sync_repo: vedderb/vesc_tool
          # upstream_repo_access_token: ${{ secrets.UPSTREAM_REPO_SECRET }}
          upstream_repo_access_token: ${{ secrets.GITHUB_TOKEN }}

          # Set test_mode true to run tests instead of the true action!!
          test_mode: false

      - name: New commits found
        if: steps.sync.outputs.has_new_commits == 'true'
        run: echo "New commits were found to sync."

      - name: No new commits
        if: steps.sync.outputs.has_new_commits == 'false'
        run: echo "There were no new commits."

      - name: Show value of 'has_new_commits'
        run: echo ${{ steps.sync.outputs.has_new_commits }}

      # master releases are started by the publish job, after the merge into
      # qt6-port is built; other branches keep releasing on new commits.
      - name: Invoke workflow
        if: steps.sync.outputs.has_new_commits == 'true' && env.VT_REF != 'master'
        uses: benc-uk/workflow-dispatch@v1
        with:
          workflow: CreateRelease
          token: ${{ secrets.VT_CR_TOKEN }}
          inputs: '{ "vt_ver": "${{ env.DEFAULT_VT_VER }}", "fw_ver": "${{ env.DEFAULT_FW_VER  }}", "prerelease": "${{ env.DEFAULT_PRERELEASE }}", "release_notes": ${{ toJSON(env.DEFAULT_RELEASE_NOTES) }} }'

  merge:
    name: Merge master into the target branch
    needs: sync_latest_from_upstream
    if: needs.sync_latest_from_upstream.outputs.vt_ref == 'master'
    runs-on: ubuntu-latest
    outputs:
      sha: ${{ steps.merge.outputs.sha }}
    steps:
      - name: Check out the merge script
        uses: actions/checkout@v4
        with:
          path: ci
      - name: Check out ${{ env.TARGET }}
        uses: actions/checkout@v4
        with:
          ref: ${{ env.TARGET }}
          path: src
          fetch-depth: 0
      - name: Configure git
        run: |
          git config --global user.name 'github-actions[bot]'
          git config --global user.email '41898282+github-actions[bot]@users.noreply.github.com'
      - name: Test the merge script
        env:
          VT_REPO: ${{ github.workspace }}/src
        run: python3 -m unittest discover -s ci/.github/scripts/tests -v
      - name: Merge
        id: merge
        working-directory: src
        run: |
          set -euo pipefail
          git fetch -q origin master
          MASTER=$(git rev-parse origin/master)
          HEAD_SHA=$(git rev-parse HEAD)
          if git merge-base --is-ancestor "$MASTER" "$HEAD_SHA"; then
            echo "master ($MASTER) is already in $TARGET, nothing to do." | tee -a "$GITHUB_STEP_SUMMARY"
            echo "sha=" >> "$GITHUB_OUTPUT"
            exit 0
          fi
          if git fetch -q origin "+refs/heads/$STAGING:refs/remotes/origin/$STAGING" 2>/dev/null; then
            PARENTS=$(git rev-list --parents -n 1 "origin/$STAGING" | cut -d' ' -f2-)
            if [ "$PARENTS" = "$HEAD_SHA $MASTER" ]; then
              echo "This merge ($TARGET $HEAD_SHA + master $MASTER) was tried before and not published, see the earlier failed run. Delete the branch $STAGING to try it again." | tee -a "$GITHUB_STEP_SUMMARY"
              exit 1
            fi
          fi
          python3 ../ci/.github/scripts/merge_master_qt6.py --ref origin/master
          if ! git push -f origin "HEAD:refs/heads/$STAGING"; then
            echo "Pushing $STAGING failed. If the error mentions the workflows permission, the merge changes .github/workflows/, which GITHUB_TOKEN may not push: merge by hand." | tee -a "$GITHUB_STEP_SUMMARY"
            exit 1
          fi
          echo "sha=$(git rev-parse HEAD)" >> "$GITHUB_OUTPUT"

  build:
    name: Build-qt6
    needs: merge
    if: needs.merge.outputs.sha != ''
    uses: ./.github/workflows/build-qt6.yml
    with:
      vt_ver: ${{ needs.merge.outputs.sha }}

  publish:
    name: Fast-forward the target branch and release
    needs: [merge, build]
    if: needs.merge.outputs.sha != ''
    runs-on: ubuntu-latest
    env:
      SHA: ${{ needs.merge.outputs.sha }}
      GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
    steps:
      - name: Fast-forward ${{ env.TARGET }}
        run: |
          set -euo pipefail
          # force=false: GitHub refuses anything but a fast-forward.
          if ! gh api -X PATCH "repos/$GITHUB_REPOSITORY/git/refs/heads/$TARGET" \
                -f sha="$SHA" -F force=false > /dev/null; then
            echo "Could not fast-forward $TARGET to $SHA. Either $TARGET moved during the build (the next run merges again) or the merge changes .github/workflows/, which GITHUB_TOKEN may not push." | tee -a "$GITHUB_STEP_SUMMARY"
            exit 1
          fi
          echo "$TARGET fast-forwarded to $SHA." | tee -a "$GITHUB_STEP_SUMMARY"
          gh api -X DELETE "repos/$GITHUB_REPOSITORY/git/refs/heads/$STAGING" || true
      - name: Start CreateRelease
        id: release
        if: env.TARGET == 'qt6-port'
        uses: benc-uk/workflow-dispatch@v1
        with:
          workflow: CreateRelease
          token: ${{ secrets.VT_CR_TOKEN }}
          inputs: '{ "vt_ver": "${{ env.DEFAULT_VT_VER }}", "fw_ver": "${{ env.DEFAULT_FW_VER  }}", "prerelease": "${{ env.DEFAULT_PRERELEASE }}", "release_notes": ${{ toJSON(env.DEFAULT_RELEASE_NOTES) }} }'
      - name: CreateRelease did not start
        if: failure() && steps.release.outcome == 'failure'
        run: |
          echo "$TARGET was fast-forwarded, but CreateRelease did not start. Start it by hand: gh workflow run createRelease.yml --repo $GITHUB_REPOSITORY --ref ci" | tee -a "$GITHUB_STEP_SUMMARY"
```

What changed against the old file: the header comment; the `target` input and the `TARGET`/`STAGING` env; `concurrency` and `permissions`; the sync job's `Version2Ref` step also writes the `vt_ref` job output; its CreateRelease dispatch now only runs for `VT_REF != master`; the new `merge`, `build` and `publish` jobs.

- [ ] **Step 2: Lint**

Run: `actionlint .github/workflows/upstream-sync.yaml .github/workflows/build-qt6.yml 2>&1 | grep upstream-sync`
Expected: no output (build-qt6.yml has pre-existing shellcheck `SC2086:info` notes; upstream-sync.yaml has none).

Run: `actionlint -shellcheck= .github/workflows/upstream-sync.yaml`
Expected: no output, exit 0 (this also checks the `build` job's inputs against `build-qt6.yml`'s `workflow_call`).

- [ ] **Step 3: Commit**

```bash
git add .github/workflows/upstream-sync.yaml
git commit -m "Upstream Sync: merge master into qt6-port, build it, then release"
```

---

### Task 10: Publish and rehearse end to end

**Files:** none (pushes and a GitHub Actions run)

- [ ] **Step 1: Ask the user before pushing**

Pushing is outward-facing. Ask the user to confirm pushing `qt6-port` (the merge 0ded2e57 plus the spec and this plan) and `ci` (Tasks 2–9). Do not continue without a yes.

- [ ] **Step 2: Push qt6-port first**

So the daily run finds master already merged, and the CI replay of 0ded2e57 is not skipped:

Run: `git -C /Users/litao/Developer/vesc_tool push origin qt6-port`
Expected: `a00859a3..<head>  qt6-port -> qt6-port`.

- [ ] **Step 3: Push ci**

Run: `git -C /Users/litao/Developer/vesc_tool-ci push origin ci`

- [ ] **Step 4: Create the rehearsal branch at the commit before 0ded2e57**

Run: `git -C /Users/litao/Developer/vesc_tool push origin a00859a3e8ecafd7d4f93f1f51f4d95cca9d1a71:refs/heads/e2e/qt6-port`

- [ ] **Step 5: Start the rehearsal**

Run: `gh workflow run upstream-sync.yaml --repo darwinbeing/vesc_tool --ref ci -f target=e2e/qt6-port`
Then: `gh run list --repo darwinbeing/vesc_tool --workflow upstream-sync.yaml --limit 1` to get the run id, and `gh run watch <id> --repo darwinbeing/vesc_tool`.

Expected:
- sync: green (it syncs master as every day; nothing is released for master there).
- merge: the test step runs 46 tests, OK, no skips. The merge step's summary shows `widgets/widgets.pri -> widgets/CMakeLists.txt` with `+ helppanel.cpp helppanel.h` and `+ knowledgebase.cpp knowledgebase.h` (if `origin/master` has moved past e2b4dc39, newer upstream changes appear too), and pushes `auto/e2e/qt6-port-merge`.
- build: all Build-qt6 jobs green (~40 min).
- publish: `e2e/qt6-port fast-forwarded to <sha>`; `Start CreateRelease` is skipped.

If a job fails, read its log and job summary; fix the cause on `ci`, push, delete `auto/e2e/qt6-port-merge` (`git push origin --delete auto/e2e/qt6-port-merge`), reset `e2e/qt6-port` to a00859a3 (`git push -f origin a00859a3e8ecafd7d4f93f1f51f4d95cca9d1a71:refs/heads/e2e/qt6-port`) and dispatch again.

- [ ] **Step 6: Verify the result**

Run: `git -C /Users/litao/Developer/vesc_tool fetch origin e2e/qt6-port && git -C /Users/litao/Developer/vesc_tool diff --stat 0ded2e57 origin/e2e/qt6-port`
Expected: no output when `origin/master` was still e2b4dc39 (same tree as the hand merge); otherwise only the newer upstream changes.

Run: `git -C /Users/litao/Developer/vesc_tool ls-remote origin 'refs/heads/auto/*'`
Expected: no output (publish deleted the staging branch).

- [ ] **Step 7: Clean up**

Run: `git -C /Users/litao/Developer/vesc_tool push origin --delete e2e/qt6-port`

---

### Task 11: First real daily run and notes

**Files:**
- Modify: `/Users/litao/.claude/projects/-Users-litao-Developer-vesc-tool/memory/release-pipeline.md`
- Modify: `/Users/litao/.claude/projects/-Users-litao-Developer-vesc-tool/memory/qt6-port.md`

- [ ] **Step 1: Check the next scheduled run (04:00 UTC)**

Run: `gh run list --repo darwinbeing/vesc_tool --workflow upstream-sync.yaml --limit 3`
Expected: the scheduled run is green. If upstream had no new commits since e2b4dc39, its merge summary says `master (…) is already in qt6-port, nothing to do` and build/publish are skipped; otherwise it merged, built and released (or failed with a report that says why).

- [ ] **Step 2: Record the new pipeline in memory**

In `release-pipeline.md`, add: the daily Upstream Sync now merges master into qt6-port via `.github/scripts/merge_master_qt6.py` (ci), builds the merge with Build-qt6 (`workflow_call`) from `auto/qt6-port-merge`, fast-forwards qt6-port and only then dispatches CreateRelease; failures just fail the run (job summary has the report); `merge_master_qt6.py --keep` is the local tool for manual merges. In `qt6-port.md`, add that master merges are automated and that `--keep` applies the portable part of a manual merge.

---

## Execution notes (2026-12-07)

Executed with subagent-driven development: one implementer per task, then a spec-compliance review and a code-quality review per task, with fix rounds until both approved. The code-quality reviews checked the code against all 290 consecutive revision pairs of upstream's ported qmake files and against the 13 real CMake files on qt6-port. **The committed code supersedes the code blocks above**; the design document was updated to match. Review-driven changes:

- **Reader (Task 2):** each scope opening is recorded as a statement, so a changed condition of an empty block before `else` is no longer invisible.
- **Comparison (Task 3):** file lists are compared as sets of plain paths. Upstream's real duplicate cleanup in `pages.pri` (aef875f5) was being reported as removing the files. In a `.pri` a value must start with `$$PWD/`; values with variables, quotes or wildcards are manual; version values must be plain; `listed_paths()` added.
- **CMake editor (Task 4):** `qmarkdowntextedit/CMakeLists.txt` starts with a UTF-8 BOM that hid its source list, so the BOM is now kept and ignored. Trailing `# comments` are preserved. Only `vesc_tool` target lists are edited. A file is removed from every top-level list. `_sub_token()` raises instead of silently reporting success.
- **port_change (Task 5):** a removal is kept while a sibling `.pri` of the same CMake file still lists the path (`still_listed`). A removed path that the CMake code still mentions elsewhere is manual (`_mentioned`, including `${VAR}/path`).
- **Driver (Task 6):** the report names the incoming commit range. Unexpected errors abort the merge (unless `--keep`). Paths are resolved from the repository root. The commit uses `--cleanup=verbatim`. The conflict-marker grep uses literal pathspecs and checks its exit code. `diff -z` is used. Under `--keep` a conflicted CMake file is left to git. Both manual-work footers tell you to release a hand-finished merge yourself.
- **Workflows (Tasks 8–9):** the `build` job runs with `permissions: contents: read`, and the failure hints are clearer (re-run failed jobs; branch protection).
- **Final review of the whole implementation:**
  - `build-qt6.yml` and `android-qt6.yml` checked the APK for a fixed `versionCode='222'`, so the first upstream Android version bump the script ports would have failed every gating build and the release. Both now read `VT_ANDROID_VERSION_ARM64` from the checked-out `CMakeLists.txt`.
  - The merge job checks "anything to merge?" before running the tests.
  - A `build_failed` job explains a failed build in that run's summary.
  - The hand-merge recipe fetches first and uses the run's branch and ref.
  - CMake files keep their line endings.

ci commits, `2038418c..1c7be3d9`:
3c2e258a, 545c87a7 (Task 2); ae86e935, 80ad6db0 (Task 3); 78c82bf6, 4cde50fa (Task 4); b4a69998 (Task 5); 3186116b, f606ce10 (Task 6); 05f26ee5 (Task 7); 970acc1c (review hardening); 2fc192e2 (Task 8); c76ab86e, cece02bd (Task 9); a08c85f5, 1c7be3d9 (final review). The suite has 73 tests.

Known limitations, accepted: CMake bracket comments and bracket arguments are read as code; qmake braces inside quotes or function arguments are treated as scopes (only the safe direction is realistic); switching a file list between `=` and `+=` is not detected; under `--keep` a conflicted CMake file's portable edits are reported but not applied; `project(vesc_tool VERSION …)` on qt6-port is not updated by a VT_VERSION bump (nothing reads it today).
