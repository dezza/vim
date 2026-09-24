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

#endif
