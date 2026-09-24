/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * event_input.c: See event_input.h.
 */

#include "vim.h"
#include "event_input.h"

    void
vim_input_describe_wait(const vim_loop_clock_T *clock, int advance,
					int has_input, int keylen,
					vim_input_wait_T *result)
{
    if (!advance)
    {
	result->deadline.kind = VIM_DEADLINE_IMMEDIATE;
	result->deadline.at = 0;
	result->wait_ms = 0;
	return;
    }
    if (!has_input
	    || !(p_timeout || (p_ttimeout && keylen == KEYLEN_PART_KEY)))
    {
	result->deadline.kind = VIM_DEADLINE_INFINITE;
	result->deadline.at = 0;
	result->wait_ms = -1L;
	return;
    }
    if (keylen == KEYLEN_PART_KEY && p_ttm >= 0)
    {
	result->deadline = vim_deadline_from_timeout(clock, p_ttm);
	result->wait_ms = p_ttm;
    }
    else
    {
	result->deadline = vim_deadline_from_timeout(clock, p_tm);
	result->wait_ms = p_tm;
    }
}

vim_input_request_T vim_cur_input_request = {VIM_INPUT_REQUEST_IDLE};

static int input_yield_allowed = FALSE;
static int input_resume_armed = FALSE;
static int input_yield_armed = FALSE;

    void
vim_input_set_yield_allowed(int allowed)
{
    input_yield_allowed = allowed != 0;
}

    int
vim_input_yield_allowed(void)
{
    return input_yield_allowed;
}

    void
vim_input_arm_resume(void)
{
    input_resume_armed = TRUE;
}

    int
vim_input_take_resume(void)
{
    int armed = input_resume_armed;

    input_resume_armed = FALSE;
    return armed;
}

    void
vim_input_arm_yield(void)
{
    input_yield_armed = TRUE;
}

    int
vim_input_take_yield_arm(void)
{
    int armed = input_yield_armed;

    input_yield_armed = FALSE;
    return armed;
}

    int
vim_input_yield_arm_pending(void)
{
    return input_yield_armed;
}

    void
vim_input_request_clear(vim_input_request_T *request)
{
    request->phase = VIM_INPUT_REQUEST_IDLE;
    request->deadline.kind = VIM_DEADLINE_IMMEDIATE;
    request->deadline.at = 0;
    request->timedout = FALSE;
    request->mapdepth = 0;
    request->mode_deleted = FALSE;
    request->shape_changed = FALSE;
    request->owner = VIM_INPUT_OWNER_NONE;
}

    int
vim_input_request_is_waiting(const vim_input_request_T *request)
{
    return request->phase == VIM_INPUT_REQUEST_WAITING;
}

/*
 * Temporary experiment vehicle (event-core-exp-normal-continuation):
 * append a marker line for the integration proof.  Silent unless
 * $VIM_EXP_LOG names a file.  Never affects editor behavior.
 */
    void
vim_exp_logf(const char *fmt, ...)
{
    const char *path = getenv("VIM_EXP_LOG");
    FILE *fp;
    va_list ap;

    if (path == NULL || *path == NUL)
	return;
    fp = fopen(path, "a");
    if (fp == NULL)
	return;
    va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fputc('\n', fp);
    fclose(fp);
}
