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
