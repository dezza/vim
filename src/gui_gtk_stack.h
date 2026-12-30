#ifndef VIM_GUI_GTK_STACK_H
#define VIM_GUI_GTK_STACK_H

#include <ucontext.h>
#include <sys/mman.h>

static ucontext_t owner, editor;
static char *usable;
static size_t stack_bytes, guard;
static int finished;
static void gui_host_run(void);

#ifdef HAVE_STACK_LIMIT
extern void gui_host_bound(char *);
#else
# define gui_host_bound(limit) ((void)0)
#endif

    static void
make_alternate(ucontext_t *ctx, void (*root)(void))
{
    long page = sysconf(_SC_PAGESIZE);
    char *area;

    if (page <= 0 || getcontext(ctx) == -1)
        g_error("cannot set up stack");
    guard = page;
    stack_bytes = 8 * 1024 * 1024;
    area = mmap(NULL, stack_bytes + 2 * guard, PROT_NONE,
            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (area == MAP_FAILED ||
            mprotect(area + guard, stack_bytes, PROT_READ | PROT_WRITE))
        g_error("cannot guard stack");
    usable = area + guard;
    ctx->uc_stack.ss_sp = usable;
    ctx->uc_stack.ss_size = stack_bytes;
    ctx->uc_stack.ss_flags = 0;
    ctx->uc_link = &editor;
    makecontext(ctx, root, 0);
}

    static void
release_alternate(void)
{
    char here;
    char *start = usable - guard;
    size_t bytes = stack_bytes + 2 * guard;

    if (!finished || outer || entered || dispatch_id || live_dialog
            || ((uintptr_t)&here >= (uintptr_t)start
                && (uintptr_t)&here < (uintptr_t)start + bytes))
        g_error("unsafe stack disposal");
    if (munmap(start, bytes))
        g_error("cannot release stack");
    usable = NULL;
}

    static void
enter_editor(void)
{
    gui_host_bound(NULL);
    if (swapcontext(&owner, &editor) == -1)
        g_error("editor entry failed");
}

    static void
suspend_editor(void)
{
    gui_host_bound(usable + stack_bytes / 16);
    if (swapcontext(&editor, &owner) == -1)
        g_error("editor suspension failed");
}

    void
gui_host_finish(void)
{
    if (!usable)
        return;
    if (finished || (outer && !entered))
        g_error("invalid stop");
    finished = TRUE;
    suspend_editor();
    release_alternate();
}

    static void
host_root(void)
{
    gui_host_run();
    gui_host_bound(NULL);
}

    void
gui_host_attach(void)
{
    if (outer)
        return;
    make_alternate(&owner, host_root);
    suspend_editor();
}

#endif // VIM_GUI_GTK_STACK_H
