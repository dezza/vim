#ifndef VIM_GUI_GTK_HOST_H
#define VIM_GUI_GTK_HOST_H

/* Dispatch a single editor from one-shot sources on GTK's default context. */

static GMainLoop *outer;
static guint dispatch_id;
static gboolean entered;
static gboolean await_dialog;
static gboolean closing, close_request;
static guint64 epoch UNUSED, live_dialog;
static int settled, result;

#include "gui_gtk_stack.h"

    static gboolean
editor_dispatch(gpointer unused UNUSED)
{
    dispatch_id = 0;
    if (entered || g_main_depth() != 1)
        g_error("recursive editor dispatch");
    entered = TRUE;
    enter_editor();
    entered = FALSE;
    if (finished)
    {
        g_main_loop_quit(outer);
    }
    return G_SOURCE_REMOVE;
}

    static void
schedule_editor(void)
{
    if (!finished && !entered && outer && !dispatch_id)
        dispatch_id = g_idle_add_full(G_PRIORITY_DEFAULT, editor_dispatch,
                NULL, NULL);
}

    void
gui_host_input(void)
{
    if (!await_dialog)
        schedule_editor();
}

    static void
gui_host_run(void)
{
    if (outer || g_main_depth())
        g_error("invalid host entry");
    outer = g_main_loop_new(NULL, FALSE);

    schedule_editor();
    g_main_loop_run(outer);
    g_main_loop_unref(outer);
    outer = NULL;
}

typedef struct
{
    void (*run)(void *, int);
    void *payload;
} notice_T;

static GQueue notices, transfers;
static int retiring;

    static void
post_notice(GQueue *queue, void (*run)(void *, int), void *payload)
{
    if (retiring)
    {
        run(payload, TRUE);
        return;
    }
    notice_T *item = g_new(notice_T, 1);

    item->run = run;
    item->payload = payload;
    g_queue_push_tail(queue, item);
}

    void
gui_host_post(void (*run)(void *, int), void *payload)
{
    post_notice(&notices, run, payload);
    gui_host_input();
}

// The requester can be waiting for us while a modal window is open.
// Only transfers may wake a modal wait, never arbitrary editor callbacks.
    void
gui_host_transfer(void (*run)(void *, int), void *payload)
{
    post_notice(&transfers, run, payload);
    schedule_editor();
}

    static void
drain_notices(GQueue *queue, int cancel)
{
    guint count = queue->length;

    while (count-- && !g_queue_is_empty(queue))
    {
        notice_T *item = g_queue_pop_head(queue);

        item->run(item->payload, cancel);
        g_free(item);
    }
}

    void
gui_host_drain(int cancel)
{
    retiring |= cancel;
    drain_notices(&transfers, cancel);
    drain_notices(&notices, cancel);
}

// Unlike a close request, loss of the native window cannot be vetoed.
// Preserve unsaved data on the editor stack, after any modal handlers retire.
    static void
preserve_window_loss(void)
{
    full_screen = FALSE;
    gui.in_use = FALSE;
    gui_host_drain(TRUE);
#ifdef FEAT_JOB_CHANNEL
    gui_host_cancel_io();
#endif
#ifdef FEAT_TIMERS
    f_timer_stopall(NULL, NULL);
#endif
    vim_strncpy(IObuff,
            (char_u *)_("Vim: Main window unexpectedly destroyed\n"),
            IOSIZE - 1);
    preserve_exit();
}

    static void
park_editor(gboolean dialog_wait)
{
    if (!entered || g_main_depth() != 1)
        g_error("yield outside editor source");
    await_dialog = dialog_wait;
    // A transfer posted by the editor itself cannot have scheduled a wake.
    if ((dialog_wait || !closing) && g_queue_is_empty(&transfers))
        suspend_editor();
    if (closing && !dialog_wait)
        preserve_window_loss();
    drain_notices(&transfers, closing || retiring || textlock);
}

static guint resume_id, idle_id;

    static gboolean
resume_editor(gpointer id)
{
    *(guint *)id = 0;
    gui_host_input();
    return G_SOURCE_REMOVE;
}

    int
gui_host_pause(int ms)
{
    if (!outer || !entered || await_dialog || closing || exiting
            || resume_id || g_main_depth() != 1)
        return FALSE;
    // Let idle work run first, without waiting forever for a quiet loop.
    if (ms == 0)
        idle_id = g_idle_add(resume_editor, &idle_id);
    resume_id = g_timeout_add(ms == 0 ? 1 : ms, resume_editor, &resume_id);
    park_editor(FALSE);
    if (idle_id)
    {
        g_source_remove(idle_id);
        idle_id = 0;
    }
    if (resume_id)
    {
        g_source_remove(resume_id);
        resume_id = 0;
    }
    return TRUE;
}

    void
gui_host_breakcheck(void)
{
    static gint64 next;

    if (outer && g_get_monotonic_time() >= next && gui_host_pause(0))
        next = g_get_monotonic_time() + 5000;
}

// Yield to the existing owner for ready work only.  Do not iterate GTK
// recursively from an editor update or wait for future keyboard input.
    static void
host_update(void)
{
    if (entered && !await_dialog && !vim_is_input_buf_full()
            && g_main_context_pending(NULL))
        gui_host_pause(0);
}

// A close belongs to the blocked editor, not to the next Normal command.
// After a veto continue the same read unless its context was replaced.
    static int
service_close(void)
{
    static int active;
    bufref_T ref;
    int winid;

    if (!close_request || active || closing || exiting || live_dialog
            || !entered || g_main_depth() != 1 || textlock
            || ex_normal_lock || ex_normal_busy || updating_screen
            || dont_parse_messages || curwin == NULL || curbuf == NULL)
        return FALSE;
    winid = curwin->w_id;
    set_bufref(&ref, curbuf);
    active = TRUE;
    close_request = FALSE;
    gui_shell_closed();
    active = FALSE;
    if (closing || !bufref_valid(&ref) || curbuf != ref.br_buf
            || curwin->w_id != winid)
    {
        got_int = TRUE;
        return TRUE;
    }
    return typebuf.tb_len != 0;
}

    void
gui_host_boundary(void)
{
    if (closing)
        preserve_window_loss();
    (void)service_close();
}

    static void
resolve_dialog(guint64 id, int value)
{
    if (!live_dialog || id != live_dialog || settled)
        return;
    settled = TRUE;
    result = value;
    schedule_editor();
}


    static void
window_lost(int cancel)
{
    closing = TRUE;
    if (live_dialog)
        resolve_dialog(live_dialog, cancel);
    else
        schedule_editor();
}

    static void
await_response(void)
{
    while (!settled)
        park_editor(TRUE);
    await_dialog = FALSE;
    live_dialog = 0;
}

    static void
apply_focus(void *data, int cancel)
{
    int flags = GPOINTER_TO_INT(data);

    if (cancel)
        return;
    if (flags & 2)
        ++hold_gui_events;
    gui_focus_change(flags & 1);
    if (flags & 2)
        --hold_gui_events;
}

#endif // VIM_GUI_GTK_HOST_H
