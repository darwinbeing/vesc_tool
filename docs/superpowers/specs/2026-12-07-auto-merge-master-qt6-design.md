# Automatic master → qt6-port Merge Design

**Date:** 2026-12-07
**Status:** Approved design

## Goal

Merge the fork's `master` (synced daily from vedderb) into `qt6-port`
automatically, port upstream's `.pro`/`.pri` changes to CMake when that can be
done mechanically, verify the result on all platforms, and only then advance
`qt6-port` and start a release. Anything that needs judgement fails the run and
is left to a person.

## Context

- `qt6-port` builds with CMake and deleted `vesc_tool.pro` and most `.pri`
  files. Every upstream change to one of them is a modify/delete conflict.
  Upstream changed them in 36 commits since 2026-05-19.
- Most of those conflicts are mechanical: a file was added to or removed from
  `SOURCES`/`HEADERS`/`FORMS`, and the same file has to be added to or removed
  from the matching `CMakeLists.txt` (e.g. da8244d1: `dbcfile.*`,
  `widgets/dbceditor.*`; 0ded2e57: `widgets/helppanel.*`,
  `widgets/knowledgebase.*`).
- A replay of the 35 non-merge upstream commits that touched these files
  (simplified rules) found 12 fully portable; most of the rest were upstream's
  own Qt 6 migration in November (DEFINES, `QT +=`, conditional blocks). Since
  2026-11-26, 7 of 9 were portable. Of the last 4 merges into `qt6-port`, 3
  (a00859a3, da8244d1, 0ded2e57) would have been fully automatic; 6ef048a6 had
  real code conflicts.
- The `ci` branch (default branch of `darwinbeing/vesc_tool`) already has
  `upstream-sync.yaml`: a daily cron (04:00 UTC) syncs `master` from vedderb
  with `aormsby/Fork-Sync-With-Upstream-action` and, when there were new
  commits, dispatches `CreateRelease` with `vt_ver=master`, which CreateRelease
  maps to `qt6-port`. Today that release is built from a `qt6-port` that lags
  `master` until someone merges by hand.
- `build-qt6.yml` on `ci` compiles a ref on Linux, Windows, Android, macOS
  (arm64 + x86_64) and iOS in ~40 minutes and publishes nothing.

## Decisions (user-approved)

- **On success:** verify before publishing. The merge goes to a staging branch,
  Build-qt6 builds it, and `qt6-port` is fast-forwarded only when every
  platform is green. Then CreateRelease is dispatched.
- **On failure:** just fail the run (GitHub emails the owner). Details go to the
  job summary. No issue, no PR.
- **Approach A:** extend `upstream-sync.yaml` on `ci`; the merge logic is a
  Python script on `ci`, also usable locally for manual merges.
- **Release trigger changes:** CreateRelease is dispatched only when
  `qt6-port` actually advanced, no longer whenever `master` got new commits.

## Part 1 — Workflow chain (`ci` branch)

### `upstream-sync.yaml`

New `workflow_dispatch` input `target` (string, default `qt6-port`): the branch
that master is merged into. Only used for the end-to-end rehearsal.

Workflow-level `concurrency: { group: upstream-sync, cancel-in-progress: false }`
so a manual run and the cron run never overlap. `permissions: contents: write`.

Jobs:

1. **sync** — the existing steps, unchanged, except that its CreateRelease
   dispatch now only runs when `VT_REF` is not `master` (a manual run for a
   release branch keeps releasing on new commits as before). Exposes `VT_REF`
   as a job output.
2. **merge** (needs sync; runs only when `VT_REF == master`)
   - Check out `ci` (for the script) and `target` with full history; fetch
     `origin/master` and `origin/qt6-port` (the latter for the replay tests).
   - If `origin/master` is already an ancestor of `target`: output an empty
     SHA and finish green. Build and publish are skipped. (Checked first, so
     that a broken test can only fail runs that have something to merge.)
   - Run the script's test suite. A failing test fails the run.
   - If the staging branch `auto/<target>-merge` exists and its merge commit's
     parents are exactly (`target` head, `origin/master` head), this exact
     merge was tried before and did not get published: fail with "already
     tried; delete auto/<target>-merge to retry". This avoids rebuilding a
     known-bad merge every day. A new upstream commit changes the master SHA
     and so allows a new attempt.
   - Run `merge_master_qt6.py --ref origin/master` as `github-actions[bot]`.
     Exit 1 or 2 fails the run.
   - Force-push the merge commit to `auto/<target>-merge`; output its full SHA.
     If the push is refused (e.g. the merge changes `.github/workflows/`, see
     below), fail with that hint.
3. **build** (needs merge; only when the SHA is not empty) —
   `uses: ./.github/workflows/build-qt6.yml` with `vt_ver: <full SHA>`, with a
   read-only token. When it fails, a small `build_failed` job writes to the
   summary what to do (re-run failed jobs for an outside cause; delete the
   staging branch after a fix on ci; finish by hand when the merge itself
   needs a fix). The Android APK checks of Build-qt6 and android-qt6 expect the
   `VT_ANDROID_VERSION_ARM64` of the checked-out source, so a ported upstream
   version bump does not fail them.
4. **publish** (needs merge and build)
   - Move `target` to the SHA with the GitHub API
     (`PATCH repos/<repo>/git/refs/heads/<target>` with `force=false`), which
     only succeeds as a fast-forward. No checkout is needed.
   - Delete `auto/<target>-merge`.
   - Only if `target == qt6-port`: dispatch CreateRelease with the same inputs
     and token (`VT_CR_TOKEN`) as the current step.

Pushes and ref updates use `GITHUB_TOKEN`. It cannot push commits that change
`.github/workflows/`; such a merge fails at the staging push or at publish
(see Part 3).

### `build-qt6.yml`

Add a `workflow_call` trigger next to `workflow_dispatch` with the same inputs:
`vt_ver` (string, required) and `mac_runner` (string, default
`macos-26-intel`; `choice` is not allowed for `workflow_call`). The existing
`concurrency` group `build-qt6-${{ inputs.vt_ver }}` stays; called with a full
SHA it cannot collide with the caller's group.

## Part 2 — Merge script `.github/scripts/merge_master_qt6.py` (`ci` branch)

### Command line

```
merge_master_qt6.py [-C <repo>] [--ref <rev>] [--dry-run | --keep]
```

- Runs in a `qt6-port` checkout (or `-C <repo>`). `--ref` defaults to
  `master`; CI passes `origin/master`.
- `--dry-run`: analyse and print the plan, then abort the merge.
- `--keep`: when manual work is needed, do not abort. Leave the merge in
  progress with every portable edit applied and list what is left.
- Exit codes: 0 = merged, or nothing to merge; 1 = manual work needed; 2 =
  error (tracked changes present, a merge already in progress, detached HEAD,
  git failure, unexpected exception).
- The report goes to stdout; when `GITHUB_STEP_SUMMARY` is set it is also
  appended there as Markdown.

### File table (hard-coded)

1. **Ported** — deleted on `qt6-port`; ported to a CMake file:

   | qmake file | CMake file |
   |---|---|
   | `vesc_tool.pro` | `CMakeLists.txt` |
   | `widgets/widgets.pri` | `widgets/CMakeLists.txt` |
   | `pages/pages.pri` | `pages/CMakeLists.txt` |
   | `mobile/mobile.pri` | `mobile/CMakeLists.txt` |
   | `map/map.pri` | `map/CMakeLists.txt` |
   | `esp32/esp32.pri` | `esp32/CMakeLists.txt` |
   | `display_tool/display_tool.pri` | `display_tool/CMakeLists.txt` |
   | `heatshrink/heatshrink.pri` | `heatshrink/CMakeLists.txt` |
   | `lzokay/lzokay.pri` | `lzokay/CMakeLists.txt` |
   | `maddy/maddy.pri` | `maddy/CMakeLists.txt` |
   | `minimp3/minimp3.pri` | `minimp3/CMakeLists.txt` |
   | `QCodeEditor/qcodeeditor.pri` | `QCodeEditor/CMakeLists.txt` |
   | `qmarkdowntextedit/qmarkdowntextedit.pri`, `-headers.pri`, `-sources.pri` | `qmarkdowntextedit/CMakeLists.txt` |

2. **Mirrored by hand** — kept on `qt6-port`, merge without conflict, but
   CMake copies their content by hand: `lispBM/lispbm.pri`,
   `ios/live_activity.pri`. Any upstream change to them → manual.
3. **Not part of the build** — ignored: `application/template/*.pro`,
   `application/template/widgets.pri`, `qmarkdowntextedit/*.pro`,
   `lispBM/lispBM/platform/qt5/lispbm_platform.pri`,
   `lispBM/lispBM/utils/qt/lispbm_utils_qt.pri`.

Any other `.pro`/`.pri` added or changed between the merge base and `--ref`
→ manual.

### Reading qmake files

Both versions (merge base and `--ref`) of each changed ported file are parsed
into statements: `\` continuations joined, `#` comments and blank lines
dropped, whitespace normalised. Each statement records its scope: the stack of
conditions from `cond {` … `}` blocks (including `else`) and `cond:` prefixes
(chains like `ios: !lispbm:` allowed). Assignments are split into variable,
operator (`=`, `+=`, `-=`, `*=`, `~=`) and values. Each scope opening is also
recorded as a statement, so that a changed condition is seen even when its
block holds no statements (`ios {} else {…}` vs `android {} else {…}`).

### Portable changes

Only statements in the unconditional scope count:

- **File lists:** `SOURCES`, `HEADERS`, `FORMS` (→ the `target_sources` /
  `qt_add_executable` lists) and `RESOURCES` (→ the `vt_add_qrc` list) with
  `=` or `+=`. A leading `$$PWD/` (or `$${PWD}/`) is stripped; paths are
  relative to the qmake file's directory, which is also the CMake file's
  directory. In a `.pri` a value must start with `$$PWD/` (qmake resolves other
  relative paths from the `.pro` file), and what remains must be a plain path
  (`[\w./+-]+`: no variables, quotes or wildcards); a changed value that is not
  → manual. CMake lists behave like sets, so added and removed files are the
  set differences of the plain paths (SOURCES/HEADERS/FORMS together,
  RESOURCES apart): dropping a duplicate entry or respelling `$$PWD` is no
  change, a file moving between SOURCES and HEADERS is no change, and a rename
  is a removal plus an addition.
- **Version variables:** a changed value of `VT_VERSION`, `VT_INTRO_VERSION`,
  `VT_CONFIG_VERSION`, `VT_IS_TEST_VERSION`, `VT_ANDROID_VERSION_ARMV7` or
  `VT_ANDROID_VERSION_ARM64` (operator `=`) in `vesc_tool.pro` → replace
  `set(<VAR> <old>)` with `set(<VAR> <new>)` in the root `CMakeLists.txt`.
  It must match exactly once, and the new value must be plain (`[\w.]+`).

### Everything else is manual

After removing the portable statements, the remaining statements of the two
versions must be identical. Every difference (DEFINES, `QT +=`, CONFIG,
QMAKE_*, `include()`, conditional blocks, file lists inside conditions, new
or removed version variables) is reported with both versions' text. Also
manual:

- any unmerged path other than a modify/delete conflict on a ported file
  (i.e. real code conflicts);
- a removed or added file that a CMake list inside `if()` holds;
- a removed file that no list the script edits holds but that the CMake code
  mentions elsewhere (outside comments, e.g. `${CMAKE_CURRENT_SOURCE_DIR}/x.cpp`).
  A removed file that the CMake file does not mention at all needs nothing and
  is only noted (the root `qt_add_executable` does not list most headers);
- a `set()` for a version variable matching zero or several times;
- a `RESOURCES` change for a CMake file without a top-level `vt_add_qrc` list.

All problems are collected and reported together, not just the first.

### Editing CMake files

Only list blocks at the top level of the CMake file (not inside
`if()`…`endif()`) are edited: `qt_add_executable(vesc_tool …)`,
`target_sources(vesc_tool PRIVATE …)` and `vt_add_qrc(…)`; lists of other
targets are ignored. A UTF-8 byte order mark (`qmarkdowntextedit/CMakeLists.txt`
has one) is kept, and trailing `# comments` on list lines are preserved: only
the code part of a line is edited.

- **Additions** are grouped by basename (`x.cpp x.h x.ui`). The anchor is the
  nearest preceding entry, in the `--ref` version's list, that is already in
  a top-level CMake list; the list used is the one holding the group's first
  file in the order SOURCES, HEADERS, FORMS, RESOURCES. The group is inserted
  after the anchor's line. If the anchor's line holds several files (the
  subdirectory style, e.g. `helpdialog.cpp helpdialog.h helpdialog.ui`), the
  group goes on one new line in `.cpp .h .ui` order; otherwise (root style)
  one file per line. Without an anchor the group goes before the closing `)`
  of the first top-level list. Indentation copies the neighbouring line. If
  some files of the group are already listed, only the missing ones are added,
  to that existing line when it uses the grouped style. A file that is already
  listed is a no-op.
- **Removals** delete the file from every top-level list; an emptied line is
  removed. In a one-line list (`target_sources(vesc_tool PRIVATE a.cpp a.h)`)
  files are added and removed on that line. A removal is skipped (and noted)
  when another qmake file mapped to the same CMake file still lists the path
  in the `--ref` version (the three qmarkdowntextedit `.pri` files share one
  CMake file).

### Procedure

1. Resolve the repository root (`-C` may name a subdirectory). Check
   preconditions (exit 2 on failure). If `--ref` is already merged, exit 0.
   The report header names the incoming range (`Incoming commits:
   <base>..<ref> (<n>)`).
2. `git merge --no-ff --no-commit <ref>`. From here on, any unexpected error
   aborts the merge (unless `--keep`) and exits 2.
3. Classify unmerged paths and analyse every changed `.pro`/`.pri`.
4. If anything is manual: print the report; `git merge --abort` (unless
   `--keep`, which first applies the portable edits); exit 1.
5. Apply the CMake edits; `git rm` the conflicted ported qmake files; `git add`
   the CMake files.
6. Check that no path is unmerged and that no file changed by the merge has
   lines starting with `<<<<<<< ` or `>>>>>>> `.
7. Commit (not with `--dry-run`, which aborts instead). Message:

   ```
   Merge branch 'master' into qt6-port

   Ported to CMake by merge_master_qt6.py:
     widgets/widgets.pri -> widgets/CMakeLists.txt
       + helppanel.cpp helppanel.h
       + knowledgebase.cpp knowledgebase.h
   ```

   The branch names are the short name of `--ref` without `origin/` and the
   current branch. The body lists each conflicted qmake file and what was
   ported for it (`(nothing to port)` when its change needed no CMake edit); it
   is omitted when no qmake file conflicted. The message is committed with
   `--cleanup=verbatim`, so git configuration cannot strip it.

## Part 3 — Failure handling and testing

### Failures

`qt6-port` is never changed by a failed run.

| Stage | Situation | Result |
|---|---|---|
| merge | master already in target | green, build/publish skipped, no release |
| merge | manual work needed (exit 1) | run fails; job summary lists conflicting files, unportable statements (base vs master text), the incoming commit range, and the local commands: `git pull --ff-only`, then `merge_master_qt6.py --keep` |
| merge | script or git error (exit 2) | run fails; traceback in the log |
| merge | same merge already tried | run fails fast, no rebuild (see Part 1) |
| merge | staging push refused (e.g. `.github/workflows/` changes) | run fails with that hint |
| build | any platform fails | run fails; `auto/<target>-merge` kept for inspection; for an outside cause (no runner) re-run that run's failed jobs |
| publish | target moved during the build (not a fast-forward) | ref update rejected, run fails; the next run merges onto the new target |
| publish | merge changes `.github/workflows/`, or branch protection | `GITHUB_TOKEN` ref update rejected; run fails and the summary names the possible causes |
| publish | CreateRelease dispatch fails | run fails after target advanced; summary says to start CreateRelease by hand |

Every failure retries on the next daily run while `master` is not contained in
`qt6-port`, except an identical already-tried merge (above). A merge finished
by hand is not released by the daily run (master is then already contained):
the script's report ends with the `gh workflow run createRelease.yml` command
to start the release by hand. The `build` job runs with a read-only token.

### Tests

`.github/scripts/tests/test_merge_master_qt6.py`, standard-library `unittest`
only: `python3 -m unittest discover -s .github/scripts/tests`.

1. **Unit tests**
   - qmake reader: continuations, comments, nested `cond { }`, `cond:`
     chains, `else`, the assignment operators, `$$PWD` paths.
   - Classification: top-level add/remove → portable; changes inside
     `ios { }`, DEFINES changes and unknown variables → manual; a version
     variable value change → portable.
   - CMake editing: insertion after an anchor in grouped and one-per-line
     style, no anchor → end of the first list, removal and empty-line removal,
     lists inside `if()` untouched, `set()` matched zero or two times → manual.
2. **Replays of real merges** (temporary worktree at the first parent, merge
   the second parent with the script, compare with the real merge commit;
   skipped with a visible message when the commit is not in the repository):
   - da8244d1, 0ded2e57: exit 0 and the resulting tree is identical to the
     real merge's, CMake files included (the prototype reproduced both
     exactly, line positions too).
   - a00859a3: exit 0 and no CMake edits.
   - 6ef048a6, 23764ac6: exit 1, and the report names the code conflicts
     (e.g. `preferences.*`, `mainwindow.ui` for 6ef048a6).
3. **In CI** the merge job runs the whole suite before merging (seconds).
4. **End-to-end rehearsal** before relying on it: create `e2e/qt6-port` at
   a00859a3 and dispatch `upstream-sync.yaml` with `target=e2e/qt6-port`.
   Expected: a merge with the same content as 0ded2e57, Build-qt6 green,
   `e2e/qt6-port` fast-forwarded, no CreateRelease. Delete the branch
   afterwards. `qt6-port` and the release are not touched.

## Rollout

1. Write the script and tests in the `ci` worktree (`../vesc_tool-ci`,
   currently behind `origin/ci`; pull first) and run them locally.
2. Push `ci`; run the end-to-end rehearsal.
3. Watch the first real daily run.

Push the local merge 0ded2e57 before step 2. Otherwise the automation creates
a merge with the same content but another SHA and the local `qt6-port` has to
be reset to `origin/qt6-port`.

## Out of scope

- Resolving real code conflicts; these always go to a person.
- Porting conditional or flag changes (DEFINES, `QT +=`, scopes) to CMake.
- Notifications other than the failed run (no issues, no PRs).
- Changes to the master sync step itself.
