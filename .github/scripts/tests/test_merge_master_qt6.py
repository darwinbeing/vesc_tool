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

    def test_byte_order_mark_is_kept_and_ignored(self):
        # qmarkdowntextedit/CMakeLists.txt on qt6-port starts with one
        cm = m.CMakeLists("\ufeff" + ONE_LINE)
        self.assertEqual([b.kind for b in cm.blocks()], ["sources"])
        self.assertTrue(cm.remove("lzokay.hpp", "sources"))
        self.assertEqual(cm.text(), "\ufefftarget_sources(vesc_tool PRIVATE lzokay.cpp)\n")

    def test_trailing_comments_stay_comments(self):
        cm = m.CMakeLists(GROUPED.replace("    c.cpp c.h\n", "    c.cpp c.h  # legacy\n"))
        cm.insert(["c.ui"], "sources", "c.h", same_group=True)
        self.assertEqual(cm.lines[2], "    c.cpp c.h c.ui  # legacy")
        cm.remove("c.cpp", "sources")
        self.assertEqual(cm.lines[2], "    c.h c.ui  # legacy")
        cm = m.CMakeLists("vt_add_qrc(qml.qrc)  # see vt_add_qrc()\n")
        cm.insert(["y.qrc"], "qrc")
        self.assertEqual(cm.lines[0], "vt_add_qrc(qml.qrc y.qrc)  # see vt_add_qrc()")

    def test_list_closed_on_the_last_files_line(self):
        cm = m.CMakeLists("target_sources(vesc_tool PRIVATE\n    a.cpp\n    b.cpp)\n")
        self.assertEqual(cm.blocks(), [m.Block("sources", 0, 2, True)])
        cm.insert(["c.cpp"], "sources")
        self.assertEqual(cm.lines[2], "    b.cpp c.cpp)")
        cm.remove("b.cpp", "sources")
        self.assertEqual(cm.lines[2], "    c.cpp)")

    def test_lists_of_other_targets_are_ignored(self):
        cm = m.CMakeLists("target_sources(other PRIVATE x.cpp)\n" + GROUPED)
        self.assertEqual([b.start for b in cm.blocks()], [1])
        cm.insert(["z.cpp"], "sources")
        self.assertEqual(cm.lines[0], "target_sources(other PRIVATE x.cpp)")
        self.assertEqual(cm.lines[4:6], ["    z.cpp", ")"])

    def test_remove_takes_the_file_out_of_every_top_level_list(self):
        cm = m.CMakeLists(ONE_LINE + ONE_LINE)
        self.assertTrue(cm.remove("lzokay.cpp", "sources"))
        self.assertEqual(cm.text(), "target_sources(vesc_tool PRIVATE lzokay.hpp)\n" * 2)

    def test_lists_inside_if_are_not_edited(self):
        cm = m.CMakeLists(ROOT)
        self.assertIsNone(cm.find("win.cpp", "sources"))
        self.assertIsNotNone(cm.find("win.cpp", "sources", top=False))
        self.assertFalse(cm.remove("win.cpp", "sources"))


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

    def test_removing_a_file_mentioned_elsewhere_is_manual(self):
        change = m.compare_qmake("vesc_tool.pro", "SOURCES += x.cpp\n", "")
        m.port_change(change, m.CMakeLists("target_sources(other PRIVATE x.cpp)\n" + ROOT))
        self.assertIn("mentions it outside the lists", change.manual[0])

    def test_removing_a_file_mentioned_after_a_directory_variable_is_manual(self):
        change = m.compare_qmake("vesc_tool.pro", "SOURCES += x.cpp\n", "")
        m.port_change(change, m.CMakeLists(
            "set_source_files_properties(${CMAKE_CURRENT_SOURCE_DIR}/x.cpp PROPERTIES A B)\n"
            + ROOT))
        self.assertIn("mentions it outside the lists", change.manual[0])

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

    def test_removal_kept_while_another_file_lists_it(self):
        # x.h moves from qmarkdowntextedit-sources.pri to -headers.pri, which
        # share one CMake file
        change = m.compare_qmake("qmarkdowntextedit/qmarkdowntextedit-sources.pri",
                                 "SOURCES += $$PWD/a.cpp\nHEADERS += $$PWD/x.h\n",
                                 "SOURCES += $$PWD/a.cpp\n")
        text = "target_sources(vesc_tool PRIVATE\n    a.cpp\n    x.h\n)\n"
        cm = m.CMakeLists(text)
        notes = m.port_change(change, cm, still_listed={"x.h"})
        self.assertEqual(cm.text(), text)
        self.assertEqual(notes, ["- x.h (kept: another file for "
                                 "qmarkdowntextedit/CMakeLists.txt lists it)"])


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

    def test_bytecode_compiler_pri_is_mirrored(self):
        # vesc_tool.pro includes lispBM/lbmc.pri outside its lispbm block;
        # CMakeLists.txt copies its file list by hand, like lispbm.pri.
        self.write("lispBM/lbmc.pri", "SOURCES += $$LBMC/lbmc.c\n")
        self.commit("lbmc")
        self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 1, out)
        self.assertIn("lispBM/lbmc.pri changed upstream; CMakeLists.txt mirrors it", out)
        self.assertNotIn("not in the file table", out)

    def test_file_moved_between_pri_files_of_one_cmake_file_stays(self):
        q = "qmarkdowntextedit/qmarkdowntextedit-"
        self.write(q + "headers.pri", "HEADERS += $$PWD/a.h\n")
        self.write(q + "sources.pri", "SOURCES += $$PWD/a.cpp\nHEADERS += $$PWD/x.h\n")
        self.commit("qmarkdowntextedit")
        self.on_qt6_port()
        git(self.repo, "merge", "-q", "--no-ff", "-m", "sync", "master")
        git(self.repo, "rm", "-q", q + "headers.pri", q + "sources.pri")
        self.write("qmarkdowntextedit/CMakeLists.txt",
                   "target_sources(vesc_tool PRIVATE\n    a.cpp\n    a.h\n    x.h\n)\n")
        self.commit("CMake for qmarkdowntextedit")
        git(self.repo, "checkout", "-q", "master")
        self.write(q + "headers.pri", "HEADERS += $$PWD/a.h $$PWD/x.h\n")
        self.write(q + "sources.pri", "SOURCES += $$PWD/a.cpp\n")
        self.commit("move x.h")
        self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 0, out)
        self.assertIn("    x.h\n", self.read("qmarkdowntextedit/CMakeLists.txt"))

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

    def test_ignored_files_are_skipped_and_unknown_ones_are_manual(self):
        self.write("application/template/application.pro", "SOURCES += x.cpp\n")
        self.write("foo/foo.pri", "SOURCES += $$PWD/foo.cpp\n")
        self.commit("template and foo")
        self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 1, out)
        self.assertIn("foo/foo.pri: a .pro/.pri file that is not in the file table "
                      "was added upstream", out)
        self.assertNotIn("application.pro", out)

    def test_ported_file_deleted_upstream_is_manual(self):
        git(self.repo, "rm", "-q", "widgets/widgets.pri")
        self.commit("drop widgets.pri")
        self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 1, out)
        self.assertIn("widgets/widgets.pri was deleted upstream", out)
        self.assertFalse(self.merge_in_progress())

    def test_dry_run_with_manual_work(self):
        self.write("widgets/widgets.pri", self.read("widgets/widgets.pri") + "DEFINES += X\n")
        self.commit("define")
        head = self.on_qt6_port()
        rc, out = run_main("-C", self.repo, "--dry-run")
        self.assertEqual(rc, 1, out)
        self.assertFalse(self.merge_in_progress())
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)

    def test_report_names_the_incoming_commits_and_the_local_steps(self):
        from unittest import mock
        self.write("widgets/widgets.pri", self.read("widgets/widgets.pri") + "DEFINES += X\n")
        self.commit("define")
        self.on_qt6_port()
        fd, summary = tempfile.mkstemp()
        os.close(fd)
        self.addCleanup(os.remove, summary)
        with mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": summary}):
            rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 1, out)
        base = git(self.repo, "merge-base", "master", "qt6-port")[:8]
        tip = git(self.repo, "rev-parse", "master")[:8]
        self.assertIn(f"Incoming commits: {base}..{tip} (1)", out)
        self.assertIn("git fetch origin && git checkout qt6-port", out)
        self.assertIn("merge_master_qt6.py --keep --ref master", out)
        self.assertIn("gh workflow run createRelease.yml", out)
        with open(summary) as f:
            self.assertIn(f"Incoming commits: {base}..{tip} (1)", f.read())

    def test_unexpected_error_aborts_the_merge(self):
        from unittest import mock
        self.upstream_adds_b()
        head = self.on_qt6_port()
        with mock.patch.object(m, "port_change", side_effect=RuntimeError("boom")):
            rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 2, out)
        self.assertIn("RuntimeError: boom", out)
        self.assertFalse(self.merge_in_progress())
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)
        self.assertEqual(git(self.repo, "status", "--porcelain", "--untracked-files=no"), "")

    def test_runs_from_a_subdirectory(self):
        self.upstream_adds_b()
        self.on_qt6_port()
        rc, out = run_main("-C", os.path.join(self.repo, "widgets"))
        self.assertEqual(rc, 0, out)
        self.assertIn("    b.cpp b.h\n", self.read("widgets/CMakeLists.txt"))

    def test_commit_message_is_kept_verbatim(self):
        self.upstream_adds_b()
        self.on_qt6_port()
        git(self.repo, "config", "commit.cleanup", "strip")
        git(self.repo, "config", "core.commentChar", " ")
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 0, out)
        self.assertIn("    + b.cpp b.h", git(self.repo, "log", "-1", "--format=%B"))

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


class KeptPriMergeTest(unittest.TestCase):
    """As MergeTest, but qt6-port keeps upstream's widgets/widgets.pri next to
    its widgets/CMakeLists.txt, as it does since 2026-12-12: the .pri merges
    as it is and its file list is still ported."""

    write = MergeTest.write
    read = MergeTest.read
    commit = MergeTest.commit
    upstream_adds_b = MergeTest.upstream_adds_b
    on_qt6_port = MergeTest.on_qt6_port
    merge_in_progress = MergeTest.merge_in_progress

    def setUp(self):
        self.repo = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.repo)
        git(self.repo, "init", "-q", "-b", "master")
        self.write("widgets/widgets.pri", "SOURCES += \\\n    $$PWD/a.cpp\nHEADERS += \\\n    $$PWD/a.h\n")
        self.write("main.cpp", "int main() {}\n")
        self.commit("base")
        git(self.repo, "checkout", "-q", "-b", "qt6-port")
        self.write("widgets/CMakeLists.txt", "target_sources(vesc_tool PRIVATE\n    a.cpp a.h\n)\n")
        self.commit("CMake")
        git(self.repo, "checkout", "-q", "master")

    def test_ports_an_added_file_and_keeps_the_pri(self):
        self.upstream_adds_b()
        head = self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 0, out)
        self.assertEqual(self.read("widgets/CMakeLists.txt"),
                         "target_sources(vesc_tool PRIVATE\n    a.cpp a.h\n    b.cpp b.h\n)\n")
        self.assertEqual(git(self.repo, "diff", "master", "HEAD", "--", "widgets/widgets.pri"), "")
        self.assertEqual(git(self.repo, "rev-parse", "HEAD^1"), head)
        self.assertIn("widgets/widgets.pri -> widgets/CMakeLists.txt\n    + b.cpp b.h",
                      git(self.repo, "log", "-1", "--format=%B"))
        self.assertEqual(git(self.repo, "status", "--porcelain", "--untracked-files=no"), "")

    def test_ports_the_modules_of_upstreams_merge_800(self):
        # Added on 2026-12-28; each has a CMakeLists.txt next to its .pri.
        modules = ("zstd", "dashsim", "lisptools", "llm", "lispassistant")
        for d_ in modules:
            self.write(f"{d_}/{d_}.pri", "SOURCES += $$PWD/a.cpp\n")
        self.commit("modules")
        self.on_qt6_port()
        git(self.repo, "merge", "-q", "--no-ff", "-m", "sync", "master")
        for d_ in modules:
            self.write(f"{d_}/CMakeLists.txt", "target_sources(vesc_tool PRIVATE\n    a.cpp\n)\n")
        self.commit("CMake for the modules")
        git(self.repo, "checkout", "-q", "master")
        for d_ in modules:
            self.write(f"{d_}/{d_}.pri", "SOURCES += $$PWD/a.cpp $$PWD/b.cpp\n")
        self.commit("add b.cpp to each")
        self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 0, out)
        for d_ in modules:
            self.assertIn("    b.cpp\n", self.read(f"{d_}/CMakeLists.txt"))

    def test_unportable_change_aborts(self):
        self.write("widgets/widgets.pri", self.read("widgets/widgets.pri") + "DEFINES += X\n")
        self.commit("define")
        head = self.on_qt6_port()
        rc, out = run_main("-C", self.repo)
        self.assertEqual(rc, 1, out)
        self.assertIn("+DEFINES += X", out)
        self.assertFalse(self.merge_in_progress())
        self.assertEqual(git(self.repo, "rev-parse", "HEAD"), head)

    def test_keep_leaves_the_pri_merged(self):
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
        self.assertIn("$$PWD/b.cpp", self.read("widgets/widgets.pri"))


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

    def test_ea497cdf_bytecode_compiler(self):
        self.replay("ea497cdf", 1, ["lispBM/lbmc.pri changed upstream; CMakeLists.txt mirrors it",
                                    "+include(lispBM/lbmc.pri)",
                                    "+ lispbytecode.cpp lispbytecode.h",
                                    "- pageswdprog.cpp pageswdprog.h pageswdprog.ui"])

    def test_23764ac6_version_800(self):
        self.replay("23764ac6", 1, ["VT_VERSION 7.01 -> 8.00", "preferences.ui",
                                    "+DEFINES += SERIAL_FLASHER_INTERFACE_USB"])

    def test_874c7813_merge_800(self):
        self.replay("874c7813", 1, ["preferences.cpp", "preferences.h", "preferences.ui",
                                    "lispBM/lispbm.pri changed upstream; CMakeLists.txt mirrors it",
                                    "llm/llm.pri was added upstream",
                                    "+include(zstd/zstd.pri)",
                                    "+ docarchive.cpp docarchive.h"])