/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * event_unix.c: Native Unix wait provider for the generic wait contract.
 *
 * Implements vim_loop_wait() directly on poll()/select() with the same
 * observable readiness coverage as RealWaitForChar(): terminal input,
 * Wayland, X11 clipboard, GPM mouse, XSMP, MzScheme scheduling and
 * job/channel descriptors.  Compatibility servicing preserved verbatim
 * (clipboard restore/update, session handling, channel checks, resize and
 * suspend handling, sound callbacks) is LEGACY_MAY_DISPATCH debt owned by
 * later controlled-dispatch work, not something this provider understands.
 *
 * Every per-round timeout is recomputed from the requested absolute
 * deadline, so EINTR retries and channel keep-open poll slices can never
 * extend the wait.  Descriptors and errno stay below this interface.
 */

#include "vim.h"
#include "event_unix.h"

#ifdef UNIX

/*
 * Real-syscall adapters used when no test function is injected.  They
 * translate the millisecond timeout exactly like the call sites below.
 */
#ifndef HAVE_SELECT
    static int
real_unix_poll(void *fds, int nfds, long timeout_ms, void *data UNUSED)
{
    return poll((struct pollfd *)fds, (nfds_t)nfds, (int)timeout_ms);
}
#else
    static int
real_unix_select(
	int nfds, void *readfds, void *writefds, void *exceptfds,
	long timeout_ms, void *data UNUSED)
{
    struct timeval tv;
    struct timeval *tvp;

    if (timeout_ms < 0)
	tvp = NULL;
    else
    {
	tv.tv_sec = timeout_ms / 1000;
	tv.tv_usec = (timeout_ms % 1000) * (1000000 / 1000);
	tvp = &tv;
    }
    return select(nfds, (fd_set *)readfds, (fd_set *)writefds,
		  (fd_set *)exceptfds, tvp);
}
#endif

/*
 * Translate a request deadline into a per-round relative timeout, in
 * milliseconds.  0 probes once, -1 waits without a deadline.  Called on
 * every round so retries always derive from the same absolute deadline.
 */
    static long
unix_request_timeout_ms(
	const vim_loop_clock_T *clock,
	const vim_loop_wait_request_T *request)
{
    if (request->deadline.kind == VIM_DEADLINE_IMMEDIATE)
	return 0;
    if (request->deadline.kind == VIM_DEADLINE_INFINITE)
	return -1;
    return vim_deadline_time_left(clock, request->deadline);
}

    void
vim_loop_unix_provider_init(
	vim_loop_unix_provider_T *state,
	const vim_loop_clock_T *clock,
	int input_fd)
{
    state->provider.wait = vim_loop_unix_wait;
    state->provider.data = state;
    state->clock = clock;
    state->input_fd = input_fd;
    state->wakeup = NULL;
    state->poll_fn = NULL;
    state->poll_data = NULL;
    state->select_fn = NULL;
    state->select_data = NULL;
}

#ifndef HAVE_SELECT
/*
 * One poll() round set: input plus every auxiliary source the legacy path
 * watches.  Counts mirror RealWaitForChar so coverage cannot narrow.
  */
#define UNIX_POLL_EXTRA 7
/*
 * Poll-based provider core.  Timeout handling, EINTR retry and result
 * mapping are shared semantics with the select core below; only the
 * syscall and set representation differ.
 */
    static int
unix_poll_round(
	vim_loop_unix_provider_T *state,
	long timeout_ms,
	int *input_ready,
	int *other_ready,
	int *wake_fired)
{
    struct pollfd fds[UNIX_POLL_EXTRA + 3 * MAX_OPEN_CHANNELS + 2 * MAX_CLIENT_CHANNELS];
    int nfd = 0;
    int towait = (int)timeout_ms;
    int ret;
#ifdef FEAT_WAYLAND_CLIPBOARD
    int wayland_idx = -1;
#endif
#ifdef FEAT_XCLIPBOARD
    int xterm_idx = -1;
    int xterm_fd;
#endif
#ifdef FEAT_MOUSE_GPM
    int gpm_idx = -1;
    int gpm_fd;
#endif
#ifdef USE_XSMP
    int xsmp_idx = -1;
#endif
    int wake_idx = -1;
#ifdef FEAT_MZSCHEME
    int mzquantum_used = FALSE;
#endif
    vim_loop_unix_poll_fn_T poll_fn =
				state->poll_fn != NULL ? state->poll_fn : real_unix_poll;
    void *fn_data = state->poll_fn != NULL ? state->poll_data : NULL;

#ifdef FEAT_MZSCHEME
    mzvim_check_threads();
    if (mzthreads_allowed() && p_mzq > 0
				&& (timeout_ms < 0 || timeout_ms > p_mzq))
    {
	towait = (int)p_mzq;
	mzquantum_used = TRUE;
    }
#endif
    fds[0].fd = state->input_fd;
    fds[0].events = POLLIN;
    nfd = 1;
    if (state->wakeup != NULL && state->wakeup->read_fd >= 0)
    {
	wake_idx = nfd;
	fds[nfd].fd = state->wakeup->read_fd;
	fds[nfd].events = POLLIN;
	nfd++;
    }

#ifdef FEAT_WAYLAND
    {
	int wayland_fd = wayland_prepare_read();

	if (wayland_fd >= 0)
	{
#ifdef FEAT_WAYLAND_CLIPBOARD
	    wayland_idx = nfd;
#endif
	    fds[nfd].fd = wayland_fd;
	    fds[nfd].events = POLLIN;
	    nfd++;
	}
    }
#endif
#ifdef FEAT_XCLIPBOARD
    xterm_fd = vim_unix_xterm_fd();
    if (xterm_fd >= 0)
    {
	xterm_idx = nfd;
	fds[nfd].fd = xterm_fd;
	fds[nfd].events = POLLIN;
	nfd++;
    }
#endif
#ifdef FEAT_MOUSE_GPM
    gpm_fd = vim_unix_gpm_fd();
    if (gpm_fd >= 0)
    {
	gpm_idx = nfd;
	fds[nfd].fd = gpm_fd;
	fds[nfd].events = POLLIN;
	nfd++;
    }
#endif
#ifdef USE_XSMP
    if (xsmp_icefd != -1)
    {
	xsmp_idx = nfd;
	fds[nfd].fd = xsmp_icefd;
	fds[nfd].events = POLLIN;
	nfd++;
    }
#endif
#ifdef FEAT_JOB_CHANNEL
    nfd = channel_poll_setup(nfd, fds, &towait);
#endif

    ret = poll_fn(fds, nfd, towait, fn_data);
    if (ret < 0)
	return -1;
    *input_ready = ret > 0 && (fds[0].revents & POLLIN);
    *other_ready = ret > 0 && !*input_ready;

#ifdef FEAT_MZSCHEME
    if (ret == 0 && mzquantum_used)
	return 1;
#endif
#ifdef FEAT_WAYLAND
#ifdef FEAT_WAYLAND_CLIPBOARD
    if (wayland_idx >= 0)
	wayland_poll_check(fds[wayland_idx].revents);
#endif
#endif
#ifdef FEAT_XCLIPBOARD
    if (xterm_idx >= 0 && (fds[xterm_idx].revents & POLLIN))
    {
	xterm_update();
	if (--ret == 0 && !input_available())
	    return 1;
    }
#endif
#ifdef FEAT_MOUSE_GPM
    if (gpm_idx >= 0 && (fds[gpm_idx].revents & POLLIN))
    {
	if (vim_unix_gpm_process() == 0)
	    return 1;
    }
#endif
#ifdef USE_XSMP
    if (xsmp_idx >= 0 && (fds[xsmp_idx].revents & (POLLIN | POLLHUP)))
    {
	if (fds[xsmp_idx].revents & POLLIN)
	{
	    xsmp_handle_requests();
	}
	else if (fds[xsmp_idx].revents & POLLHUP)
	{
	    if (p_verbose > 0)
		verb_msg(_("XSMP lost ICE connection"));
	    xsmp_close();
	}
	if (--ret == 0)
	    return 1;
    }
#endif
#ifdef FEAT_JOB_CHANNEL
    /* Channel readiness is only reported (see other_ready); servicing
     * runs at parse_queued_messages() so no callback executes here. */
#endif
    if (wake_idx >= 0 && (fds[wake_idx].revents & POLLIN))
    {
	vim_loop_unix_wakeup_drain(state->wakeup);
	*wake_fired = TRUE;
	--ret;
    }
    return 0;
}
#endif

#ifdef HAVE_SELECT
/*
 * Select-based provider core; same contract as the poll core above.
 * The static sets spare the signal stack, as in the legacy path.
 */
    static int
unix_select_round(
	vim_loop_unix_provider_T *state,
	long timeout_ms,
	int *input_ready,
	int *other_ready,
	int *wake_fired)
{
    static fd_set rfds, wfds, efds;
    struct timeval tv;
    struct timeval *tvp;
    int maxfd;
    int ret;
#ifdef FEAT_WAYLAND
    int wayland_fd = -1;
#endif
    int wake_fd = -1;
    vim_loop_unix_select_fn_T select_fn =
			state->select_fn != NULL ? state->select_fn : real_unix_select;
    void *fn_data = state->select_fn != NULL ? state->select_data : NULL;

#ifdef FEAT_MZSCHEME
    int mzquantum_capped = FALSE;
#endif
#ifdef FEAT_MZSCHEME
    mzvim_check_threads();
    // Mirror the legacy select path (and the poll round above): an
    // indefinite wait is still capped by 'mzquantum' so MzThreads get
    // scheduled (ret == 0 then retries via the caller loop).
    if (mzthreads_allowed() && p_mzq > 0
				    && (timeout_ms < 0 || timeout_ms > p_mzq))
    {
	tv.tv_sec = p_mzq / 1000;
	tv.tv_usec = (p_mzq % 1000) * (1000000 / 1000);
	tvp = &tv;
	mzquantum_capped = TRUE;
    }
    else
#endif
    if (timeout_ms >= 0)
    {
	tv.tv_sec = timeout_ms / 1000;
	tv.tv_usec = (timeout_ms % 1000) * (1000000 / 1000);
	tvp = &tv;
    }
    else
	tvp = NULL;

    FD_ZERO(&rfds);
    FD_ZERO(&wfds);
    FD_ZERO(&efds);
    FD_SET(state->input_fd, &rfds);
#ifndef __QNX__
    FD_SET(state->input_fd, &efds);
#endif
    maxfd = state->input_fd;
    if (state->wakeup != NULL)
	wake_fd = vim_loop_unix_wakeup_read_fd(state->wakeup);
    if (wake_fd >= 0)
    {
	FD_SET(wake_fd, &rfds);
	if (maxfd < wake_fd)
	    maxfd = wake_fd;
    }

#ifdef FEAT_WAYLAND
    if ((wayland_fd = wayland_prepare_read()) >= 0)
    {
	FD_SET(wayland_fd, &rfds);
	if (maxfd < wayland_fd)
	    maxfd = wayland_fd;
    }
#endif
#ifdef FEAT_XCLIPBOARD
    {
	int xterm_fd = vim_unix_xterm_fd();

	if (xterm_fd >= 0)
	{
	    FD_SET(xterm_fd, &rfds);
	    if (maxfd < xterm_fd)
		maxfd = xterm_fd;
	    xterm_update();
	}
    }
#endif
#ifdef FEAT_MOUSE_GPM
    {
	int gpm_fd = vim_unix_gpm_fd();

	if (gpm_fd >= 0)
	{
	    FD_SET(gpm_fd, &rfds);
	    FD_SET(gpm_fd, &efds);
	    if (maxfd < gpm_fd)
		maxfd = gpm_fd;
	}
    }
#endif
#ifdef USE_XSMP
    if (xsmp_icefd != -1)
    {
	FD_SET(xsmp_icefd, &rfds);
	FD_SET(xsmp_icefd, &efds);
	if (maxfd < xsmp_icefd)
	    maxfd = xsmp_icefd;
    }
#endif
#ifdef FEAT_JOB_CHANNEL
    maxfd = channel_select_setup(maxfd, &rfds, &wfds, &tv, &tvp);
#endif

    ret = select_fn(maxfd + 1, &rfds, &wfds, &efds, tvp != NULL
					? (tv.tv_sec * 1000 + tv.tv_usec / 1000) : -1,
			fn_data);
#ifdef __TANDEM
    if (ret == -1)
    {
	FD_ZERO(&rfds);
	FD_ZERO(&efds);
	ret = 0;
    }
#endif
    if (ret < 0)
	return -1;
    *input_ready = ret > 0 && FD_ISSET(state->input_fd, &rfds);
    if (*input_ready)
	--ret;
    else if (ret > 0)
	*other_ready = TRUE;
    else
	*other_ready = FALSE;

#ifdef FEAT_MZSCHEME
    if (ret == 0 && mzquantum_capped)
	return 1;
#endif
#ifdef FEAT_WAYLAND
    if (wayland_fd != -1)
	wayland_select_check(ret > 0 && FD_ISSET(wayland_fd, &rfds));
#endif
#ifdef FEAT_XCLIPBOARD
    {
	int xterm_fd = vim_unix_xterm_fd();

	if (ret > 0 && xterm_fd >= 0 && FD_ISSET(xterm_fd, &rfds))
	{
	    xterm_update();
	    if (--ret == 0 && !input_available())
		return 1;
	}
    }
#endif
#ifdef FEAT_MOUSE_GPM
    {
	int gpm_fd = vim_unix_gpm_fd();

	if (ret > 0 && gpm_fd >= 0)
	{
	    if (FD_ISSET(gpm_fd, &efds))
		vim_unix_gpm_close();
	    else if (FD_ISSET(gpm_fd, &rfds) && vim_unix_gpm_process() == 0)
		return 1;
	}
    }
#endif
#ifdef USE_XSMP
    if (ret > 0 && xsmp_icefd != -1)
    {
	if (FD_ISSET(xsmp_icefd, &efds))
	{
	    if (p_verbose > 0)
		verb_msg(_("XSMP lost ICE connection"));
	    xsmp_close();
	    if (--ret == 0)
		return 1;
	}
	else if (FD_ISSET(xsmp_icefd, &rfds))
	{
	    xsmp_handle_requests();
	    if (--ret == 0)
		return 1;
	}
    }
#endif
#ifdef FEAT_JOB_CHANNEL
    /* Same as poll round: report readiness, service it at the safe point. */
#endif
    if (wake_fd >= 0 && ret > 0 && FD_ISSET(wake_fd, &rfds))
    {
	vim_loop_unix_wakeup_drain(state->wakeup);
	*wake_fired = TRUE;
	--ret;
    }
    return 0;
}
#endif

#if defined(FEAT_XCLIPBOARD) || defined(USE_XSMP) || defined(FEAT_MZSCHEME)
/* Mirrors the legacy recursion guard: session-manager and scheduler paths
 * can re-enter the wait through breakcheck.  Report empty rather than
 * nesting providers. */
static int unix_wait_busy = FALSE;
#define UNIX_MAY_RECURSE
#endif

/*
 * Legacy RealWaitForChar retry fidelity, test-visible: an immediate
 * request probes once (never retries on auxiliary-only rounds), a finite
 * request retries only while its absolute deadline still owns future
 * time, and an infinite request always retries.  Every per-round timeout
 * derives from the same absolute deadline, so expiry here mirrors the
 * legacy "recompute remaining, break at <= 0".
 */
    int
vim_loop_unix_wait_should_retry(
	const vim_loop_clock_T *clock,
	const vim_loop_wait_request_T *request)
{
    if (request->deadline.kind == VIM_DEADLINE_IMMEDIATE)
	return FALSE;
    if (request->deadline.kind == VIM_DEADLINE_ABSOLUTE
	    && vim_deadline_time_left(clock, request->deadline) <= 0)
	return FALSE;
    return TRUE;
}

    int
vim_loop_unix_wait(
	void *data,
	const vim_loop_wait_request_T *request,
	vim_loop_wait_result_T *result)
{
    vim_loop_unix_provider_T *state = data;
    int input_ready = FALSE;
    int other_ready = FALSE;
    int wake_fired = FALSE;
    int round;

    result->input_ready = FALSE;
    result->reasons = 0;
    result->backend_error = 0;

#ifdef UNIX_MAY_RECURSE
    if (unix_wait_busy)
	return OK;
    unix_wait_busy = TRUE;
#endif
    for (;;)
    {
	long timeout_ms = unix_request_timeout_ms(state->clock, request);

#ifdef HAVE_SELECT
	round = unix_select_round(state, timeout_ms, &input_ready,
					&other_ready, &wake_fired);
#else
	round = unix_poll_round(state, timeout_ms, &input_ready,
					&other_ready, &wake_fired);
#endif
	if (round < 0)
	{
#ifdef EINTR
	    if (errno == EINTR)
	    {
		vim_unix_handle_eintr_signals();
		continue;
	    }
#endif
	    result->reasons = VIM_LOOP_WAIT_ERROR;
	    result->backend_error = VIM_LOOP_ERROR_PROVIDER;
#ifdef UNIX_MAY_RECURSE
	    unix_wait_busy = FALSE;
#endif
	    return FAIL;
	}
	if (round > 0)
	{
#if defined(FEAT_CLIENTSERVER) && defined(FEAT_X11)
	    if (clientserver_method == CLIENTSERVER_METHOD_X11
						&& server_waiting())
		break;
#endif
	    /* Legacy RealWaitForChar fidelity (see
	     * vim_loop_unix_wait_should_retry): an auxiliary-only round
	     * retries only while the request still owns future time. */
	    if (!vim_loop_unix_wait_should_retry(state->clock, request))
		break;
	    continue;
	}
	break;
    }
#ifdef UNIX_MAY_RECURSE
    unix_wait_busy = FALSE;
#endif
    /* Explicit result construction, not last-writer-wins: a consumed wake
     * obliges the caller to reconsider published state even when ordinary
     * input is also available, so INTERRUPTED is preserved independently
     * of input_ready.  The two facts are orthogonal and the result model
     * carries both. */
    result->input_ready = input_ready;
    if (wake_fired || (!input_ready && other_ready))
	result->reasons = VIM_LOOP_WAIT_INTERRUPTED;
    return OK;
}
#endif
/*
 * Wakeup lifecycle.  The pipe is the durability: bytes persist until
 * drained, so a signal can never slip between publishing state and the
 * next wait.  Nonblocking ends keep signal and drain from ever sleeping;
 * close-on-exec keeps the descriptors out of child processes.
 */
    int
vim_loop_unix_wakeup_init(vim_loop_unix_wakeup_T *state, int *backend_error)
{
    int fds[2];

    if (backend_error != NULL)
	*backend_error = 0;
    state->wakeup.wake = vim_loop_unix_wakeup_signal;
    state->wakeup.data = state;
    state->read_fd = -1;
    state->write_fd = -1;
    if (pipe(fds) != 0)
    {
	if (backend_error != NULL)
	    *backend_error = VIM_LOOP_ERROR_PROVIDER;
	return FAIL;
    }
    state->read_fd = fds[0];
    state->write_fd = fds[1];
    if (fcntl(state->read_fd, F_SETFL, O_NONBLOCK) != 0
	    || fcntl(state->write_fd, F_SETFL, O_NONBLOCK) != 0)
    {
	vim_loop_unix_wakeup_destroy(state);
	if (backend_error != NULL)
	    *backend_error = VIM_LOOP_ERROR_PROVIDER;
	return FAIL;
    }
#ifdef HAVE_FD_CLOEXEC
    {
	int flags = fcntl(state->read_fd, F_GETFD, 0);

	if (flags >= 0)
	    (void)fcntl(state->read_fd, F_SETFD, flags | FD_CLOEXEC);
	flags = fcntl(state->write_fd, F_GETFD, 0);
	if (flags >= 0)
	    (void)fcntl(state->write_fd, F_SETFD, flags | FD_CLOEXEC);
    }
#endif
    return OK;
}

    void
vim_loop_unix_wakeup_destroy(vim_loop_unix_wakeup_T *state)
{
    if (state->read_fd >= 0)
    {
	close(state->read_fd);
	state->read_fd = -1;
    }
    if (state->write_fd >= 0)
    {
	close(state->write_fd);
	state->write_fd = -1;
    }
}

    int
vim_loop_unix_wakeup_signal(void *data, int *backend_error)
{
    vim_loop_unix_wakeup_T *state = data;
    char_u byte_in = (char_u)'x';

    if (state == NULL || state->write_fd < 0)
    {
	if (backend_error != NULL)
	    *backend_error = VIM_LOOP_ERROR_PROVIDER;
	return FAIL;
    }
    if (write(state->write_fd, &byte_in, 1) == 1)
	return OK;
    if (errno == EAGAIN)
	/* The pipe already holds an unread wake: still woken. */
	return OK;
#ifdef EWOULDBLOCK
    if (errno == EWOULDBLOCK)
	/* Same as EAGAIN on systems that distinguish them. */
	return OK;
#endif
    if (backend_error != NULL)
	*backend_error = VIM_LOOP_ERROR_PROVIDER;
    return FAIL;
}

    int
vim_loop_unix_wakeup_read_fd(const vim_loop_unix_wakeup_T *state)
{
    return state->read_fd;
}

    void
vim_loop_unix_wakeup_drain(vim_loop_unix_wakeup_T *state)
{
    char_u buf[64];
    int i;

    if (state->read_fd < 0)
	return;
    for (i = 0; i < 64; ++i)
    {
	if (read(state->read_fd, buf, sizeof(buf)) <= 0)
	    break;
    }
}

    vim_loop_unix_wakeup_T *
vim_loop_unix_default_wakeup(void)
{
    static vim_loop_unix_wakeup_T wakeup = VIM_LOOP_UNIX_WAKEUP_INIT;
    static int wakeup_inited = FALSE;
    int backend_error = 0;

    if (!wakeup_inited)
    {
	if (vim_loop_unix_wakeup_init(&wakeup, &backend_error) != OK)
	    return NULL;
	wakeup_inited = TRUE;
    }
    return &wakeup;
}
