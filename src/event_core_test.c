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

    int
main(void)
{
    test_deadline_selection();
    test_empty_immediate_wait();
    test_ready_and_timeout();
    test_immediate_ready();
    test_spurious_return();
    test_controlled_result_order();
    test_legacy_results();
    test_recursive_wait_rejected();
    test_provider_failure();
    test_typebuf_invalidation();
    return 0;
}
