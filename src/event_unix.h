/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * event_unix.h: Native Unix wait provider for the generic wait contract.
 *
 * Implements vim_loop_wait() directly on poll()/select() with the same
 * observable readiness coverage as the legacy Unix wait path: terminal
 * input, Wayland, X11 clipboard, GPM mouse, XSMP, MzScheme scheduling and
 * job/channel descriptors.  Semantic work performed while waiting (clipboard
 * and session handling, channel servicing, resize/suspend handling) is
 * preserved as legacy compatibility behavior; moving it to controlled
 * dispatch belongs to later work, as do durable wakeup signaling and
 * resumable input.
 *
 * The provider derives every per-round timeout from the requested absolute
 * deadline, so EINTR and compatibility poll slices never extend the wait.
 * File descriptors and errno stay below this interface; callers only see
 * the generic READY/TIMEOUT/INTERRUPTED/ERROR result.
 */

#ifndef VIM_EVENT_UNIX_H
# define VIM_EVENT_UNIX_H

# include "event_core.h"

/*
 * Test-injectable syscall layer.  A NULL function selects the real
 * poll()/select() wrapper.  fds are pollfd arrays or fd_set triples;
 * their concrete types stay in event_unix.c (as in channel.c).  The
 * functions return the syscall result and report failures with errno,
 * exactly like the real calls, so EINTR handling is exercised faithfully.
 */
typedef int (*vim_loop_unix_poll_fn_T)(
	void *fds, int nfds, long timeout_ms, void *data);
typedef int (*vim_loop_unix_select_fn_T)(
	int nfds, void *readfds, void *writefds, void *exceptfds,
	long timeout_ms, void *data);

/* Empty initializer: no descriptors owned.  Safe to destroy. */
#define VIM_LOOP_UNIX_WAKEUP_INIT { { NULL, NULL }, -1, -1 }

/*
 * Durable Unix wakeup: a self-pipe whose read end joins the backend fd
 * set.  Signaling appends a byte; the backend drains on observation, so
 * a wake can neither block the producer (full pipe still reads ready)
 * nor get lost (bytes persist until drained).  Both ends are nonblocking
 * and close-on-exec.  Weak semantics only: a wake means reconsider Vim
 * state, never run anything.  Publish state before signaling, never after.
 */
typedef struct
{
    vim_loop_wakeup_T	wakeup;
    int			read_fd;
    int			write_fd;
} vim_loop_unix_wakeup_T;

typedef struct
{
    vim_loop_wait_provider_T provider;
    const vim_loop_clock_T	*clock;
    int			input_fd;
    vim_loop_unix_wakeup_T	*wakeup;
    vim_loop_unix_poll_fn_T poll_fn;
    void			*poll_data;
    vim_loop_unix_select_fn_T select_fn;
    void			*select_data;
} vim_loop_unix_provider_T;

/*
 * The clock and any injected functions must outlive the provider.
 * provider.wait/provider.data are set for direct use as a generic provider.
 */
void vim_loop_unix_provider_init(
	vim_loop_unix_provider_T *state,
	const vim_loop_clock_T *clock,
	int input_fd);

/*
 * Generic provider entry: implements vim_loop_wait_provider_T.wait.
 * Never invokes Vim callbacks beyond the preserved legacy compatibility
 * servicing documented above; never mutates editor state.
 */
int vim_loop_unix_wait(
	void *data,
	const vim_loop_wait_request_T *request,
	vim_loop_wait_result_T *result);

/*
 * Test-visible auxiliary-retry predicate (see event_unix.c): FALSE for
 * immediate requests and expired finite requests, TRUE otherwise.
 */
int vim_loop_unix_wait_should_retry(
	const vim_loop_clock_T *clock,
	const vim_loop_wait_request_T *request);

/*
 * Unix integration points implemented by os_unix.c beside the small static
 * state that cannot leave that file (GPM dynamic symbols, X11 shell widget,
 * signal flags).  Each is a few lines; they exist so this provider can
 * preserve the exact legacy readiness coverage without duplicating state.
 */
int vim_unix_gpm_fd(void);
int vim_unix_gpm_process(void);
void vim_unix_handle_eintr_signals(void);
void vim_unix_gpm_close(void);
int vim_unix_xterm_fd(void);

/*
 * Create the pipe.  The generic wake entry is installed so the instance
 * also serves vim_loop_wakeup().  Returns FAIL with PROVIDER when the
 * pipe or its flags cannot be established.
 */
int vim_loop_unix_wakeup_init(
	vim_loop_unix_wakeup_T *state, int *backend_error);
/* Close owned descriptors; safe on VIM_LOOP_UNIX_WAKEUP_INIT. */
void vim_loop_unix_wakeup_destroy(vim_loop_unix_wakeup_T *state);
/* Append one wake byte.  A full pipe already reads ready: still OK. */
int vim_loop_unix_wakeup_signal(void *data, int *backend_error);
/* Read end to watch, or -1 when closed. */
int vim_loop_unix_wakeup_read_fd(const vim_loop_unix_wakeup_T *state);
/* Discard pending wake bytes; used by the backend after observing one. */
void vim_loop_unix_wakeup_drain(vim_loop_unix_wakeup_T *state);
/*
 * Process-wide default instance for the RealWaitForChar() path.  Created
 * on first use; NULL when the pipe cannot be established (waits then run
 * exactly as before, just not wakeable).  Not for concurrent use.
 */
vim_loop_unix_wakeup_T *vim_loop_unix_default_wakeup(void);


#endif
