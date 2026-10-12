# PR17 Sol Repair Handoff

## Status

`REPAIRS INTEGRATED — READY FOR SOL RE-REVIEW`

Integration branch: `ev-pr17-sol-repair`

Corrective commit: `3e1c4e34efad49793b910eaa5d4b127afb2b3a7a` (`Problem: Resumed Normal dispatch can re-WAIT after its owner becomes invalid.`)

The integration branch is based on the parallel Luna PR17 tree reviewed by Sol.  Canonical PR17 and PR18-PR20 refs are unchanged.  Readiness here means the reviewed Luna cumulative tree is repaired and validated; it does not mean the canonical PR17 line or its descendants have incorporated these changes.

## Verified lineage

The branches diverged at PR07, commit `9a0aca9a0124b79e6295e72771995c38df53ba15`.

| Line | Ref | Commit | Tree | Parent |
| --- | --- | --- | --- | --- |
| Canonical PR17 | `ev-pr17-insert-paste` | `a1255057716b1b8b87dbc78ea541e32560f894ea` | `5ccbfd084bcf5d4ec63de03d613fea7d728cdb62` | `06a8a66f1f7a415b78a3eb647ecc648d3ea18a31` |
| Parallel PR17 | `ev-pr17-insert-paste-luna` | `816274e5f8a41208bdef4153ae5c167531c6e6da` | `eb15a00efa1dafbb0ff6b6cad07353b35cf68973` | `8e2ad704d14c9b74156382e69cd38de47ab8a66f` |
| Repair integration | `ev-pr17-sol-repair` | `3e1c4e34efad49793b910eaa5d4b127afb2b3a7a` | `fbaae65a29816e4133584aad2eb9070234974129` | `816274e5f8a41208bdef4153ae5c167531c6e6da` |

Both PR17 refs contain distinct PR08-PR17 commit sequences after PR07.  `git range-diff` reports materially different patches throughout those sequences.  The tip tree comparison spans 36 paths, with 12,216 insertions and 1,516 deletions from canonical to parallel.  These are alternate implementations, not equivalent refs with one extra repair commit.

The existing downstream chain is canonical:

- PR18 `ev-pr18-cmdline-main` `3409e36cbe2c17c577809c90d1807a077a66b11b` has parent canonical PR17 `a1255057716b1b8b87dbc78ea541e32560f894ea`.
- PR19 `ev-pr19-cmdline-helpers` `aac65f270f59578631200a761cdf143e575b87aa` has parent PR18.
- PR20 `ev-pr20-cmdline-input-helpers` `30f3f6500c44da9054e0fb5984d96b7768fc36d7` has parent PR19.

A direct `git apply --check` of the Luna repair diff onto canonical PR17 fails in `src/edit.c`, `src/getchar.c`, `src/main.c`, `src/normal.c`, and `src/structs.h`.  The fixes are therefore integrated on the reviewed Luna line.  Do not merge the parallel PR08-PR17 history into canonical just to carry this corrective commit.

## Worktree and change classification

At inspection, the repair worktree had no staged changes.  The integration commit stages only these repair files:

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
5. **B5, Insert executing/suspended lifecycle:** Insert continuations bind to the driver's `oparg_T`, distinguish live execution from suspended work, and use the semantic Insert abort path on genuine abandonment.  cedit nesting and dropped Insert/Replace resume tests pass.

## Validation

The test tree was the repaired cumulative Luna tree, not a historical milestone checkout.  Build/test commands used the isolated vimdev config for this worktree:

`XDG_CONFIG_HOME=/tmp/opencode/vimdev-repair BUILDTMP=/tmp/opencode/vimdev-build-repair VIMSRC=/home/dza/src/c/vim/refactor-events`

| Command | Result |
| --- | --- |
| `vimdev mk vim` | Passed.  Re-run after the final indentation-only correction; linked successfully with GTK3 and XIM. |
| `vimdev test_event_core_normal_yield` | Passed, 116 tests.  GUI case `Test_normal_yield_gui_writedelay_operator_buffer()` skipped because GUI could not start. |
| `vimdev test_event_core_insert_yield` | Passed, 27 tests. |
| `vimdev test_input test_mapping test_edit test_digraph test_paste test_cmdline` | Passed.  Reported skips: `Test_cd_bslash_completion_windows()` (Windows-only), `Test_redrawtabpanel_error()` (tabpanel feature present). |
| `vimdev mk run_event_core_test` | Exit status 0. |
| `vimdev pre` | Passed after the final indentation-only correction.  The non-terminal harness emitted `vimcmd` fallback and TTY warnings; no check failed. |
| `git diff --check` | Passed for the repair diff. |

Both focused Normal regressions were run before and after the correction.  The focused filter was temporarily inserted into `src/testdir/runtest.vim` because this vimdev wrapper did not pass `TEST_FILTER` through; that temporary edit was reverted.  The full Normal suite above was rerun after the correction.  The final source-only adjustment after that full run changed indentation only; the final build and `vimdev pre` passed afterward.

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
- Cancellation preserves fresh typeahead and does not clear another driver's lower request, pending operator, continuation, or helper identity.

The original `AGENT_OUTPUT/PR17_SOL_ARCH_REVIEW.md` remains unchanged.  Sol's architectural approval remains pending.
