/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * event_core.c: Internal typed wait and deadline interface.
 */

#include "vim.h"
#include "event_core.h"

    static vim_msec_T
monotonic_now(void *data UNUSED)
{
#ifdef MSWIN
    LARGE_INTEGER counter;
    LARGE_INTEGER frequency;

    if (!QueryPerformanceCounter(&counter)
	    || !QueryPerformanceFrequency(&frequency)
	    || frequency.QuadPart <= 0)
	return (vim_msec_T)GetTickCount();
    return (vim_msec_T)(counter.QuadPart / frequency.QuadPart) * 1000
	+ (vim_msec_T)(counter.QuadPart % frequency.QuadPart) * 1000
						 / frequency.QuadPart;
#else
# if defined(HAVE_CLOCK_GETTIME) && defined(CLOCK_MONOTONIC)
    struct timespec monotonic;

    if (clock_gettime(CLOCK_MONOTONIC, &monotonic) == 0)
	return (vim_msec_T)monotonic.tv_sec * 1000
					+ monotonic.tv_nsec / 1000000;
# endif
# ifdef HAVE_GETTIMEOFDAY
    struct timeval wall;

    // Fallback only: some supported systems lack a monotonic clock.
    if (gettimeofday(&wall, NULL) == 0)
	return (vim_msec_T)wall.tv_sec * 1000 + wall.tv_usec / 1000;
# endif
    // Last-resort wall-clock fallback; resolution is one second.
    time_t wall_seconds = time(NULL);

    if (wall_seconds == (time_t)-1)
	return 0;
    return (vim_msec_T)wall_seconds * 1000;
#endif
}

    const vim_loop_clock_T *
vim_loop_monotonic_clock(void)
{
    static const vim_loop_clock_T clock = { monotonic_now, NULL };

    return &clock;
}

    vim_deadline_T
vim_deadline_from_timeout(const vim_loop_clock_T *clock, long timeout)
{
    vim_deadline_T deadline;

    if (timeout < 0)
    {
	deadline.kind = VIM_DEADLINE_INFINITE;
	deadline.at = 0;
    }
    else if (timeout == 0)
    {
	deadline.kind = VIM_DEADLINE_IMMEDIATE;
	deadline.at = 0;
    }
    else
    {
	vim_msec_T now = clock->now(clock->data);

	deadline.kind = VIM_DEADLINE_ABSOLUTE;
	if ((vim_msec_T)timeout > UVARNUM_MAX - now)
	    deadline.at = UVARNUM_MAX;
	else
	    deadline.at = now + (vim_msec_T)timeout;
    }
    return deadline;
}

    vim_deadline_T
vim_deadline_min(
	const vim_loop_clock_T *clock UNUSED,
	vim_deadline_T a,
	vim_deadline_T b)
{
    /* INFINITE never expires: anything else beats it.  All other kinds
     * carry their expiry in .at (IMMEDIATE is at == 0, expired ABSOLUTE
     * sorts by its timestamp like any other): the smaller stamp expires
     * first, with no clock read. */
    if (a.kind == VIM_DEADLINE_INFINITE)
	return b;
    if (b.kind == VIM_DEADLINE_INFINITE)
	return a;
    return a.at <= b.at ? a : b;
}

    long
vim_deadline_time_left(
	const vim_loop_clock_T *clock,
	vim_deadline_T deadline)
{
    vim_msec_T now;
    vim_msec_T left;

    if (deadline.kind == VIM_DEADLINE_IMMEDIATE)
	return 0;
    if (deadline.kind == VIM_DEADLINE_INFINITE)
	return -1;

    now = clock->now(clock->data);
    if (now >= deadline.at)
	return 0;
    left = deadline.at - now;
    return left > (vim_msec_T)LONG_MAX ? LONG_MAX : (long)left;
}

    void
vim_loop_init(
	vim_loop_T *loop,
	const vim_loop_clock_T *clock,
	const vim_loop_wait_provider_T *provider)
{
    loop->clock = clock;
    loop->provider = provider;
    loop->waiting = FALSE;
}

    static void
clear_wait_result(vim_loop_wait_result_T *result)
{
    result->input_ready = FALSE;
    result->reasons = 0;
    result->backend_error = 0;
}

/*
 * Acquire observations from a callback-free provider.  A provider may report
 * input together with timeout or another reason.  This operation does not run
 * Vim callbacks or mutate editor state and must not be called recursively.
 */
    int
vim_loop_wait(
	vim_loop_T *loop,
	const vim_loop_wait_request_T *request,
	vim_loop_wait_result_T *result)
{
    vim_loop_wait_request_T effective = *request;
    unsigned pre_reasons = 0;
    int status;

    clear_wait_result(result);
    if (loop->waiting)
    {
	result->reasons = VIM_LOOP_WAIT_ERROR;
	result->backend_error = VIM_LOOP_ERROR_RECURSIVE;
	return FAIL;
    }

    if (vim_deadline_time_left(loop->clock, effective.deadline) == 0)
    {
	pre_reasons |= VIM_LOOP_WAIT_TIMEOUT;
	effective.deadline.kind = VIM_DEADLINE_IMMEDIATE;
	effective.deadline.at = 0;
    }

    loop->waiting = TRUE;
    status = loop->provider->wait(loop->provider->data, &effective, result);
    loop->waiting = FALSE;
    result->reasons |= pre_reasons;

    if (status == FAIL)
    {
	result->reasons |= VIM_LOOP_WAIT_ERROR;
	if (result->backend_error == 0)
	    result->backend_error = VIM_LOOP_ERROR_PROVIDER;
    }
    if (vim_deadline_time_left(loop->clock, request->deadline) == 0)
	result->reasons |= VIM_LOOP_WAIT_TIMEOUT;
    return status;
}

    int
vim_loop_wakeup(const vim_loop_wakeup_T *wakeup, int *backend_error)
{
    int status;

    if (backend_error != NULL)
	*backend_error = 0;
    if (wakeup == NULL || wakeup->wake == NULL)
    {
	if (backend_error != NULL)
	    *backend_error = VIM_LOOP_ERROR_PROVIDER;
	return FAIL;
    }
    status = wakeup->wake(wakeup->data, backend_error);
    if (status == FAIL && backend_error != NULL && *backend_error == 0)
	*backend_error = VIM_LOOP_ERROR_PROVIDER;
    return status;
}

/*
 * Wrap a current callback-capable input wait without claiming conformance.
 * The old timeout is passed through unchanged to preserve backend policy.
 */
    void
vim_loop_legacy_wait(
	const vim_loop_clock_T *clock,
	int (*wait_func)(long timeout, int *interrupted, int ignore_input),
	long timeout,
	int *interrupted,
	int ignore_input,
	vim_loop_wait_result_T *result)
{
    vim_deadline_T deadline = vim_deadline_from_timeout(clock, timeout);
    int wait_status;

    clear_wait_result(result);
    wait_status = wait_func(timeout, interrupted, ignore_input);
    result->input_ready = wait_status > 0;
    result->reasons = VIM_LOOP_WAIT_LEGACY_MAY_DISPATCH;
    if (wait_status < 0)
    {
	result->reasons |= VIM_LOOP_WAIT_ERROR;
	result->backend_error = wait_status;
    }
    if (interrupted != NULL && *interrupted)
	result->reasons |= VIM_LOOP_WAIT_INTERRUPTED;
    if (vim_deadline_time_left(clock, deadline) == 0)
	result->reasons |= VIM_LOOP_WAIT_TIMEOUT;
    else if (!result->input_ready
			&& (result->reasons & (VIM_LOOP_WAIT_INTERRUPTED
					   | VIM_LOOP_WAIT_ERROR)) == 0)
	result->reasons |= VIM_LOOP_WAIT_AUXILIARY;
}
