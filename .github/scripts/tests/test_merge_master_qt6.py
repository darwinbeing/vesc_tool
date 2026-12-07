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
        self.assertEqual([(s.scope, s.text) for s in stmts], [
            ((), "ios {"),
            (("ios",), "QT += location"),
            ((), "else {"),
            (("else",), "QT += printsupport"),
            (("win32", "!mingw"), "LIBS += -lole32"),
            ((), "A = 1"),
        ])

    def test_condition_of_an_empty_block_is_recorded(self):
        a = m.read_qmake("ios {\n} else {\n    QT += printsupport\n}\n")
        b = m.read_qmake("android {\n    # QT += x\n} else {\n    QT += printsupport\n}\n")
        self.assertNotEqual(a, b)

    def test_forms_from_upstream_vesc_tool_pro(self):
        stmts = m.read_qmake(d("""
            !win32-msvc*: { !android: {
                QMAKE_CXXFLAGS += -Wno-deprecated-copy
            }}
            contains(DEFINES, HAS_BLUETOOTH) {
                QT += bluetooth
            }else: {
                QT += network
            }
            ios { A = 1 }
            """))
        self.assertEqual([(s.scope, s.text) for s in stmts if s.var], [
            (("!win32-msvc*", "!android"), "QMAKE_CXXFLAGS += -Wno-deprecated-copy"),
            (("contains(DEFINES, HAS_BLUETOOTH)",), "QT += bluetooth"),
            (("else",), "QT += network"),
            (("ios",), "A = 1"),
        ])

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
        c = m.compare_qmake(self.PRI, "SOURCES += $$PWD/a.h\n", "HEADERS += $$PWD/a.h\n")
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
        self.assertIn("is not a plain path", c.manual[0])

    def test_quoted_path_is_manual(self):
        c = m.compare_qmake(self.PRI, "SOURCES += a.cpp\n", 'SOURCES += a.cpp "my file.cpp"\n')
        self.assertEqual(c.added, [])
        self.assertEqual(len(c.manual), 2)  # '"my' and 'file.cpp"'
        self.assertIn("is not a plain path", c.manual[0])

    def test_removing_a_duplicate_is_no_change(self):
        # pages.pri, aef875f5: a duplicate pageappimu.* block was dropped
        c = m.compare_qmake(self.PRI, "SOURCES += $$PWD/a.cpp $$PWD/a.cpp\n",
                            "SOURCES += $$PWD/a.cpp\n")
        self.assertEqual((c.added, c.removed, c.manual), ([], [], []))

    def test_respelling_pwd_is_no_change(self):
        c = m.compare_qmake(self.PRI, "SOURCES += $$PWD/a.cpp\n", "SOURCES += $${PWD}/a.cpp\n")
        self.assertEqual((c.added, c.removed, c.manual), ([], [], []))

    def test_resources_are_kept_apart_from_sources(self):
        c = m.compare_qmake(self.PRI, "SOURCES += $$PWD/x.qrc\n", "RESOURCES += $$PWD/x.qrc\n")
        self.assertEqual((c.added, c.removed), ([("RESOURCES", "x.qrc")], [("SOURCES", "x.qrc")]))

    def test_unreadable_file_is_manual(self):
        c = m.compare_qmake(self.PRI, "", "ios {\n")
        self.assertIn("cannot read it", c.manual[0])

    def test_pri_paths_need_pwd(self):
        # qmake resolves other relative paths in a .pri from the .pro file
        c = m.compare_qmake(self.PRI, "", "SOURCES += foo.cpp\n")
        self.assertEqual(c.added, [])
        self.assertIn("is not a plain path", c.manual[0])
        c = m.compare_qmake("vesc_tool.pro", "", "SOURCES += foo.cpp\n")
        self.assertEqual((c.added, c.manual), ([("SOURCES", "foo.cpp")], []))

    def test_wildcard_is_manual(self):
        c = m.compare_qmake(self.PRI, "", "SOURCES += $$PWD/*.cpp\n")
        self.assertEqual(c.added, [])
        self.assertIn("is not a plain path", c.manual[0])

    def test_version_value_must_be_plain(self):
        c = m.compare_qmake("vesc_tool.pro", "VT_VERSION = 8.00\n", "VT_VERSION = 8.01 beta\n")
        self.assertEqual(c.versions, [])
        self.assertIn("is not a plain value", c.manual[0])

    def test_listed_paths(self):
        text = "SOURCES += $$PWD/a.cpp\nios {\n    SOURCES += $$PWD/b.cpp\n}\nRESOURCES += $$PWD/r.qrc\n"
        self.assertEqual(m.listed_paths(self.PRI, text), {"a.cpp", "r.qrc"})
        self.assertEqual(m.listed_paths(self.PRI, "ios {\n"), set())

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
