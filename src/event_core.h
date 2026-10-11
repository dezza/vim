/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * event_core.h: Internal typed wait and deadline interface.
 */

#ifndef VIM_EVENT_CORE_H
# define VIM_EVENT_CORE_H

typedef uvarnumber_T vim_msec_T;

typedef enum
{
    VIM_DEADLINE_IMMEDIATE,
    VIM_DEADLINE_INFINITE,
    VIM_DEADLINE_ABSOLUTE,
} vim_deadline_kind_T;

typedef struct
{
    vim_deadline_kind_T	kind;
    vim_msec_T		at;
} vim_deadline_T;

typedef struct
{
    vim_msec_T	(*now)(void *data);
    void	*data;
} vim_loop_clock_T;

typedef struct
{
    vim_deadline_T	deadline;
    int			ignore_input;
} vim_loop_wait_request_T;

# define VIM_LOOP_WAIT_TIMEOUT		0x01
# define VIM_LOOP_WAIT_AUXILIARY	0x02
# define VIM_LOOP_WAIT_INTERRUPTED	0x04
# define VIM_LOOP_WAIT_ERROR		0x08
# define VIM_LOOP_WAIT_LEGACY_MAY_DISPATCH 0x10

# define VIM_LOOP_ERROR_RECURSIVE	(-1)
# define VIM_LOOP_ERROR_PROVIDER	(-2)

typedef struct
{
    int		input_ready;
    unsigned	reasons;
    int		backend_error;
} vim_loop_wait_result_T;

/*
 * A conforming provider only acquires observations.  It must not invoke Vim
 * callbacks or mutate editor state.  Immediate and expired requests must not
 * block; an empty result is a valid spurious return.  Input readiness and
 * completion reasons are independent.
 */
typedef struct
{
    int	(*wait)(void *data, const vim_loop_wait_request_T *request,
					vim_loop_wait_result_T *result);
    void	*data;
} vim_loop_wait_provider_T;

/*
 * The caller owns this state and the borrowed clock/provider.  Both borrowed
 * objects must outlive it.  Deadline helpers invoke only clock->now(), which
 * must not invoke backend/Vim callbacks, recurse into the loop, or mutate
 * editor state.  The helpers mutate no state.  vim_loop_init() invokes no
 * callback and mutates only the supplied state.
 */
typedef struct
{
    const vim_loop_clock_T		*clock;
    const vim_loop_wait_provider_T	*provider;
    int					waiting;
} vim_loop_T;

const vim_loop_clock_T *vim_loop_monotonic_clock(void);
vim_deadline_T vim_deadline_from_timeout(
				const vim_loop_clock_T *clock, long timeout);
long vim_deadline_time_left(
			 const vim_loop_clock_T *clock, vim_deadline_T deadline);
/* Earlier of two deadlines (IMMEDIATE beats ABSOLUTE beats INFINITE;
 * earlier ABSOLUTE beats later ABSOLUTE).  Pure value comparison:
 * ordering two ABSOLUTE deadlines compares their timestamps directly
 * and reads no clock, so an advancing clock cannot misorder them. */
vim_deadline_T vim_deadline_min(
			 const vim_loop_clock_T *clock UNUSED,
			 vim_deadline_T a, vim_deadline_T b);
void vim_loop_init(vim_loop_T *loop, const vim_loop_clock_T *clock,
				 const vim_loop_wait_provider_T *provider);

/*
 * vim_loop_wait() invokes provider->wait(), may mutate provider state and the
 * loop's recursion guard, and writes result.  A conforming provider invokes no
 * Vim callback and cannot recursively call vim_loop_wait().
 */
int vim_loop_wait(vim_loop_T *loop, const vim_loop_wait_request_T *request,
					vim_loop_wait_result_T *result);

/*
 * Minimal wake contract for PR03: a wake only asks an in-progress or future
 * wait to return so the caller re-examines already-published Vim state.
 * It runs nothing and delivers no event.  A backend reports FAIL with
 * backend_error 0 only when it cannot say more; that normalizes to
 * PROVIDER here so every failure carries a reason.
 */
typedef struct
{
    int	(*wake)(void *data, int *backend_error);
    void	*data;
} vim_loop_wakeup_T;

int vim_loop_wakeup(const vim_loop_wakeup_T *wakeup, int *backend_error);

/*
 * Compatibility only: wait_func may invoke backend and Vim callbacks, recurse,
 * and mutate editor state.  It does not mutate event-core state.
 */
void vim_loop_legacy_wait(
	const vim_loop_clock_T *clock,
	int (*wait_func)(long timeout, int *interrupted, int ignore_input),
	long timeout,
	int *interrupted,
	int ignore_input,
	vim_loop_wait_result_T *result);

#endif
