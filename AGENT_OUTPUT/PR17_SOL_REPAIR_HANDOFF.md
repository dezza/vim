# PR17 Sol Repair Handoff

## Status

`CTRL-O RESERVATION FIXED — READY FOR FINAL VERIFICATION`

Integration branch: `ev-pr17-sol-repair`

PR17 Sol repairs commit: `3e1c4e34efad49793b910eaa5d4b127afb2b3a7a` (`Problem: Resumed Normal dispatch can re-WAIT after its owner becomes invalid.`)

B5 corrective commit: `eb425903b248ed4cb27f70ddcdc2153af91babc0` (`Problem: Insert cancellation corrupts lower busy state and nested Insert steals the owner.`)

CTRL-O reservation commit: `41d719147fe2ddf16ba78d8275001d979330cec1` (`Problem: Synchronous CTRL-O restart leaves an executing owner reserved.`)

The integration branch is based on the parallel Luna PR17 tree reviewed by Sol.  Canonical PR17 and PR18-PR20 refs are unchanged.  Readiness here means the reviewed Luna cumulative tree is repaired and validated; it does not mean the canonical PR17 line or its descendants have incorporated these changes.

## Verified lineage

The branches diverged at PR07, commit `9a0aca9a0124b79e6295e72771995c38df53ba15`.

| Line | Ref | Commit | Tree | Parent |
| --- | --- | --- | --- | --- |
| Canonical PR17 | `ev-pr17-insert-paste` | `a1255057716b1b8b87dbc78ea541e32560f894ea` | `5ccbfd084bcf5d4ec63de03d613fea7d728cdb62` | `06a8a66f1f7a415b78a3eb647ecc648d3ea18a31` |
| Parallel PR17 | `ev-pr17-insert-paste-luna` | `816274e5f8a41208bdef4153ae5c167531c6e6da` | `eb15a00efa1dafbb0ff6b6cad07353b35cf68973` | `8e2ad704d14c9b74156382e69cd38de47ab8a66f` |
| Initial Sol integration | `ev-pr17-sol-repair` | `3e1c4e34efad49793b910eaa5d4b127afb2b3a7a` | `fbaae65a29816e4133584aad2eb9070234974129` | `816274e5f8a41208bdef4153ae5c167531c6e6da` |
| B5 repair | `ev-pr17-sol-repair` | `eb425903b248ed4cb27f70ddcdc2153af91babc0` | `ddf8607f0950d4877d204894a30c6c47d0056e59` | `a6e161788cdf8ebb5f3a47a5d16b3347cb0f2e65` |
| CTRL-O reservation fix | `ev-pr17-sol-repair` | `41d719147fe2ddf16ba78d8275001d979330cec1` | `74b8dabbea499ebc31eb30239e98d2e4d8c54bd0` | `f65c45ee6bd0c0fcf9ca17c7c6bbc6a2d775377d` |

Both PR17 refs contain distinct PR08-PR17 commit sequences after PR07.  `git range-diff` reports materially different patches throughout those sequences.  The tip tree comparison spans 36 paths, with 12,216 insertions and 1,516 deletions from canonical to parallel.  These are alternate implementations, not equivalent refs with one extra repair commit.

The existing downstream chain is canonical:

- PR18 `ev-pr18-cmdline-main` `3409e36cbe2c17c577809c90d1807a077a66b11b` has parent canonical PR17 `a1255057716b1b8b87dbc78ea541e32560f894ea`.
- PR19 `ev-pr19-cmdline-helpers` `aac65f270f59578631200a761cdf143e575b87aa` has parent PR18.
- PR20 `ev-pr20-cmdline-input-helpers` `30f3f6500c44da9054e0fb5984d96b7768fc36d7` has parent PR19.

A direct `git apply --check` of the Luna repair diff onto canonical PR17 fails in `src/edit.c`, `src/getchar.c`, `src/main.c`, `src/normal.c`, and `src/structs.h`.  The fixes are therefore integrated on the reviewed Luna line.  Do not merge the parallel PR08-PR17 history into canonical just to carry this corrective commit.

## Worktree and change classification

The initial integration commit staged only the PR17 repair files below.  The B5 commit changes only `src/edit.c`, `src/main.c`, `src/normal.c`, `src/proto/edit.pro`, and the Insert-yield test file:

- `src/edit.c`, `src/getchar.c`, `src/main.c`, `src/normal.c`, `src/structs.h`
- `src/proto/edit.pro`, `src/proto/normal.pro`, `src/ex_getln.c`
- `src/testdir/test_event_core_insert_yield.vim`
- `src/testdir/test_event_core_normal_yield.vim`

Uncommitted edits in `AGENTS.md`, `src/event_core.c`, `src/event_core_test.c`, `src/event_unix.c`, and `src/event_unix.h` were not part of the repair and remain untouched.  Existing untracked reports, scripts, session data, and `.diag-pr12/` remain untouched.  The isolated canonical diagnostic worktree and temporary test filters were removed or reverted.

## Normal regression diagnoses

Both failures were repair-induced by the same return path in `src/main.c`.

`vim_editor_wait_for_owned_continuation()` had been added to preserve a newly suspended Insert handoff after resumed Normal dispatch.  It also accepted an owned Normal re-WAIT.  That return happened before `vim_normal_resume_validate()` checked the Normal continuation's committed dependencies.  In both regressions, the callback invalidates the operator buffer, then the resumed command re-yields; the premature WAIT publishes stale work instead of canceling it.

The helper now takes `include_normal`.  Resumed Normal dispatch uses `FALSE` so an Insert-owner handoff is returned to the driver while a Normal re-WAIT continues through Normal validation.  Fresh Normal dispatch paths pass `TRUE` and retain their existing wait behavior.

| Regression | Clean Luna PR17 baseline | Repaired draft before correction | Corrected tree |
| --- | --- | --- | --- |
| `Test_normal_yield_operator_buffer_not_recaptured` | Passed, 0.03s | Failed with an extra WAIT before ABANDON | Passed |
| `Test_normal_yield_visual_spell_word_loss` | Passed, 0.57s | Failed with an extra WAIT before ABANDON | Passed |

The clean baseline was tested in a detached worktree with XIM enabled.  Both tests exist on the Luna line; they are absent from canonical PR17's test file.  No infrastructure issue explains the repaired-draft failures.

## Sol blocker status

1. **B1, Normal-to-Insert handoff:** preserved as an owned Insert WAIT after resumed Normal dispatch releases its Normal record.  `gI` and count-to-`i` regressions pass.
2. **B2, mapping deadline lifetime:** retire the expired finite sub-wait when a resumed retry consumes/replaces its prefix, allowing the following empty-buffer wait to be infinite.  Added `<Nop>` and empty-expression RHS regressions; the log-read assertion is guarded until the log exists.
3. **B3, nested Normal handler status:** suspension status now lives in the dispatch-local `cmdarg_T`; nested commands cannot inherit an outer handler's return state.  The nested Normal-during-handler-WAIT regression passes.
4. **B4, Insert helper ownership/status:** helper completion is tied to its owner; literal, digraph, and paste APIs return explicit per-call suspension status.  Nested helper completion and resumed helper regressions pass.
5. **B5, Insert executing/suspended lifecycle:** Insert continuations bind to the driver's `oparg_T`, distinguish live execution from suspended work, use the semantic Insert abort path on genuine abandonment, and release completed synchronous reservations.  R1, R2, and CTRL-O synchronous completion are covered below.

## Final B5 lifecycle repairs

### R1: cancellation no longer arms a lower resume

`vim_insert_abort_continuation()` first abandons the suspended input request, which clears it and releases its retained `vgetc_busy` ownership.  Previously, the resumed `edit()` entry then unconditionally armed `input_resume_armed` before checking `edit_cont.cancel`.  Its ESC cleanup performs peeks.  A peek could consume that fabricated token, skip `++vgetc_busy`, and still execute `--vgetc_busy`, leaving the lower busy count negative.

The cancellation check now precedes `vim_input_arm_resume()`.  Only a real retained lower WAIT receives a resume token.  `Test_insert_yield_dropped_resume_exit_cleanup()` now unsets the test drop switch after ABANDON, then starts a fresh granted Insert session and checks for its WAIT, resumption, single completion, two InsertLeave events, and exact `yaa` buffer result.

Before the fix, the added regression expected the second/third WAIT and resumed completion but observed only the initial WAIT; completion was not logged.  After the fix, both Insert and Replace cancellation iterations pass.

Red result: `Test_insert_yield_dropped_resume_exit_cleanup()` timed out waiting for WAIT 2 (actual count stayed at 1), then WAIT 3 and the resumed `EXP INSERT EXEC` were absent.  Green result: both Insert and Replace paths produce the second WAIT, resume through the third WAIT, complete once, and preserve the expected `yaa` buffer.

### R2: executing session reservation survives phase NONE

`vim_insert_save_caller()` reserves `owner_oap` and marks the session executing at granted entry, before `edit_cont.phase` changes from NONE.  The old grant tests used only `vim_insert_continuation_active()`, so a nested cedit driver could grant a command-window Insert, overwrite the outer `owner_oap` and caller payload, then clear them on nested completion before the outer session's first WAIT.

`vim_insert_session_executing()` now reports the occupied executing reservation separately from resumable continuation state.  Both new Insert-yield grant sites require it to be false.  This keeps nested Insert synchronous while an outer granted session is executing, without treating that session as resumable or broadening yield eligibility.  `Test_insert_yield_expression_cedit_nested_before_first_wait()` types `i<C-R>=` without an outer WAIT, opens cedit, verifies the nested Insert does not publish WAIT, then verifies the outer Insert owns its first WAIT and completes with `Xyaaa`.

Before the grant guard, the new regression observed `EXP WAIT` while the nested command-window Insert was waiting.  After returning from cedit, the expected outer-owned WAIT did not arrive and the outer text stayed `Xaaa`.  After the fix, the nested edit stays synchronous, the outer session publishes WAIT 1, resumes to WAIT 2, and completes with `Xyaaa`.

### Invalid resume with no record

The forced event-core unit run also exposed `test_driver_turn_resume_missing_records()`: cancellation returned early when a driver was marked resuming but had neither an owner record nor a lower WAIT, leaving `driver.resuming` set and the pending operator intact.  The shared cancellation path now always clears the invalid driver's state and operator, even when there is no lower request to abandon.  The existing unit regression failed at `event_core_test.c:1256` before the change and passes after it.

### Synchronous CTRL-O restart releases its reservation

The granted restart tail in `normal_end` reserves `owner_oap` before calling `edit()`.  Its suspended branch already pauses and returns, but the synchronous completion path previously fell through without `vim_insert_finish_session(oap)`.  The stale phase-NONE executing reservation then made `vim_insert_session_executing()` reject a later plain Insert yield grant.

After the suspended-continuation branch, a granted synchronous completion now calls `vim_insert_finish_session(oap)`.  The new `Test_insert_yield_ctrl_o_sync_releases_reservation()` uses an expression mapping to queue `i<C-O>3j<Esc>` before the command dispatch, followed by a marker.  It checks that this restart completes without a resumed Insert execution, then starts a fresh Insert and requires its WAIT, resumption, single completion and exact `zddddd` buffer output.

Before the fix, the test failed waiting for the fresh Insert WAIT (`no wait log` after the new `i`).  After the fix, the focused test and existing `Test_insert_yield_ctrl_o_reenter()` both pass.  Inspection found `invoke_edit()` already calls `vim_insert_finish_session()` after synchronous granted completion; the restart tail was the only concrete completion path missing release.

## Validation

The test tree was the repaired cumulative Luna tree, not a historical milestone checkout.  Build/test commands used the isolated vimdev config for this worktree:

`XDG_CONFIG_HOME=/tmp/opencode/vimdev-repair BUILDTMP=/tmp/opencode/vimdev-build-repair VIMSRC=/home/dza/src/c/vim/refactor-events`

| Command | Result |
| --- | --- |
| `vimdev mk -B vim` | Passed after the CTRL-O fix; linked successfully with GTK3 and XIM. |
| `vimdev test_event_core_normal_yield` | Passed, 117 tests.  GUI case `Test_normal_yield_gui_writedelay_operator_buffer()` skipped because GUI could not start. |
| `vimdev test_event_core_insert_yield` | Passed, 29 tests, including R1, R2, and synchronous CTRL-O restart. |
| `vimdev test_input test_mapping test_edit test_digraph test_paste test_cmdline` | Passed.  Reported skips: `Test_cd_bslash_completion_windows()` (Windows-only), `Test_redrawtabpanel_error()` (tabpanel feature present). |
| `vimdev mk -B run_event_core_test` | Passed.  The forced target executed `./event_core_test`; it caught the missing-record cleanup defect before its fix. |
| `vimdev pre` | Passed after the final B5 changes.  The non-terminal harness emitted `vimcmd` fallback and TTY warnings; no check failed. |
| `git show --check` on all three source corrective commits | Passed. |

The R1, R2, and CTRL-O tests were each run red before their respective fixes and green after.  Focused filters were temporarily inserted into `src/testdir/runtest.vim` because this vimdev wrapper did not pass `TEST_FILTER` through; those temporary edits were reverted.  Full Normal, Insert, input/mapping/edit/digraph/paste/Cmdline, forced event-core unit, and preflight checks were rerun on the final tree.  The non-forced `vimdev mk run_event_core_test` invocation did not execute the unit binary in this mirror; the `-B` invocation did and is the recorded unit result.

## Remaining risks

- Canonical PR17 and PR18-PR20 still need an independent port and validation.  The Luna diff does not apply directly to their distinct source implementation.
- The GUI-dependent Normal test skipped because the GUI could not start.  No sanitizer/OOM run or full feature matrix was performed.
- Architectural approval is still pending from focused Sol re-review.

## Integration and downstream plan

Canonical PR17 (`a1255057`) and PR18-PR20 retain their original tips.  No downstream branch has incorporated this repair commit.  After Sol verifies the repaired Luna implementation:

1. Port the equivalent owner-validation/Insert-handoff distinction and the five repaired contracts into canonical PR17's different implementation.
2. Add equivalent regressions to canonical PR17 and validate its cumulative tree.
3. Propagate those additive corrective commits into PR18, PR19, and PR20 through ordinary merges or cherry-picks of the adapted canonical commits.  Do not cherry-pick the parallel PR08-PR17 history and do not rewrite downstream history.

Integration readiness does not imply downstream incorporation.  Sol re-review should specifically verify:

- A resumed Normal re-WAIT is validated against its committed owner/dependencies before publishing WAIT; only a valid Insert handoff bypasses Normal validation.
- Empty/expr-empty mapping completion retires only its completed finite sub-wait, preserving deadlines for still-pending prefixes.
- Nested handlers and Insert helpers report suspension only to their own invocation and do not mutate a foreign continuation slot.
- Insert execution and suspended ownership remain distinct across nested drivers; abandonment runs exactly-once Insert/Replace cleanup.
- Cancellation preserves fresh typeahead, does not arm a lower resume after abandoning its WAIT, and clears even a malformed resuming driver with no record.
- An executing Insert reservation remains occupied while its phase is NONE; nested Insert stays synchronous and cannot replace the owner or caller payload.

The original `AGENT_OUTPUT/PR17_SOL_ARCH_REVIEW.md` remains unchanged.  Sol's architectural approval remains pending.
