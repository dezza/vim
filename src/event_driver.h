/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * event_driver.h: Persistent top-level editor driver.
 *
 * One bounded editor turn per call, so a future external owner (such as
 * a GLib main loop) can schedule Vim without owning Vim's stack.  The
 * storage stays valid across turns; current_oap always points at live
 * storage while a driver is active.  Abnormal control flow recovery
 * (X11 SETJMP) stays with the caller.  With allow_blocking FALSE the
 * turn reports VIM_EDITOR_NEED_INPUT instead of entering dispatch that
 * would block on missing input; deeper synchronous input waits inside
 * commands remain documented islands, not resumable continuations.
 */

#ifndef VIM_EVENT_DRIVER_H
# define VIM_EVENT_DRIVER_H

# include "event_core.h"

typedef enum
{
    VIM_EDITOR_CONTINUE,
    VIM_EDITOR_NEED_INPUT,
    VIM_EDITOR_WAIT,
    VIM_EDITOR_DONE
} vim_editor_turn_result_T;

typedef struct
{
    oparg_T	oa;
    oparg_T	*prev_oap;
    volatile int previous_got_int;
    int		cmdwin;
    int		allow_blocking;
    int		noexmode;
    /* Set by the driver to resume a suspended Normal input continuation
     * on the next turn; consumed by that turn.  EXPERIMENTAL. */
    int		resuming;
    /* Valid only when the last turn returned VIM_EDITOR_WAIT. */
    vim_deadline_T	wait_deadline;
} vim_editor_driver_T;

void vim_editor_driver_init(vim_editor_driver_T *driver,
						int cmdwin, int noexmode);
vim_editor_turn_result_T vim_editor_driver_turn(
						vim_editor_driver_T *driver);
void vim_editor_driver_destroy(vim_editor_driver_T *driver);

#endif
