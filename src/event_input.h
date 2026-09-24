/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * event_input.h: Input wait description for the vgetorpeek() wait point.
 *
 * Describes the single wait vgetorpeek() performs when it needs another
 * key, in both the legacy relative form used by inchar() and the absolute
 * PR01 deadline form a future suspended input request must retain across
 * yields.  Pure policy mapping; performs no waiting itself.
 */

#ifndef VIM_EVENT_INPUT_H
# define VIM_EVENT_INPUT_H

# include "event_core.h"

typedef struct
{
    vim_deadline_T	deadline;
    long		wait_ms;
} vim_input_wait_T;

void vim_input_describe_wait(const vim_loop_clock_T *clock, int advance,
					int has_input, int keylen,
					vim_input_wait_T *result);

/*
 * Suspended logical input request for one vgetorpeek() wait point.
 * EXPERIMENTAL (event-core-exp-normal-continuation): persists exactly the
 * cross-wait scalars the wait site needs to resume with identical
 * semantics.  Typebuf/match bytes, options, and editor globals stay where
 * they are; display prologue/epilogue re-runs per round exactly as legacy
 * timeout retries do.  A single process-global slot suffices: Vim runs one
 * logical input request at a time, and nested vgetorpeek() waits keep the
 * legacy blocking path (see the depth gate at the wait site).
 */
typedef enum
{
    VIM_INPUT_REQUEST_IDLE,
    VIM_INPUT_REQUEST_WAITING
} vim_input_request_phase_T;

/*
 * Owner binding (PR08 repair): which editor continuation owns a
 * suspended logical request.  Set once when the owning continuation
 * records its suspend; cleared with the request.  Later owners
 * (Insert, Cmdline) extend this enum in their own commits; the
 * validator for each owner interprets its own slot state.
 */
typedef enum
{
    VIM_INPUT_OWNER_NONE,
    VIM_INPUT_OWNER_NORMAL
} vim_input_owner_T;

typedef struct
{
    vim_input_request_phase_T	phase;
    vim_deadline_T		deadline;
    int				timedout;
    int				mapdepth;
    int				mode_deleted;
    int				shape_changed;
    vim_input_owner_T		owner;
} vim_input_request_T;

extern vim_input_request_T vim_cur_input_request;

void vim_input_request_clear(vim_input_request_T *request);
int vim_input_request_is_waiting(const vim_input_request_T *request);

/*
 * Defined reset path: abandon a suspended logical input request after
 * error unwind or when the outer driver drops the resumption.  Idles
 * the request and releases its vgetc_busy ownership.  Implemented next
 * to the vgetorpeek() wait site that owns the busy counting.
 */
void vim_input_abandon_suspended(void);

/*
 * External-driver mode switch (experiment-scoped): when set, the
 * vgetorpeek() wait site may suspend the logical request instead of
 * blocking.  Only the driver/test sets this; all blocking paths stay
 * identical when it is FALSE (the default).
 */
void vim_input_set_yield_allowed(int allowed);
int vim_input_yield_allowed(void);

/* One-shot resume token: consumed by the next vgetorpeek() entry to
 * distinguish the legitimate resumption from nested stranger reads
 * (which keep the legacy NUL-refusal while a request is suspended).
 */
void vim_input_arm_resume(void);
int vim_input_take_resume(void);

/*
 * Scoped yield permission for one read attempt, set by the
 * get_more_chars() continuation owner around its plain_vgetc() calls and
 * consumed once by the vgetorpeek() wait site that observes it.  Nested
 * evaluations never see it (their depth gate fails first), and a consumed
 * arm never outlives its read.
 *
 * Per-invocation suspension status: an owner clears stale arms, arms,
 * reads, then treats `!vim_input_take_yield_arm()` as "this read spent
 * the permission".  Suspension requires that AND a waiting request;
 * a nested/foreign read that completes synchronously returns normally
 * even while another request is WAITING (single slot is kept: such
 * reads never spend an arm they were not given).
 */
void vim_input_arm_yield(void);
int vim_input_take_yield_arm(void);
int vim_input_yield_arm_pending(void);

/*
 * Temporary experiment vehicle (event-core-exp-normal-continuation):
 * outer-loop wait fill and marker logging for the two-turn proof.
 * vim_exp_outer_wait() blocks for the next typed input exactly the way
 * the legacy wait site fills (inchar into the typebuf tail), but from
 * the outer loop so the editor C stack stays unwound.  vim_exp_logf()
 * appends a marker line to $VIM_EXP_LOG when set, otherwise silent.
 */
void vim_exp_outer_wait(vim_deadline_T deadline);
void vim_exp_logf(const char *fmt, ...);

#endif
