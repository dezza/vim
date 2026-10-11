/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * event_core_test.c: Deterministic tests for event_core.c.
 */

#undef NDEBUG
#include <assert.h>

// Must include main.c because it contains much more than just main().
#define NO_VIM_MAIN
#include "main.c"
#include "event_core.h"
#include "event_input.h"

#define FAKE_STEP_COUNT 8

typedef struct
{
    vim_msec_T	now;
} fake_clock_T;

typedef struct
{
    vim_loop_wait_result_T result;
    vim_msec_T		 advance;
    int			 status;
} fake_step_T;

typedef struct
{
    fake_clock_T		 *clock;
    fake_step_T		 steps[FAKE_STEP_COUNT];
    vim_loop_wait_request_T requests[FAKE_STEP_COUNT];
    int			 step_count;
    int			 next_step;
} fake_provider_T;

    static vim_msec_T
fake_now(void *data)
{
    return ((fake_clock_T *)data)->now;
}

    static void
fake_add_step(
	fake_provider_T *fake,
	int input_ready,
	unsigned reasons,
	vim_msec_T advance,
	int status)
{
    fake_step_T *step;

    assert(fake->step_count < FAKE_STEP_COUNT);
    step = &fake->steps[fake->step_count++];
    step->result.input_ready = input_ready;
    step->result.reasons = reasons;
    step->result.backend_error = 0;
    step->advance = advance;
    step->status = status;
}

    static int
fake_wait(
	void *data,
	const vim_loop_wait_request_T *request,
	vim_loop_wait_result_T *result)
{
    fake_provider_T *fake = data;
    fake_step_T *step;

    assert(fake->next_step < fake->step_count);
    fake->requests[fake->next_step] = *request;
    step = &fake->steps[fake->next_step++];
    fake->clock->now += step->advance;
    *result = step->result;
    return step->status;
}

    static void
init_fake(
	fake_clock_T *fake_clock,
	vim_loop_clock_T *clock,
	fake_provider_T *fake,
	vim_loop_wait_provider_T *provider,
	vim_loop_T *loop,
	vim_msec_T now)
{
    vim_memset(fake, 0, sizeof(*fake));
    fake_clock->now = now;
    fake->clock = fake_clock;
    clock->now = fake_now;
    clock->data = fake_clock;
    provider->wait = fake_wait;
    provider->data = fake;
    vim_loop_init(loop, clock, provider);
}

    static void
test_deadline_selection(void)
{
    fake_clock_T fake_clock = { 100 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_deadline_T deadline;

    deadline = vim_deadline_from_timeout(&clock, -1);
    assert(deadline.kind == VIM_DEADLINE_INFINITE);
    assert(vim_deadline_time_left(&clock, deadline) == -1);

    deadline = vim_deadline_from_timeout(&clock, 0);
    assert(deadline.kind == VIM_DEADLINE_IMMEDIATE);
    assert(vim_deadline_time_left(&clock, deadline) == 0);

    deadline = vim_deadline_from_timeout(&clock, 25);
    assert(deadline.kind == VIM_DEADLINE_ABSOLUTE);
    assert(deadline.at == 125);
    assert(vim_deadline_time_left(&clock, deadline) == 25);
    fake_clock.now = 125;
    assert(vim_deadline_time_left(&clock, deadline) == 0);

    fake_clock.now = UVARNUM_MAX - 5;
    deadline = vim_deadline_from_timeout(&clock, 10);
    assert(deadline.at == UVARNUM_MAX);
}

    /*
     * S3 regression: vim_deadline_min() orders by value, never by two
     * clock samples.  Two close ABSOLUTE deadlines must keep their
     * timestamp order even when the clock advances between any reads;
     * the old double time_left() comparison could invert them.
     */
    static void
test_deadline_min_ordering(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_deadline_T early, late, inf, imm, won;

    early = vim_deadline_from_timeout(&clock, 100);   // at 1100
    late = vim_deadline_from_timeout(&clock, 101);    // at 1101
    inf = vim_deadline_from_timeout(&clock, -1);
    imm = vim_deadline_from_timeout(&clock, 0);

    /* Advancing clock between the comparisons must not matter. */
    fake_clock.now = 1099;
    won = vim_deadline_min(&clock, early, late);
    assert(won.at == early.at);
    fake_clock.now = 1100;
    won = vim_deadline_min(&clock, late, early);
    assert(won.at == early.at);
    /* Expired ABSOLUTE still sorts before live ABSOLUTE. */
    fake_clock.now = 5000;
    won = vim_deadline_min(&clock, early, late);
    assert(won.at == early.at);

    assert(vim_deadline_min(&clock, inf, late).at == late.at);
    assert(vim_deadline_min(&clock, early, inf).at == early.at);
    assert(vim_deadline_min(&clock, imm, late).kind
						== VIM_DEADLINE_IMMEDIATE);
    assert(vim_deadline_min(&clock, late, imm).kind
						== VIM_DEADLINE_IMMEDIATE);
}

    static void
test_empty_immediate_wait(void)
{
    fake_clock_T fake_clock;
    vim_loop_clock_T clock;
    fake_provider_T fake;
    vim_loop_wait_provider_T provider;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;

    init_fake(&fake_clock, &clock, &fake, &provider, &loop, 100);
    fake_add_step(&fake, FALSE, 0, 0, OK);
    request.deadline = vim_deadline_from_timeout(&clock, 0);
    request.ignore_input = FALSE;
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(fake.next_step == 1);
    assert(fake.requests[0].deadline.kind == VIM_DEADLINE_IMMEDIATE);
    assert(!result.input_ready);
    assert(result.reasons == VIM_LOOP_WAIT_TIMEOUT);
}

    static void
test_ready_and_timeout(void)
{
    fake_clock_T fake_clock;
    vim_loop_clock_T clock;
    fake_provider_T fake;
    vim_loop_wait_provider_T provider;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;

    init_fake(&fake_clock, &clock, &fake, &provider, &loop, 200);
    fake_add_step(&fake, TRUE, 0, 10, OK);
    request.deadline = vim_deadline_from_timeout(&clock, 10);
    request.ignore_input = TRUE;
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(fake.requests[0].deadline.kind == VIM_DEADLINE_ABSOLUTE);
    assert(fake.requests[0].deadline.at == 210);
    assert(fake.requests[0].ignore_input);
    assert(result.input_ready);
    assert(result.reasons == VIM_LOOP_WAIT_TIMEOUT);
}

    static void
test_immediate_ready(void)
{
    fake_clock_T fake_clock;
    vim_loop_clock_T clock;
    fake_provider_T fake;
    vim_loop_wait_provider_T provider;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;

    init_fake(&fake_clock, &clock, &fake, &provider, &loop, 250);
    fake_add_step(&fake, TRUE, 0, 0, OK);
    request.deadline = vim_deadline_from_timeout(&clock, 0);
    request.ignore_input = FALSE;
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(result.input_ready);
    assert(result.reasons == VIM_LOOP_WAIT_TIMEOUT);
}

    static void
test_spurious_return(void)
{
    fake_clock_T fake_clock;
    vim_loop_clock_T clock;
    fake_provider_T fake;
    vim_loop_wait_provider_T provider;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;

    init_fake(&fake_clock, &clock, &fake, &provider, &loop, 275);
    fake_add_step(&fake, FALSE, 0, 0, OK);
    request.deadline = vim_deadline_from_timeout(&clock, -1);
    request.ignore_input = FALSE;
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(!result.input_ready);
    assert(result.reasons == 0);
    assert(fake_clock.now == 275);
}

    static void
test_controlled_result_order(void)
{
    fake_clock_T fake_clock;
    vim_loop_clock_T clock;
    fake_provider_T fake;
    vim_loop_wait_provider_T provider;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;

    init_fake(&fake_clock, &clock, &fake, &provider, &loop, 300);
    fake_add_step(&fake, FALSE, VIM_LOOP_WAIT_AUXILIARY, 1, OK);
    fake_add_step(&fake, TRUE, 0, 0, OK);
    request.deadline = vim_deadline_from_timeout(&clock, -1);
    request.ignore_input = FALSE;

    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(!result.input_ready);
    assert(result.reasons == VIM_LOOP_WAIT_AUXILIARY);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(result.input_ready);
    assert(result.reasons == 0);
    assert(fake.next_step == 2);
}

static fake_clock_T *legacy_clock;
static vim_msec_T legacy_advance;
static int legacy_status;
static int legacy_interrupt;
static int legacy_calls;
static long legacy_timeout;

    static int
fake_legacy_wait(long timeout, int *interrupted, int ignore_input UNUSED)
{
    ++legacy_calls;
    legacy_timeout = timeout;
    legacy_clock->now += legacy_advance;
    if (interrupted != NULL)
	*interrupted = legacy_interrupt;
    return legacy_status;
}

    static void
test_legacy_results(void)
{
    fake_clock_T fake_clock = { 400 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_wait_result_T result;
    int interrupted = FALSE;

    legacy_clock = &fake_clock;
    legacy_advance = 5;
    legacy_status = FALSE;
    legacy_interrupt = FALSE;
    legacy_calls = 0;
    vim_loop_legacy_wait(&clock, fake_legacy_wait, 20, &interrupted,
							FALSE, &result);
    assert(legacy_calls == 1);
    assert(legacy_timeout == 20);
    assert(!result.input_ready);
    assert(result.reasons == (VIM_LOOP_WAIT_AUXILIARY
				  | VIM_LOOP_WAIT_LEGACY_MAY_DISPATCH));

    legacy_advance = 15;
    legacy_status = TRUE;
    vim_loop_legacy_wait(&clock, fake_legacy_wait, 15, &interrupted,
							FALSE, &result);
    assert(result.input_ready);
    assert(result.reasons == (VIM_LOOP_WAIT_TIMEOUT
				  | VIM_LOOP_WAIT_LEGACY_MAY_DISPATCH));

    legacy_advance = 0;
    legacy_status = FALSE;
    legacy_interrupt = TRUE;
    vim_loop_legacy_wait(&clock, fake_legacy_wait, -1, &interrupted,
							FALSE, &result);
    assert(!result.input_ready);
    assert(result.reasons == (VIM_LOOP_WAIT_INTERRUPTED
				  | VIM_LOOP_WAIT_LEGACY_MAY_DISPATCH));

    interrupted = FALSE;
    legacy_interrupt = FALSE;
    legacy_status = -7;
    vim_loop_legacy_wait(&clock, fake_legacy_wait, -1, &interrupted,
							FALSE, &result);
    assert(!result.input_ready);
    assert(result.reasons == (VIM_LOOP_WAIT_ERROR
				  | VIM_LOOP_WAIT_LEGACY_MAY_DISPATCH));
    assert(result.backend_error == -7);
}

typedef struct
{
    vim_loop_T			*loop;
    vim_loop_wait_request_T	request;
    vim_loop_wait_result_T	nested_result;
    int				nested_status;
} recursive_provider_T;

    static int
recursive_wait(
	void *data,
	const vim_loop_wait_request_T *request UNUSED,
	vim_loop_wait_result_T *result)
{
    recursive_provider_T *recursive = data;

    recursive->nested_status = vim_loop_wait(recursive->loop,
				 &recursive->request, &recursive->nested_result);
    result->input_ready = FALSE;
    result->reasons = VIM_LOOP_WAIT_AUXILIARY;
    result->backend_error = 0;
    return OK;
}

    static void
test_recursive_wait_rejected(void)
{
    fake_clock_T fake_clock = { 500 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    recursive_provider_T recursive;
    vim_loop_wait_provider_T provider = { recursive_wait, &recursive };
    vim_loop_T loop;
    vim_loop_wait_result_T result;

    recursive.request.deadline = vim_deadline_from_timeout(&clock, -1);
    recursive.request.ignore_input = FALSE;
    recursive.loop = &loop;
    vim_loop_init(&loop, &clock, &provider);
    assert(vim_loop_wait(&loop, &recursive.request, &result) == OK);
    assert(result.reasons == VIM_LOOP_WAIT_AUXILIARY);
    assert(recursive.nested_status == FAIL);
    assert(recursive.nested_result.reasons == VIM_LOOP_WAIT_ERROR);
    assert(recursive.nested_result.backend_error == VIM_LOOP_ERROR_RECURSIVE);
}

    static void
test_provider_failure(void)
{
    fake_clock_T fake_clock;
    vim_loop_clock_T clock;
    fake_provider_T fake;
    vim_loop_wait_provider_T provider;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;

    init_fake(&fake_clock, &clock, &fake, &provider, &loop, 600);
    fake_add_step(&fake, FALSE, 0, 0, FAIL);
    request.deadline = vim_deadline_from_timeout(&clock, -1);
    request.ignore_input = FALSE;
    assert(vim_loop_wait(&loop, &request, &result) == FAIL);
    assert(result.reasons == VIM_LOOP_WAIT_ERROR);
    assert(result.backend_error == VIM_LOOP_ERROR_PROVIDER);
}

    static int
change_typebuf_wait(
	long timeout UNUSED,
	int *interrupted UNUSED,
	int ignore_input UNUSED)
{
    ++typebuf.tb_change_cnt;
    return TRUE;
}

    static void
test_typebuf_invalidation(void)
{
    int old_change_count = typebuf.tb_change_cnt;

    assert(inchar_loop(NULL, 0, 0, old_change_count,
					change_typebuf_wait, NULL) == 0);
    assert(typebuf.tb_change_cnt == old_change_count + 1);
    typebuf.tb_change_cnt = old_change_count;
}

#ifdef UNIX
/*
 * Deterministic Unix provider tests.  Real pipes give the provider valid
 * descriptors; a fake clock plus injected syscall functions control time
 * and interruption without sleeping or signaling.
 */
#include "event_unix.h"

typedef struct
{
    long		seen[4];
    int			seen_count;
    int			fail_errno;
    int			fail_times;
    fake_clock_T	*clock;
    long		clock_advance;
} mock_syscall_T;

    static int
mock_select(
	int nfds UNUSED,
	void *readfds UNUSED,
	void *writefds UNUSED,
	void *exceptfds UNUSED,
	long timeout_ms,
	void *data)
{
    mock_syscall_T *mock = data;

    if (mock->seen_count < 4)
	mock->seen[mock->seen_count++] = timeout_ms;
    if (mock->clock != NULL)
	mock->clock->now += (vim_msec_T)mock->clock_advance;
    if (mock->fail_times > 0)
    {
	--mock->fail_times;
	errno = mock->fail_errno;
	return -1;
    }
    return 0;
}

    static void
init_unix_pipe(int *read_fd, int *write_fd)
{
    int fds[2];

    assert(pipe(fds) == 0);
    *read_fd = fds[0];
    *write_fd = fds[1];
}

    static void
test_unix_immediate_empty(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    int read_fd, write_fd;

    init_unix_pipe(&read_fd, &write_fd);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    vim_loop_init(&loop, &clock, &unix_state.provider);
    request.deadline = vim_deadline_from_timeout(&clock, 0);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(!result.input_ready);
    close(read_fd);
    close(write_fd);
}

    static void
test_unix_immediate_ready(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    int read_fd, write_fd;
    char_u byte_in = (char_u)'x';
    char_u byte_out = 0;

    init_unix_pipe(&read_fd, &write_fd);
    assert(write(write_fd, &byte_in, 1) == 1);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    vim_loop_init(&loop, &clock, &unix_state.provider);
    request.deadline = vim_deadline_from_timeout(&clock, 0);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(result.input_ready);
    assert(read(read_fd, &byte_out, 1) == 1);
    assert(byte_out == byte_in);
    close(read_fd);
    close(write_fd);
}

    static void
test_unix_finite_ready(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    int read_fd, write_fd;
    char_u byte_in = (char_u)'x';
    char_u byte_out = 0;

    init_unix_pipe(&read_fd, &write_fd);
    assert(write(write_fd, &byte_in, 1) == 1);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    vim_loop_init(&loop, &clock, &unix_state.provider);
    request.deadline = vim_deadline_from_timeout(&clock, 1000);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(result.input_ready);
    assert(read(read_fd, &byte_out, 1) == 1);
    close(read_fd);
    close(write_fd);
}

    static void
test_unix_infinite_ready(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    int read_fd, write_fd;
    char_u byte_in = (char_u)'x';
    char_u byte_out = 0;

    init_unix_pipe(&read_fd, &write_fd);
    assert(write(write_fd, &byte_in, 1) == 1);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    vim_loop_init(&loop, &clock, &unix_state.provider);
    request.deadline = vim_deadline_from_timeout(&clock, -1);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(result.input_ready);
    assert(read(read_fd, &byte_out, 1) == 1);
    close(read_fd);
    close(write_fd);
}

    static void
test_unix_eintr_keeps_deadline(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    mock_syscall_T mock;
    int read_fd, write_fd;

    init_unix_pipe(&read_fd, &write_fd);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    vim_memset(&mock, 0, sizeof(mock));
    mock.clock = &fake_clock;
    mock.clock_advance = 20;
    mock.fail_errno = EINTR;
    mock.fail_times = 1;
    unix_state.select_fn = mock_select;
    unix_state.select_data = &mock;
    vim_loop_init(&loop, &clock, &unix_state.provider);
    request.deadline = vim_deadline_from_timeout(&clock, 50);
    assert(request.deadline.at == 1050);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(mock.seen_count == 2);
    assert(mock.seen[0] == 50);
    assert(mock.seen[1] == 30);
    assert(!result.input_ready);
    close(read_fd);
    close(write_fd);
}

    /*
     * C11 regression: auxiliary-only rounds retry only while the request
     * owns future time.  Immediate probes once; an expired finite
     * deadline stops; live finite and infinite retry.  Before the fix the
     * wait loop retried unboundedly for immediate/expired requests when
     * an auxiliary source kept consuming rounds.
     */
    static void
test_unix_retry_bounds(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_wait_request_T request;

    request.deadline = vim_deadline_from_timeout(&clock, 0);
    assert(request.deadline.kind == VIM_DEADLINE_IMMEDIATE);
    assert(!vim_loop_unix_wait_should_retry(&clock, &request));

    request.deadline = vim_deadline_from_timeout(&clock, 1000);
    assert(vim_loop_unix_wait_should_retry(&clock, &request));
    fake_clock.now += 1000;
    assert(!vim_loop_unix_wait_should_retry(&clock, &request));
    fake_clock.now += 5000;
    assert(!vim_loop_unix_wait_should_retry(&clock, &request));

    request.deadline = vim_deadline_from_timeout(&clock, -1);
    assert(request.deadline.kind == VIM_DEADLINE_INFINITE);
    assert(vim_loop_unix_wait_should_retry(&clock, &request));
}

    static void
test_unix_provider_error(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    mock_syscall_T mock;
    int read_fd, write_fd;

    init_unix_pipe(&read_fd, &write_fd);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    vim_memset(&mock, 0, sizeof(mock));
    mock.fail_errno = EINVAL;
    mock.fail_times = 1;
    unix_state.select_fn = mock_select;
    unix_state.select_data = &mock;
    vim_loop_init(&loop, &clock, &unix_state.provider);
    request.deadline = vim_deadline_from_timeout(&clock, -1);
    assert(vim_loop_wait(&loop, &request, &result) == FAIL);
    assert(result.reasons & VIM_LOOP_WAIT_ERROR);
    assert(result.backend_error == VIM_LOOP_ERROR_PROVIDER);
    close(read_fd);
    close(write_fd);
}
    static void
test_unix_wakeup_lifecycle(void)
{
    vim_loop_unix_wakeup_T wakeup = VIM_LOOP_UNIX_WAKEUP_INIT;
    int backend_error = 0;
    int flags;

    assert(wakeup.read_fd < 0 && wakeup.write_fd < 0);
    vim_loop_unix_wakeup_destroy(&wakeup);
    assert(wakeup.read_fd < 0 && wakeup.write_fd < 0);
    assert(vim_loop_unix_wakeup_init(&wakeup, &backend_error) == OK);
    assert(backend_error == 0);
    assert(wakeup.read_fd >= 0 && wakeup.write_fd >= 0);
    assert(wakeup.read_fd != wakeup.write_fd);
    assert(wakeup.wakeup.wake == vim_loop_unix_wakeup_signal);
    assert(wakeup.wakeup.data == &wakeup);
    flags = fcntl(wakeup.read_fd, F_GETFL, 0);
    assert(flags >= 0 && (flags & O_NONBLOCK) != 0);
    flags = fcntl(wakeup.write_fd, F_GETFL, 0);
    assert(flags >= 0 && (flags & O_NONBLOCK) != 0);
#ifdef HAVE_FD_CLOEXEC
    flags = fcntl(wakeup.read_fd, F_GETFD, 0);
    assert(flags >= 0 && (flags & FD_CLOEXEC) != 0);
    flags = fcntl(wakeup.write_fd, F_GETFD, 0);
    assert(flags >= 0 && (flags & FD_CLOEXEC) != 0);
#endif
    assert(vim_loop_unix_wakeup_read_fd(&wakeup) == wakeup.read_fd);
    vim_loop_unix_wakeup_destroy(&wakeup);
    assert(wakeup.read_fd < 0 && wakeup.write_fd < 0);
    assert(vim_loop_wakeup(&wakeup.wakeup, &backend_error) == FAIL);
    assert(backend_error == VIM_LOOP_ERROR_PROVIDER);
}

    static void
test_unix_wakeup_signal_before_wait(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_unix_wakeup_T wakeup = VIM_LOOP_UNIX_WAKEUP_INIT;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    int backend_error = 0;
    int read_fd, write_fd;

    assert(vim_loop_unix_wakeup_init(&wakeup, &backend_error) == OK);
    init_unix_pipe(&read_fd, &write_fd);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    unix_state.wakeup = &wakeup;
    vim_loop_init(&loop, &clock, &unix_state.provider);
    assert(vim_loop_wakeup(&wakeup.wakeup, &backend_error) == OK);
    request.deadline = vim_deadline_from_timeout(&clock, 5000);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(!result.input_ready);
    assert(result.reasons & VIM_LOOP_WAIT_INTERRUPTED);
    close(read_fd);
    close(write_fd);
    vim_loop_unix_wakeup_destroy(&wakeup);
}

    static void
test_unix_wakeup_with_input(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_unix_wakeup_T wakeup = VIM_LOOP_UNIX_WAKEUP_INIT;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    int backend_error = 0;
    int read_fd, write_fd;
    char_u byte_in = (char_u)'x';
    char_u byte_out = 0;

    assert(vim_loop_unix_wakeup_init(&wakeup, &backend_error) == OK);
    init_unix_pipe(&read_fd, &write_fd);
    assert(write(write_fd, &byte_in, 1) == 1);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    unix_state.wakeup = &wakeup;
    vim_loop_init(&loop, &clock, &unix_state.provider);
    assert(vim_loop_wakeup(&wakeup.wakeup, &backend_error) == OK);
    request.deadline = vim_deadline_from_timeout(&clock, 5000);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(result.input_ready);
    assert(result.reasons & VIM_LOOP_WAIT_INTERRUPTED);
    assert(read(read_fd, &byte_out, 1) == 1);
    assert(byte_out == byte_in);
    request.deadline = vim_deadline_from_timeout(&clock, 0);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(!result.input_ready);
    assert((result.reasons & VIM_LOOP_WAIT_INTERRUPTED) == 0);
    close(read_fd);
    close(write_fd);
    vim_loop_unix_wakeup_destroy(&wakeup);
}

    static void
test_unix_wakeup_drained(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_unix_wakeup_T wakeup = VIM_LOOP_UNIX_WAKEUP_INIT;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    int backend_error = 0;
    int read_fd, write_fd;

    assert(vim_loop_unix_wakeup_init(&wakeup, &backend_error) == OK);
    init_unix_pipe(&read_fd, &write_fd);
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    unix_state.wakeup = &wakeup;
    vim_loop_init(&loop, &clock, &unix_state.provider);
    assert(vim_loop_wakeup(&wakeup.wakeup, &backend_error) == OK);
    request.deadline = vim_deadline_from_timeout(&clock, 5000);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(result.reasons & VIM_LOOP_WAIT_INTERRUPTED);
    request.deadline = vim_deadline_from_timeout(&clock, 0);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(!result.input_ready);
    assert((result.reasons & VIM_LOOP_WAIT_INTERRUPTED) == 0);
    close(read_fd);
    close(write_fd);
    vim_loop_unix_wakeup_destroy(&wakeup);
}

    static void
test_unix_wakeup_pipe_full(void)
{
    vim_loop_unix_wakeup_T wakeup = VIM_LOOP_UNIX_WAKEUP_INIT;
    int backend_error = 0;
    int i;

    assert(vim_loop_unix_wakeup_init(&wakeup, &backend_error) == OK);
    for (i = 0; i < 256; ++i)
    {
	char_u chunk[4096];

	vim_memset(chunk, 'x', sizeof(chunk));
	if (write(wakeup.write_fd, chunk, sizeof(chunk)) <= 0)
	    break;
    }
    assert(vim_loop_wakeup(&wakeup.wakeup, &backend_error) == OK);
    assert(backend_error == 0);
    vim_loop_unix_wakeup_drain(&wakeup);
    assert(vim_loop_wakeup(&wakeup.wakeup, &backend_error) == OK);
    vim_loop_unix_wakeup_destroy(&wakeup);
}

    static void
test_unix_wakeup_null_normalized(void)
{
    int backend_error = 0;

    assert(vim_loop_wakeup(NULL, &backend_error) == FAIL);
    assert(backend_error == VIM_LOOP_ERROR_PROVIDER);
}

#endif

#ifdef FEAT_JOB_CHANNEL
    static void
test_channel_service_ready_noop(void)
{
    /* No channels are open here: must return promptly without blocking.
     * Zero-timeout servicing is structural; a hang would fail the run. */
    channel_service_ready();
}
#if defined(UNIX) && defined(FEAT_JOB_CHANNEL)
    static void
test_channel_dispatch_location(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_loop_unix_provider_T unix_state;
    vim_loop_T loop;
    vim_loop_wait_request_T request;
    vim_loop_wait_result_T result;
    channel_T *channel;
    int fds[2];
    int read_fd, write_fd;

    init_unix_pipe(&read_fd, &write_fd);
    assert(pipe(fds) == 0);
    assert(write(fds[1], "x\n", 2) == 2);
    channel = add_channel();
    assert(channel != NULL);
    channel->ch_part[PART_SOCK].ch_fd = fds[0];
    vim_loop_unix_provider_init(&unix_state, &clock, read_fd);
    vim_loop_init(&loop, &clock, &unix_state.provider);
    request.deadline = vim_deadline_from_timeout(&clock, 1000);
    assert(vim_loop_wait(&loop, &request, &result) == OK);
    assert(!result.input_ready);
    assert(result.reasons & VIM_LOOP_WAIT_INTERRUPTED);
    assert(!channel_any_readahead());
    channel_service_ready();
    assert(channel_any_readahead());
    channel_service_ready();
    assert(channel_any_readahead());
    /* ch_close_part() closes the descriptor; the channel struct itself is
     * left for process teardown, as the deferred free pass never runs in
     * this unit binary. */
    ch_close_part(channel, PART_SOCK);
    close(fds[1]);
    close(read_fd);
    close(write_fd);
}
#endif
#endif

    static void
test_input_wait_deadlines(void)
{
    fake_clock_T fake_clock = { 1000 };
    vim_loop_clock_T clock = { fake_now, &fake_clock };
    vim_input_wait_T described;
    int save_timeout = p_timeout;
    int save_ttimeout = p_ttimeout;
    long save_tm = p_tm;
    long save_ttm = p_ttm;

    p_timeout = FALSE;
    p_ttimeout = FALSE;
    p_tm = 1000;
    p_ttm = 100;
    vim_input_describe_wait(&clock, FALSE, FALSE, 0, &described);
    assert(described.deadline.kind == VIM_DEADLINE_IMMEDIATE);
    assert(described.wait_ms == 0);
    vim_input_describe_wait(&clock, TRUE, FALSE, 0, &described);
    assert(described.deadline.kind == VIM_DEADLINE_INFINITE);
    assert(described.wait_ms == -1L);
    vim_input_describe_wait(&clock, TRUE, TRUE, 0, &described);
    assert(described.deadline.kind == VIM_DEADLINE_INFINITE);
    p_timeout = TRUE;
    vim_input_describe_wait(&clock, TRUE, TRUE, 0, &described);
    assert(described.deadline.kind == VIM_DEADLINE_ABSOLUTE);
    assert(described.deadline.at == 2000);
    assert(described.wait_ms == 1000);
    p_timeout = FALSE;
    p_ttimeout = TRUE;
    vim_input_describe_wait(&clock, TRUE, TRUE, KEYLEN_PART_KEY, &described);
    assert(described.deadline.kind == VIM_DEADLINE_ABSOLUTE);
    assert(described.deadline.at == 1100);
    assert(described.wait_ms == 100);
    p_ttm = -1;
    vim_input_describe_wait(&clock, TRUE, TRUE, KEYLEN_PART_KEY, &described);
    assert(described.deadline.kind == VIM_DEADLINE_ABSOLUTE);
    assert(described.deadline.at == 2000);
    assert(described.wait_ms == 1000);
    p_timeout = save_timeout;
    p_ttimeout = save_ttimeout;
    p_tm = save_tm;
    p_ttm = save_ttm;
}

    static void
test_input_request_lifecycle(void)
{
    vim_input_request_T request;

    vim_input_request_clear(&request);
    assert(!vim_input_request_is_waiting(&request));
    request.phase = VIM_INPUT_REQUEST_WAITING;
    assert(vim_input_request_is_waiting(&request));
    vim_input_request_clear(&request);
    assert(!vim_input_request_is_waiting(&request));
    assert(request.deadline.kind == VIM_DEADLINE_IMMEDIATE);
    assert(request.timedout == FALSE);
    assert(request.mapdepth == 0);
}

    static void
test_input_yield_tokens(void)
{
    vim_input_set_yield_allowed(FALSE);
    assert(!vim_input_yield_allowed());
    vim_input_set_yield_allowed(TRUE);
    assert(vim_input_yield_allowed());
    vim_input_set_yield_allowed(FALSE);
    assert(!vim_input_take_yield_arm());
    vim_input_arm_yield();
    assert(vim_input_take_yield_arm());
    assert(!vim_input_take_yield_arm());
    assert(!vim_input_take_resume());
    vim_input_arm_resume();
    assert(vim_input_take_resume());
    assert(!vim_input_take_resume());
    vim_normal_arm_resume();
    assert(vim_normal_take_resume());
    assert(!vim_normal_take_resume());
}

    static tabpage_T *yield_save_curtab;
    static win_T *yield_save_curwin;
    static char_u *yield_save_p_pt;
    static char_u *yield_save_p_cpo;

    /* Minimal valid environment for ordinary vgetc() calls, which assume
     * editor objects this standalone binary never creates.  Test-only;
     * production behavior is untouched. */
    static void
yield_harness_setup(void)
{
    /* vgetc() consults popup state through curtab: stub tab so
     * popup_no_mapping() can run; nothing here creates windows. */
    yield_save_curtab = curtab;
    curtab = ALLOC_CLEAR_ONE(tabpage_T);
    assert(curtab != NULL);
    /* vgetorpeek() snapshots curwin->w_wcol/w_wrow before waiting:
     * stub window; nothing here positions a cursor. */
    yield_save_curwin = curwin;
    curwin = ALLOC_CLEAR_ONE(win_T);
    assert(curwin != NULL);
    /* handle_mapping() and check_termcode() read 'pastetoggle' and
     * 'cpoptions', which stay NULL without option init: empty defaults. */
    yield_save_p_pt = p_pt;
    yield_save_p_cpo = p_cpo;
    p_pt = (char_u *)"";
    p_cpo = (char_u *)"";
    vim_input_request_clear(&vim_cur_input_request);
}

    static void
yield_harness_teardown(void)
{
    vim_input_request_clear(&vim_cur_input_request);
    p_pt = yield_save_p_pt;
    p_cpo = yield_save_p_cpo;
    vim_free(curwin);
    curwin = yield_save_curwin;
    vim_free(curtab);
    curtab = yield_save_curtab;
}

    static void
test_input_yield_resume(void)
{
    int c;

    yield_harness_setup();
    assert(typebuf.tb_len == 0);
    vim_input_set_yield_allowed(TRUE);
    vim_input_arm_yield();
    c = plain_vgetc();
    assert(c == NUL);
    assert(vim_input_request_is_waiting(&vim_cur_input_request));
    assert(vgetc_busy == 1);
    assert(vim_cur_input_request.deadline.kind == VIM_DEADLINE_INFINITE);
    ins_typebuf((char_u *)"x", 0, 0, TRUE, FALSE);
    vim_input_arm_resume();
    c = plain_vgetc();
    assert(c == 'x');
    assert(!vim_input_request_is_waiting(&vim_cur_input_request));
    assert(vgetc_busy == 0);
    vim_input_set_yield_allowed(FALSE);
    /* FLUSH_MINIMAL: FLUSH_INPUT polls the real keyboard with inchar(),
     * which divides by the screen size and crashes headless (SIGFPE with
     * Rows/Columns == 0).  Minimal flush only resets the typebuf. */
    flush_buffers(FLUSH_MINIMAL);
    yield_harness_teardown();
}

    /*
     * C5 regression: per-invocation suspension status.  While an outer
     * request is WAITING, a nested/foreign read (here under
     * ex_normal_busy, as callbacks use) that synchronously consumes
     * input must return that input normally instead of being confused
     * by the process-global WAITING predicate into NUL.  Before the
     * fix, vgetc() discarded the consumed character; the outer request
     * must stay suspended and resume correctly afterwards.
     */
    static void
test_input_nested_read_during_wait(void)
{
    int c, c2, c3;
    int save_ex_normal_busy = ex_normal_busy;

    yield_harness_setup();
    assert(typebuf.tb_len == 0);
    vim_input_set_yield_allowed(TRUE);

    /* Outer request suspends with no input (spends its arm). */
    (void)vim_input_take_yield_arm();
    vim_input_arm_yield();
    c = plain_vgetc();
    assert(c == NUL);
    assert(!vim_input_yield_arm_pending());
    assert(vim_input_request_is_waiting(&vim_cur_input_request));
    assert(vgetc_busy == 1);

    /* Nested read consumes available input and returns it normally,
     * even though the outer request is WAITING. */
    ex_normal_busy = 1;
    ins_typebuf((char_u *)"y", 0, 0, TRUE, FALSE);
    c2 = plain_vgetc();
    ex_normal_busy = save_ex_normal_busy;
    assert(c2 == 'y');
    assert(vim_input_request_is_waiting(&vim_cur_input_request));
    assert(vgetc_busy == 1);

    /* The outer request still owns its suspension and resumes. */
    ins_typebuf((char_u *)"z", 0, 0, TRUE, FALSE);
    vim_input_arm_resume();
    c3 = plain_vgetc();
    assert(c3 == 'z');
    assert(!vim_input_request_is_waiting(&vim_cur_input_request));
    assert(vgetc_busy == 0);

    vim_input_set_yield_allowed(FALSE);
    flush_buffers(FLUSH_MINIMAL);
    yield_harness_teardown();
}

    static void
test_input_abandon_suspended(void)
{
    int c;

    /* A fresh turn must never inherit a half-held logical request:
     * abandon (error unwind, dropped resumption) idles the request,
     * releases busy ownership and discards Normal slots, so the next
     * fresh read starts clean instead of refusing all input. */
    yield_harness_setup();
    vim_input_set_yield_allowed(TRUE);
    vim_input_arm_yield();
    c = plain_vgetc();
    assert(c == NUL);
    assert(vim_input_request_is_waiting(&vim_cur_input_request));
    assert(vgetc_busy == 1);
    vim_input_abandon_suspended();
    vim_normal_discard_continuation();
    assert(!vim_input_request_is_waiting(&vim_cur_input_request));
    assert(vgetc_busy == 0);
    assert(!vim_normal_continuation_active());
    ins_typebuf((char_u *)"y", 0, 0, TRUE, FALSE);
    c = plain_vgetc();
    assert(c == 'y');
    assert(!vim_input_request_is_waiting(&vim_cur_input_request));
    assert(vgetc_busy == 0);
    vim_input_set_yield_allowed(FALSE);
    flush_buffers(FLUSH_MINIMAL);
    yield_harness_teardown();
}

    /*
     * Resume validation must reject a turn that carries no Normal record
     * to resume: with a clean state (no waiting lower WAIT) and, more
     * pointedly, while the input layer holds a WAIT but the Normal
     * continuation records were never created (missing-record).  The
     * driver cancels on FALSE instead of dispatching a phantom read.
     */
    static void
test_normal_resume_validate_missing(void)
{
    oparg_T oa;
    int c;

    vim_memset(&oa, 0, sizeof(oa));
    oa.op_type = OP_NOP;

    /* Clean state: nothing waiting, no records. */
    yield_harness_setup();
    assert(!vim_normal_continuation_active());
    assert(!vim_normal_resume_validate(&oa));

    /* Lower WAIT held but no Normal record was ever created: the
     * missing-record case must not validate either. */
    vim_input_set_yield_allowed(TRUE);
    vim_input_arm_yield();
    c = plain_vgetc();
    assert(c == NUL);
    assert(vim_input_request_is_waiting(&vim_cur_input_request));
    assert(!vim_normal_continuation_active());
    assert(!vim_normal_resume_validate(&oa));

    /* Abandon idles the request again; validation stays FALSE. */
    vim_input_abandon_suspended();
    vim_normal_discard_continuation();
    assert(!vim_normal_resume_validate(&oa));

    vim_input_set_yield_allowed(FALSE);
    flush_buffers(FLUSH_MINIMAL);
    yield_harness_teardown();
}

    /*
     * bufref_valid() must never validate a dangling buffer pointer: the
     * free-epoch fast path, the list-membership fallback with the buffer
     * number, and the address-reuse trap are exercised deterministically
     * by controlling the captured epoch and the list instead of relying
     * on allocator luck.
     */
    static void
test_bufref_free_epoch_and_reuse(void)
{
    buf_T *holder;
    bufref_T ref;
    buf_T *save_lastbuf;

    holder = ALLOC_CLEAR_ONE(buf_T);
    assert(holder != NULL);
    holder->b_fnum = 42;
    save_lastbuf = lastbuf;

    /* No list membership: the epoch fast path validates. */
    set_bufref(&ref, holder);
    assert(ref.br_buf == holder);
    assert(ref.br_fnum == 42);
    assert(bufref_valid(&ref));

    /* Advance the captured epoch behind the global one, as one
     * intervening free_buffer() would: the fallback needs list
     * membership now. */
    ++ref.br_buf_free_count;
    assert(!bufref_valid(&ref));

    /* Same buffer still listed, number intact: validates. */
    lastbuf = holder;
    assert(bufref_valid(&ref));

    /* Freed address reused by a different buffer: same pointer, listed,
     * but the number no longer matches: must not validate. */
    holder->b_fnum = 77;
    assert(!bufref_valid(&ref));

    /* No-dependency marker: NULL buffer, used by the continuation
     * record while no operator is pending. */
    set_bufref(&ref, NULL);
    assert(ref.br_buf == NULL);

    lastbuf = save_lastbuf;
    vim_free(holder);
}

    /*
     * The driver itself must refuse to dispatch when the records it
     * would resume are missing: validator alone proves the predicate,
     * this proves the turn cancels exactly once (EXP ABANDON) instead
     * of running a phantom read, drops the pending operator/register
     * plus finish_op, and falls through without RESUME or EXEC.
     * noexmode short-circuits the fresh path before any dispatch so the
     * test observes rejection deterministically against stub state.
     */
    static void
test_driver_turn_resume_missing_records(void)
{
    vim_editor_driver_T driver;
    int save_exmode;
    long save_redrawing;
    vim_editor_turn_result_T res;
    FILE *fp;
    char line[256];
    int abandon = 0;
    int resume = 0;
    int exec = 0;
    static const char logpath[] = "evcore_drvturn.log";

    yield_harness_setup();
    vim_editor_driver_init(&driver, FALSE, TRUE);
    driver.oa.op_type = OP_DELETE;
    driver.oa.regname = 'a';
    driver.resuming = TRUE;
    finish_op = TRUE;

    assert(setenv("VIM_EXP_LOG", logpath, 1) == 0);
    (void)remove(logpath);

    save_exmode = exmode_active;
    exmode_active = EXMODE_VIM;
    /* Stub state has no screen or options: keep setcursor() a no-op. */
    save_redrawing = RedrawingDisabled;
    RedrawingDisabled = 1;
    res = vim_editor_driver_turn(&driver);
    RedrawingDisabled = save_redrawing;
    exmode_active = save_exmode;

    assert(res == VIM_EDITOR_DONE);
    assert(!driver.resuming);
    assert(driver.oa.op_type == OP_NOP);
    assert(driver.oa.regname == NUL);
    assert(!finish_op);

    fp = fopen(logpath, "r");
    assert(fp != NULL);
    while (fgets(line, sizeof(line), fp) != NULL)
    {
	if (strncmp(line, "EXP ABANDON", 11) == 0)
	    ++abandon;
	else if (strncmp(line, "EXP RESUME", 10) == 0)
	    ++resume;
	else if (strncmp(line, "EXP EXEC", 8) == 0)
	    ++exec;
    }
    fclose(fp);
    assert(abandon == 1 && resume == 0 && exec == 0);

    unsetenv("VIM_EXP_LOG");
    (void)remove(logpath);
    vim_editor_driver_destroy(&driver);
    flush_buffers(FLUSH_MINIMAL);
    yield_harness_teardown();
}

    /*
     * The driver must release an actually held lower WAIT when the
     * records are invalid: same rejection as the missing-record case,
     * but starting with the input layer holding a live suspended read.
     * After the turn the request is idle again (its held busy count
     * released), exactly one ABANDON is logged, and the pending
     * operator is dropped without dispatch.
     */
    static void
test_driver_turn_resume_releases_held_wait(void)
{
    vim_editor_driver_T driver;
    int save_exmode;
    long save_redrawing;
    vim_editor_turn_result_T res;
    FILE *fp;
    char line[256];
    int abandon = 0;
    int resume = 0;
    int exec = 0;
    int c;
    static const char logpath[] = "evcore_drvwait.log";

    yield_harness_setup();
    vim_editor_driver_init(&driver, FALSE, TRUE);
    driver.oa.op_type = OP_DELETE;
    driver.resuming = TRUE;

    /* Hold a real lower WAIT with no Normal record behind it. */
    vim_input_set_yield_allowed(TRUE);
    vim_input_arm_yield();
    c = plain_vgetc();
    assert(c == NUL);
    assert(vim_input_request_is_waiting(&vim_cur_input_request));

    assert(setenv("VIM_EXP_LOG", logpath, 1) == 0);
    (void)remove(logpath);

    save_exmode = exmode_active;
    exmode_active = EXMODE_VIM;
    save_redrawing = RedrawingDisabled;
    RedrawingDisabled = 1;
    res = vim_editor_driver_turn(&driver);
    RedrawingDisabled = save_redrawing;
    exmode_active = save_exmode;

    assert(res == VIM_EDITOR_DONE);
    assert(!driver.resuming);
    assert(!vim_input_request_is_waiting(&vim_cur_input_request));
    assert(driver.oa.op_type == OP_NOP);

    fp = fopen(logpath, "r");
    assert(fp != NULL);
    while (fgets(line, sizeof(line), fp) != NULL)
    {
	if (strncmp(line, "EXP ABANDON", 11) == 0)
	    ++abandon;
	else if (strncmp(line, "EXP RESUME", 10) == 0)
	    ++resume;
	else if (strncmp(line, "EXP EXEC", 8) == 0)
	    ++exec;
    }
    fclose(fp);
    assert(abandon == 1 && resume == 0 && exec == 0);

    unsetenv("VIM_EXP_LOG");
    (void)remove(logpath);
    vim_editor_driver_destroy(&driver);
    vim_input_set_yield_allowed(FALSE);
    flush_buffers(FLUSH_MINIMAL);
    yield_harness_teardown();
}

    int
main(void)
{
    test_input_yield_resume();
    test_input_nested_read_during_wait();
    test_input_abandon_suspended();
    test_normal_resume_validate_missing();
    test_bufref_free_epoch_and_reuse();
    test_driver_turn_resume_missing_records();
    test_driver_turn_resume_releases_held_wait();
    test_deadline_selection();
    test_deadline_min_ordering();
    test_empty_immediate_wait();
    test_ready_and_timeout();
    test_immediate_ready();
    test_spurious_return();
    test_controlled_result_order();
    test_legacy_results();
    test_recursive_wait_rejected();
    test_provider_failure();
    test_typebuf_invalidation();
    test_input_wait_deadlines();
    test_input_request_lifecycle();
    test_input_yield_tokens();
#ifdef UNIX
    test_unix_immediate_empty();
    test_unix_immediate_ready();
    test_unix_finite_ready();
    test_unix_infinite_ready();
    test_unix_eintr_keeps_deadline();
    test_unix_provider_error();
    test_unix_retry_bounds();
    test_unix_wakeup_lifecycle();
    test_unix_wakeup_signal_before_wait();
    test_unix_wakeup_with_input();
    test_unix_wakeup_drained();
    test_unix_wakeup_pipe_full();
    test_unix_wakeup_null_normalized();
#endif
#ifdef FEAT_JOB_CHANNEL
    test_channel_service_ready_noop();
    test_channel_dispatch_location();
#endif
    return 0;
}
