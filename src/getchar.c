/* vi:set ts=8 sts=4 sw=4 noet:
 *
 * VIM - Vi IMproved	by Bram Moolenaar
 *
 * Do ":help uganda"  in Vim to read copying and usage conditions.
 * Do ":help credits" in Vim to see a list of people who contributed.
 * See README.txt for an overview of the Vim source code.
 */

/*
 * getchar.c: Code related to getting a character from the user or a script
 * file, manipulations with redo buffer and stuff buffer.
 */

#include "vim.h"
#include "event_input.h"

/*
 * These buffers are used for storing:
 * - stuffed characters: A command that is translated into another command.
 * - redo characters: will redo the last change.
 * - recorded characters: for the "q" command.
 *
 * The bytes are stored like in the typeahead buffer:
 * - K_SPECIAL introduces a special key (two more bytes follow).  A literal
 *   K_SPECIAL is stored as K_SPECIAL KS_SPECIAL KE_FILLER.
 * - CSI introduces a GUI termcap code (also when gui.in_use is FALSE,
 *   otherwise switching the GUI on would make mappings invalid).
 *   A literal CSI is stored as CSI KS_EXTRA KE_CSI.
 * These translations are also done on multi-byte characters!
 *
 * Escaping CSI bytes is done by the system-specific input functions, called
 * by ui_inchar().
 * Escaping K_SPECIAL is done by inchar().
 * Un-escaping is done by vgetc().
 */

#define MINIMAL_SIZE 20			// minimal size for b_str

static buffheader_T redobuff = {{NULL, 0, NULL, {NUL}}, NULL, 0, 0, FALSE};
static buffheader_T old_redobuff = {{NULL, 0, NULL, {NUL}}, NULL, 0, 0, FALSE};
static buffheader_T recordbuff = {{NULL, 0, NULL, {NUL}}, NULL, 0, 0, FALSE};

static int typeahead_char = 0;		// typeahead char that's not flushed

#ifdef FEAT_EVAL
static char_u typedchars[MAXMAPLEN + 1] = { NUL };  // typed chars before map
static int typedchars_pos = 0;
#endif

/*
 * When block_redo is TRUE the redo buffer will not be changed.
 * Used by edit() to repeat insertions.
 */
static int	block_redo = FALSE;

static int	KeyNoremap = 0;	    // remapping flags

/*
 * Variables used by vgetorpeek() and flush_buffers().
 *
 * typebuf.tb_buf[] contains all characters that are not consumed yet.
 * typebuf.tb_buf[typebuf.tb_off] is the first valid character.
 * typebuf.tb_buf[typebuf.tb_off + typebuf.tb_len - 1] is the last valid char.
 * typebuf.tb_buf[typebuf.tb_off + typebuf.tb_len] must be NUL.
 * The head of the buffer may contain the result of mappings, abbreviations
 * and @a commands.  The length of this part is typebuf.tb_maplen.
 * typebuf.tb_silent is the part where <silent> applies.
 * After the head are characters that come from the terminal.
 * typebuf.tb_no_abbr_cnt is the number of characters in typebuf.tb_buf that
 * should not be considered for abbreviations.
 * Some parts of typebuf.tb_buf may not be mapped. These parts are remembered
 * in typebuf.tb_noremap[], which is the same length as typebuf.tb_buf and
 * contains RM_NONE for the characters that are not to be remapped.
 * typebuf.tb_noremap[typebuf.tb_off] is the first valid flag.
 * (typebuf has been put in globals.h, because check_termcode() needs it).
 */
#define RM_YES		0	// tb_noremap: remap
#define RM_NONE		1	// tb_noremap: don't remap
#define RM_SCRIPT	2	// tb_noremap: remap local script mappings
#define RM_ABBR		4	// tb_noremap: don't remap, do abbrev.
#define RM_SIMPLIFIED	8	// tb_noremap: modifiers merged into the key

// typebuf.tb_buf has three parts: room in front (for result of mappings), the
// middle for typeahead and room for new characters (which needs to be 3 *
// MAXMAPLEN for the Amiga).
#ifdef FEAT_NORMAL
// Add extra space to handle large OSC responses in bigger chunks (improve
// performance)
# define TYPELEN_INIT	(5 * (MAXMAPLEN + 3) + 2048)
#else // Tiny version
# define TYPELEN_INIT	(5 * (MAXMAPLEN + 3))
#endif
static char_u	typebuf_init[TYPELEN_INIT];	// initial typebuf.tb_buf
static char_u	noremapbuf_init[TYPELEN_INIT];	// initial typebuf.tb_noremap
static input_origin_T originbuf_init[TYPELEN_INIT];
static bool typebuf_was_literal;
static bool mouse_read_transfer;
static mouse_event_T *mouse_byte_event;
static mouse_link_T *mouse_byte_link;
static mouse_event_T *mouse_stuff_event;
static mouse_link_T *mouse_stuff_link;
static mouse_event_T *mouse_record_event;
static mouse_link_T *mouse_record_link;
static mouse_event_T *mouse_record_pending_event;
static mouse_link_T *mouse_record_pending_link;
static mouse_string_T *recorded_mouse;

static size_t	last_recorded_len = 0;	// number of last recorded chars

#ifdef FEAT_EVAL
mapblock_T	*last_used_map = NULL;
int		last_used_sid = -1;
#endif

static int	read_readbuf(buffheader_T *buf, int advance);
static void	init_typebuf(void);
static void	may_sync_undo(void);
static void	closescript(void);
static void	updatescript(int c);
static int	vgetorpeek(int advance, int may_yield);
static int	inchar(char_u *buf, int maxlen, long wait_time);
static int fix_input_buffer_origins(char_u *buf, int len, input_origin_T *origins);
static void mouse_native_bind(mouse_carrier_T *carrier);
static input_origin_T *mouse_plan(char_u *str, int len, mouse_link_T *capture,
	mouse_event_T *transfer, bool native, input_origin_T *given);
static void mouse_plan_free(input_origin_T *plan, int len);
#ifdef FEAT_EVAL
static int	do_key_input_pre(int c);
#endif

// Capture order is independent of semantic authorization and saved queues.
static mouse_link_T mouse_orphan = {0, 0, true, false, MPR_ORPHAN, NULL, NULL, NULL, NULL};
static mouse_link_T mouse_unknown = {0, 0, true, false, MPR_UNKNOWN, NULL, NULL, NULL, NULL};
static mouse_link_T *mouse_frontier = &mouse_orphan;
static mouse_link_T initial_mouse_links[512];
static mouse_link_T *free_mouse_links;
static size_t free_mouse_link_count;
static bool mouse_links_initialized;

typedef struct mouse_links_S
{
    struct mouse_links_S *next;
    mouse_link_T links[1];
} mouse_links_T;
static mouse_links_T *mouse_link_blocks;

    void
mouse_link_ref(mouse_link_T *link)
{
    if (link != NULL && link != &mouse_orphan && link != &mouse_unknown)
	++link->refs;
}

    void
mouse_link_unref(mouse_link_T *link)
{
    while (link != NULL && link != &mouse_orphan && link != &mouse_unknown
	    && --link->refs == 0)
    {
	mouse_link_T *parent = link->parent;
	if (parent != NULL && parent->child == link)
	    parent->child = NULL;
	mouse_episode_unref(link->episode);
	vim_memset(link, 0, sizeof(*link));
	link->free_next = free_mouse_links;
	free_mouse_links = link;
	++free_mouse_link_count;
#ifdef FEAT_EVAL
	--mouse_link_count;
#endif
	link = parent;
    }
}

    static void
mouse_links_add(mouse_link_T *links, size_t count)
{
    for (size_t i = 0; i < count; ++i)
    {
	links[i].free_next = free_mouse_links;
	free_mouse_links = &links[i];
	++free_mouse_link_count;
    }
}

    int
mouse_input_prepare(size_t count)
{
    if (!mouse_links_initialized)
    {
	mouse_links_initialized = true;
	mouse_links_add(initial_mouse_links, 512);
    }
    for (int attempt = 0; free_mouse_link_count < count && attempt < 2; ++attempt)
    {
	size_t needed = count - free_mouse_link_count;
	mouse_links_T *block;
	if (needed < 512)
	    needed = 512;
	if (needed > (INT_MAX - offsetof(mouse_links_T, links)) / sizeof(mouse_link_T))
	    return FAIL;
	block = (mouse_links_T *)alloc_id(offsetof(mouse_links_T, links)
				+ needed * sizeof(mouse_link_T), aid_mouse_links);
	if (block == NULL)
	    return FAIL;
	vim_memset(block->links, 0, needed * sizeof(mouse_link_T));
	block->next = mouse_link_blocks;
	mouse_link_blocks = block;
	mouse_links_add(block->links, needed);
    }
    return free_mouse_link_count >= count ? OK : FAIL;
}

static mouse_link_T *
mouse_capture_at(mouse_link_T *before, bool barrier)
{
    mouse_link_T *link;

    if (!mouse_links_initialized)
    {
	mouse_links_initialized = true;
	mouse_links_add(initial_mouse_links, 512);
    }
    link = free_mouse_links;
    if (link == NULL)
    {
	mouse_link_unref(mouse_frontier);
	mouse_frontier = &mouse_unknown;
	return &mouse_unknown;
    }
    free_mouse_links = link->free_next;
    --free_mouse_link_count;
    vim_memset(link, 0, sizeof(*link));
    link->refs = 1;
    link->parent = before;
    link->barrier = barrier;
    mouse_link_ref(link->parent);
    if (link->parent != &mouse_orphan && link->parent != &mouse_unknown
	    && link->parent->child == NULL)
	link->parent->child = link;
    if (mouse_frontier == before)
    {
	mouse_link_unref(mouse_frontier);
	mouse_frontier = link;
	mouse_link_ref(link); // caller and frontier have independent ownership
    }
#ifdef FEAT_EVAL
    ++mouse_link_count;
#endif
    return link;
}

    static mouse_link_T *
mouse_press_point(mouse_link_T *before)
{
    mouse_link_T *link = free_mouse_links;

    if (link == NULL)
	return &mouse_unknown;
    free_mouse_links = link->free_next;
    --free_mouse_link_count;
    vim_memset(link, 0, sizeof(*link));
    link->refs = 1;
#ifdef FEAT_EVAL
    ++mouse_link_count;
#endif
    if (mouse_frontier == before)
    {
	mouse_link_unref(mouse_frontier);
	mouse_frontier = link;
	mouse_link_ref(link);
    }
    return link;
}

    static void
mouse_link_set(mouse_link_T *link, mouse_provenance_T kind, mouse_episode_T *episode)
{
    mouse_link_ref(link);
    while (link != NULL && link != &mouse_orphan && link != &mouse_unknown)
    {
	mouse_link_T *parent = link->parent;
	mouse_link_T *child;
	if (link->settled)
	{
	    mouse_link_unref(link);
	    return;
	}
	link->settled = true;
	link->alias = false;
	link->kind = kind;
	link->episode = episode;
	mouse_episode_ref(episode);
	link->parent = NULL;
	if (parent != NULL && parent->child == link)
	    parent->child = NULL;
	child = link->child;
	if (child != NULL && child->alias)
	    mouse_link_ref(child);
	else
	    child = NULL;
	mouse_link_unref(parent);
	mouse_link_unref(link);
	link = child;
    }
}

    static void
mouse_link_alias(mouse_link_T *link)
{
    if (link == NULL || link->settled)
	return;
    link->alias = true;
    while (link->parent != NULL && link->parent->alias && !link->parent->settled)
    {
	mouse_link_T *parent = link->parent;
	mouse_link_T *grandparent = parent->parent;
	mouse_link_ref(grandparent);
	if (parent->child == link)
	    parent->child = NULL;
	link->parent = grandparent;
	if (grandparent != NULL && grandparent->child == NULL)
	    grandparent->child = link;
	mouse_link_unref(parent);
    }
    if (link->parent == NULL)
	mouse_link_set(link, MPR_UNKNOWN, NULL);
    else if (link->parent->settled)
	mouse_link_set(link, link->parent->kind, link->parent->episode);
}

/* Following input depends on the replacement of this captured mapping. */
    static void
mouse_link_forward(mouse_link_T *link, mouse_link_T *parent)
{
    mouse_link_T *before;

    if (link->settled || link == parent)
	return;
    if (parent == NULL)
	parent = &mouse_unknown;
    mouse_link_ref(parent);
    before = link->parent;
    if (before != NULL && before->child == link)
	before->child = NULL;
    link->parent = parent;
    if (parent != &mouse_orphan && parent != &mouse_unknown && !parent->settled)
	parent->child = link;
    mouse_link_unref(before);
    mouse_link_alias(link);
}

    mouse_episode_T *
mouse_link_episode(mouse_link_T *link)
{
    if (link != NULL && link->alias)
	mouse_link_alias(link);
    return link != NULL && link->settled && link->kind == MPR_EPISODE
						 ? link->episode : NULL;
}

    mouse_episode_T *
mouse_event_episode(mouse_event_T *event)
{
    return event == NULL ? NULL : event->press != NULL
					 ? event->press : mouse_link_episode(event->origin);
}

    void
mouse_event_hold(mouse_event_T *event)
{
    if (event != NULL)
	++event->refs;
}

    void
mouse_event_drop(mouse_event_T *event)
{
    if (event != NULL && --event->refs == 0)
    {
	mouse_link_unref(event->origin);
	mouse_episode_unref(event->press);
#ifdef FEAT_EVAL
	--mouse_event_count;
#endif
	vim_free(event);
    }
}

    void
mouse_event_ref(mouse_event_T *event)
{
    if (event != NULL)
    {
	if (event->press != NULL)
	    ++event->press->live_refs;
	mouse_event_hold(event);
    }
}

    void
mouse_event_unref(mouse_event_T *event)
{
    if (event != NULL)
    {
	if (event->press != NULL && --event->press->live_refs == 0
					 && event->press->state == ME_PENDING)
	    mouse_episode_retire(event->press);
	mouse_event_drop(event);
    }
}

    void
mouse_input_set(mouse_event_T *event, mouse_link_T *link)
{
    mouse_event_ref(event);
    mouse_link_ref(link);
    mouse_event_unref(mouse_input_event);
    mouse_link_unref(mouse_input_link);
    mouse_input_event = event;
    mouse_input_link = link;
}

    void
input_origin_ref(input_origin_T *origin)
{
    mouse_link_ref(origin->mouse_link);
    if (origin->mouse_producer && origin->mouse_link != NULL
					 && origin->mouse_link != &mouse_unknown)
	++origin->mouse_link->producers;
    mouse_event_ref(origin->mouse_event);
}

    void
input_origin_unref(input_origin_T *origin, bool transfer)
{
    mouse_link_T *link = origin->mouse_link;
    if (origin->mouse_producer && link != NULL && link != &mouse_unknown
		&& --link->producers == 0 && !link->settled)
    {
	if (transfer || !link->barrier)
	    mouse_link_alias(link);
	else
	    mouse_link_set(link, MPR_ORPHAN, NULL);
    }
    mouse_link_unref(link);
    mouse_event_unref(origin->mouse_event);
    origin->mouse_link = NULL;
    origin->mouse_event = NULL;
    origin->mouse_producer = false;
}

    void
input_origins_ref(input_origin_T *origins, int len)
{
    if (origins == NULL)
	return;
    for (int i = 0; i < len; ++i)
	input_origin_ref(&origins[i]);
}

    void
input_origins_unref(input_origin_T *origins, int len, bool transfer)
{
    if (origins == NULL)
	return;
    for (int i = 0; i < len; ++i)
	input_origin_unref(&origins[i], transfer);
}

    void
mouse_string_ref(mouse_string_T *string)
{
    if (string != NULL)
	++string->refs;
}

    void
mouse_string_unref(mouse_string_T *string)
{
    if (string != NULL && --string->refs == 0)
    {
	input_origins_unref(string->origins, string->len, false);
	vim_free(string->origins);
	vim_free(string->bytes);
	vim_free(string);
    }
}

    mouse_string_T *
mouse_string_alloc(char_u *bytes, int len)
{
    mouse_string_T *string;

    if (len < 0 || (size_t)len > INT_MAX / sizeof(input_origin_T))
	return NULL;
    string = ALLOC_CLEAR_ONE_ID(mouse_string_T, aid_mouse_string);
    if (string == NULL)
	return NULL;
    string->refs = 1;
    string->bytes = vim_strnsave(bytes, len);
    string->origins = len == 0 ? NULL : ALLOC_CLEAR_MULT(input_origin_T, len);
    if (string->bytes == NULL || (len != 0 && string->origins == NULL))
    {
	mouse_string_unref(string);
	return NULL;
    }
    string->len = len;
    return string;
}

    mouse_string_T *
mouse_string_join(mouse_string_T *a, mouse_string_T *b)
{
    mouse_string_T *joined;
    char_u *bytes;

    if (a == NULL || b == NULL || a->len > INT_MAX - b->len)
	return NULL;
    mouse_string_ref(a);
    mouse_string_ref(b);
    bytes = alloc(a->len + b->len + 1);
    if (bytes == NULL)
	joined = NULL;
    else
    {
	mch_memmove(bytes, a->bytes, a->len);
	mch_memmove(bytes + a->len, b->bytes, b->len);
	joined = mouse_string_alloc(bytes, a->len + b->len);
	vim_free(bytes);
	if (joined != NULL)
	{
	    mch_memmove(joined->origins, a->origins, a->len * sizeof(input_origin_T));
	    mch_memmove(joined->origins + a->len, b->origins, b->len * sizeof(input_origin_T));
	    input_origins_ref(joined->origins, joined->len);
	}
    }
    mouse_string_unref(a);
    mouse_string_unref(b);
    return joined;
}

    mouse_string_T *
get_recorded_mouse(void)
{
    mouse_string_T *string = recorded_mouse;

    recorded_mouse = NULL;
    return string;
}

    void
mouse_capture_reset(int kind)
{
    mouse_link_unref(mouse_frontier);
    mouse_frontier = kind == MPR_ORPHAN ? &mouse_orphan : &mouse_unknown;
}

/*
 * Free and clear a buffer.
 */
    static void
free_buff(buffheader_T *buf)
{
    buffblock_T	*p, *np;

    for (p = buf->bh_first.b_next; p != NULL; p = np)
    {
	np = p->b_next;
	input_origins_unref(p->b_mouse, (int)p->b_strlen, false);
	vim_free(p->b_mouse);
	vim_free(p);
    }
    buf->bh_first.b_next = NULL;
    buf->bh_curr = NULL;
}

/*
 * Return the contents of a buffer as a single string.
 * K_SPECIAL and CSI in the returned string are escaped.
 */
    static char_u *
get_buffcont(
    buffheader_T	*buffer,
    int			dozero,	    // count == zero is not an error
    size_t		*len)	    // the length of the returned buffer
{
    long_u	    count = 0;
    char_u	    *p = NULL;
    char_u	    *p2;
    char_u	    *str;
    buffblock_T *bp;
    size_t	    i = 0;

    // compute the total length of the string
    for (bp = buffer->bh_first.b_next; bp != NULL; bp = bp->b_next)
	count += (long_u)bp->b_strlen;

    if ((count > 0 || dozero) && (p = alloc(count + 1)) != NULL)
    {
	p2 = p;
	for (bp = buffer->bh_first.b_next; bp != NULL; bp = bp->b_next)
	    for (str = bp->b_str; *str; )
		*p2++ = *str++;
	*p2 = NUL;
	i = (size_t)(p2 - p);
    }

    if (len != NULL)
	*len = i;

    return p;
}

/*
 * Return the contents of the record buffer as a single string
 * and clear the record buffer.
 * K_SPECIAL and CSI in the returned string are escaped.
 */
    char_u *
get_recorded(void)
{
    char_u	*p;
    size_t	len;
    buffheader_T saved = recordbuff;

    recordbuff.bh_first.b_next = NULL;
    recordbuff.bh_curr = NULL;
    mouse_string_unref(recorded_mouse);
    recorded_mouse = NULL;

    p = get_buffcont(&saved, TRUE, &len);
    if (p == NULL)
    {
	free_buff(&saved);
	return NULL;
    }

    /*
     * Remove the characters that were added the last time, these must be the
     * (possibly mapped) characters that stopped the recording.
     */
    if (len >= last_recorded_len)
    {
	len -= last_recorded_len;
	p[len] = NUL;
    }

    /*
     * When stopping recording from Insert mode with CTRL-O q, also remove the
     * CTRL-O.
     */
    if (len > 0 && restart_edit != 0 && p[len - 1] == Ctrl_O)
	p[len - 1] = NUL;
    len = STRLEN(p);
    for (buffblock_T *block = saved.bh_first.b_next; block != NULL; block = block->b_next)
	for (size_t i = 0; i < block->b_strlen; ++i)
	    if (block->b_mouse[i].mouse_event != NULL)
	    {
		recorded_mouse = mouse_string_alloc(p, (int)len);
		if (recorded_mouse == NULL)
		{
		    vim_free(p);
		    p = NULL;
		}
		else
		{
		    int offset = 0;
		    for (buffblock_T *b = saved.bh_first.b_next; b != NULL && offset < (int)len;
								b = b->b_next)
		    {
			int count = (int)b->b_strlen;
			if (count > (int)len - offset)
			    count = (int)len - offset;
			mch_memmove(recorded_mouse->origins + offset, b->b_mouse,
							count * sizeof(input_origin_T));
			input_origins_ref(recorded_mouse->origins + offset, count);
			offset += count;
		    }
		}
		goto recorded_done;
	    }
recorded_done:
    free_buff(&saved);

    return (p);
}

/*
 * Return the contents of the redo buffer as a single string.
 * K_SPECIAL and CSI in the returned string are escaped.
 */
    string_T
get_inserted(void)
{
    size_t len = 0;
    char_u *str = get_buffcont(&redobuff, FALSE, &len);
    string_T ret = { str, len };
    return ret;
}

/*
 * Add string "s" after the current block of buffer "buf".
 * K_SPECIAL and CSI should have been escaped already.
 */
    static void
add_buff(
    buffheader_T	*buf,
    char_u		*s,
    long		slen)	// length of "s" or -1
{
    input_origin_T *plan;
    mouse_link_T *capture;
    mouse_event_T *transfer;

    if (slen < 0)
	slen = (long)STRLEN(s);
    if (slen == 0)				// don't add empty strings
	return;
    capture = buf == &recordbuff && mouse_record_link != NULL ? mouse_record_link
	: mouse_input_link == NULL ? mouse_frontier : mouse_input_link;
    transfer = buf == &recordbuff ? mouse_record_event : mouse_input_event;
    mouse_link_ref(capture);
    mouse_event_ref(transfer);
    if (mouse_input_prepare((size_t)slen) == FAIL)
    {
	mouse_event_unref(transfer);
	mouse_link_unref(capture);
	return;
    }
    plan = mouse_plan(s, (int)slen, capture, transfer, false, NULL);
    mouse_event_unref(transfer);
    mouse_link_unref(capture);
    if (plan == NULL)
	return;

    if (buf->bh_first.b_next == NULL)	// first add to list
    {
	buf->bh_curr = &(buf->bh_first);
	buf->bh_create_newblock = TRUE;
    }
    else if (buf->bh_curr == NULL)	// buffer has already been read
    {
	iemsg(e_add_to_internal_buffer_that_was_already_read_from);
	mouse_plan_free(plan, (int)slen);
	return;
    }
    else if (buf->bh_index != 0)
    {
	mch_memmove(buf->bh_first.b_next->b_str,
		    buf->bh_first.b_next->b_str + buf->bh_index,
		    (buf->bh_first.b_next->b_strlen - buf->bh_index) + 1);
	mch_memmove(buf->bh_first.b_next->b_mouse,
		    buf->bh_first.b_next->b_mouse + buf->bh_index,
		    (buf->bh_first.b_next->b_strlen - buf->bh_index) * sizeof(input_origin_T));
	buf->bh_first.b_next->b_strlen -= buf->bh_index;
	buf->bh_space += buf->bh_index;
    }
    buf->bh_index = 0;

    if (!buf->bh_create_newblock && buf->bh_space >= (int)slen)
    {
	vim_strncpy(buf->bh_curr->b_str + buf->bh_curr->b_strlen, s, (size_t)slen);
	mch_memmove(buf->bh_curr->b_mouse + buf->bh_curr->b_strlen, plan,
						 slen * sizeof(input_origin_T));
	buf->bh_curr->b_strlen += slen;
	buf->bh_space -= slen;
    }
    else
    {
	long_u	    len;
	buffblock_T *p;

	if (slen < MINIMAL_SIZE)
	    len = MINIMAL_SIZE;
	else
	    len = slen;
	p = alloc(offsetof(buffblock_T, b_str) + len + 1);
	if (p == NULL)
	{
	    mouse_plan_free(plan, (int)slen);
	    return; // no space, just forget it
	}
	p->b_mouse = ALLOC_CLEAR_MULT(input_origin_T, len);
	if (p->b_mouse == NULL)
	{
	    vim_free(p);
	    mouse_plan_free(plan, (int)slen);
	    return;
	}
	// Preparation can run input recovery.  Select the current insertion link.
	if (buf->bh_first.b_next == NULL)
	    buf->bh_curr = &buf->bh_first;
	else if (buf->bh_curr == NULL)
	{
	    vim_free(p->b_mouse);
	    vim_free(p);
	    mouse_plan_free(plan, (int)slen);
	    return;
	}
	vim_strncpy(p->b_str, s, (size_t)slen);
	mch_memmove(p->b_mouse, plan, slen * sizeof(input_origin_T));
	p->b_strlen = slen;
	buf->bh_space = (int)(len - slen);
	buf->bh_create_newblock = FALSE;

	p->b_next = buf->bh_curr->b_next;
	buf->bh_curr->b_next = p;
	buf->bh_curr = p;
    }
    vim_free(plan); // ownership of metadata moved into the block
}

/*
 * Delete "slen" bytes from the end of "buf".
 * Only works when it was just added.
 */
    static void
delete_buff_tail(buffheader_T *buf, int slen)
{
    if (buf->bh_curr == NULL)
	return;  // nothing to delete
    if (buf->bh_curr->b_strlen < (size_t)slen)
	return;
    input_origins_unref(buf->bh_curr->b_mouse + buf->bh_curr->b_strlen - slen,
								  slen, false);

    buf->bh_curr->b_str[buf->bh_curr->b_strlen - (size_t)slen] = NUL;
    buf->bh_curr->b_strlen -= slen;
    buf->bh_space += slen;
}

/*
 * Add number "n" to buffer "buf".
 */
    static void
add_num_buff(buffheader_T *buf, long n)
{
    char_u	number[32];
    int		numberlen;

    numberlen = vim_snprintf((char *)number, sizeof(number), "%ld", n);
    add_buff(buf, number, (long)numberlen);
}

/*
 * Add character 'c' to buffer "buf".
 * Translates special keys, NUL, CSI, K_SPECIAL and multibyte characters.
 */
    static void
add_char_buff(buffheader_T *buf, int c)
{
    char_u	bytes[MB_MAXBYTES + 1];
    int		len;
    int		i;
    char_u	temp[4];
    long	templen;

    if (IS_SPECIAL(c))
	len = 1;
    else
	len = (*mb_char2bytes)(c, bytes);
    for (i = 0; i < len; ++i)
    {
	if (!IS_SPECIAL(c))
	    c = bytes[i];

	if (IS_SPECIAL(c) || c == K_SPECIAL || c == NUL)
	{
	    // translate special key code into three byte sequence
	    temp[0] = K_SPECIAL;
	    temp[1] = K_SECOND(c);
	    temp[2] = K_THIRD(c);
	    temp[3] = NUL;
	    templen = 3;
	}
#ifdef FEAT_GUI
	else if (c == CSI)
	{
	    // Translate a CSI to a CSI - KS_EXTRA - KE_CSI sequence
	    temp[0] = CSI;
	    temp[1] = KS_EXTRA;
	    temp[2] = (int)KE_CSI;
	    temp[3] = NUL;
	    templen = 3;
	}
#endif
	else
	{
	    temp[0] = c;
	    temp[1] = NUL;
	    templen = 1;
	}
	add_buff(buf, temp, templen);
    }
}

// First read ahead buffer. Used for translated commands.
static buffheader_T readbuf1 = {{NULL, 0, NULL, {NUL}}, NULL, 0, 0, FALSE};

// Second read ahead buffer. Used for redo.
static buffheader_T readbuf2 = {{NULL, 0, NULL, {NUL}}, NULL, 0, 0, FALSE};

/*
 * Get one byte from the read buffers.  Use readbuf1 one first, use readbuf2
 * if that one is empty.
 * If advance == TRUE go to the next char.
 * No translation is done K_SPECIAL and CSI are escaped.
 */
    static int
read_readbuffers(int advance)
{
    int c;

    mouse_event_unref(mouse_stuff_event);
    mouse_link_unref(mouse_stuff_link);
    mouse_stuff_event = NULL;
    mouse_stuff_link = NULL;

    c = read_readbuf(&readbuf1, advance);
    if (c == NUL)
	c = read_readbuf(&readbuf2, advance);
    return c;
}

    static int
read_readbuf(buffheader_T *buf, int advance)
{
    char_u	c;
    buffblock_T	*curr;

    if (buf->bh_first.b_next == NULL)  // buffer is empty
	return NUL;

    curr = buf->bh_first.b_next;
    c = curr->b_str[buf->bh_index];
    mouse_stuff_event = curr->b_mouse[buf->bh_index].mouse_event;
    mouse_stuff_link = curr->b_mouse[buf->bh_index].mouse_link;
    mouse_event_ref(mouse_stuff_event);
    mouse_link_ref(mouse_stuff_link);

    if (advance)
    {
	input_origin_unref(&curr->b_mouse[buf->bh_index], true);
	if (curr->b_str[++buf->bh_index] == NUL)
	{
	    buf->bh_first.b_next = curr->b_next;
	    vim_free(curr->b_mouse);
	    vim_free(curr);
	    buf->bh_index = 0;
	}
    }
    return c;
}

/*
 * Prepare the read buffers for reading (if they contain something).
 */
    static void
start_stuff(void)
{
    if (readbuf1.bh_first.b_next != NULL)
    {
	readbuf1.bh_curr = &(readbuf1.bh_first);
	readbuf1.bh_create_newblock = TRUE;		// force a new block to be created (see add_buff())
    }
    if (readbuf2.bh_first.b_next != NULL)
    {
	readbuf2.bh_curr = &(readbuf2.bh_first);
	readbuf2.bh_create_newblock = TRUE;		// force a new block to be created (see add_buff())
    }
}

/*
 * Return TRUE if the stuff buffer is empty.
 */
    int
stuff_empty(void)
{
    return (readbuf1.bh_first.b_next == NULL
	 && readbuf2.bh_first.b_next == NULL);
}

#if defined(FEAT_EVAL)
/*
 * Return TRUE if readbuf1 is empty.  There may still be redo characters in
 * readbuf2.
 */
    int
readbuf1_empty(void)
{
    return (readbuf1.bh_first.b_next == NULL);
}
#endif

/*
 * Set a typeahead character that won't be flushed.
 */
    void
typeahead_noflush(int c)
{
    typeahead_char = c;
}

/*
 * Remove the contents of the stuff buffer and the mapped characters in the
 * typeahead buffer (used in case of an error).  If "flush_typeahead" is true,
 * flush all typeahead characters (used when interrupted by a CTRL-C).
 */
    void
flush_buffers(flush_buffers_T flush_typeahead)
{
    init_typebuf();

    start_stuff();
    while (read_readbuffers(TRUE) != NUL)
	;

    if (flush_typeahead == FLUSH_MINIMAL)
    {
	// remove mapped characters at the start only,
	// but only when enough space left in typebuf
	if (typebuf.tb_off + typebuf.tb_maplen >= typebuf.tb_buflen)
	{
	    typebuf_native_delete(typebuf.tb_len, 0);
	    input_origins_unref(typebuf_owner->tbo_origins + typebuf.tb_off,
						      typebuf.tb_len, false);
	    typebuf.tb_off = MAXMAPLEN;
	    typebuf.tb_len = 0;
	}
	else
	{
	    typebuf_native_delete(typebuf.tb_maplen, 0);
	    input_origins_unref(typebuf_owner->tbo_origins + typebuf.tb_off,
						   typebuf.tb_maplen, false);
	    typebuf.tb_off += typebuf.tb_maplen;
	    typebuf.tb_len -= typebuf.tb_maplen;
	}
#if defined(FEAT_CLIENTSERVER) || defined(FEAT_EVAL)
	if (typebuf.tb_len == 0)
	    typebuf_was_filled = FALSE;
#endif
    }
    else
    {
	// remove typeahead
	if (flush_typeahead == FLUSH_INPUT)
	    // We have to get all characters, because we may delete the first
	    // part of an escape sequence.  In an xterm we get one char at a
	    // time and we have to get them all.
	    while (inchar(typebuf.tb_buf, typebuf.tb_buflen - 1, 10L) != 0)
		;
	typebuf_native_delete(typebuf.tb_len, 0);
	input_origins_unref(typebuf_owner->tbo_origins + typebuf.tb_off,
						      typebuf.tb_len, false);
	typebuf.tb_off = MAXMAPLEN;
	typebuf.tb_len = 0;
#if defined(FEAT_CLIENTSERVER) || defined(FEAT_EVAL)
	// Reset the flag that text received from a client or from feedkeys()
	// was inserted in the typeahead buffer.
	typebuf_was_filled = FALSE;
#endif
    }
    typebuf.tb_maplen = 0;
    typebuf.tb_silent = 0;
    cmd_silent = FALSE;
    typebuf.tb_no_abbr_cnt = 0;
    if (++typebuf.tb_change_cnt == 0)
	typebuf.tb_change_cnt = 1;
}

/*
 * The previous contents of the redo buffer is kept in old_redobuffer.
 * This is used for the CTRL-O <.> command in insert mode.
 */
    void
ResetRedobuff(void)
{
    if (block_redo)
	return;

    free_buff(&old_redobuff);
    old_redobuff = redobuff;
    redobuff.bh_first.b_next = NULL;
}

/*
 * Discard the contents of the redo buffer and restore the previous redo
 * buffer.
 */
    void
CancelRedo(void)
{
    if (block_redo)
	return;

    free_buff(&redobuff);
    redobuff = old_redobuff;
    old_redobuff.bh_first.b_next = NULL;
    start_stuff();
    while (read_readbuffers(TRUE) != NUL)
	;
}

/*
 * Save redobuff and old_redobuff to save_redobuff and save_old_redobuff.
 * Used before executing autocommands and user functions.
 */
    void
saveRedobuff(save_redo_T *save_redo)
{
    char_u	*s;
    size_t	slen;

    save_redo->sr_redobuff = redobuff;
    redobuff.bh_first.b_next = NULL;
    save_redo->sr_old_redobuff = old_redobuff;
    old_redobuff.bh_first.b_next = NULL;

    // Make a copy, so that ":normal ." in a function works.
    s = get_buffcont(&save_redo->sr_redobuff, FALSE, &slen);
    if (s == NULL)
	return;

    add_buff(&redobuff, s, (long)slen);
    vim_free(s);
}

/*
 * Restore redobuff and old_redobuff from save_redobuff and save_old_redobuff.
 * Used after executing autocommands and user functions.
 */
    void
restoreRedobuff(save_redo_T *save_redo)
{
    free_buff(&redobuff);
    redobuff = save_redo->sr_redobuff;
    free_buff(&old_redobuff);
    old_redobuff = save_redo->sr_old_redobuff;
}

/*
 * Append "s" to the redo buffer.
 * K_SPECIAL and CSI should already have been escaped.
 */
    void
AppendToRedobuff(char_u *s)
{
    if (!block_redo)
	add_buff(&redobuff, s, -1L);
}

/*
 * Append to Redo buffer literally, escaping special characters with CTRL-V.
 * K_SPECIAL and CSI are escaped as well.
 */
    void
AppendToRedobuffLit(
    char_u	*str,
    int		len)	    // length of "str" or -1 for up to the NUL
{
    char_u	*s = str;
    int		c;
    char_u	*start;

    if (block_redo)
	return;

    while (len < 0 ? *s != NUL : s - str < len)
    {
	// Put a string of normal characters in the redo buffer (that's
	// faster).
	start = s;
	while (*s >= ' ' && *s < DEL && (len < 0 || s - str < len))
	    ++s;

	// Don't put '0' or '^' as last character, just in case a CTRL-D is
	// typed next.
	if (*s == NUL && (s[-1] == '0' || s[-1] == '^'))
	    --s;
	if (s > start)
	    add_buff(&redobuff, start, (long)(s - start));

	if (*s == NUL || (len >= 0 && s - str >= len))
	    break;

	// Handle a special or multibyte character.
	if (has_mbyte)
	    // Handle composing chars separately.
	    c = mb_cptr2char_adv(&s);
	else
	    c = *s++;
	if (c < ' ' || c == DEL || (*s == NUL && (c == '0' || c == '^')))
	    add_char_buff(&redobuff, Ctrl_V);

	// CTRL-V '0' must be inserted as CTRL-V 048
	if (*s == NUL && c == '0')
	    add_buff(&redobuff, (char_u *)"048", 3L);
	else
	    add_char_buff(&redobuff, c);
    }
}

/*
 * Append "s" to the redo buffer, leaving 3-byte special key codes unmodified
 * and escaping other K_SPECIAL and CSI bytes.
 */
    void
AppendToRedobuffSpec(char_u *s)
{
    if (block_redo)
	return;

    while (*s != NUL)
    {
	if (*s == K_SPECIAL && s[1] != NUL && s[2] != NUL)
	{
	    // Insert special key literally.
	    add_buff(&redobuff, s, 3L);
	    s += 3;
	}
	else
	    add_char_buff(&redobuff, mb_cptr2char_adv(&s));
    }
}

/*
 * Append a character to the redo buffer.
 * Translates special keys, NUL, CSI, K_SPECIAL and multibyte characters.
 */
    void
AppendCharToRedobuff(int c)
{
    if (!block_redo)
	add_char_buff(&redobuff, c);
}

/*
 * Append a number to the redo buffer.
 */
    void
AppendNumberToRedobuff(long n)
{
    if (!block_redo)
	add_num_buff(&redobuff, n);
}

/*
 * Append string "s" to the stuff buffer.
 * CSI and K_SPECIAL must already have been escaped.
 */
    void
stuffReadbuff(char_u *s)
{
    add_buff(&readbuf1, s, -1L);
}

/*
 * Append string "s" to the redo stuff buffer.
 * CSI and K_SPECIAL must already have been escaped.
 */
    void
stuffRedoReadbuff(char_u *s)
{
    add_buff(&readbuf2, s, -1L);
}

    void
stuffReadbuffLen(char_u *s, long len)
{
#ifdef FEAT_EVAL
    if (add_last_insert == 1) // Only add if this is the first call, for
			      // recursive calls, ignore.
	ga_concat_len(&last_insert_ga, s, (size_t)len);
#endif
    add_buff(&readbuf1, s, len);
}

#if defined(FEAT_EVAL)
/*
 * Stuff "s" into the stuff buffer, leaving special key codes unmodified and
 * escaping other K_SPECIAL and CSI bytes.
 * Change CR, LF and ESC into a space.
 */
    void
stuffReadbuffSpec(char_u *s)
{
    int c;

    while (*s != NUL)
    {
	if (*s == K_SPECIAL && s[1] != NUL && s[2] != NUL)
	{
	    // Insert special key literally.
	    stuffReadbuffLen(s, 3L);
	    s += 3;
	}
	else
	{
	    c = mb_cptr2char_adv(&s);
	    if (c == CAR || c == NL || c == ESC)
		c = ' ';
	    stuffcharReadbuff(c);
	}
    }
}
#endif

/*
 * Append a character to the stuff buffer.
 * Translates special keys, NUL, CSI, K_SPECIAL and multibyte characters.
 */
    void
stuffcharReadbuff(int c)
{
    add_char_buff(&readbuf1, c);
}

/*
 * Append a number to the stuff buffer.
 */
    void
stuffnumReadbuff(long n)
{
    add_num_buff(&readbuf1, n);
}

/*
 * Stuff a string into the typeahead buffer, such that edit() will insert it
 * literally ("literally" TRUE) or interpret is as typed characters.
 */
    void
stuffescaped(char_u *arg, int literally)
{
    int		c;
    char_u	*start;

    while (*arg != NUL)
    {
	// Stuff a sequence of normal ASCII characters, that's fast.  Also
	// stuff K_SPECIAL to get the effect of a special key when "literally"
	// is TRUE.
	start = arg;
	while ((*arg >= ' ' && *arg < DEL)
		|| (*arg == K_SPECIAL && !literally))
	    ++arg;
	if (arg > start)
	    stuffReadbuffLen(start, (long)(arg - start));

	// stuff a single special character
	if (*arg != NUL)
	{
	    if (has_mbyte)
		c = mb_cptr2char_adv(&arg);
	    else
		c = *arg++;
	    if (literally && ((c < ' ' && c != TAB) || c == DEL))
		stuffcharReadbuff(Ctrl_V);
	    stuffcharReadbuff(c);
	}
    }
}

/*
 * Read a character from the redo buffer.  Translates K_SPECIAL, CSI and
 * multibyte characters.
 * The redo buffer is left as it is.
 * If init is TRUE, prepare for redo, return FAIL if nothing to redo, OK
 * otherwise.
 * If old is TRUE, use old_redobuff instead of redobuff.
 */
    static int
read_redo(int init, int old_redo)
{
    static buffblock_T	*bp;
    static char_u	*p;
    int			c;
    int			n;
    char_u		buf[MB_MAXBYTES + 1];
    int			i;

    if (init)
    {
	if (old_redo)
	    bp = old_redobuff.bh_first.b_next;
	else
	    bp = redobuff.bh_first.b_next;
	if (bp == NULL)
	    return FAIL;
	p = bp->b_str;
	return OK;
    }
    if ((c = *p) != NUL)
    {
	// Reverse the conversion done by add_char_buff()
	// For a multi-byte character get all the bytes and return the
	// converted character.
	if (has_mbyte && (c != K_SPECIAL || p[1] == KS_SPECIAL))
	    n = MB_BYTE2LEN_CHECK(c);
	else
	    n = 1;
	for (i = 0; ; ++i)
	{
	    if (c == K_SPECIAL) // special key or escaped K_SPECIAL
	    {
		c = TO_SPECIAL(p[1], p[2]);
		p += 2;
	    }
#ifdef FEAT_GUI
	    if (c == CSI)	// escaped CSI
		p += 2;
#endif
	    if (*++p == NUL && bp->b_next != NULL)
	    {
		bp = bp->b_next;
		p = bp->b_str;
	    }
	    buf[i] = c;
	    if (i == n - 1)	// last byte of a character
	    {
		if (n != 1)
		    c = (*mb_ptr2char)(buf);
		break;
	    }
	    c = *p;
	    if (c == NUL)	// cannot happen?
		break;
	}
    }

    return c;
}

/*
 * Copy the rest of the redo buffer into the stuff buffer (in a slow way).
 * If old_redo is TRUE, use old_redobuff instead of redobuff.
 * The escaped K_SPECIAL and CSI are copied without translation.
 */
    static void
copy_redo(int old_redo)
{
    int	    c;

    while ((c = read_redo(FALSE, old_redo)) != NUL)
	add_char_buff(&readbuf2, c);
}

/*
 * Stuff the redo buffer into readbuf2.
 * Insert the redo count into the command.
 * If "old_redo" is TRUE, the last but one command is repeated
 * instead of the last command (inserting text). This is used for
 * CTRL-O <.> in insert mode
 *
 * return FAIL for failure, OK otherwise
 */
    int
start_redo(long count, int old_redo)
{
    int	    c;

    // init the pointers; return if nothing to redo
    if (read_redo(TRUE, old_redo) == FAIL)
	return FAIL;

    c = read_redo(FALSE, old_redo);

#ifdef FEAT_EVAL
    if (c == K_SID)
    {
	// Copy the <SID>{sid}; sequence
	add_char_buff(&readbuf2, c);
	for (;;)
	{
	    c = read_redo(FALSE, old_redo);
	    add_char_buff(&readbuf2, c);
	    if (!SAFE_isdigit(c))
		break;
	}
	c = read_redo(FALSE, old_redo);
    }
#endif

    // copy the buffer name, if present
    if (c == '"')
    {
	add_buff(&readbuf2, (char_u *)"\"", 1L);
	c = read_redo(FALSE, old_redo);

	// if a numbered buffer is used, increment the number
	if (c >= '1' && c < '9')
	    ++c;
	add_char_buff(&readbuf2, c);

	// the expression register should be re-evaluated
	if (c == '=')
	{
	    add_char_buff(&readbuf2, CAR);
	    cmd_silent = TRUE;
	}

	c = read_redo(FALSE, old_redo);
    }

    if (c == 'v')   // redo Visual
    {
	VIsual = curwin->w_cursor;
	VIsual_active = TRUE;
	VIsual_select = FALSE;
	VIsual_reselect = TRUE;
	redo_VIsual_busy = TRUE;
	c = read_redo(FALSE, old_redo);
    }

    // try to enter the count (in place of a previous count)
    if (count)
    {
	while (VIM_ISDIGIT(c))	// skip "old" count
	    c = read_redo(FALSE, old_redo);
	add_num_buff(&readbuf2, count);
    }

    // copy the rest from the redo buffer into the stuff buffer
    add_char_buff(&readbuf2, c);
    copy_redo(old_redo);
    return OK;
}

/*
 * Repeat the last insert (R, o, O, a, A, i or I command) by stuffing
 * the redo buffer into readbuf2.
 * return FAIL for failure, OK otherwise
 */
    int
start_redo_ins(void)
{
    int	    c;

    if (read_redo(TRUE, FALSE) == FAIL)
	return FAIL;
    start_stuff();

    // skip the count and the command character
    while ((c = read_redo(FALSE, FALSE)) != NUL)
    {
	if (vim_strchr((char_u *)"AaIiRrOo", c) != NULL)
	{
	    if (c == 'O' || c == 'o')
		add_buff(&readbuf2, NL_STR, -1L);
	    break;
	}
    }

    // copy the typed text from the redo buffer into the stuff buffer
    copy_redo(FALSE);
    block_redo = TRUE;
    return OK;
}

    void
stop_redo_ins(void)
{
    block_redo = FALSE;
}

/*
 * Initialize typebuf.tb_buf to point to typebuf_init.
 * alloc() cannot be used here: In out-of-memory situations it would
 * be impossible to type anything.
 */
    static void
init_typebuf(void)
{
    if (typebuf.tb_buf != NULL)
	return;

    typebuf.tb_buf = typebuf_init;
    typebuf.tb_noremap = noremapbuf_init;
    typebuf_owner->tbo_origins = originbuf_init;
    typebuf.tb_buflen = TYPELEN_INIT;
    typebuf.tb_len = 0;
    typebuf.tb_off = MAXMAPLEN + 4;
    typebuf.tb_change_cnt = 1;
}

/*
 * Native source positions and normalized storage identities are independent.
 */
    void
input_origin_new(input_origin_T *origins, char_u *bytes, int len)
{
    static long_u next = 0;
    int i;

    for (i = 0; i < len; ++i)
    {
	// Exhaustion stays unknown; an old native identity is never reused.
	origins[i].mouse_link = mouse_capture_at(mouse_frontier,
				    bytes[i] == ESC || bytes[i] == CSI);
	origins[i].mouse_event = NULL;
	origins[i].mouse_producer = origins[i].mouse_link != &mouse_unknown;
	origins[i].mouse_native = true;
	if (origins[i].mouse_producer)
	    ++origins[i].mouse_link->producers;
	origins[i].spent = false;
	origins[i].literal = false;
	if (next != (long_u)-1)
	    origins[i].first = origins[i].last = ++next;
	else
	    origins[i].first = origins[i].last = 0;
    }
    // Assign storage identities separately from native source positions.
    input_origin_identity(origins, len);
}

    void
input_origin_identity(input_origin_T *origins, int len)
{
    static long_u next = 0;
    int i;

    for (i = 0; i < len; ++i)
	origins[i].identity = next == (long_u)-1 ? 0 : ++next;
}

    void
input_origin_unknown(input_origin_T *origins, int len)
{
    int i;

    input_origin_identity(origins, len);
    for (i = 0; i < len; ++i)
    {
	origins[i].first = origins[i].last = 0;
	origins[i].mouse_link = NULL;
	origins[i].mouse_event = NULL;
	origins[i].mouse_producer = false;
	origins[i].mouse_native = false;
	origins[i].spent = false;
	origins[i].literal = false;
    }
}

    input_origin_T
input_origin_span(input_origin_T *origins, int len)
{
    input_origin_T span = {0, 0, 0, false, false};
    int i;

    if (len <= 0 || origins == NULL)
	return span;
    span = origins[0];
    for (i = 1; i < len; ++i)
    {
	span.spent = span.spent || origins[i].spent;
	span.literal = span.literal || origins[i].literal;
	if (span.first == 0 || origins[i].first == 0
		|| origins[i].first < origins[i - 1].first
		|| (origins[i].first > span.last
		    && origins[i].first - span.last != 1))
	{
	    span.first = span.last = 0;
	}
	if (span.first != 0 && origins[i].last > span.last)
	    span.last = origins[i].last;
    }
    return span;
}

    void
mouse_carrier_ref(mouse_carrier_T *carrier)
{
    if (carrier != NULL)
	++carrier->refs;
}

    void
mouse_carrier_unref(mouse_carrier_T *carrier)
{
    if (carrier != NULL && --carrier->refs == 0)
    {
#ifdef FEAT_EVAL
	--mouse_carrier_count;
#endif
	vim_free(carrier->bytes);
	input_origins_unref(carrier->origins, carrier->len, true);
	vim_free(carrier->origins);
	vim_free(carrier->packets);
	mouse_event_drop(carrier->mouse_event);
	mouse_episode_unref(carrier->reserved_episode);
	vim_free(carrier);
    }
}

/* Mark only interpreted source bytes, not a reservation's lookahead tail. */
    static void
mouse_carrier_spend(mouse_carrier_T *carrier, int insertion, int inserted)
{
    typebuf_owner_T *owner = carrier->owner;
    int i;

    if (owner == NULL || owner->tbo_closed
	    || (carrier->state != MC_DECODED_READY && !carrier->decoding))
	return;
    for (i = 0; i < carrier->consumed; ++i)
    {
	int pos = carrier->offset + i;
	if (pos >= insertion)
	    pos += inserted;
	if (pos >= 0 && owner->tbo_typebuf.tb_off + pos
						 < owner->tbo_typebuf.tb_buflen
		&& owner->tbo_origins[owner->tbo_typebuf.tb_off + pos].identity
						== carrier->origins[i].identity)
	    owner->tbo_origins[owner->tbo_typebuf.tb_off + pos].spent = true;
    }
}

    static void
mouse_carrier_literal(mouse_carrier_T *carrier, int insertion, int inserted)
{
    typebuf_owner_T *owner = carrier->owner;
    int len = carrier->state == MC_PUBLISHED
					 ? carrier->coverage : carrier->consumed;

    if (owner == NULL || owner->tbo_closed)
	return;
    for (int i = 0; i < len; ++i)
    {
	int pos = carrier->offset + i;
	if (pos >= insertion)
	    pos += inserted;
	if (pos >= 0 && owner->tbo_typebuf.tb_off + pos
						 < owner->tbo_typebuf.tb_buflen)
	{
	    input_origin_T *origin = &owner->tbo_origins[owner->tbo_typebuf.tb_off + pos];
	    long_u identity = carrier->state == MC_PUBLISHED
		? carrier->result_ids[carrier->view_start + i]
		: carrier->origins[i].identity;
	    if (origin->spent && origin->identity == identity)
		origin->literal = true;
	}
    }
}

    static void
mouse_carrier_discard(mouse_carrier_T *carrier)
{
    if (carrier->state != MC_PUBLISHED)
    {
	carrier->disposition = carrier->state == MC_DECODED_READY
		|| carrier->decoding ? MC_CANCELED_DECODED : MC_UNINTERPRETED;
	carrier->state = MC_DISCARDED;
	if (carrier->mouse_event != NULL && carrier->mouse_event->press != NULL
		&& carrier->mouse_event->press->state == ME_PENDING)
	    mouse_episode_retire(carrier->mouse_event->press);
    }
}

/* Mutation hooks allocate nothing, including detaching retained carriers. */
    static void
typebuf_native_remove(int len, int offset, bool deletion)
{
    mouse_carrier_T **link = &typebuf_owner->tbo_carriers;

    while (*link != NULL)
    {
	mouse_carrier_T *carrier = *link;
	int end = carrier->offset + carrier->coverage;

	if (offset < end && offset + len > carrier->offset)
	{
	    if (carrier->state == MC_PUBLISHED && deletion
		    && offset <= carrier->offset && offset + len < end)
	    {
		int removed = offset + len - carrier->offset;
		carrier->view_start += removed;
		carrier->coverage -= removed;
		carrier->offset = offset;
		link = &carrier->next;
		continue;
	    }
	    mouse_carrier_spend(carrier, INT_MAX, 0);
	    mouse_carrier_literal(carrier, INT_MAX, 0);
	    mouse_carrier_discard(carrier);
	    carrier->dropped = offset <= carrier->offset && offset + len >= end;
	    carrier->damaged = !carrier->dropped;
	    carrier->owner = NULL;
	    *link = carrier->next;
	    carrier->next = NULL;
	    mouse_carrier_unref(carrier);
	}
	else
	{
	    if (deletion && offset + len <= carrier->offset)
		carrier->offset -= len;
	    link = &carrier->next;
	}
    }
}

    void
typebuf_native_delete(int len, int offset)
{
    if (len > 0)
	typebuf_native_remove(len, offset, true);
}

    void
typebuf_native_replace(int len, int offset)
{
    if (len > 0)
    {
	typebuf_native_remove(len, offset, false);
	input_origins_unref(typebuf_owner->tbo_origins + typebuf.tb_off + offset,
		len, false);
	input_origin_unknown(typebuf_owner->tbo_origins + typebuf.tb_off + offset,
		len);
    }
}

    void
typebuf_native_insert(int len, int offset)
{
    mouse_carrier_T **link = &typebuf_owner->tbo_carriers;

    if (len == 0)
	return;
    while (*link != NULL)
    {
	mouse_carrier_T *carrier = *link;
	if (offset > carrier->offset
		&& offset < carrier->offset + carrier->coverage)
	{
	    mouse_carrier_spend(carrier, offset, len);
	    mouse_carrier_literal(carrier, offset, len);
	    mouse_carrier_discard(carrier);
	    carrier->damaged = true;
	    carrier->owner = NULL;
	    *link = carrier->next;
	    carrier->next = NULL;
	    mouse_carrier_unref(carrier);
	}
	else
	{
	    if (offset <= carrier->offset)
		carrier->offset += len;
	    link = &carrier->next;
	}
    }
}

/*
 * Reserve before the decoder can write coordinates or held-button state.
 * One record per input byte bounds all possible packet starts.  The carrier
 * owns an immutable prefix image; an incomplete admission may extend it after
 * validation.  Packet identities are (retained carrier, image byte offset).
 */
    static int
mouse_sources_equal(input_origin_T *a, input_origin_T *b, int len)
{
    for (int i = 0; i < len; ++i)
	if (a[i].identity != b[i].identity || a[i].first != b[i].first
		|| a[i].last != b[i].last || a[i].spent != b[i].spent
		|| a[i].literal != b[i].literal || a[i].mouse_link != b[i].mouse_link
		|| a[i].mouse_event != b[i].mouse_event)
	    return false;
    return true;
}

    mouse_carrier_T *
mouse_carrier_prepare(int offset, bool *retry)
{
    typebuf_owner_T *owner = typebuf_owner;
    mouse_carrier_T *carrier;
    mouse_carrier_T *prepared;
    int count = typebuf.tb_change_cnt;
    int len = typebuf.tb_len - offset;
    int available = len;
    int old_off = typebuf.tb_off;
    input_origin_T anchor;

    if (retry != NULL)
	*retry = false;
    for (int i = 0; i < len; ++i)
	if (owner->tbo_origins[old_off + offset + i].spent)
	{
	    len = i;
	    break;
	}
    if (len <= 0 || (size_t)len > (size_t)INT_MAX / sizeof(mouse_packet_T))
	return NULL;
    anchor = owner->tbo_origins[old_off + offset];
    if (anchor.identity == 0)
	return NULL;
    for (carrier = owner->tbo_carriers; carrier != NULL; carrier = carrier->next)
	if (carrier->offset == offset)
	    break;
    if (carrier != NULL && carrier->len == len)
	return carrier;

    typebuf_owner_ref(owner);
    mouse_carrier_ref(carrier);
    prepared = ALLOC_CLEAR_ONE_ID(mouse_carrier_T, aid_mouse_carrier);
    if (prepared != NULL)
    {
#ifdef FEAT_EVAL
	++mouse_carrier_count;
#endif
	prepared->refs = 1;
	prepared->survivor = -1;
	prepared->bytes = alloc_id(len + 1, aid_mouse_carrier_bytes);
	if (prepared->bytes != NULL)
	    prepared->origins = (input_origin_T *)alloc_id(
			len * sizeof(input_origin_T), aid_mouse_carrier_origins);
	if (prepared->origins != NULL)
	    prepared->packets = (mouse_packet_T *)alloc_id(
			len * sizeof(mouse_packet_T), aid_mouse_carrier_packets);
	if (prepared->packets != NULL)
	{
	    prepared->mouse_event = ALLOC_CLEAR_ONE_ID(mouse_event_T, aid_mouse_event);
	    if (prepared->mouse_event != NULL)
	    {
		prepared->mouse_event->refs = 1;
#ifdef FEAT_EVAL
		++mouse_event_count;
#endif
		prepared->reserved_episode = mouse_episode_new();
	    }
	}
    }
#ifdef FEAT_EVAL
    if (mouse_prepare_term_for_testing)
    {
	mouse_prepare_term_for_testing = FALSE;
	(void)set_option_value((char_u *)"ttymouse", 0, (char_u *)"", 0);
    }
    if (mouse_prepare_flush_for_testing)
    {
	mouse_prepare_flush_for_testing = FALSE;
	flush_buffers(FLUSH_MINIMAL);
    }
#endif
    if (prepared == NULL || prepared->packets == NULL
	    || prepared->mouse_event == NULL || prepared->reserved_episode == NULL
	    || owner != typebuf_owner || owner->tbo_closed
	    || typebuf.tb_change_cnt != count
	    || typebuf.tb_off != old_off || typebuf.tb_len - offset != available
	    || owner->tbo_origins[old_off + offset].identity != anchor.identity
	    || (carrier != NULL && (carrier->owner != owner
		|| carrier->len > len
		|| memcmp(carrier->bytes, typebuf.tb_buf + typebuf.tb_off + offset,
							 carrier->len) != 0
		|| !mouse_sources_equal(carrier->origins,
			owner->tbo_origins + old_off + offset, carrier->len))))
    {
	mouse_carrier_unref(prepared);
	mouse_carrier_unref(carrier);
	typebuf_owner_unref(owner);
	return NULL;
    }
    mch_memmove(prepared->bytes, typebuf.tb_buf + typebuf.tb_off + offset, len);
    prepared->bytes[len] = NUL;
    mch_memmove(prepared->origins, owner->tbo_origins + typebuf.tb_off + offset,
						len * sizeof(input_origin_T));
    for (int i = 0; i < len; ++i)
    {
	prepared->origins[i].mouse_producer = false;
	input_origin_ref(&prepared->origins[i]);
    }
    prepared->len = len;
    prepared->coverage = len;
    prepared->barrier = len < available;
    prepared->offset = offset;
    prepared->owner = owner;
    if (carrier == NULL)
    {
	carrier = prepared;
	carrier->next = owner->tbo_carriers;
	owner->tbo_carriers = carrier;
    }
    else
    {
	mch_memmove(prepared->packets, carrier->packets,
				  carrier->packet_count * sizeof(mouse_packet_T));
	vim_free(carrier->bytes);
	input_origins_unref(carrier->origins, carrier->len, true);
	vim_free(carrier->origins);
	vim_free(carrier->packets);
	carrier->bytes = prepared->bytes;
	carrier->origins = prepared->origins;
	carrier->packets = prepared->packets;
	carrier->len = len;
	carrier->coverage = len;
	carrier->barrier = prepared->barrier;
	prepared->bytes = NULL;
	prepared->origins = NULL;
	prepared->packets = NULL;
	mouse_carrier_unref(prepared);
	mouse_carrier_unref(carrier); // preparation pin, owner still holds it
    }
    typebuf_owner_unref(owner);
    if (retry != NULL)
	*retry = true;
#ifdef FEAT_EVAL
    if (mouse_carrier_hold_for_testing)
    {
	mouse_carrier_unref(mouse_carrier_for_testing);
	mouse_carrier_for_testing = carrier;
	mouse_carrier_ref(carrier);
    }
#endif
    return carrier;
}

    void
mouse_carrier_packet(mouse_carrier_T *carrier, int start, int end)
{
    mouse_packet_T *packet;

    if (carrier == NULL || start < 0 || end <= start || end > carrier->len)
	return;
    packet = &carrier->packets[carrier->packet_count++];
    packet->start = start;
    packet->len = end - start;
    packet->origin = input_origin_span(carrier->origins + start, end - start);
    packet->disposition = MP_PENDING;
    carrier->consumed = end;
}

    static void
mouse_native_bind(mouse_carrier_T *carrier)
{
    mouse_event_T *event = carrier->mouse_event;
    mouse_packet_T *survivor;
    input_origin_T *first;
    mouse_link_T *before;
    int click = false;
    int drag = false;

    if (carrier->survivor < 0 || carrier->survivor >= carrier->packet_count)
	return;
    survivor = &carrier->packets[carrier->survivor];
    first = &carrier->origins[survivor->start];
    before = first->mouse_link;
    if (first->mouse_native && before != NULL && !before->settled)
	before = before->parent;
    if (before == NULL)
	before = &mouse_unknown;
    event->key = carrier->key;
    get_mouse_button(KEY2TERMCAP1(event->key), &click, &drag);
    if (click)
    {
	event->press = carrier->reserved_episode;
	carrier->reserved_episode = NULL;
	event->origin = carrier->origins[survivor->start + survivor->len - 1].mouse_link;
	if (event->origin == NULL)
	    event->origin = &mouse_unknown;
    }
    else
    {
	event->origin = drag || carrier->is_release ? before : &mouse_orphan;
	mouse_episode_unref(carrier->reserved_episode);
	carrier->reserved_episode = NULL;
    }
    mouse_link_ref(event->origin);
    if (carrier->state == MC_DISCARDED && event->press != NULL)
	mouse_episode_retire(event->press);
    for (int packet = 0; packet < carrier->packet_count; ++packet)
    {
	mouse_packet_T *part = &carrier->packets[packet];
	for (int i = part->start; i < part->start + part->len; ++i)
	{
	    input_origin_T *origin = &carrier->origins[i];
	    if (!origin->mouse_native || origin->mouse_link == NULL)
		continue;
	    if (click)
		mouse_link_set(origin->mouse_link,
			packet == carrier->survivor ? MPR_EPISODE : MPR_ORPHAN,
			packet == carrier->survivor ? event->press : NULL);
	    else if (packet == carrier->survivor && !drag)
		mouse_link_set(origin->mouse_link, MPR_ORPHAN, NULL);
	    else
		mouse_link_alias(origin->mouse_link);
	}
    }
    if (carrier->owner != NULL && !carrier->owner->tbo_closed
		&& carrier->state == MC_RAW)
	for (int i = 0; i < carrier->consumed; ++i)
	{
	    input_origin_T *origin = &carrier->owner->tbo_origins[
			    carrier->owner->tbo_typebuf.tb_off + carrier->offset + i];
	    if (origin->identity == carrier->origins[i].identity)
	    {
		mouse_event_unref(origin->mouse_event);
		origin->mouse_event = event;
		mouse_event_ref(event);
	    }
	}
}

/* Cache even a canceled decode for inspection, without resurrecting it. */
    void
mouse_carrier_cache(mouse_carrier_T *carrier, char_u *bytes, int len,
	int key, int modifiers)
{
    int i;

    if (carrier == NULL || carrier->result_valid)
	return;
    mch_memmove(carrier->result, bytes, len);
    carrier->result[len] = NUL;
    carrier->result_len = len;
    carrier->key = key;
    carrier->modifiers = modifiers;
    carrier->row = mouse_row;
    carrier->col = mouse_col;
    carrier->result_valid = true;
    mouse_native_bind(carrier);
    carrier->decoding = false;
    for (i = 0; i < carrier->packet_count; ++i)
	carrier->packets[i].disposition = i == carrier->survivor
						 ? MP_SURVIVOR : MP_COALESCED;
    if (carrier->state == MC_RAW)
    {
	carrier->state = MC_DECODED_READY;
	mouse_carrier_spend(carrier, INT_MAX, 0);
    }
}

    static mouse_carrier_T **
mouse_carrier_link(typebuf_owner_T *owner, mouse_carrier_T *carrier)
{
    mouse_carrier_T **link = &owner->tbo_carriers;

    while (*link != NULL && *link != carrier)
	link = &(*link)->next;
    return link;
}

    static int
mouse_carrier_valid(typebuf_owner_T *owner, mouse_carrier_T *carrier)
{
    typebuf_T *buf = &owner->tbo_typebuf;
    int i;
    int offset = carrier->offset;

    if (owner->tbo_closed || carrier->owner != owner
	    || carrier->state != MC_DECODED_READY || !carrier->result_valid
	    || *mouse_carrier_link(owner, carrier) == NULL
	    || offset < 0 || carrier->coverage != carrier->consumed
	    || carrier->coverage <= 0 || offset > buf->tb_len
	    || carrier->coverage > buf->tb_len - offset)
	return false;
    if (memcmp(carrier->bytes, buf->tb_buf + buf->tb_off + offset,
						     carrier->coverage) != 0)
	return false;
    for (i = 0; i < carrier->coverage; ++i)
    {
	input_origin_T *origin = &owner->tbo_origins[buf->tb_off + offset + i];
	input_origin_T *source = &carrier->origins[i];
	if (origin->identity != source->identity
		|| origin->first != source->first || origin->last != source->last)
	    return false;
    }
    return true;
}

    static void
mouse_carrier_cancel(typebuf_owner_T *owner, mouse_carrier_T *carrier)
{
    mouse_carrier_T **link = mouse_carrier_link(owner, carrier);

    if (*link == NULL)
	return;
    mouse_carrier_spend(carrier, INT_MAX, 0);
    mouse_carrier_literal(carrier, INT_MAX, 0);
    mouse_carrier_discard(carrier);
    carrier->damaged = true;
    *link = carrier->next;
    carrier->next = NULL;
    carrier->owner = NULL;
    mouse_carrier_unref(carrier);
}

    static int
typebuf_count_delete(int count, int offset, int len)
{
    return count <= offset ? count : count < offset + len ? offset : count - len;
}

/*
 * The sole realization endpoint.  Prepared arrays contain no old input: copy
 * current owned storage only after revalidation.  One capacity reprepare is
 * allowed; a continually growing producer cannot trap a reader in a retry loop.
 */
    int
mouse_carrier_publish(mouse_carrier_T *carrier)
{
    typebuf_owner_T *owner;
    char_u *bytes = NULL;
    char_u *flags = NULL;
    input_origin_T *origins = NULL;
    int status = OK;
    int attempt;

    if (carrier == NULL || carrier->state != MC_DECODED_READY)
	return OK;
    owner = carrier->owner;
    if (owner == NULL)
	return OK;
    mouse_carrier_ref(carrier);
    typebuf_owner_ref(owner);
    if (owner == typebuf_owner && carrier->result_len > carrier->consumed)
	state_no_longer_safe("mouse carrier publication");
    for (attempt = 0; attempt < 2; ++attempt)
    {
	typebuf_T *buf = &owner->tbo_typebuf;
	int extra = carrier->result_len - carrier->consumed;
	int capacity = 0;
	int offset;
	int oldoff;
	int newoff;
	int tail;
	bool allocate;
	mouse_carrier_T **link;
	input_origin_T projected;
	char_u *oldbytes = NULL;
	char_u *oldflags = NULL;
	input_origin_T *oldorigins = NULL;

	if (carrier->state != MC_DECODED_READY || owner->tbo_closed)
	{
	    status = OK;
	    break;
	}
	if (!mouse_carrier_valid(owner, carrier))
	{
	    mouse_carrier_cancel(owner, carrier);
	    status = OK;
	    break;
	}
	allocate = extra > 0 && !(carrier->offset == 0 && extra <= buf->tb_off);
#ifdef FEAT_EVAL
	allocate = allocate || mouse_publish_force_for_testing;
#endif
	if (allocate)
	{
	    int margin = 5 * (MAXMAPLEN + 4);
	    if (buf->tb_len > INT_MAX - margin - (extra > 0 ? extra : 0))
	    {
		status = FAIL;
		break;
	    }
	    capacity = buf->tb_len + (extra > 0 ? extra : 0) + margin;
	    if ((size_t)capacity > (size_t)INT_MAX / sizeof(input_origin_T))
	    {
		status = FAIL;
		break;
	    }
	    bytes = alloc_id(capacity, aid_mouse_publish_bytes);
	    if (bytes != NULL)
		flags = alloc_id(capacity, aid_mouse_publish_flags);
	    if (flags != NULL)
		origins = (input_origin_T *)alloc_id(
			capacity * sizeof(input_origin_T), aid_mouse_publish_origins);
#ifdef FEAT_EVAL
	    if (mouse_publish_flush_for_testing)
	    {
		mouse_publish_flush_for_testing = FALSE;
		flush_buffers(FLUSH_MINIMAL);
	    }
	    if (mouse_publish_callback_for_testing)
	    {
		int busy = vgetc_busy;
		mouse_publish_callback_for_testing = FALSE;
		vgetc_busy = 0;
		do_cmdline_cmd((char_u *)"call NativePublishCallback()");
		vgetc_busy = busy;
	    }
#endif
	}
	// No borrowed pointer or pre-recovery geometry is used below this point.
	if (carrier->state != MC_DECODED_READY || owner->tbo_closed)
	{
	    status = OK;
	    break;
	}
	if (!mouse_carrier_valid(owner, carrier))
	{
	    mouse_carrier_cancel(owner, carrier);
	    status = OK;
	    break;
	}
	if (allocate && origins == NULL)
	{
	    status = FAIL;
	    break;
	}
	offset = carrier->offset;
	oldoff = buf->tb_off;
	newoff = allocate ? MAXMAPLEN + 4 : oldoff;
	if (!allocate && extra > 0)
	    newoff -= extra;
	else if (!allocate && extra < 0)
	{
	    if (offset == 0 && buf->tb_buflen - (oldoff - extra) >= 3 * MAXMAPLEN + 3)
		newoff -= extra;
	    else if (oldoff > MAXMAPLEN)
		newoff = MAXMAPLEN;
	}
	if (allocate && buf->tb_len + extra > capacity - newoff - 1)
	{
	    vim_free(bytes);
	    vim_free(flags);
	    vim_free(origins);
	    bytes = flags = NULL;
	    origins = NULL;
	    status = FAIL;
	    continue;
	}
	status = OK;
	if (!allocate)
	{
	    bytes = buf->tb_buf;
	    flags = buf->tb_noremap;
	    origins = owner->tbo_origins;
	}
	// Dispositions and destination ownership are committed without callbacks.
	mouse_event_ref(carrier->mouse_event);
	link = &owner->tbo_carriers;
	while (*link != NULL)
	{
	    mouse_carrier_T *other = *link;
	    if (other == carrier)
		link = &other->next;
	    else if (other->offset < offset + carrier->consumed
		    && other->offset + other->coverage > offset)
	    {
		mouse_carrier_spend(other, INT_MAX, 0);
		mouse_carrier_discard(other);
		other->dropped = true;
		other->owner = NULL;
		*link = other->next;
		other->next = NULL;
		mouse_carrier_unref(other);
	    }
	    else
	    {
		if (other->offset >= offset + carrier->consumed)
		    other->offset += extra;
		link = &other->next;
	    }
	}
	tail = buf->tb_len - offset - carrier->consumed;
	input_origins_unref(owner->tbo_origins + oldoff + offset,
							carrier->consumed, true);
	mch_memmove(bytes + newoff, buf->tb_buf + oldoff, offset);
	mch_memmove(flags + newoff, buf->tb_noremap + oldoff, offset);
	mch_memmove(origins + newoff, owner->tbo_origins + oldoff,
						offset * sizeof(input_origin_T));
	if (extra > 0)
	{
	    vim_memset(flags + newoff + offset, RM_YES, extra);
	    mch_memmove(flags + newoff + offset + extra,
			buf->tb_noremap + oldoff + offset, carrier->consumed);
	}
	else
	    mch_memmove(flags + newoff + offset,
			buf->tb_noremap + oldoff + offset - extra, carrier->result_len);
	mch_memmove(bytes + newoff + offset + carrier->result_len,
		buf->tb_buf + oldoff + offset + carrier->consumed, tail + 1);
	mch_memmove(flags + newoff + offset + carrier->result_len,
		buf->tb_noremap + oldoff + offset + carrier->consumed, tail);
	mch_memmove(origins + newoff + offset + carrier->result_len,
		owner->tbo_origins + oldoff + offset + carrier->consumed,
		tail * sizeof(input_origin_T));
	mch_memmove(bytes + newoff + offset, carrier->result, carrier->result_len);
	projected = carrier->packets[carrier->survivor].origin;
	projected.spent = true;
	projected.literal = false;
	projected.mouse_event = carrier->mouse_event;
	projected.mouse_link = carrier->mouse_event->origin;
	projected.mouse_producer = false;
	projected.mouse_native = false;
	for (int i = 0; i < carrier->result_len; ++i)
	{
	    origins[newoff + offset + i] = projected;
	    input_origin_ref(&origins[newoff + offset + i]);
	}
	input_origin_identity(origins + newoff + offset, carrier->result_len);
	for (int i = 0; i < carrier->result_len; ++i)
	    carrier->result_ids[i] = origins[newoff + offset + i].identity;
	if (extra > 0)
	{
	    if (buf->tb_maplen > offset)
		buf->tb_maplen += extra;
	    if (buf->tb_silent > offset)
	    {
		buf->tb_silent += extra;
		if (owner == typebuf_owner)
		    cmd_silent = TRUE;
	    }
	    if (buf->tb_no_abbr_cnt && offset == 0)
		buf->tb_no_abbr_cnt += extra;
	}
	else if (extra < 0)
	{
	    buf->tb_maplen = typebuf_count_delete(buf->tb_maplen, offset, -extra);
	    buf->tb_silent = typebuf_count_delete(buf->tb_silent, offset, -extra);
	    buf->tb_no_abbr_cnt = typebuf_count_delete(buf->tb_no_abbr_cnt, offset, -extra);
#if defined(FEAT_CLIENTSERVER) || defined(FEAT_EVAL)
	    if (owner == typebuf_owner)
		typebuf_was_filled = FALSE;
#endif
	}
	if (extra != 0 && ++buf->tb_change_cnt == 0)
	    buf->tb_change_cnt = 1;
	buf->tb_len += extra;
	buf->tb_off = newoff;
	if (allocate)
	{
	    oldbytes = buf->tb_buf;
	    oldflags = buf->tb_noremap;
	    oldorigins = owner->tbo_origins;
	    buf->tb_buf = bytes;
	    buf->tb_noremap = flags;
	    owner->tbo_origins = origins;
	    buf->tb_buflen = capacity;
	}
	bytes = flags = NULL;
	origins = NULL;
	carrier->coverage = carrier->result_len;
	carrier->view_start = 0;
	carrier->state = MC_PUBLISHED;
	carrier->disposition = MC_DELIVERED;
	mouse_event_unref(carrier->mouse_event);
	if (oldbytes != typebuf_init)
	    vim_free(oldbytes);
	if (oldflags != noremapbuf_init)
	    vim_free(oldflags);
	if (oldorigins != originbuf_init)
	    vim_free(oldorigins);
#ifdef FEAT_EVAL
	++mouse_publish_count;
#endif
	if (carrier->coverage == 0)
	{
	    link = mouse_carrier_link(owner, carrier);
	    *link = carrier->next;
	    carrier->next = NULL;
	    carrier->owner = NULL;
	    carrier->dropped = true;
	    mouse_carrier_unref(carrier);
	}
	break;
    }
    vim_free(bytes);
    vim_free(flags);
    vim_free(origins);
    typebuf_owner_unref(owner);
    mouse_carrier_unref(carrier);
    return status;
}

/* Normalize the authoritative queue before any mapping or byte observation. */
    int
typebuf_normalize(void)
{
    typebuf_owner_T *owner = typebuf_owner;
    mouse_carrier_T *carrier;

    for (carrier = owner->tbo_carriers; carrier != NULL; carrier = carrier->next)
    {
	if (carrier->decoding)
	    return FAIL;
	if (carrier->state == MC_DECODED_READY)
	{
	    if (mouse_carrier_publish(carrier) == FAIL)
		return FAIL;
	    // Publication can reenter, change owners, or remove this list node.
	    return KEYLEN_CACHE_RETRY;
	}
    }
    for (carrier = owner->tbo_carriers; carrier != NULL; carrier = carrier->next)
	if (carrier->state == MC_PUBLISHED && carrier->offset == 0)
	{
	    mouse_row = carrier->row;
	    mouse_col = carrier->col;
	    break;
	}
    return OK;
}

    static mouse_event_T *
mouse_logical_event(int key, mouse_link_T *before, mouse_link_T *after,
	mouse_event_T *transfer)
{
    mouse_event_T *event;
    int click = false;
    int drag = false;

    if (transfer != NULL && transfer->key == key)
    {
	mouse_event_hold(transfer);
	return transfer;
    }
    event = ALLOC_CLEAR_ONE_ID(mouse_event_T, aid_mouse_event);
    if (event == NULL)
	return NULL;
    event->refs = 1;
    event->key = key;
#ifdef FEAT_EVAL
    ++mouse_event_count;
#endif
    get_mouse_button(KEY2TERMCAP1(key), &click, &drag);
    if (click)
    {
	event->press = mouse_episode_new();
	if (event->press == NULL)
	{
	    mouse_event_drop(event);
	    return NULL;
	}
	mouse_link_set(after, MPR_EPISODE, event->press);
	event->origin = after;
	mouse_link_ref(after);
    }
    else
    {
	event->origin = before;
	mouse_link_ref(before);
    }
    return event;
}

    static void
mouse_plan_free(input_origin_T *plan, int len)
{
    if (plan == NULL)
	return;
    for (int i = 0; i < len; ++i)
	input_origin_unref(&plan[i], false);
    vim_free(plan);
}

/* Only complete encoded logical mouse events introduce event identities. */
    static input_origin_T *
mouse_plan(char_u *str, int len, mouse_link_T *capture, mouse_event_T *transfer,
	bool native, input_origin_T *given)
{
    input_origin_T *plan;
    mouse_link_T *current = capture == NULL ? &mouse_unknown : capture;

    if ((size_t)len > INT_MAX / sizeof(input_origin_T))
	return NULL;
    plan = (input_origin_T *)alloc_id(len * sizeof(input_origin_T), aid_mouse_event_plan);
    if (plan == NULL)
	return NULL;
    vim_memset(plan, 0, len * sizeof(input_origin_T));
    mouse_link_ref(current);
    for (int i = 0; i < len; )
    {
	int keypos = i;
	if (i + 5 < len && str[i] == K_SPECIAL && str[i + 1] == KS_MODIFIER
		&& str[i + 3] == K_SPECIAL)
	    keypos += 3;
	if (keypos + 2 < len && str[keypos] == K_SPECIAL
		&& is_mouse_key(TERMCAP2KEY(str[keypos + 1], str[keypos + 2])))
	{
	    int click = false;
	    int drag = false;
	    int key = TERMCAP2KEY(str[keypos + 1], str[keypos + 2]);
	    mouse_event_T *forward = transfer != NULL && transfer->key == key
							    ? transfer : NULL;
	    if (given != NULL && given[keypos].mouse_event != NULL)
		forward = given[keypos].mouse_event;
	    mouse_link_T *after;
	    get_mouse_button(KEY2TERMCAP1(key), &click, &drag);
	    after = forward != NULL ? forward->origin
		: click ? mouse_press_point(current) : current;
	    if (forward != NULL || after == current)
		mouse_link_ref(after);
	    mouse_event_T *event = mouse_logical_event(
		    key, current, after, forward);
	    if (event == NULL)
	    {
		if (click && forward == NULL)
		    mouse_link_set(after, MPR_ORPHAN, NULL);
		mouse_link_unref(after);
		mouse_link_unref(current);
		mouse_plan_free(plan, len);
		return NULL;
	    }
	    for (int j = i; j < keypos + 3; ++j)
	    {
		plan[j].mouse_event = event;
		plan[j].mouse_link = after;
		input_origin_ref(&plan[j]);
	    }
	    mouse_event_drop(event);
	    if (!click && !drag && mouse_frontier == current)
	    {
		mouse_link_unref(mouse_frontier);
		mouse_frontier = &mouse_orphan;
	    }
	    if (!click && !drag)
	    {
		mouse_link_unref(after);
		after = &mouse_orphan;
	    }
	    mouse_link_unref(current);
	    current = after;
	    i = keypos + 3;
	}
	else
	{
	    if (given != NULL)
	    {
		plan[i] = given[i];
		plan[i].mouse_producer = false;
		input_origin_ref(&plan[i]);
	    }
	    else
	    {
		mouse_link_T *point = mouse_capture_at(current,
				native && (str[i] == ESC || str[i] == CSI));
		plan[i].mouse_link = point;
		plan[i].mouse_producer = point != &mouse_unknown;
		plan[i].mouse_native = native;
		if (plan[i].mouse_producer)
		    ++point->producers;
		mouse_link_unref(current);
		current = point;
		mouse_link_ref(current);
	    }
	    ++i;
	}
    }
    mouse_link_unref(current);
    return plan;
}

    int
noremap_keys(void)
{
    return KeyNoremap & (RM_NONE|RM_SCRIPT);
}

/*
 * Insert a string in position 'offset' in the typeahead buffer (for "@r"
 * and ":normal" command, vgetorpeek() and check_termcode()).
 *
 * If "noremap" is REMAP_YES, new string can be mapped again.
 * If "noremap" is REMAP_NONE, new string cannot be mapped again.
 * If "noremap" is REMAP_SKIP, first char of new string cannot be mapped again,
 * but abbreviations are allowed.
 * If "noremap" is REMAP_SCRIPT, new string cannot be mapped again, except for
 *			script-local mappings.
 * If "noremap" is > 0, that many characters of the new string cannot be mapped.
 *
 * If "nottyped" is TRUE, the string does not return KeyTyped (don't use when
 * "offset" is non-zero!).
 *
 * If "silent" is TRUE, cmd_silent is set when the characters are obtained.
 *
 * return FAIL for failure, OK otherwise
 */
    int
ins_typebuf_impl(
    char_u	*str,
    int		noremap,
    int		offset,
    int		nottyped,
    int		silent,
    mouse_link_T *capture,
    mouse_event_T *transfer,
    input_origin_T *given)
{
    char_u	*s1, *s2;
    int		newlen;
    int		addlen;
    int		i;
    int		newoff;
    int		val;
    int		nrm;
    input_origin_T *origins;
    input_origin_T *plan = NULL;
    typebuf_owner_T *plan_owner;
    int plan_count;

    init_typebuf();
    if (++typebuf.tb_change_cnt == 0)
	typebuf.tb_change_cnt = 1;
    state_no_longer_safe("ins_typebuf()");

    addlen = (int)STRLEN(str);
    plan_owner = typebuf_owner;
    plan_count = typebuf.tb_change_cnt;
    typebuf_owner_ref(plan_owner);
    if (addlen > 0)
    {
	if (mouse_input_prepare(addlen) == OK)
	    plan = mouse_plan(str, addlen, capture, transfer, !nottyped, given);
	if (plan == NULL || typebuf_owner != plan_owner || plan_owner->tbo_closed
		|| typebuf.tb_change_cnt != plan_count)
	{
	    mouse_plan_free(plan, addlen);
	    typebuf_owner_unref(plan_owner);
	    return FAIL;
	}
    }
    typebuf_owner_unref(plan_owner);

    if (offset == 0 && addlen <= typebuf.tb_off)
    {
	/*
	 * Easy case: there is room in front of typebuf.tb_buf[typebuf.tb_off]
	 */
	typebuf.tb_off -= addlen;
	mch_memmove(typebuf.tb_buf + typebuf.tb_off, str, (size_t)addlen);
    }
    else if (typebuf.tb_len == 0 && typebuf.tb_buflen
					       >= addlen + 3 * (MAXMAPLEN + 4))
    {
	/*
	 * Buffer is empty and string fits in the existing buffer.
	 * Leave some space before and after, if possible.
	 */
	typebuf.tb_off = (typebuf.tb_buflen - addlen - 3 * (MAXMAPLEN + 4)) / 2;
	mch_memmove(typebuf.tb_buf + typebuf.tb_off, str, (size_t)addlen);
    }
    else
    {
	int extra;

	/*
	 * Need to allocate a new buffer.
	 * In typebuf.tb_buf there must always be room for 3 * (MAXMAPLEN + 4)
	 * characters.  We add some extra room to avoid having to allocate too
	 * often.
	 */
	newoff = MAXMAPLEN + 4;
	extra = addlen + newoff + 4 * (MAXMAPLEN + 4);
	if (typebuf.tb_len > 2147483647 - extra)
	{
	    // string is getting too long for a 32 bit int
	    emsg(_(e_command_too_complex));    // also calls flush_buffers
	    setcursor();
	    mouse_plan_free(plan, addlen);
	    return FAIL;
	}
	newlen = typebuf.tb_len + extra;
	if ((size_t)newlen > (size_t)INT_MAX / sizeof(input_origin_T))
	{
	    mouse_plan_free(plan, addlen);
	    return FAIL;
	}
	typebuf_owner_T *owner = typebuf_owner;
	int change_cnt = typebuf.tb_change_cnt;
	typebuf_owner_ref(owner);
	s1 = alloc(newlen);
	if (s1 == NULL)		    // out of memory
	{
	    typebuf_owner_unref(owner);
	    mouse_plan_free(plan, addlen);
	    return FAIL;
	}
	s2 = alloc(newlen);
	origins = s2 == NULL ? NULL : (input_origin_T *)alloc_id(
			newlen * sizeof(input_origin_T), aid_typebuf_origins);
	if (origins == NULL || owner != typebuf_owner || owner->tbo_closed
		|| typebuf.tb_change_cnt != change_cnt)
	{
	    vim_free(s1);
	    vim_free(s2);
	    vim_free(origins);
	    typebuf_owner_unref(owner);
	    mouse_plan_free(plan, addlen);
	    return FAIL;
	}
	mch_memmove(origins + newoff, owner->tbo_origins + typebuf.tb_off,
					  offset * sizeof(input_origin_T));
	mch_memmove(origins + newoff + offset + addlen,
		owner->tbo_origins + typebuf.tb_off + offset,
		(typebuf.tb_len - offset) * sizeof(input_origin_T));
	if (owner->tbo_origins != originbuf_init)
	    vim_free(owner->tbo_origins);
	owner->tbo_origins = origins;
	typebuf_owner_unref(owner);
	typebuf.tb_buflen = newlen;

	// copy the old chars, before the insertion point
	mch_memmove(s1 + newoff, typebuf.tb_buf + typebuf.tb_off,
							      (size_t)offset);
	// copy the new chars
	mch_memmove(s1 + newoff + offset, str, (size_t)addlen);
	// copy the old chars, after the insertion point, including the	NUL at
	// the end
	mch_memmove(s1 + newoff + offset + addlen,
				     typebuf.tb_buf + typebuf.tb_off + offset,
				       (size_t)(typebuf.tb_len - offset + 1));
	if (typebuf.tb_buf != typebuf_init)
	    vim_free(typebuf.tb_buf);
	typebuf.tb_buf = s1;

	mch_memmove(s2 + newoff, typebuf.tb_noremap + typebuf.tb_off,
							      (size_t)offset);
	mch_memmove(s2 + newoff + offset + addlen,
		   typebuf.tb_noremap + typebuf.tb_off + offset,
					   (size_t)(typebuf.tb_len - offset));
	if (typebuf.tb_noremap != noremapbuf_init)
	    vim_free(typebuf.tb_noremap);
	typebuf.tb_noremap = s2;

	typebuf.tb_off = newoff;
    }
    typebuf_native_insert(addlen, offset);
    input_origin_unknown(typebuf_owner->tbo_origins + typebuf.tb_off + offset,
	    addlen);
    for (int i = 0; i < addlen; ++i)
    {
	input_origin_T *origin = &typebuf_owner->tbo_origins[typebuf.tb_off + offset + i];
	origin->mouse_event = plan[i].mouse_event;
	origin->mouse_link = plan[i].mouse_link;
	origin->mouse_producer = plan[i].mouse_producer;
	origin->mouse_native = plan[i].mouse_native;
	plan[i].mouse_event = NULL;
	plan[i].mouse_link = NULL;
	plan[i].mouse_producer = false;
    }
    mouse_plan_free(plan, addlen);
    typebuf.tb_len += addlen;

    // If noremap == REMAP_SCRIPT: do remap script-local mappings.
    if (noremap == REMAP_SCRIPT)
	val = RM_SCRIPT;
    else if (noremap == REMAP_SKIP)
	val = RM_ABBR;
    else
	val = RM_NONE;

    /*
     * Adjust typebuf.tb_noremap[] for the new characters:
     * If noremap == REMAP_NONE or REMAP_SCRIPT: new characters are
     *			(sometimes) not remappable
     * If noremap == REMAP_YES: all the new characters are mappable
     * If noremap  > 0: "noremap" characters are not remappable, the rest
     *			mappable
     */
    if (noremap == REMAP_SKIP)
	nrm = 1;
    else if (noremap < 0)
	nrm = addlen;
    else
	nrm = noremap;
    for (i = 0; i < addlen; ++i)
	typebuf.tb_noremap[typebuf.tb_off + i + offset] =
						  (--nrm >= 0) ? val : RM_YES;

    // tb_maplen and tb_silent only remember the length of mapped and/or
    // silent mappings at the start of the buffer, assuming that a mapped
    // sequence doesn't result in typed characters.
    if (nottyped || typebuf.tb_maplen > offset)
	typebuf.tb_maplen += addlen;
    if (silent || typebuf.tb_silent > offset)
    {
	typebuf.tb_silent += addlen;
	cmd_silent = TRUE;
    }
    if (typebuf.tb_no_abbr_cnt && offset == 0)	// and not used for abbrev.s
	typebuf.tb_no_abbr_cnt += addlen;

    return OK;
}

    int
ins_typebuf_provenance(char_u *str, int noremap, int offset, int nottyped,
	int silent, mouse_link_T *capture, mouse_event_T *transfer)
{
    int result;

    mouse_link_ref(capture);
    mouse_event_ref(transfer);
    result = ins_typebuf_impl(str, noremap, offset, nottyped, silent, capture, transfer, NULL);
    mouse_event_unref(transfer);
    mouse_link_unref(capture);
    return result;
}

    int
ins_typebuf_mouse(mouse_string_T *string, int noremap, int offset, int nottyped, int silent)
{
    mouse_link_T *capture = mouse_frontier;
    int result;

    mouse_string_ref(string);
    mouse_link_ref(capture);
    result = ins_typebuf_impl(string->bytes, noremap, offset, nottyped, silent,
					capture, NULL, string->origins);
    mouse_link_unref(capture);
    mouse_string_unref(string);
    return result;
}

    int
ins_typebuf(char_u *str, int noremap, int offset, int nottyped, int silent)
{
    return ins_typebuf_provenance(str, noremap, offset, nottyped, silent,
							mouse_frontier, NULL);
}

/*
 * Put character "c" back into the typeahead buffer.
 * Can be used for a character obtained by vgetc() that needs to be put back.
 * Uses cmd_silent, KeyTyped and KeyNoremap to restore the flags belonging to
 * the char.
 * Returns the length of what was inserted.
 */
    int
ins_char_typebuf(int c, int modifiers)
{
    char_u	buf[MB_MAXBYTES * 3 + 4];
    int		len = special_to_buf(c, modifiers, TRUE, buf);

    buf[len] = NUL;
    (void)ins_typebuf_provenance(buf, KeyNoremap, 0, !KeyTyped, cmd_silent,
						mouse_input_link, mouse_input_event);
    return len;
}

/*
 * Return TRUE if the typeahead buffer was changed (while waiting for a
 * character to arrive).  Happens when a message was received from a client or
 * from feedkeys().
 * But check in a more generic way to avoid trouble: When "typebuf.tb_buf"
 * changed it was reallocated and the old pointer can no longer be used.
 * Or "typebuf.tb_off" may have been changed and we would overwrite characters
 * that was just added.
 * Pending asynchronous input also makes this return TRUE.  For synchronous
 * allocation revalidation, compare the owner and change counter directly.
 */
    int
typebuf_changed(
    int		tb_change_cnt)	// old value of typebuf.tb_change_cnt
{
    return (tb_change_cnt != 0 && (typebuf.tb_change_cnt != tb_change_cnt
#if defined(FEAT_CLIENTSERVER) || defined(FEAT_EVAL)
	    || typebuf_was_filled
#endif
	   ));
}

/*
 * Return TRUE if there are no characters in the typeahead buffer that have
 * not been typed (result from a mapping or come from ":normal").
 */
    int
typebuf_typed(void)
{
    return typebuf.tb_maplen == 0;
}

/*
 * Return the number of characters that are mapped (or not typed).
 */
    int
typebuf_maplen(void)
{
    return typebuf.tb_maplen;
}

/*
 * remove "len" characters from typebuf.tb_buf[typebuf.tb_off + offset]
 */
    void
del_typebuf(int len, int offset)
{
    int	    i;

    if (len == 0)
	return;		// nothing to do

    typebuf_native_delete(len, offset);
    input_origins_unref(typebuf_owner->tbo_origins + typebuf.tb_off + offset,
							   len, mouse_read_transfer);
    typebuf.tb_len -= len;

    /*
     * Easy case: Just increase typebuf.tb_off.
     */
    if (offset == 0 && typebuf.tb_buflen - (typebuf.tb_off + len)
							 >= 3 * MAXMAPLEN + 3)
	typebuf.tb_off += len;
    /*
     * Have to move the characters in typebuf.tb_buf[] and typebuf.tb_noremap[]
     */
    else
    {
	i = typebuf.tb_off + offset;
	/*
	 * Leave some extra room at the end to avoid reallocation.
	 */
	if (typebuf.tb_off > MAXMAPLEN)
	{
	    mch_memmove(typebuf.tb_buf + MAXMAPLEN,
			     typebuf.tb_buf + typebuf.tb_off, (size_t)offset);
	    mch_memmove(typebuf.tb_noremap + MAXMAPLEN,
			 typebuf.tb_noremap + typebuf.tb_off, (size_t)offset);
	    mch_memmove(typebuf_owner->tbo_origins + MAXMAPLEN,
		    typebuf_owner->tbo_origins + typebuf.tb_off,
		    offset * sizeof(input_origin_T));
	    typebuf.tb_off = MAXMAPLEN;
	}
	// adjust typebuf.tb_buf (include the NUL at the end)
	mch_memmove(typebuf.tb_buf + typebuf.tb_off + offset,
						     typebuf.tb_buf + i + len,
				       (size_t)(typebuf.tb_len - offset + 1));
	// adjust typebuf.tb_noremap[]
	mch_memmove(typebuf.tb_noremap + typebuf.tb_off + offset,
					 typebuf.tb_noremap + i + len,
					   (size_t)(typebuf.tb_len - offset));
	mch_memmove(typebuf_owner->tbo_origins + typebuf.tb_off + offset,
		typebuf_owner->tbo_origins + i + len,
		(typebuf.tb_len - offset) * sizeof(input_origin_T));
    }

    if (typebuf.tb_maplen > offset)		// adjust tb_maplen
    {
	if (typebuf.tb_maplen < offset + len)
	    typebuf.tb_maplen = offset;
	else
	    typebuf.tb_maplen -= len;
    }
    if (typebuf.tb_silent > offset)		// adjust tb_silent
    {
	if (typebuf.tb_silent < offset + len)
	    typebuf.tb_silent = offset;
	else
	    typebuf.tb_silent -= len;
    }
    if (typebuf.tb_no_abbr_cnt > offset)	// adjust tb_no_abbr_cnt
    {
	if (typebuf.tb_no_abbr_cnt < offset + len)
	    typebuf.tb_no_abbr_cnt = offset;
	else
	    typebuf.tb_no_abbr_cnt -= len;
    }

#if defined(FEAT_CLIENTSERVER) || defined(FEAT_EVAL)
    // Reset the flag that text received from a client or from feedkeys()
    // was inserted in the typeahead buffer.
    typebuf_was_filled = FALSE;
#endif
    if (++typebuf.tb_change_cnt == 0)
	typebuf.tb_change_cnt = 1;
}

/*
 * State for adding bytes to a recording or 'showcmd'.
 */
typedef struct
{
    char_u	buf[MB_MAXBYTES * 3 + 4];
    int		prev_c;
    size_t	buflen;
    unsigned	pending_special;
    unsigned	pending_mbyte;
} gotchars_state_T;

/*
 * Add a single byte to a recording or 'showcmd'.
 * Return TRUE if a full key has been received, FALSE otherwise.
 */
    static int
gotchars_add_byte(gotchars_state_T *state, char_u byte)
{
    int		c = state->buf[state->buflen++] = byte;
    int		retval = FALSE;
    int		in_special = state->pending_special > 0;
    int		in_mbyte = state->pending_mbyte > 0;

    if (in_special)
	state->pending_special--;
    else if (c == K_SPECIAL
#ifdef FEAT_GUI
		|| c == CSI
#endif
	    )
	// When receiving a special key sequence, store it until we have all
	// the bytes and we can decide what to do with it.
	state->pending_special = 2;

    if (state->pending_special > 0)
	goto ret_false;

    if (in_mbyte)
	state->pending_mbyte--;
    else
    {
	if (in_special)
	{
	    if (state->prev_c == KS_MODIFIER)
		// When receiving a modifier, wait for the modified key.
		goto ret_false;
	    c = TO_SPECIAL(state->prev_c, c);
	    // Drop K_FOCUSGAINED, K_FOCUSLOST and K_COMPLETE_DELAY, they are
	    // not useful in a recording.
	    if (c == K_FOCUSGAINED || c == K_FOCUSLOST || c == K_COMPLETE_DELAY)
		state->buflen = 0;
	}
	// When receiving a multibyte character, store it until we have all
	// the bytes, so that it won't be split between two buffer blocks,
	// and delete_buff_tail() will work properly.
	state->pending_mbyte = MB_BYTE2LEN_CHECK(c) - 1;
    }

    if (state->pending_mbyte > 0)
	goto ret_false;

    retval = TRUE;
ret_false:
    state->prev_c = c;
    return retval;
}

/*
 * Write typed characters to script file.
 * If recording is on put the character in the record buffer.
 */
    static void
gotchars(char_u *chars, int len, input_origin_T *origins)
{
    char_u		*s = chars;
    size_t		i;
    int			todo = len;
    static gotchars_state_T state;

    while (todo-- > 0)
    {
	if (state.buflen == 0)
	{
	    mouse_event_unref(mouse_record_pending_event);
	    mouse_link_unref(mouse_record_pending_link);
	    mouse_record_pending_event = origins == NULL ? NULL : origins[len - todo - 1].mouse_event;
	    mouse_record_pending_link = origins == NULL ? NULL : origins[len - todo - 1].mouse_link;
	    mouse_event_ref(mouse_record_pending_event);
	    mouse_link_ref(mouse_record_pending_link);
	}
	if (!gotchars_add_byte(&state, *s++))
	    continue;

	// Handle one byte at a time; no translation to be done.
	for (i = 0; i < state.buflen; ++i)
	    updatescript(state.buf[i]);

	if (reg_recording != 0)
	{
	    state.buf[state.buflen] = NUL;
	    mouse_record_event = mouse_record_pending_event;
	    mouse_record_link = mouse_record_pending_link;
	    add_buff(&recordbuff, state.buf, (long)state.buflen);
	    mouse_record_event = NULL;
	    mouse_record_link = NULL;
	    // remember how many chars were last recorded
	    last_recorded_len += state.buflen;
	}
	state.buflen = 0;
	mouse_event_unref(mouse_record_pending_event);
	mouse_link_unref(mouse_record_pending_link);
	mouse_record_pending_event = NULL;
	mouse_record_pending_link = NULL;
    }

    may_sync_undo();

#ifdef FEAT_EVAL
    // output "debug mode" message next time in debug mode
    debug_did_msg = FALSE;
#endif

    // Since characters have been typed, consider the following to be in
    // another mapping.  Search string will be kept in history.
    ++maptick;
}

/*
 * Record an <Ignore> key.
 */
    void
gotchars_ignore(void)
{
    char_u nop_buf[3] = { K_SPECIAL, KS_EXTRA, KE_IGNORE };
    gotchars(nop_buf, 3, NULL);
}

/*
 * Undo the last gotchars() for "len" bytes.  To be used when putting a typed
 * character back into the typeahead buffer, thus gotchars() will be called
 * again.
 * Only affects recorded characters.
 */
    void
ungetchars(int len)
{
    if (reg_recording == 0)
	return;

    delete_buff_tail(&recordbuff, len);
    last_recorded_len -= len;
}

/*
 * Sync undo.  Called when typed characters are obtained from the typeahead
 * buffer, or when a menu is used.
 * Do not sync:
 * - In Insert mode, unless cursor key has been used.
 * - While reading a script file.
 * - When no_u_sync is non-zero.
 */
    static void
may_sync_undo(void)
{
    if ((!(State & (MODE_INSERT | MODE_CMDLINE)) || arrow_used)
					       && scriptin[curscript] == NULL)
	u_sync(FALSE);
}

/*
 * Keep an owner alive independently of its active or saved queue handle.
 */
    void
typebuf_owner_ref(typebuf_owner_T *owner)
{
    if (owner != NULL)
	++owner->tbo_refcount;
}

/*
 * Closing releases storage even when a retained reference keeps the owner
 * object alive.  A closed owner must not be used for input publication.
 */
    static void
typebuf_owner_close(typebuf_owner_T *owner)
{
    typebuf_T *buf;

    if (owner == NULL || owner->tbo_closed)
	return;
    owner->tbo_closed = true;
    input_origins_unref(owner->tbo_origins + owner->tbo_typebuf.tb_off,
						 owner->tbo_typebuf.tb_len, false);
    while (owner->tbo_carriers != NULL)
    {
	mouse_carrier_T *carrier = owner->tbo_carriers;
	owner->tbo_carriers = carrier->next;
	carrier->owner = NULL;
	carrier->next = NULL;
	carrier->dropped = true;
	mouse_carrier_discard(carrier);
	mouse_carrier_unref(carrier);
    }
    if (owner->tbo_origins != originbuf_init)
	vim_free(owner->tbo_origins);
    owner->tbo_origins = NULL;
    buf = &owner->tbo_typebuf;
    if (buf->tb_buf != typebuf_init)
	vim_free(buf->tb_buf);
    if (buf->tb_noremap != noremapbuf_init)
	vim_free(buf->tb_noremap);
    buf->tb_buf = NULL;
    buf->tb_noremap = NULL;
    buf->tb_buflen = 0;
    buf->tb_off = 0;
    buf->tb_len = 0;
    buf->tb_maplen = 0;
    buf->tb_silent = 0;
    buf->tb_no_abbr_cnt = 0;
}

    void
typebuf_owner_unref(typebuf_owner_T *owner)
{
    if (owner != NULL && --owner->tbo_refcount == 0)
    {
	typebuf_owner_close(owner);
	if (owner != &initial_typebuf_owner)
	{
#ifdef FEAT_EVAL
	    --typebuf_owner_count;
#endif
	    vim_free(owner);
	}
    }
}

/*
 * Prepare an empty owner without modifying the current one.  Allocation
 * recovery may change current input; do not take a header snapshot here.
 */
    static typebuf_owner_T *
alloc_typebuf_owner(void)
{
    typebuf_owner_T *owner;
#ifdef FEAT_EVAL
    static unsigned int next_test_id = 0;
#endif

    owner = ALLOC_CLEAR_ONE_ID(typebuf_owner_T, aid_typebuf_owner);
    if (owner == NULL)
	return NULL;
    owner->tbo_refcount = 1;
#ifdef FEAT_EVAL
    owner->tbo_test_id = ++next_test_id;
    ++typebuf_owner_count;
    if (typebuf_prepare_flush_for_testing)
    {
	typebuf_prepare_flush_for_testing = FALSE;
	flush_buffers(FLUSH_MINIMAL);
    }
#endif
    owner->tbo_typebuf.tb_buf = alloc_id(TYPELEN_INIT, aid_typebuf_buffer);
    if (owner->tbo_typebuf.tb_buf != NULL)
	owner->tbo_typebuf.tb_noremap = alloc_id(TYPELEN_INIT,
							 aid_typebuf_noremap);
    if (owner->tbo_typebuf.tb_noremap != NULL)
	owner->tbo_origins = (input_origin_T *)alloc_id(
		TYPELEN_INIT * sizeof(input_origin_T), aid_typebuf_origins);
    if (owner->tbo_typebuf.tb_buf == NULL
		|| owner->tbo_typebuf.tb_noremap == NULL
		|| owner->tbo_origins == NULL)
    {
	typebuf_owner_unref(owner);
	return NULL;
    }
    owner->tbo_typebuf.tb_buflen = TYPELEN_INIT;
    owner->tbo_typebuf.tb_off = MAXMAPLEN + 4;
    owner->tbo_typebuf.tb_buf[owner->tbo_typebuf.tb_off] = NUL;
    return owner;
}

/*
 * Switch only after all allocations are finished.  Seed the new counter from
 * the current owner, including any changes made during allocation recovery.
 */
    static void
use_typebuf_owner(typebuf_owner_T *owner)
{
    owner->tbo_typebuf.tb_change_cnt = typebuf.tb_change_cnt;
    if (++owner->tbo_typebuf.tb_change_cnt == 0)
	owner->tbo_typebuf.tb_change_cnt = 1;
    typebuf_owner = owner;
#if defined(FEAT_CLIENTSERVER) || defined(FEAT_EVAL)
    typebuf_was_filled = FALSE;
#endif
}

/*
 * When doing ":so! file", the current typeahead needs to be saved, and
 * restored when "file" has been read completely.
 */
static typebuf_owner_T *saved_typebuf[NSCRIPT];

    int
save_typebuf(void)
{
    typebuf_owner_T *owner;

    init_typebuf();
    owner = alloc_typebuf_owner();
    if (owner == NULL)
    {
	// No owner was switched.  Close only the newly opened script.
	fclose(scriptin[curscript]);
	scriptin[curscript] = NULL;
	if (curscript > 0)
	    --curscript;
	return FAIL;
    }
    saved_typebuf[curscript] = typebuf_owner;
    use_typebuf_owner(owner);
    return OK;
}

static int old_char = -1;	// character put back by vungetc()
static int old_mod_mask;	// mod_mask for ungotten character
static int old_mouse_row;	// mouse_row related to old_char
static int old_mouse_col;	// mouse_col related to old_char
static int old_KeyStuffed;	// whether old_char was stuffed
static mouse_event_T *old_mouse_event;
static mouse_link_T *old_mouse_link;

static int can_get_old_char(void)
{
    // If the old character was not stuffed and characters have been added to
    // the stuff buffer, need to first get the stuffed characters instead.
    return old_char != -1 && (old_KeyStuffed || stuff_empty());
}

/*
 * Prepare all storage before a caller obtains a movable save-stack slot.
 * Until save_prepared_typeahead(), save_typebuf holds the prepared new owner.
 */
    int
prepare_typeahead(tasave_T *tp)
{
    vim_memset(tp, 0, sizeof(*tp));
    tp->save_typebuf = alloc_typebuf_owner();
    if (tp->save_typebuf == NULL)
	return FAIL;
#ifdef USE_INPUT_BUF
    tp->save_inputbuf = alloc_input_buf();
    if (tp->save_inputbuf == NULL)
    {
	discard_typeahead(tp);
	return FAIL;
    }
#endif
    return OK;
}

/*
 * Save current input with no allocation or callback between capture and the
 * owner switch.  The destination must be selected after prepare_typeahead().
 */
    void
save_prepared_typeahead(tasave_T *tp)
{
    typebuf_owner_T *owner = tp->save_typebuf;

    tp->save_typebuf = typebuf_owner;
    use_typebuf_owner(owner);
    tp->typebuf_valid = TRUE;

    tp->old_char = old_char;
    tp->old_mod_mask = old_mod_mask;
    tp->old_mouse_event = old_mouse_event;
    tp->old_mouse_link = old_mouse_link;
    tp->old_mouse_row = old_mouse_row;
    tp->old_mouse_col = old_mouse_col;
    old_mouse_event = NULL;
    old_mouse_link = NULL;
    tp->input_mouse_event = mouse_input_event;
    tp->input_mouse_link = mouse_input_link;
    mouse_event_ref(tp->input_mouse_event);
    mouse_link_ref(tp->input_mouse_link);
    mouse_input_set(NULL, NULL);
    old_char = -1;

    tp->save_readbuf1 = readbuf1;
    readbuf1.bh_first.b_next = NULL;
    tp->save_readbuf2 = readbuf2;
    readbuf2.bh_first.b_next = NULL;
#ifdef USE_INPUT_BUF
    get_input_buf(tp->save_inputbuf);
#endif
}

    void
save_typeahead(tasave_T *tp)
{
    if (prepare_typeahead(tp) == OK)
	save_prepared_typeahead(tp);
}

/*
 * Dispose of an unused preparation or saved input without changing current
 * ownership.  Used for preparation failures and final teardown.
 */
    void
discard_typeahead(tasave_T *tp)
{
    if (tp->save_typebuf != NULL)
    {
	typebuf_owner_close(tp->save_typebuf);
	typebuf_owner_unref(tp->save_typebuf);
	tp->save_typebuf = NULL;
    }
    if (tp->typebuf_valid)
    {
	mouse_event_unref(tp->old_mouse_event);
	mouse_link_unref(tp->old_mouse_link);
	mouse_event_unref(tp->input_mouse_event);
	mouse_link_unref(tp->input_mouse_link);
	tp->old_mouse_event = NULL;
	tp->old_mouse_link = NULL;
	tp->input_mouse_event = NULL;
	tp->input_mouse_link = NULL;
	free_buff(&tp->save_readbuf1);
	free_buff(&tp->save_readbuf2);
    }
#ifdef USE_INPUT_BUF
    free_input_buf(tp->save_inputbuf);
    tp->save_inputbuf = NULL;
#endif
    tp->typebuf_valid = FALSE;
}

/*
 * Restore the typeahead to what it was before calling save_typeahead().
 * The allocated memory is freed, can only be called once!
 * When "overwrite" is FALSE input typed later is kept.
 */
    void
restore_typeahead(tasave_T *tp, int overwrite UNUSED)
{
    typebuf_owner_T *owner;

    if (!tp->typebuf_valid)
	return;
    owner = typebuf_owner;
    typebuf_owner = tp->save_typebuf;
    tp->save_typebuf = NULL;
    tp->typebuf_valid = FALSE;
    typebuf_owner_close(owner);
    typebuf_owner_unref(owner);

    old_char = tp->old_char;
    old_mod_mask = tp->old_mod_mask;
    mouse_event_unref(old_mouse_event);
    mouse_link_unref(old_mouse_link);
    old_mouse_event = tp->old_mouse_event;
    old_mouse_link = tp->old_mouse_link;
    tp->old_mouse_event = NULL;
    tp->old_mouse_link = NULL;
    old_mouse_row = tp->old_mouse_row;
    old_mouse_col = tp->old_mouse_col;
    mouse_input_set(tp->input_mouse_event, tp->input_mouse_link);
    mouse_event_unref(tp->input_mouse_event);
    mouse_link_unref(tp->input_mouse_link);
    tp->input_mouse_event = NULL;
    tp->input_mouse_link = NULL;

    free_buff(&readbuf1);
    readbuf1 = tp->save_readbuf1;
    free_buff(&readbuf2);
    readbuf2 = tp->save_readbuf2;
#ifdef USE_INPUT_BUF
    set_input_buf(tp->save_inputbuf, overwrite);
    tp->save_inputbuf = NULL;
#endif
}

/*
 * Open a new script file for the ":source!" command.
 */
    void
openscript(
    char_u	*name,
    int		directly)	// when TRUE execute directly
{
    if (curscript + 1 == NSCRIPT)
    {
	emsg(_(e_scripts_nested_too_deep));
	return;
    }

    // Disallow sourcing a file in the sandbox, the commands would be executed
    // later, possibly outside of the sandbox.
    if (check_secure())
	return;

#ifdef FEAT_EVAL
    if (ignore_script)
	// Not reading from script, also don't open one.  Warning message?
	return;
#endif

    if (scriptin[curscript] != NULL)	// already reading script
	++curscript;
				// use NameBuff for expanded name
    expand_env(name, NameBuff, MAXPATHL);
    if ((scriptin[curscript] = mch_fopen((char *)NameBuff, READBIN)) == NULL)
    {
	semsg(_(e_cant_open_file_str), name);
	if (curscript)
	    --curscript;
	return;
    }
    if (save_typebuf() == FAIL)
	return;

    /*
     * Execute the commands from the file right now when using ":source!"
     * after ":global" or ":argdo" or in a loop.  Also when another command
     * follows.  This means the display won't be updated.  Don't do this
     * always, "make test" would fail.
     */
    if (directly)
    {
	oparg_T	oa;
	int	oldcurscript;
	int	save_State = State;
	int	save_restart_edit = restart_edit;
	int	save_insertmode = p_im;
	int	save_finish_op = finish_op;
	int	save_msg_scroll = msg_scroll;

	State = MODE_NORMAL;
	msg_scroll = FALSE;	// no msg scrolling in Normal mode
	restart_edit = 0;	// don't go to Insert mode
	p_im = FALSE;		// don't use 'insertmode'
	clear_oparg(&oa);
	finish_op = FALSE;

	oldcurscript = curscript;
	do
	{
	    update_topline_cursor();	// update cursor position and topline
	    normal_cmd(&oa, FALSE);	// execute one command
	    (void)vpeekc();		// check for end of file
	}
	while (scriptin[oldcurscript] != NULL);

	State = save_State;
	msg_scroll = save_msg_scroll;
	restart_edit = save_restart_edit;
	p_im = save_insertmode;
	finish_op = save_finish_op;
    }
}

/*
 * Close the currently active input script.
 */
    static void
closescript(void)
{
    typebuf_owner_T *owner = typebuf_owner;

    typebuf_owner = saved_typebuf[curscript];
    saved_typebuf[curscript] = NULL;
    typebuf_owner_close(owner);
    typebuf_owner_unref(owner);

    fclose(scriptin[curscript]);
    scriptin[curscript] = NULL;
    if (curscript > 0)
	--curscript;
}

#if defined(EXITFREE)
    void
close_all_scripts(void)
{
    while (scriptin[0] != NULL)
	closescript();
}

    void
free_typeahead(void)
{
    typebuf_owner_T *owner = typebuf_owner;

    typebuf_owner = &initial_typebuf_owner;
    typebuf_owner_close(owner);
    typebuf_owner_unref(owner);
    free_buff(&readbuf1);
    free_buff(&readbuf2);
    vim_normal_discard_continuation();
    free_mouse_ui();
    mouse_input_set(NULL, NULL);
    mouse_event_unref(mouse_byte_event);
    mouse_link_unref(mouse_byte_link);
    mouse_byte_event = NULL;
    mouse_byte_link = NULL;
    mouse_event_unref(mouse_stuff_event);
    mouse_link_unref(mouse_stuff_link);
    mouse_stuff_event = NULL;
    mouse_stuff_link = NULL;
    mouse_event_unref(old_mouse_event);
    mouse_link_unref(old_mouse_link);
    old_mouse_event = NULL;
    old_mouse_link = NULL;
    mouse_event_unref(mouse_record_pending_event);
    mouse_link_unref(mouse_record_pending_link);
    mouse_record_pending_event = NULL;
    mouse_record_pending_link = NULL;
    mouse_string_unref(recorded_mouse);
    recorded_mouse = NULL;
    free_buff(&recordbuff);
    free_buff(&redobuff);
    free_buff(&old_redobuff);
    mouse_episode_retire(mouse_accepted_episode());
    mouse_capture_reset(MPR_ORPHAN);
    while (mouse_link_blocks != NULL)
    {
	mouse_links_T *block = mouse_link_blocks;
	mouse_link_blocks = block->next;
	vim_free(block);
    }
}
#endif

/*
 * Return TRUE when reading keys from a script file.
 */
    int
using_script(void)
{
    return scriptin[curscript] != NULL;
}

/*
 * This function is called just before doing a blocking wait.  Thus after
 * waiting 'updatetime' for a character to arrive.
 */
    void
before_blocking(void)
{
    // Tell terminal to flush screen contents before blocking
    term_set_sync_output(TERM_SYNC_OUTPUT_FLUSH);

    updatescript(0);
#ifdef FEAT_EVAL
    if (may_garbage_collect)
	garbage_collect(FALSE);
#endif
}

/*
 * updatescript() is called when a character can be written into the script
 * file or when we have waited some time for a character (c == 0)
 *
 * All the changed memfiles are synced if c == 0 or when the number of typed
 * characters reaches 'updatecount' and 'updatecount' is non-zero.
 */
    static void
updatescript(int c)
{
    static int	    count = 0;

    if (c && scriptout)
	putc(c, scriptout);
    if (c == 0 || (p_uc > 0 && ++count >= p_uc))
    {
	ml_sync_all(c == 0, TRUE);
	count = 0;
    }
#ifdef FEAT_EVAL
    if (typedchars_pos < MAXMAPLEN)
    {
	typedchars[typedchars_pos] = c;
	typedchars_pos++;
    }
#endif
}

/*
 * Convert "c_arg" plus "modifiers" to merge the effect of modifyOtherKeys into
 * the character.  Also for when the Kitty key protocol is used.
 */
    int
merge_modifyOtherKeys(int c_arg, int *modifiers)
{
    int c = c_arg;

    // CTRL only uses the lower 5 bits of the character.
    if (*modifiers & MOD_MASK_CTRL)
    {
	if ((c >= '`' && c <= 0x7f) || (c >= '@' && c <= '_'))
	{
	    c &= 0x1f;
	    if (c == NUL)
		c = K_ZERO;
	}
	else if (c == '6')
	    // CTRL-6 is equivalent to CTRL-^
	    c = 0x1e;
#ifdef FEAT_GUI_GTK
	// These mappings look arbitrary at the first glance, but in fact
	// resemble quite exactly the behaviour of the GTK+ 1.2 GUI on my
	// machine.  The only difference is BS vs. DEL for CTRL-8 (makes
	// more sense and is consistent with usual terminal behaviour).
	else if (c == '2')
	    c = NUL;
	else if (c >= '3' && c <= '7')
	    c = c ^ 0x28;
	else if (c == '8')
	    c = BS;
	else if (c == '?')
	    c = DEL;
#endif
	if (c != c_arg)
	    *modifiers &= ~MOD_MASK_CTRL;
    }

    // Alt/Meta sets the 8th bit of the character.
    if ((*modifiers & (MOD_MASK_META | MOD_MASK_ALT))
	    && c >= 0 && c <= 127)
    {
	// Some terminals (esp. Kitty) do not include Shift in the character.
	// Apply it here to get consistency across terminals.  Only do ASCII
	// letters, for other characters it depends on the keyboard layout.
	if ((*modifiers & MOD_MASK_SHIFT) && c >= 'a' && c <= 'z')
	{
	    c += 'a' - 'A';
	    *modifiers &= ~MOD_MASK_SHIFT;
	}
	c += 0x80;
	*modifiers &= ~(MOD_MASK_META | MOD_MASK_ALT);
    }

    return c;
}

/*
 * Add a single byte to 'showcmd' for a partially matched mapping.
 * Call add_to_showcmd() if a full key has been received.
 */
    static void
add_byte_to_showcmd(char_u byte)
{
    static gotchars_state_T state;
    char_u	*ptr;
    int		modifiers = 0;
    int		c = NUL;

    if (!p_sc || msg_silent != 0)
	return;

    if (!gotchars_add_byte(&state, byte))
	return;

    state.buf[state.buflen] = NUL;
    state.buflen = 0;

    ptr = state.buf;
    if (ptr[0] == K_SPECIAL && ptr[1] == KS_MODIFIER && ptr[2] != NUL)
    {
	modifiers = ptr[2];
	ptr += 3;
    }

    if (*ptr != NUL)
    {
	char_u		*mb_ptr = mb_unescape(&ptr);

	c = mb_ptr != NULL ? (*mb_ptr2char)(mb_ptr) : *ptr++;
	if (c <= 0x7f)
	{
	    // Merge modifiers into the key to make the result more readable.
	    int		modifiers_after = modifiers;
	    int		mod_c = merge_modifyOtherKeys(c, &modifiers_after);

	    if (modifiers_after == 0)
	    {
		modifiers = 0;
		c = mod_c;
	    }
	}
    }

    // TODO: is there a more readable and yet compact representation of
    // modifiers and special keys?
    if (modifiers != 0)
    {
	add_to_showcmd(K_SPECIAL);
	add_to_showcmd(KS_MODIFIER);
	add_to_showcmd(modifiers);
    }
    if (c != NUL)
	add_to_showcmd(c);
    while (*ptr != NUL)
	add_to_showcmd(*ptr++);
}

/*
 * Get the next input character.
 * Can return a special key or a multi-byte character.
 * Can return NUL when called recursively, use safe_vgetc() if that's not
 * wanted.
 * This translates escaped K_SPECIAL and CSI bytes to a K_SPECIAL or CSI byte.
 * Collects the bytes of a multibyte character into the whole character.
 * Returns the modifiers in the global "mod_mask".
 */
    int
vgetc(void)
{
    int		c, c2;
    int		n;
    char_u	buf[MB_MAXBYTES + 1];
    int		i;
    int		first_vgetorpeek = TRUE;
    int		armed_entry = vim_input_yield_arm_pending();
    mouse_event_T *event = NULL;
    mouse_link_T *link = NULL;

#ifdef FEAT_EVAL
    // Do garbage collection when garbagecollect() was called previously and
    // we are now at the toplevel.
    if (may_garbage_collect && want_garbage_collect)
	garbage_collect(FALSE);
#endif

    /*
     * If a character was put back with vungetc, it was already processed.
     * Return it directly.
     */
    if (can_get_old_char())
    {
	c = old_char;
	old_char = -1;
	event = old_mouse_event;
	old_mouse_event = NULL;
	link = old_mouse_link;
	old_mouse_link = NULL;
	mod_mask = old_mod_mask;
	mouse_row = old_mouse_row;
	mouse_col = old_mouse_col;
    }
    else
    {
	// number of characters recorded from the last vgetc() call
	static size_t	last_vgetc_recorded_len = 0;

	mod_mask = 0;
	vgetc_mod_mask = 0;
	vgetc_char = 0;

	// last_recorded_len can be larger than last_vgetc_recorded_len
	// if peeking records more
	last_recorded_len -= last_vgetc_recorded_len;

	for (;;)		// this is done twice if there are modifiers
	{
	    int did_inc = FALSE;

	    // No mapping after modifier has been read, using an input method
	    // and when a popup window has disabled mapping.
	    if (mod_mask
#if defined(FEAT_XIM) && defined(FEAT_GUI_GTK)
		    || im_is_preediting()
#endif
#if defined(FEAT_PROP_POPUP)
		    || popup_no_mapping()
#endif
		    )
	    {
		++no_mapping;
		++allow_keys;
		// mod_mask value may change, remember we did the increment
		did_inc = TRUE;
	    }
	    c = vgetorpeek(TRUE, first_vgetorpeek);
	    if (mouse_byte_event != NULL)
	    {
		mouse_event_ref(mouse_byte_event);
		mouse_event_unref(event);
		event = mouse_byte_event;
	    }
	    mouse_link_ref(mouse_byte_link);
	    mouse_link_unref(link);
	    link = mouse_byte_link;
	    first_vgetorpeek = FALSE;
	    if (did_inc)
	    {
		--no_mapping;
		--allow_keys;
	    }
	    /* Per-invocation suspension status (not the process-global
	     * predicate): return NUL early only when THIS read spent the
	     * yield permission.  A nested/foreign read that completed
	     * synchronously keeps its input even while another request
	     * is WAITING (single slot is kept: it never spends an arm
	     * it was not given). */
	    if (armed_entry && !vim_input_yield_arm_pending())
	    {
		mouse_event_unref(event);
		mouse_link_unref(link);
		return NUL;
	    }

	    // Get two extra bytes for special keys, handle modifiers.
	    if (!typebuf_was_literal && (c == K_SPECIAL
#ifdef FEAT_GUI
		    || c == CSI
#endif
	       ))
	    {
		int	    save_allow_keys = allow_keys;

		++no_mapping;
		allow_keys = 0;		// make sure BS is not found
		c2 = vgetorpeek(TRUE, FALSE);	// no mapping for these chars
		c = vgetorpeek(TRUE, FALSE);
		--no_mapping;
		allow_keys = save_allow_keys;
		if (c2 == KS_MODIFIER)
		{
		    mod_mask = c;
		    continue;
		}
		c = TO_SPECIAL(c2, c);

		if (allow_osc_key == 0 && c == K_OSC)
		    continue;

		// K_ESC is used to avoid ambiguity with the single Esc
		// character that might be the start of an escape sequence.
		// Convert it back to a single Esc here.
		if (c == K_ESC)
		    c = ESC;

#if defined(FEAT_GUI_MSWIN) && defined(FEAT_MENU) && defined(FEAT_TEAROFF)
		// Handle K_TEAROFF here, the caller of vgetc() doesn't need to
		// know that a menu was torn off
		if (
# ifdef VIMDLL
		    gui.in_use &&
# endif
		    c == K_TEAROFF)
		{
		    char_u	name[200];
		    int		j;

		    // get menu path, it ends with a <CR>
		    for (j = 0; (c = vgetorpeek(TRUE, FALSE)) != '\r'; )
		    {
			name[j] = c;
			if (j < 199)
			    ++j;
		    }
		    name[j] = NUL;
		    gui_make_tearoff(name);
		    continue;
		}
#endif
#if defined(FEAT_GUI) && defined(FEAT_GUI_GTK) && !defined(USE_GTK4) && defined(FEAT_MENU)
		// GTK: <F10> normally selects the menu, but it's passed until
		// here to allow mapping it.  Intercept and invoke the GTK
		// behavior if it's not mapped.
		if (c == K_F10 && gui.menubar != NULL)
		{
		    gtk_menu_shell_select_first(
					   GTK_MENU_SHELL(gui.menubar), FALSE);
		    continue;
		}
#endif
#ifdef FEAT_GUI
		// Handle focus event here, so that the caller doesn't need to
		// know about it.  Return K_IGNORE so that we loop once (needed
		// if 'lazyredraw' is set).
		if (c == K_FOCUSGAINED || c == K_FOCUSLOST)
		{
		    ui_focus_change(c == K_FOCUSGAINED);
		    c = K_IGNORE;
		}

		// Translate K_CSI to CSI.  The special key is only used to
		// avoid it being recognized as the start of a special key.
		if (c == K_CSI)
		    c = CSI;
#endif
#ifdef FEAT_EVAL
		if (c == K_SID)
		{
		    int	    j;

		    // Handle <SID>{sid};  Do up to 20 digits for safety.
		    last_used_sid = 0;
		    for (j = 0; j < 20 && SAFE_isdigit(c = vgetorpeek(TRUE, FALSE)); ++j)
			last_used_sid = last_used_sid * 10 + (c - '0');
		    last_used_map = NULL;
		    continue;
		}
#endif
	    }

	    // For a multi-byte character get all the bytes and return the
	    // converted character.
	    // Note: This will loop until enough bytes are received!
	    if (!typebuf_was_literal && has_mbyte && (n = MB_BYTE2LEN_CHECK(c)) > 1)
	    {
		++no_mapping;
		buf[0] = c;
		for (i = 1; i < n; ++i)
		{
		    buf[i] = vgetorpeek(TRUE, FALSE);
		    if (buf[i] == K_SPECIAL
#ifdef FEAT_GUI
			    || (buf[i] == CSI)
#endif
			    )
		    {
			// Must be a K_SPECIAL - KS_SPECIAL - KE_FILLER
			// sequence, which represents a K_SPECIAL (0x80),
			// or a CSI - KS_EXTRA - KE_CSI sequence, which
			// represents a CSI (0x9B),
			// or a K_SPECIAL - KS_EXTRA - KE_CSI, which is CSI
			// too.
			c = vgetorpeek(TRUE, FALSE);
			if (vgetorpeek(TRUE, FALSE) == KE_CSI && c == KS_EXTRA)
			    buf[i] = CSI;
		    }
		}
		--no_mapping;
		c = (*mb_ptr2char)(buf);
	    }

	    if (vgetc_char == 0)
	    {
		vgetc_mod_mask = mod_mask;
		vgetc_char = c;
	    }

	    // A keypad or special function key was not mapped, use it like
	    // its ASCII equivalent.
	    switch (c)
	    {
		case K_KPLUS:	c = '+'; break;
		case K_KMINUS:	c = '-'; break;
		case K_KDIVIDE:	c = '/'; break;
		case K_KMULTIPLY: c = '*'; break;
		case K_KENTER:	c = CAR; break;
		case K_KPOINT:
#ifdef MSWIN
				// Can be either '.' or a ',',
				// depending on the type of keypad.
				c = MapVirtualKey(VK_DECIMAL, 2); break;
#else
				c = '.'; break;
#endif
		case K_K0:	c = '0'; break;
		case K_K1:	c = '1'; break;
		case K_K2:	c = '2'; break;
		case K_K3:	c = '3'; break;
		case K_K4:	c = '4'; break;
		case K_K5:	c = '5'; break;
		case K_K6:	c = '6'; break;
		case K_K7:	c = '7'; break;
		case K_K8:	c = '8'; break;
		case K_K9:	c = '9'; break;

		case K_XHOME:
		case K_ZHOME:	if (mod_mask == MOD_MASK_SHIFT)
				{
				    c = K_S_HOME;
				    mod_mask = 0;
				}
				else if (mod_mask == MOD_MASK_CTRL)
				{
				    c = K_C_HOME;
				    mod_mask = 0;
				}
				else
				    c = K_HOME;
				break;
		case K_XEND:
		case K_ZEND:	if (mod_mask == MOD_MASK_SHIFT)
				{
				    c = K_S_END;
				    mod_mask = 0;
				}
				else if (mod_mask == MOD_MASK_CTRL)
				{
				    c = K_C_END;
				    mod_mask = 0;
				}
				else
				    c = K_END;
				break;

		case K_XUP:	c = K_UP; break;
		case K_XDOWN:	c = K_DOWN; break;
		case K_XLEFT:	c = K_LEFT; break;
		case K_XRIGHT:	c = K_RIGHT; break;
	    }

	    break;
	}

	last_vgetc_recorded_len = last_recorded_len;
    }

#ifdef FEAT_EVAL
    /*
     * In the main loop "may_garbage_collect" can be set to do garbage
     * collection in the first next vgetc().  It's disabled after that to
     * avoid internally used Lists and Dicts to be freed.
     */
    may_garbage_collect = FALSE;
#endif

#ifdef FEAT_BEVAL_TERM
    if (c != K_MOUSEMOVE && c != K_IGNORE && c != K_CURSORHOLD
	    && c != K_COMPLETE_DELAY)
    {
	// Don't trigger 'balloonexpr' unless only the mouse was moved.
	bevalexpr_due_set = FALSE;
	ui_remove_balloon();
    }
#endif
#ifdef FEAT_PROP_POPUP
    // Only filter keys that do not come from ":normal".  Keys from feedkeys()
    // are filtered.
    if ((!ex_normal_busy || in_feedkeys) && popup_do_filter(c))
    {
	if (c == Ctrl_C)
	    got_int = FALSE;  // avoid looping
	c = K_IGNORE;
    }
#endif

    mouse_input_set(event != NULL && event->key == c ? event : NULL,
						 event == NULL ? link : event->origin);
#ifdef FEAT_EVAL
    int input_key = c;
    c = do_key_input_pre(c);
    if (c != input_key)
	mouse_input_set(NULL, &mouse_unknown);
    else
	mouse_input_set(event != NULL && event->key == c ? event : NULL,
						 event == NULL ? link : event->origin);

    // Clear the next typedchars_pos
    typedchars_pos = 0;
#endif

    // Need to process the character before we know it's safe to do something
    // else.
    if (c != K_IGNORE)
	state_no_longer_safe("key typed");

    mouse_event_unref(mouse_byte_event);
    mouse_link_unref(mouse_byte_link);
    mouse_byte_event = NULL;
    mouse_byte_link = NULL;
    mouse_event_unref(event);
    mouse_link_unref(link);
    return c;
}

#ifdef FEAT_EVAL
/*
 * Handle the KeyInputPre autocommand.
 * "c" is the character that was typed.
 * Return new input character.
 */
    static int
do_key_input_pre(int c)
{
    int		res = c;
    char_u	buf[MB_MAXBYTES + 1];
    size_t	buflen;
    char_u	curr_mode[MODE_MAX_LENGTH];
    int		save_State = State;
    save_v_event_T save_v_event;
    dict_T	*v_event;

    // Return quickly when there is nothing to do.
    if (!has_keyinputpre())
	return res;

    if (IS_SPECIAL(c))
    {
	buf[0] = K_SPECIAL;
	buf[1] = KEY2TERMCAP0(c);
	buf[2] = KEY2TERMCAP1(c);
	buflen = 3;
    }
    else
	buflen = (*mb_char2bytes)(c, buf);
    buf[buflen] = NUL;

    typedchars[typedchars_pos] = NUL;
    vim_unescape_csi(typedchars);

    get_mode(curr_mode);

    // Lock the text to avoid weird things from happening.
    ++textlock;
    set_vim_var_string(VV_CHAR, buf, (int)buflen);  // set v:char

    v_event = get_v_event(&save_v_event);
    (void)dict_add_bool(v_event, "typed", KeyTyped);
    (void)dict_add_string_len(v_event, "typedchar", typedchars, typedchars_pos);

    if (apply_autocmds(EVENT_KEYINPUTPRE, curr_mode, curr_mode, FALSE, curbuf))
    {
	string_T    v_char;

	// Get the value of v:char.  It may be empty or more than one
	// character.  Only use it when changed, otherwise continue with the
	// original character.
	v_char.string = get_vim_var_str(VV_CHAR);
	if (STRCMP(buf, v_char.string) != 0)
	{
	    v_char.length = STRLEN(v_char.string);
	    // Convert special bytes when it is special string.
	    if (v_char.length >= 3 && v_char.string[0] == K_SPECIAL)
		res = TERMCAP2KEY(v_char.string[1], v_char.string[2]);
	    else if (v_char.length > 0)
		res = PTR2CHAR(v_char.string);
	}
    }

    restore_v_event(v_event, &save_v_event);

    set_vim_var_string(VV_CHAR, NULL, -1);  // clear v:char
    --textlock;

    // Restore the State, it may have been changed.
    State = save_State;

    return res;
}
#endif

/*
 * Like vgetc(), but never return a NUL when called recursively, get a key
 * directly from the user (ignoring typeahead).
 */
    int
safe_vgetc(void)
{
    int	c;

    c = vgetc();
    if (c == NUL
	    && !vim_input_request_is_waiting(&vim_cur_input_request))
	c = get_keystroke();
    return c;
}

/*
 * Like safe_vgetc(), but loop to handle K_IGNORE.
 * Also ignore scrollbar events.
 * Does not handle bracketed paste - do not use the result for commands.
 */
    static int
plain_vgetc_nopaste(void)
{
    int c;

    do
	c = safe_vgetc();
    while (c == K_IGNORE
	    || c == K_VER_SCROLLBAR || c == K_HOR_SCROLLBAR
	    || c == K_MOUSEMOVE);
    return c;
}

/*
 * Like safe_vgetc(), but loop to handle K_IGNORE.
 * Also ignore scrollbar events.
 */
    int
plain_vgetc(void)
{
    int c = plain_vgetc_nopaste();

    if (c == K_PS)
    {
	/* Bind the yield permission to the intended read: park any arm an
	 * outer resumable read still holds across the nested legacy-only
	 * paste (which owns no continuation), then restore it so the
	 * outer read observes its own outcome.  Parked, not consumed:
	 * the nested reads keep legacy blocking/refusal behavior and
	 * can never suspend ownerless, and the outer
	 * spent-permission signal still means exactly "this read
	 * yielded". */
	int outer_armed = vim_input_take_yield_arm();
	// Only handle the first pasted character.  Drop the rest, since we
	// don't know what to do with it.
	c = bracketed_paste(PASTE_ONE_CHAR, FALSE, NULL, FALSE, FALSE, NULL);
	if (outer_armed)
	    vim_input_arm_yield();
    }

    return c;
}

/*
 * Check if a character is available, such that vgetc() will not block.
 * If the next character is a special character or multi-byte, the returned
 * character is not valid!.
 * Returns NUL if no character is available.
 */
    int
vpeekc(void)
{
    if (can_get_old_char())
	return old_char;
    return vgetorpeek(FALSE, FALSE);
}

#if defined(FEAT_TERMRESPONSE) || defined(FEAT_TERMINAL)
/*
 * Like vpeekc(), but don't allow mapping.  Do allow checking for terminal
 * codes.
 */
    int
vpeekc_nomap(void)
{
    int		c;

    ++no_mapping;
    ++allow_keys;
    c = vpeekc();
    --no_mapping;
    --allow_keys;
    return c;
}
#endif

#ifdef FEAT_CLIPBOARD_OSC52
/* Process terminal responses without consuming queued user input. */
    int
osc52_input_pending(void)
{
    int c;

    for (;;)
    {
	c = vpeekc_nomap();
	if (c != K_SPECIAL || can_get_old_char() || typeahead_char != 0
		|| !stuff_empty() || typebuf.tb_len < 3
		|| typebuf.tb_buf[typebuf.tb_off] != K_SPECIAL
		|| typebuf.tb_buf[typebuf.tb_off + 1] != KS_EXTRA
		|| typebuf.tb_buf[typebuf.tb_off + 2] != KE_OSC)
	    return c != NUL;
	del_typebuf(3, 0);
    }
}
#endif

/*
 * Check if any character is available, also half an escape sequence.
 * Trick: when no typeahead found, but there is something in the typeahead
 * buffer, it must be an ESC that is recognized as the start of a key code.
 */
    int
vpeekc_any(void)
{
    int		c;

    c = vpeekc();
    if (c == NUL && typebuf.tb_len > 0)
	c = ESC;
    return c;
}

/*
 * Call vpeekc() without causing anything to be mapped.
 * Return TRUE if a character is available, FALSE otherwise.
 */
    int
char_avail(void)
{
    int	    retval;

#ifdef FEAT_EVAL
    // When test_override("char_avail", 1) was called pretend there is no
    // typeahead.
    if (disable_char_avail_for_testing)
	return FALSE;
#endif
    ++no_mapping;
    retval = vpeekc();
    --no_mapping;
    return (retval != NUL);
}

#if defined(FEAT_EVAL)
/*
 * "getchar()" and "getcharstr()" functions
 */
    static void
getchar_common(typval_T *argvars, typval_T *rettv, int allow_number)
{
    varnumber_T		n = 0;
    int			called_emsg_start = called_emsg;
    int			error = FALSE;
    int			simplify = TRUE;
    char_u		cursor_flag = 'm';

    if ((in_vim9script()
		&& check_for_opt_bool_or_number_arg(argvars, 0) == FAIL)
	    || (argvars[0].v_type != VAR_UNKNOWN
		    && check_for_opt_dict_arg(argvars, 1) == FAIL))
	return;

    if (argvars[0].v_type != VAR_UNKNOWN && argvars[1].v_type == VAR_DICT)
    {
	dict_T		*d = argvars[1].vval.v_dict;
	char_u		*cursor_str;

	if (allow_number)
	    allow_number = dict_get_bool(d, "number", TRUE);
	else if (dict_has_key(d, "number"))
	    semsg(_(e_invalid_argument_str), "number");

	simplify = dict_get_bool(d, "simplify", TRUE);

	cursor_str = dict_get_string(d, "cursor", FALSE);
	if (cursor_str != NULL)
	{
	    if (STRCMP(cursor_str, "hide") != 0
		    && STRCMP(cursor_str, "keep") != 0
		    && STRCMP(cursor_str, "msg") != 0)
		semsg(_(e_invalid_value_for_argument_str_str), "cursor",
								   cursor_str);
	    else
		cursor_flag = cursor_str[0];
	}
    }

    if (called_emsg != called_emsg_start)
	return;

# ifdef MESSAGE_QUEUE
    // vpeekc() used to check for messages, but that caused problems, invoking
    // a callback where it was not expected.  Some plugins use getchar(1) in a
    // loop to await a message, therefore make sure we check for messages here.
    parse_queued_messages();
# endif

    if (cursor_flag == 'h')
	cursor_sleep();
    else if (cursor_flag == 'm')
	windgoto(msg_row, cmdline_col_off + msg_col);

    ++no_mapping;
    ++allow_keys;
    ++allow_osc_key;
    if (!simplify)
	++no_reduce_keys;
    for (;;)
    {
	if (argvars[0].v_type == VAR_UNKNOWN
		|| (argvars[0].v_type == VAR_NUMBER
			&& argvars[0].vval.v_number == -1))
	    // getchar(): blocking wait.
	    n = plain_vgetc_nopaste();
	else if (tv_get_bool_chk(&argvars[0], &error))
	    // getchar(1): only check if char avail
	    n = vpeekc_any();
	else if (error || vpeekc_any() == NUL)
	    // illegal argument or getchar(0) and no char avail: return zero
	    n = 0;
	else
	    // getchar(0) and char avail() != NUL: get a character.
	    // Note that vpeekc_any() returns K_SPECIAL for K_IGNORE.
	    n = safe_vgetc();

	if (n == K_IGNORE || n == K_MOUSEMOVE
		|| n == K_VER_SCROLLBAR || n == K_HOR_SCROLLBAR)
	    continue;
	break;
    }
    --no_mapping;
    --allow_keys;
    --allow_osc_key;
    if (!simplify)
	--no_reduce_keys;

    if (cursor_flag == 'h')
	cursor_unsleep();

    set_vim_var_nr(VV_MOUSE_WIN, 0);
    set_vim_var_nr(VV_MOUSE_WINID, 0);
    set_vim_var_nr(VV_MOUSE_LNUM, 0);
    set_vim_var_nr(VV_MOUSE_COL, 0);

    if (n != 0 && (!allow_number || IS_SPECIAL(n) || mod_mask != 0))
    {
	char_u		temp[10];   // modifier: 3, mbyte-char: 6, NUL: 1
	int		i = 0;

	// Turn a special key into three bytes, plus modifier.
	if (mod_mask != 0)
	{
	    temp[i++] = K_SPECIAL;
	    temp[i++] = KS_MODIFIER;
	    temp[i++] = mod_mask;
	}
	if (IS_SPECIAL(n))
	{
	    temp[i++] = K_SPECIAL;
	    temp[i++] = K_SECOND(n);
	    temp[i++] = K_THIRD(n);
	}
	else if (has_mbyte)
	    i += (*mb_char2bytes)(n, temp + i);
	else
	    temp[i++] = n;
	temp[i] = NUL;
	rettv->v_type = VAR_STRING;
	rettv->vval.v_string = vim_strnsave(temp, i);

	if (is_mouse_key(n))
	{
	    int		row = mouse_row;
	    int		col = mouse_col;
	    win_T	*win;
	    linenr_T	lnum;
	    win_T	*wp;
	    int		winnr = 1;

	    if (row >= 0 && col >= 0)
	    {
		// Find the window at the mouse coordinates and compute the
		// text position.
		win = mouse_find_win(&row, &col, FIND_POPUP);
		if (win == NULL)
		    return;
		(void)mouse_comp_pos(win, &row, &col, &lnum, NULL);
# ifdef FEAT_PROP_POPUP
		if (WIN_IS_POPUP(win))
		    winnr = 0;
		else
# endif
		    for (wp = firstwin; wp != win && wp != NULL;
							       wp = wp->w_next)
			++winnr;
		set_vim_var_nr(VV_MOUSE_WIN, winnr);
		set_vim_var_nr(VV_MOUSE_WINID, win->w_id);
		set_vim_var_nr(VV_MOUSE_LNUM, lnum);
		set_vim_var_nr(VV_MOUSE_COL, col + 1);
	    }
	}
    }
    else if (!allow_number)
	rettv->v_type = VAR_STRING;
    else
	rettv->vval.v_number = n;
}

/*
 * "getchar()" function
 */
    void
f_getchar(typval_T *argvars, typval_T *rettv)
{
    getchar_common(argvars, rettv, TRUE);
}

/*
 * "getcharstr()" function
 */
    void
f_getcharstr(typval_T *argvars, typval_T *rettv)
{
    getchar_common(argvars, rettv, FALSE);
}

/*
 * "getcharmod()" function
 */
    void
f_getcharmod(typval_T *argvars UNUSED, typval_T *rettv)
{
    rettv->vval.v_number = mod_mask;
}
#endif // FEAT_EVAL

#if defined(MESSAGE_QUEUE)
# define MAX_REPEAT_PARSE 8

/*
 * Process messages that have been queued for netbeans or clientserver.
 * Also check if any jobs have ended.
 * These functions can call arbitrary Vim script and should only be called when
 * it is safe to do so.
 */
    void
parse_queued_messages(void)
{
    int	    old_curwin_id;
    int	    old_curbuf_fnum;
    int	    i;
    int	    save_may_garbage_collect = may_garbage_collect;
    static int entered = 0;
    int	    was_safe = get_was_safe_state();

    // Do not handle messages while redrawing, because it may cause buffers to
    // change or be wiped while they are being redrawn.
    // Also bail out when parsing messages was explicitly disabled.
    if (updating_screen || dont_parse_messages)
	return;

    // If memory allocation fails during startup we'll exit but curbuf or
    // curwin could be NULL.
    if (curbuf == NULL || curwin == NULL)
	return;

    old_curbuf_fnum = curbuf->b_fnum;
    old_curwin_id = curwin->w_id;

    ++entered;

    // may_garbage_collect is set in main_loop() to do garbage collection when
    // blocking to wait on a character.  We don't want that while parsing
    // messages, a callback may invoke vgetc() while lists and dicts are in use
    // in the call stack.
    may_garbage_collect = FALSE;

    // Loop when a job ended, but don't keep looping forever.
    for (i = 0; i < MAX_REPEAT_PARSE; ++i)
    {
	// For Win32 mch_breakcheck() does not check for input, do it here.
# if (defined(MSWIN) || defined(__HAIKU__)) && defined(FEAT_JOB_CHANNEL)
	channel_handle_events(FALSE);
# endif

# ifdef FEAT_NETBEANS_INTG
	// Process the queued netbeans messages.
	netbeans_parse_messages();
# endif
# ifdef FEAT_SOCKETSERVER
	socketserver_parse_messages();
# endif
# ifdef FEAT_JOB_CHANNEL
	// Service channels that became ready.  The Unix wait backend only
	// reports their readiness; the actual I/O and callbacks run here,
	// where invoking Vimscript is safe.  Zero-timeout: never blocks.
	channel_service_ready();

	// Write any buffer lines still to be written.
	channel_write_any_lines();

	// Process the messages queued on channels.
	channel_parse_messages();
# endif
# if defined(FEAT_CLIENTSERVER) && defined(FEAT_X11)
	// Process the queued clientserver messages.
	server_parse_messages();
# endif
# ifdef FEAT_JOB_CHANNEL
	// Check if any jobs have ended.  If so, repeat the above to handle
	// changes, e.g. stdin may have been closed.
	if (job_check_ended())
	    continue;
# endif
# ifdef FEAT_TERMINAL
	free_unused_terminals();
# endif

# ifdef FEAT_SOUND_MACOSX
	process_cfrunloop();
# endif
# ifdef FEAT_SOUND_CANBERRA
	if (has_sound_callback_in_queue())
	    invoke_sound_callback();
# endif
# ifdef SIGUSR1
	if (got_sigusr1)
	{
	    apply_autocmds(EVENT_SIGUSR1, NULL, NULL, FALSE, curbuf);
	    got_sigusr1 = FALSE;
	}
# endif
	break;
    }

    // When not nested we'll go back to waiting for a typed character.  If it
    // was safe before then this triggers a SafeStateAgain autocommand event.
    if (entered == 1 && was_safe)
	may_trigger_safestateagain();

    may_garbage_collect = save_may_garbage_collect;

    // If the current window or buffer changed we need to bail out of the
    // waiting loop.  E.g. when a job exit callback closes the terminal window.
    if (curwin->w_id != old_curwin_id || curbuf->b_fnum != old_curbuf_fnum)
	ins_char_typebuf(K_IGNORE, 0);

    --entered;
}
#endif


typedef enum {
    map_result_fail,    // failed, break loop
    map_result_cache_fail, // abort this request, retain decoded cache
    map_result_get,     // get a character from typeahead
    map_result_retry,   // try to map again
    map_result_nomatch  // no matching mapping, get char
} map_result_T;

/*
 * Check if the bytes at the start of the typeahead buffer are a character used
 * in Insert mode completion.  This includes the form with a CTRL modifier.
 * During completion started by complete() keys are mapped as usual.
 */
    static int
at_ins_compl_key(void)
{
    char_u  *p = typebuf.tb_buf + typebuf.tb_off;
    int	    c = *p;

    if (typebuf.tb_len > 3
	    && (c == K_SPECIAL || c == CSI)  // CSI is used by the GUI
	    && p[1] == KS_MODIFIER
	    && (p[2] & MOD_MASK_CTRL)
	    // CTRL-SHIFT-N/P scroll the info popup, so they must not be folded
	    // to the CTRL-N/CTRL-P completion keys here.
	    && !(p[2] & MOD_MASK_SHIFT))
	c = p[3] & 0x1f;
    return !ctrl_x_mode_eval()
	    && ((ctrl_x_mode_not_default() && vim_is_ctrl_x_key(c))
		|| (compl_status_local() && (c == Ctrl_N || c == Ctrl_P)));
}

/*
 * Check if typebuf.tb_buf[] contains a modifier plus key that can be changed
 * into just a key, apply that.
 * Check from typebuf.tb_buf[typebuf.tb_off] to typebuf.tb_buf[typebuf.tb_off
 * + "max_offset"].
 * Return the length of the replaced bytes, 0 if nothing changed, -1 for error.
 */
    static int
check_simplify_modifier(int max_offset)
{
    int		offset;
    char_u	*tp;

    for (offset = 0; offset < max_offset; ++offset)
    {
	if (offset + 3 >= typebuf.tb_len)
	    break;
	tp = typebuf.tb_buf + typebuf.tb_off + offset;
	if ((tp[0] == K_SPECIAL || tp[0] == CSI) && tp[1] == KS_MODIFIER)
	{
	    // A modifier was not used for a mapping, apply it to ASCII keys.
	    // Shift would already have been applied.
	    int modifier = tp[2];
	    int	c = tp[3];
	    int new_c = merge_modifyOtherKeys(c, &modifier);

	    if (new_c != c)
	    {
		char_u	new_string[MB_MAXBYTES];
		int	len;
		int	key_offset = offset;

		if (offset == 0)
		{
		    // At the start: remember the character and mod_mask before
		    // merging, in some cases, e.g. at the hit-return prompt,
		    // they are put back in the typeahead buffer.
		    vgetc_char = c;
		    vgetc_mod_mask = tp[2];
		}
		if (IS_SPECIAL(new_c))
		{
		    new_string[0] = K_SPECIAL;
		    new_string[1] = K_SECOND(new_c);
		    new_string[2] = K_THIRD(new_c);
		    len = 3;
		}
		else
		    len = mb_char2bytes(new_c, new_string);
		if (modifier == 0)
		{
		    if (put_string_in_typebuf(offset, 4, new_string, len,
							NULL, 0, NULL) == FAIL)
			return -1;
		}
		else
		{
		    tp[2] = modifier;
		    key_offset = offset + 3;
		    if (put_string_in_typebuf(key_offset, 1, new_string, len,
							NULL, 0, NULL) == FAIL)
			return -1;
		}

		// A mapping for the simplified key can be used for it even
		// when the key protocol is enabled.
		for (int i = 0; i < len; ++i)
		    typebuf.tb_noremap[typebuf.tb_off + key_offset + i]
							    |= RM_SIMPLIFIED;
		return len;
	    }
	}
    }
    return 0;
}

/*
 * Return TRUE if the terminal sends modifiers with various keys.  This is when
 * modifyOtherKeys level 2 is enabled or the kitty keyboard protocol is
 * enabled.
 */
    int
key_protocol_enabled(void)
{
    // If xterm has responded to XTQMODKEYS it overrules seenModifyOtherKeys.
    int using_mok = modify_otherkeys_state != MOKS_INITIAL
			? modify_otherkeys_state == MOKS_ENABLED
			: seenModifyOtherKeys;
    return using_mok || kitty_protocol_state == KKPS_ENABLED;
}

/*
 * Handle mappings in the typeahead buffer.
 * - When something was mapped, return map_result_retry for recursive mappings.
 * - When nothing mapped and typeahead has a character: return map_result_get.
 * - When there is no match yet, return map_result_nomatch, need to get more
 *   typeahead.
 * - On failure (out of memory) return map_result_fail.
 */
    static int
handle_mapping(
	    int *keylenp,
	    int *timedout,
	    int *mapdepth)
{
    mapblock_T	*mp = NULL;
    mapblock_T	*mp2;
    mapblock_T	*mp_match;
    int		mp_match_len = 0;
    int		max_mlen = 0;
    int		want_termcode = 0;  // 1 if termcode expected after max_mlen
    int		tb_c1;
    int		mlen;
#ifdef FEAT_LANGMAP
    int		nolmaplen;
#endif
    int		keylen = *keylenp;
    int		i;
    int		local_State = get_real_state();
    int		is_plug_map = FALSE;
    bool	in_osc = in_osc_sequence(); // If we are in an OSC sequence,
					    // then go straight to
					    // check_termcode() in order to
					    // consume chars.

    int normalized = typebuf_normalize();
    if (normalized == FAIL)
	return map_result_cache_fail;
    if (normalized == KEYLEN_CACHE_RETRY)
	return map_result_retry;

    // If typeahead starts with <Plug> then remap, even for a "noremap" mapping.
    if (!in_osc && typebuf.tb_len >= 3
	    && typebuf.tb_buf[typebuf.tb_off] == K_SPECIAL
	    && typebuf.tb_buf[typebuf.tb_off + 1] == KS_EXTRA
	    && typebuf.tb_buf[typebuf.tb_off + 2] == KE_PLUG)
	is_plug_map = TRUE;

    /*
     * Check for a mappable key sequence.
     * Walk through one maphash[] list until we find an entry that matches.
     *
     * Don't look for mappings if:
     * - no_mapping set: mapping disabled (e.g. for CTRL-V)
     * - maphash_valid not set: no mappings present.
     * - typebuf.tb_buf[typebuf.tb_off] should not be remapped
     * - in insert or cmdline mode and 'paste' option set
     * - waiting for "hit return to continue" and CR or SPACE typed
     * - waiting for a char with --more--
     * - in Ctrl-X mode (not started by complete()), and we get a valid char
     *   for that mode
     * - currently receiving OSC sequence
     */
    tb_c1 = typebuf.tb_buf[typebuf.tb_off];
    if (!in_osc && no_mapping == 0 && is_maphash_valid()
	    && (no_zero_mapping == 0 || tb_c1 != '0')
	    && (typebuf.tb_maplen == 0 || is_plug_map
		|| (p_remap
		    && (typebuf.tb_noremap[typebuf.tb_off]
				    & (RM_NONE|RM_ABBR)) == 0))
	    && !(p_paste && (State & (MODE_INSERT | MODE_CMDLINE)))
	    && !(State == MODE_HITRETURN && (tb_c1 == CAR || tb_c1 == ' '))
	    && State != MODE_ASKMORE
	    && State != MODE_CONFIRM
	    && !at_ins_compl_key())
    {
#ifdef FEAT_GUI
	if (gui.in_use && tb_c1 == CSI && typebuf.tb_len >= 2
		&& typebuf.tb_buf[typebuf.tb_off + 1] == KS_MODIFIER)
	{
	    // The GUI code sends CSI KS_MODIFIER {flags}, but mappings expect
	    // K_SPECIAL KS_MODIFIER {flags}.
	    tb_c1 = K_SPECIAL;
	}
#endif
#ifdef FEAT_LANGMAP
	if (tb_c1 == K_SPECIAL)
	    nolmaplen = 2;
	else
	{
	    LANGMAP_ADJUST(tb_c1, (State & (MODE_CMDLINE | MODE_INSERT)) == 0
					   && get_real_state() != MODE_SELECT);
	    nolmaplen = 0;
	}
#endif
	// First try buffer-local mappings.
	mp = get_buf_maphash_list(local_State, tb_c1);
	mp2 = get_maphash_list(local_State, tb_c1);
	if (mp == NULL)
	{
	    // There are no buffer-local mappings.
	    mp = mp2;
	    mp2 = NULL;
	}

	/*
	 * Loop until a partly matching mapping is found or all (local)
	 * mappings have been checked.
	 * The longest full match is remembered in "mp_match".
	 * A full match is only accepted if there is no partly match, so "aa"
	 * and "aaa" can both be mapped.
	 */
	mp_match = NULL;
	mp_match_len = 0;
	for ( ; mp != NULL;
	       mp->m_next == NULL ? (mp = mp2, mp2 = NULL) : (mp = mp->m_next))
	{
	    // Only consider an entry if the first character matches and it is
	    // for the current state.
	    // Skip ":lmap" mappings if keys were mapped.
	    if (mp->m_keys[0] == tb_c1
		    && (mp->m_mode & local_State)
		    && !(mp->m_simplified && key_protocol_enabled()
			    && typebuf.tb_maplen == 0
			    && (typebuf.tb_noremap[typebuf.tb_off]
							& RM_SIMPLIFIED) == 0)
		    && ((mp->m_mode & MODE_LANGMAP) == 0
						    || typebuf.tb_maplen == 0))
	    {
#ifdef FEAT_LANGMAP
		int	nomap = nolmaplen;
		int	modifiers = 0;
#endif
		// find the match length of this mapping
		for (mlen = 1; mlen < typebuf.tb_len; ++mlen)
		{
		    int	c2 = typebuf.tb_buf[typebuf.tb_off + mlen];
#ifdef FEAT_LANGMAP
		    if (nomap > 0)
		    {
			if (nomap == 2 && c2 == KS_MODIFIER)
			    modifiers = 1;
			else if (nomap == 1 && modifiers == 1)
			    modifiers = c2;
			--nomap;
		    }
		    else
		    {
			if (c2 == K_SPECIAL)
			    nomap = 2;
			else if (merge_modifyOtherKeys(c2, &modifiers) == c2)
			    // Only apply 'langmap' if merging modifiers into
			    // the key will not result in another character,
			    // so that 'langmap' behaves consistently in
			    // different terminals and GUIs.
			    LANGMAP_ADJUST(c2, TRUE);
			modifiers = 0;
		    }
#endif
		    if (mp->m_keys[mlen] != c2)
			break;
		}

		// Don't allow mapping the first byte(s) of a multi-byte char.
		// Happens when mapping <M-a> and then changing 'encoding'.
		// Beware that 0x80 is escaped.
		{
		    char_u *p1 = mp->m_keys;
		    char_u *p2 = mb_unescape(&p1);

		    if (has_mbyte && p2 != NULL
					&& MB_BYTE2LEN(tb_c1) > mb_ptr2len(p2))
			mlen = 0;
		}

		// Check an entry whether it matches.
		// - Full match: mlen == keylen
		// - Partly match: mlen == typebuf.tb_len
		keylen = mp->m_keylen;
		if (mlen == keylen || (mlen == typebuf.tb_len
						   && typebuf.tb_len < keylen))
		{
		    char_u  *s;
		    int	    n;

		    // If only script-local mappings are allowed, check if the
		    // mapping starts with K_SNR.
		    s = typebuf.tb_noremap + typebuf.tb_off;
		    if ((*s & ~RM_SIMPLIFIED) == RM_SCRIPT
			    && (mp->m_keys[0] != K_SPECIAL
				|| mp->m_keys[1] != KS_EXTRA
				|| mp->m_keys[2] != KE_SNR))
			continue;

		    // If one of the typed keys cannot be remapped, skip the
		    // entry.
		    for (n = mlen; --n >= 0; )
			if (*s++ & (RM_NONE|RM_ABBR))
			    break;
		    if (!is_plug_map && n >= 0)
			continue;

		    if (keylen > typebuf.tb_len)
		    {
			if (!*timedout && !(mp_match != NULL
							&& mp_match->m_nowait))
			{
			    // break at a partly match
			    keylen = KEYLEN_PART_MAP;
			    break;
			}
		    }
		    else if (keylen > mp_match_len)
		    {
			// found a longer match
			mp_match = mp;
			mp_match_len = keylen;
		    }
		}
		else
		{
		    // No match; may have to check for termcode at next
		    // character.

		    // If the first character that didn't match is
		    // K_SPECIAL then check for a termcode.  This isn't perfect
		    // but should work in most cases.
		    if (max_mlen < mlen)
		    {
			max_mlen = mlen;
			want_termcode = mp->m_keys[mlen] == K_SPECIAL;
		    }
		    else if (max_mlen == mlen && mp->m_keys[mlen] == K_SPECIAL)
			want_termcode = 1;

		    // Check termcode for uppercase character to properly
		    // process "ESC[27;2;<ascii code>~" control sequences.
		    if (ASCII_ISUPPER(mp->m_keys[mlen]))
			want_termcode = 1;
		}
	    }
	}

	// If no partly match found, use the longest full match.
	if (keylen != KEYLEN_PART_MAP && mp_match != NULL)
	{
	    mp = mp_match;
	    keylen = mp_match_len;
	}
    }

    /*
     * Check for match with 'pastetoggle'
     */
    if (!in_osc && *p_pt != NUL && mp == NULL &&
	    (State & (MODE_INSERT | MODE_NORMAL)))
    {
	for (mlen = 0; mlen < typebuf.tb_len && p_pt[mlen]; ++mlen)
	    if (p_pt[mlen] != typebuf.tb_buf[typebuf.tb_off + mlen])
		    break;
	if (p_pt[mlen] == NUL)	// match
	{
	    // write chars to script file(s)
	    if (mlen > typebuf.tb_maplen)
		gotchars(typebuf.tb_buf + typebuf.tb_off + typebuf.tb_maplen,
		    mlen - typebuf.tb_maplen,
		    typebuf_owner->tbo_origins + typebuf.tb_off + typebuf.tb_maplen);

	    del_typebuf(mlen, 0); // remove the chars
	    set_option_value_give_err((char_u *)"paste",
						      (long)!p_paste, NULL, 0);
	    if (!(State & MODE_INSERT))
	    {
		msg_col = 0;
		msg_row = Rows - 1;
		msg_clr_eos();		// clear ruler
	    }
	    status_redraw_all();
	    redraw_statuslines();
	    showmode();
	    setcursor();
	    *keylenp = keylen;
	    return map_result_retry;
	}
	// Need more chars for partly match.
	if (mlen == typebuf.tb_len)
	    keylen = KEYLEN_PART_KEY;
	else if (max_mlen < mlen)
	    // no match, may have to check for termcode at next character
	    max_mlen = mlen + 1;
    }

    // May check for a terminal code when there is no mapping or only a partial
    // mapping.  Also check if there is a full mapping with <Esc>, unless timed
    // out, since that is nearly always a partial match with a terminal code.
    if (in_osc || ((mp == NULL || max_mlen + want_termcode > mp_match_len
		    || (mp_match_len == 1 && *mp->m_keys == ESC && !*timedout))
	    && keylen != KEYLEN_PART_MAP))
    {
	int	save_keylen = keylen;

	/*
	 * When no matching mapping found or found a non-matching mapping that
	 * matches at least what the matching mapping matched:
	 * Check if we have a terminal code, when:
	 * - mapping is allowed,
	 * - keys have not been mapped,
	 * - and not an ESC sequence, not in insert mode or p_ek is on,
	 * - and when not timed out,
	 */
	if (in_osc || no_mapping == 0 || allow_keys != 0)
	{
	    if (in_osc || ((typebuf.tb_maplen == 0
			    || (p_remap && (typebuf.tb_noremap[typebuf.tb_off]
						& ~RM_SIMPLIFIED) == RM_YES))
		    && !*timedout))
		keylen = check_termcode(max_mlen + 1, NULL, 0, NULL);
	    else
		keylen = 0;
	    if (keylen == KEYLEN_CACHE_FAIL)
		return map_result_cache_fail;
	    if (keylen == KEYLEN_CACHE_RETRY)
		return map_result_retry;

	    // If no termcode matched but 'pastetoggle' matched partially
	    // it's like an incomplete key sequence.
	    if (keylen == 0 && save_keylen == KEYLEN_PART_KEY && !*timedout)
		keylen = KEYLEN_PART_KEY;

	    // If no termcode matched, try to include the modifier into the
	    // key.  This is for when modifyOtherKeys is working.
#ifdef FEAT_TERMINAL
	    check_no_simplify_keys();  // may update the no_simplify_keys flag
#endif
	    if (keylen == 0 && !no_reduce_keys && !no_simplify_keys)
	    {
		keylen = check_simplify_modifier(max_mlen + 1);
		if (keylen < 0)
		    // ins_typebuf() failed
		    return map_result_fail;
	    }

	    // When getting a partial match, but the last characters were not
	    // typed, don't wait for a typed character to complete the
	    // termcode.  This helps a lot when a ":normal" command ends in an
	    // ESC.
	    if (keylen < 0 && typebuf.tb_len == typebuf.tb_maplen)
		keylen = 0;
	}
	else
	    keylen = 0;
	if (keylen == 0)	// no matching terminal code
	{
#ifdef AMIGA
	    // check for window bounds report
	    if (typebuf.tb_maplen == 0 && (typebuf.tb_buf[
						typebuf.tb_off] & 0xff) == CSI)
	    {
		char_u *s;

		for (s = typebuf.tb_buf + typebuf.tb_off + 1;
			   s < typebuf.tb_buf + typebuf.tb_off + typebuf.tb_len
		   && (VIM_ISDIGIT(*s) || *s == ';' || *s == ' ');
			++s)
		    ;
		if (*s == 'r' || *s == '|') // found one
		{
		    del_typebuf(
			  (int)(s + 1 - (typebuf.tb_buf + typebuf.tb_off)), 0);
		    // get size and redraw screen
		    shell_resized();
		    *keylenp = keylen;
		    return map_result_retry;
		}
		if (*s == NUL)	    // need more characters
		    keylen = KEYLEN_PART_KEY;
	    }
	    if (keylen >= 0)
#endif
		// When there was a matching mapping and no termcode could be
		// replaced after another one, use that mapping (loop around).
		// If there was no mapping at all use the character from the
		// typeahead buffer right here.
		if (mp == NULL)
		{
		    *keylenp = keylen;
		    return map_result_get;    // get character from typeahead
		}
	}

	if (keylen > 0)	    // full matching terminal code
	{
#if defined(FEAT_GUI) && defined(FEAT_MENU)
	    if (typebuf.tb_len >= 2
		    && typebuf.tb_buf[typebuf.tb_off] == K_SPECIAL
			      && typebuf.tb_buf[typebuf.tb_off + 1] == KS_MENU)
	    {
		int	idx;

		// Using a menu may cause a break in undo!  It's like using
		// gotchars(), but without recording or writing to a script
		// file.
		may_sync_undo();
		del_typebuf(3, 0);
		idx = get_menu_index(current_menu, local_State);
		if (idx != MENU_INDEX_INVALID)
		{
		    // In Select mode and a Visual mode menu is used:  Switch
		    // to Visual mode temporarily.  Append K_SELECT to switch
		    // back to Select mode.
		    if (VIsual_active && VIsual_select
					&& (current_menu->modes & MODE_VISUAL))
		    {
			VIsual_select = FALSE;
			(void)ins_typebuf(K_SELECT_STRING,
						   REMAP_NONE, 0, TRUE, FALSE);
		    }
		    ins_typebuf(current_menu->strings[idx],
				current_menu->noremap[idx],
				0, TRUE, current_menu->silent[idx]);
		}
	    }
#endif // FEAT_GUI && FEAT_MENU
	    *keylenp = keylen;
	    return map_result_retry;	// try mapping again
	}

	// Partial match: get some more characters.  When a matching mapping
	// was found use that one.
	if (mp == NULL || keylen < 0)
	    keylen = KEYLEN_PART_KEY;
	else
	    keylen = mp_match_len;
    }

    /*
     * complete match
     */
    if (keylen >= 0 && keylen <= typebuf.tb_len)
    {
	char_u *map_str;
	input_origin_T mapped_origin = {0};
	mouse_event_T *mapped_event = typebuf_owner->tbo_origins[typebuf.tb_off].mouse_event;
	mouse_link_T *mapped_link = typebuf_owner->tbo_origins[typebuf.tb_off].mouse_link;

	if (mapped_event != NULL)
	    mapped_link = mapped_event->origin;
	else if (typebuf_owner->tbo_origins[typebuf.tb_off].mouse_producer
		    && mapped_link != NULL && !mapped_link->settled)
	    mapped_link = mapped_link->parent;
	if (mapped_link == NULL)
	    mapped_link = &mouse_unknown;
	mouse_event_ref(mapped_event);
	mouse_link_ref(mapped_link);
	if (keylen > 0 && typebuf_owner->tbo_origins[
				typebuf.tb_off + keylen - 1].mouse_producer)
	{
	    mapped_origin = typebuf_owner->tbo_origins[typebuf.tb_off + keylen - 1];
	    input_origin_ref(&mapped_origin);
	}

#ifdef FEAT_EVAL
	int	save_m_expr;
	int	save_m_noremap;
	int	save_m_silent;
	char_u	*save_m_keys;
	char_u	*save_alt_m_keys;
	int	save_alt_m_keylen;
#else
# define save_m_noremap mp->m_noremap
# define save_m_silent mp->m_silent
#endif

	// write chars to script file(s)
	if (keylen > typebuf.tb_maplen)
	    gotchars(typebuf.tb_buf + typebuf.tb_off + typebuf.tb_maplen,
		keylen - typebuf.tb_maplen,
		typebuf_owner->tbo_origins + typebuf.tb_off + typebuf.tb_maplen);

	cmd_silent = (typebuf.tb_silent > 0);
	del_typebuf(keylen, 0);	// remove the mapped keys

	/*
	 * Put the replacement string in front of mapstr.
	 * The depth check catches ":map x y" and ":map y x".
	 */
	if (++*mapdepth >= p_mmd)
	{
	    emsg(_(e_recursive_mapping));
	    if (State & MODE_CMDLINE)
		redrawcmdline();
	    else
		setcursor();
	    flush_buffers(FLUSH_MINIMAL);
	    *mapdepth = 0;	// for next one
	    *keylenp = keylen;
	    mouse_event_unref(mapped_event);
	    mouse_link_unref(mapped_link);
	    input_origin_unref(&mapped_origin, false);
	    return map_result_fail;
	}

	/*
	 * In Select mode and a Visual mode mapping is used: Switch to Visual
	 * mode temporarily.  Append K_SELECT to switch back to Select mode.
	 */
	if (VIsual_active && VIsual_select && (mp->m_mode & MODE_VISUAL))
	{
	    VIsual_select = FALSE;
	    (void)ins_typebuf(K_SELECT_STRING, REMAP_NONE, 0, TRUE, FALSE);
	}

#ifdef FEAT_EVAL
	// Copy the values from *mp that are used, because evaluating the
	// expression may invoke a function that redefines the mapping, thereby
	// making *mp invalid.
	save_m_expr = mp->m_expr;
	save_m_noremap = mp->m_noremap;
	save_m_silent = mp->m_silent;
	save_m_keys = NULL;  // only saved when needed
	save_alt_m_keys = NULL;  // only saved when needed
	save_alt_m_keylen = mp->m_alt != NULL ? mp->m_alt->m_keylen : 0;

	/*
	 * Handle ":map <expr>": evaluate the {rhs} as an expression.  Also
	 * save and restore the command line for "normal :".
	 */
	if (mp->m_expr)
	{
	    int save_vgetc_busy = vgetc_busy;
	    int save_may_garbage_collect = may_garbage_collect;
	    int was_screen_col = screen_cur_col;
	    int was_screen_row = screen_cur_row;
	    int prev_did_emsg = did_emsg;

	    vgetc_busy = 0;
	    may_garbage_collect = FALSE;

	    save_m_keys = vim_strnsave(mp->m_keys, (size_t)mp->m_keylen);
	    save_alt_m_keys = mp->m_alt != NULL
				    ? vim_strnsave(mp->m_alt->m_keys,
					     (size_t)save_alt_m_keylen) : NULL;
	    map_str = eval_map_expr(mp, NUL);

	    // The mapping may do anything, but we expect it to take care of
	    // redrawing.  Do put the cursor back where it was.
	    windgoto(was_screen_row, was_screen_col);
	    out_flush();

	    // If an error was displayed and the expression returns an empty
	    // string, generate a <Nop> to allow for a redraw.
	    if (prev_did_emsg != did_emsg
				       && (map_str == NULL || *map_str == NUL))
	    {
		char_u	buf[4];

		vim_free(map_str);
		buf[0] = K_SPECIAL;
		buf[1] = KS_EXTRA;
		buf[2] = KE_IGNORE;
		buf[3] = NUL;
		map_str = vim_strnsave(buf, 3);
		if (State & MODE_CMDLINE)
		{
		    // redraw the command below the error
		    msg_didout = TRUE;
		    if (msg_row < cmdline_row)
			msg_row = cmdline_row;
		    redrawcmd();
		}
	    }

	    vgetc_busy = save_vgetc_busy;
	    may_garbage_collect = save_may_garbage_collect;
	}
	else
#endif
	    map_str = mp->m_str;

	/*
	 * Insert the 'to' part in the typebuf.tb_buf.
	 * If 'from' field is the same as the start of the 'to' field, don't
	 * remap the first character (but do allow abbreviations).
	 * If m_noremap is set, don't remap the whole 'to' part.
	 */
	if (map_str == NULL)
	    i = FAIL;
	else
	{
	    int noremap;
	    int map_len = (int)STRLEN(map_str);

#ifdef FEAT_EVAL
	    last_used_map = mp;
	    last_used_sid = -1;
#endif
	    if (save_m_noremap != REMAP_YES)
		noremap = save_m_noremap;
	    else if (
#ifdef FEAT_EVAL
		save_m_expr ?
		(save_m_keys != NULL
			&& STRNCMP(map_str, save_m_keys, (size_t)keylen) == 0)
		|| (save_alt_m_keys != NULL
			&& STRNCMP(map_str, save_alt_m_keys,
					    (size_t)save_alt_m_keylen) == 0) :
#endif
		STRNCMP(map_str, mp->m_keys, (size_t)keylen) == 0
		|| (mp->m_alt != NULL
			&& STRNCMP(map_str, mp->m_alt->m_keys,
					    (size_t)mp->m_alt->m_keylen) == 0))
		noremap = REMAP_SKIP;
	    else
		noremap = REMAP_YES;
	    i = ins_typebuf_provenance(map_str, noremap, 0, TRUE,
			cmd_silent || save_m_silent, mapped_link, mapped_event);
	    if (i == OK && map_len > 0 && mapped_origin.mouse_producer)
	    {
		input_origin_T *last = typebuf_owner->tbo_origins
						+ typebuf.tb_off + map_len - 1;
		mouse_link_T *next = last->mouse_link;
		if (last->mouse_event != NULL)
		{
		    int click, drag;
		    get_mouse_button(KEY2TERMCAP1(last->mouse_event->key),
								&click, &drag);
		    if (!click && !drag)
			next = &mouse_orphan;
		}
		mouse_link_forward(mapped_origin.mouse_link, next);
	    }
#ifdef FEAT_EVAL
	    if (save_m_expr)
		vim_free(map_str);
#endif
	}
#ifdef FEAT_EVAL
	vim_free(save_m_keys);
	vim_free(save_alt_m_keys);
#endif
	*keylenp = keylen;
	mouse_event_unref(mapped_event);
	mouse_link_unref(mapped_link);
	input_origin_unref(&mapped_origin, i == OK);
	if (i == FAIL)
	    return map_result_fail;
	return map_result_retry;
    }

    *keylenp = keylen;
    return map_result_nomatch;
}

/*
 * unget one character (can only be done once!)
 * If the character was stuffed, vgetc() will get it next time it is called.
 * Otherwise vgetc() will only get it when the stuff buffer is empty.
 */
    void
vungetc(int c)
{
    old_char = c;
    mouse_event_ref(mouse_input_event);
    mouse_link_ref(mouse_input_link);
    mouse_event_unref(old_mouse_event);
    mouse_link_unref(old_mouse_link);
    old_mouse_event = mouse_input_event;
    old_mouse_link = mouse_input_link;
    old_mod_mask = mod_mask;
    old_mouse_row = mouse_row;
    old_mouse_col = mouse_col;
    old_KeyStuffed = KeyStuffed;
}

/*
 * When peeking and not getting a character, reg_executing cannot be cleared
 * yet, so set a flag to clear it later.
 */
    static void
check_end_reg_executing(int advance)
{
    if (reg_executing != 0 && (typebuf.tb_maplen == 0
						|| pending_end_reg_executing))
    {
	if (advance)
	{
	    reg_executing = 0;
	    pending_end_reg_executing = FALSE;
	}
	else
	    pending_end_reg_executing = TRUE;
    }

}

/*
 * Get a byte:
 * 1. from the stuffbuffer
 *	This is used for abbreviated commands like "D" -> "d$".
 *	Also used to redo a command for ".".
 * 2. from the typeahead buffer
 *	Stores text obtained previously but not used yet.
 *	Also stores the result of mappings.
 *	Also used for the ":normal" command.
 * 3. from the user
 *	This may do a blocking wait if "advance" is TRUE.
 *
 * if "advance" is TRUE (vgetc()):
 *	Really get the character.
 *	KeyTyped is set to TRUE in the case the user typed the key.
 *	KeyStuffed is TRUE if the character comes from the stuff buffer.
 * if "advance" is FALSE (vpeekc()):
 *	Just look whether there is a character available.
 *	Return NUL if not.
 *
 * When "no_mapping" is zero, checks for mappings in the current mode.
 * Only returns one byte (of a multi-byte character).
 * K_SPECIAL and CSI may be escaped, need to get two more bytes then.
 */
/*
 * Undo one round of partial-match display, exactly balancing the prologue
 * that shows partially matched characters before waiting.  Shared by the
 * post-inchar path and the suspend path so the showcmd stack can never
 * leak across a yield.
 */
    static void
vgetorpeek_undo_display(int showcmd_idx, int showing_partial)
{
    if (showcmd_idx != 0)
	pop_showcmd();
    if (showing_partial)
    {
	if (State & MODE_INSERT)
	    edit_unputchar();
	if ((State & MODE_CMDLINE)
			&& get_cmdline_info()->cmdbuff != NULL)
	    unputcmdline();
	else
	    setcursor();	// put cursor back where it belongs
    }
}

    static int
vgetorpeek(int advance, int may_yield)
{
    int		c;
    int		timedout = FALSE;	// waited for more than 'timeoutlen'
					// for mapping to complete or
					// 'ttimeoutlen' for complete key code
    int		mapdepth = 0;		// check for recursive mapping
    int		mode_deleted = FALSE;   // set when mode has been deleted
    int		new_wcol, new_wrow;
#ifdef FEAT_GUI
    int		shape_changed = FALSE;  // adjusted cursor shape
#endif
    int		n;
    int		old_wcol, old_wrow;
    int		wait_tb_len;
    int		got_typeahead = FALSE;	// consumed typeahead_char this call
    int		resumed_request = FALSE;	// entry consumed a resume token
    bool literal = false;
    mouse_event_T *event = NULL;
    mouse_link_T *link = NULL;

    typebuf_was_literal = false;

    /*
     * This function doesn't work very well when called recursively.  This may
     * happen though, because of:
     * 1. The call to add_to_showcmd().	char_avail() is then used to check if
     * there is a character available, which calls this function.  In that
     * case we must return NUL, to indicate no character is available.
     * 2. A GUI callback function writes to the screen, causing a
     * wait_return().
     * Using ":normal" can also do this, but it saves the typeahead buffer,
     * thus it should be OK.  But don't get a key from the user then.
     */
    resumed_request = vim_input_take_resume();
    if (resumed_request)
    {
	/* Resumption of a suspended logical request: busy ownership was
	 * retained across the yield.  Restore the cross-wait scalars; the
	 * typeahead/stuff prefix below re-runs harmlessly on current state
	 * except for an already-consumed typeahead byte, which the yield
	 * gate excludes.  No second ++vgetc_busy applies here. */
	timedout = vim_cur_input_request.timedout;
	mapdepth = vim_cur_input_request.mapdepth;
	mode_deleted = vim_cur_input_request.mode_deleted;
#ifdef FEAT_GUI
	shape_changed = vim_cur_input_request.shape_changed;
#endif
    }
    else
    {
	if ((vgetc_busy > 0
		|| vim_input_request_is_waiting(&vim_cur_input_request))
		&& ex_normal_busy == 0)
	    return NUL;

	++vgetc_busy;
    }

    if (advance)
    {
	KeyStuffed = FALSE;
	typebuf_was_empty = FALSE;
    }

    init_typebuf();
    start_stuff();
    check_end_reg_executing(advance);
    do
    {
/*
 * get a character: 1. from the stuffbuffer
 */
	if (typeahead_char != 0)
	{
	    c = typeahead_char;
	    if (advance)
	    {
		typeahead_char = 0;
		got_typeahead = TRUE;
	    }
	}
	else
	    c = read_readbuffers(advance);
	if (c != NUL && !got_int)
	{
	    event = mouse_stuff_event;
	    link = mouse_stuff_link;
	    mouse_event_ref(event);
	    mouse_link_ref(link);
	    if (advance)
	    {
		// KeyTyped = FALSE;  When the command that stuffed something
		// was typed, behave like the stuffed command was typed.
		// needed for CTRL-W CTRL-] to open a fold, for example.
		KeyStuffed = TRUE;
	    }
	    if (typebuf.tb_no_abbr_cnt == 0)
		typebuf.tb_no_abbr_cnt = 1;	// no abbreviations now
	}
	else
	{
	    /*
	     * Loop until we either find a matching mapped key, or we
	     * are sure that it is not a mapped key.
	     * If a mapped key sequence is found we go back to the start to
	     * try re-mapping.
	     */
	    for (;;)
	    {
		long	wait_time;
		int	keylen = 0;
		int	showcmd_idx;
		int	wait_expired = FALSE;   // resumed finite wait past
						// its absolute deadline
		check_end_reg_executing(advance);
		/*
		 * ui_breakcheck() is slow, don't use it too often when
		 * inside a mapping.  But call it each time for typed
		 * characters.
		 */
		if (typebuf.tb_maplen)
		    line_breakcheck();
		else
		    ui_breakcheck();		// check for CTRL-C
		if (got_int)
		{
		    // flush all input
		    c = inchar(typebuf.tb_buf, typebuf.tb_buflen - 1, 0L);

		    /*
		     * If inchar() returns TRUE (script file was active) or we
		     * are inside a mapping, get out of Insert mode.
		     * Otherwise we behave like having gotten a CTRL-C.
		     * As a result typing CTRL-C in insert mode will
		     * really insert a CTRL-C.
		     */
		    if ((c || typebuf.tb_maplen)
				     && (State & (MODE_INSERT | MODE_CMDLINE)))
			c = ESC;
		    else
			c = Ctrl_C;
		    flush_buffers(FLUSH_INPUT);	// flush all typeahead

		    if (advance)
		    {
			// Also record this character, it might be needed to
			// get out of Insert mode.
			*typebuf.tb_buf = c;
			gotchars(typebuf.tb_buf, 1, NULL);
		    }
		    cmd_silent = FALSE;

		    break;
		}
		else if (typebuf.tb_len > 0)
		{
		    /*
		     * Check for a mapping in "typebuf".
		     */
		    map_result_T result = handle_mapping(
						&keylen, &timedout, &mapdepth);

		    if (result == map_result_retry)
		    {
			/* Mapping/termcode processing consumed or replaced the
			 * prefix that owned the old finite deadline.  Do not
			 * carry that completed sub-wait into a new empty-buffer
			 * wait (e.g. a timed-out <Nop> mapping).  The next
			 * iteration describes any new pending prefix and can
			 * attach its own deadline. */
			if (resumed_request
				&& vim_input_request_is_waiting(
						&vim_cur_input_request))
			{
			    vim_cur_input_request.deadline.kind =
						VIM_DEADLINE_INFINITE;
			    vim_cur_input_request.deadline.at = 0;
			}
			// try mapping again
			continue;
		    }
		    if (result == map_result_cache_fail)
		    {
			// No raw representation may escape after decoder effects.
			// A later request can realize the retained cache.
			c = advance ? K_CANCEL : NUL;
			break;
		    }
		    if (result == map_result_fail)
		    {
			// failed, use the outer loop
			c = -1;
			break;
		    }
		    if (result == map_result_get)
		    {
/*
 * get a character: 2. from the typeahead buffer
 */
			int normalized = typebuf_normalize();
			if (normalized == KEYLEN_CACHE_RETRY)
			    continue;
			if (normalized == FAIL)
			{
			    c = advance ? K_CANCEL : NUL;
			    break;
			}
			c = typebuf.tb_buf[typebuf.tb_off];
			literal = typebuf_owner->tbo_origins[typebuf.tb_off].literal;
			event = typebuf_owner->tbo_origins[typebuf.tb_off].mouse_event;
			link = typebuf_owner->tbo_origins[typebuf.tb_off].mouse_link;
			mouse_event_ref(event);
			mouse_link_ref(link);
			if (advance)	// remove chars from typebuf
			{
			    cmd_silent = (typebuf.tb_silent > 0);
			    if (typebuf.tb_maplen > 0)
				KeyTyped = FALSE;
			    else
			    {
				KeyTyped = TRUE;
				// write char to script file(s)
				gotchars(typebuf.tb_buf + typebuf.tb_off, 1,
				    typebuf_owner->tbo_origins + typebuf.tb_off);
			    }
			    KeyNoremap = typebuf.tb_noremap[typebuf.tb_off]
							    & ~RM_SIMPLIFIED;
			    mouse_read_transfer = true;
			    del_typebuf(1, 0);
			    mouse_read_transfer = false;
			}
			break;  // got character, break the for loop
		    }

		    // not enough characters, get more
		}

/*
 * get a character: 3. from the user - handle <Esc> in Insert mode
 */
		/*
		 * Special case: if we get an <ESC> in Insert mode and there
		 * are no more characters at once, we pretend to go out of
		 * Insert mode.  This prevents the one second delay after
		 * typing an <ESC>.  If we get something after all, we may
		 * have to redisplay the mode. That the cursor is in the wrong
		 * place does not matter.
		 * Do not do this if the kitty keyboard protocol is used, every
		 * <ESC> is the start of an escape sequence then.
		 */
		c = 0;
		new_wcol = curwin->w_wcol;
		new_wrow = curwin->w_wrow;
		if (	   advance
			&& typebuf.tb_len == 1
			&& typebuf.tb_buf[typebuf.tb_off] == ESC
			&& !no_mapping
			&& kitty_protocol_state != KKPS_ENABLED
			&& ex_normal_busy == 0
			&& typebuf.tb_maplen == 0
			&& (State & MODE_INSERT)
			&& (p_timeout
			    || (keylen == KEYLEN_PART_KEY && p_ttimeout))
			&& (c = inchar(typebuf.tb_buf + typebuf.tb_off
					       + typebuf.tb_len, 3, 25L)) == 0)
		{
		    colnr_T	col = 0;
		    char_u	*ptr;

		    if (mode_displayed)
		    {
			unshowmode(TRUE);
			mode_deleted = TRUE;
		    }
#ifdef FEAT_GUI
		    // may show a different cursor shape
		    if (gui.in_use && State != MODE_NORMAL && !cmd_silent)
		    {
			int	    save_State;

			save_State = State;
			State = MODE_NORMAL;
			gui_update_cursor(TRUE, FALSE);
			State = save_State;
			shape_changed = TRUE;
		    }
#endif
		    validate_cursor();
		    old_wcol = curwin->w_wcol;
		    old_wrow = curwin->w_wrow;

		    // move cursor left, if possible
		    if (curwin->w_cursor.col != 0)
		    {
			if (curwin->w_wcol > 0)
			{
			    // After auto-indenting and no text is following,
			    // we are expecting to truncate the trailing
			    // white-space, so find the last non-white
			    // character -- webb
			    if (did_ai && *skipwhite(ml_get_curline()
						+ curwin->w_cursor.col) == NUL)
			    {
				chartabsize_T cts;

				curwin->w_wcol = 0;
				ptr = ml_get_curline();
				init_chartabsize_arg(&cts, curwin,
					  curwin->w_cursor.lnum, 0, ptr, ptr);
				while (cts.cts_ptr < ptr + curwin->w_cursor.col)
				{
				    if (!VIM_ISWHITE(*cts.cts_ptr))
					curwin->w_wcol = cts.cts_vcol;
				    cts.cts_vcol += lbr_chartabsize(&cts);
				    if (has_mbyte)
					cts.cts_ptr +=
						   (*mb_ptr2len)(cts.cts_ptr);
				    else
					++cts.cts_ptr;
				}
				clear_chartabsize_arg(&cts);

				curwin->w_wrow = curwin->w_cline_row
					   + curwin->w_wcol / curwin->w_width;
				curwin->w_wcol %= curwin->w_width;
				curwin->w_wcol += curwin_col_off();
				col = 0;	// no correction needed
			    }
			    else
			    {
				--curwin->w_wcol;
				col = curwin->w_cursor.col - 1;
			    }
			}
			else if (curwin->w_p_wrap && curwin->w_wrow)
			{
			    --curwin->w_wrow;
			    curwin->w_wcol = curwin->w_width - 1;
			    col = curwin->w_cursor.col - 1;
			}
			if (has_mbyte && col > 0 && curwin->w_wcol > 0)
			{
			    // Correct when the cursor is on the right halve
			    // of a double-wide character.
			    ptr = ml_get_curline();
			    col -= (*mb_head_off)(ptr, ptr + col);
			    if ((*mb_ptr2cells)(ptr + col) > 1)
				--curwin->w_wcol;
			}
		    }
		    setcursor();
		    out_flush();
		    new_wcol = curwin->w_wcol;
		    new_wrow = curwin->w_wrow;
		    curwin->w_wcol = old_wcol;
		    curwin->w_wrow = old_wrow;
		}
		if (c < 0)
		    continue;	// end of input script reached

		// Allow mapping for just typed characters. When we get here c
		// is the number of extra bytes and typebuf.tb_len is 1.
		for (n = 1; n <= c; ++n)
		    typebuf.tb_noremap[typebuf.tb_off + n] = RM_YES;
		typebuf.tb_len += c;

		// buffer full, don't map
		if (typebuf.tb_len >= typebuf.tb_maplen + MAXMAPLEN)
		{
		    timedout = TRUE;
		    continue;
		}

		if (ex_normal_busy > 0)
		{
		    static int tc = 0;

		    // No typeahead left and inside ":normal".  Must return
		    // something to avoid getting stuck.  When an incomplete
		    // mapping is present, behave like it timed out.
		    if (typebuf.tb_len > 0)
		    {
			timedout = TRUE;
			continue;
		    }

		    // When 'insertmode' is set, ESC just beeps in Insert
		    // mode.  Use CTRL-L to make edit() return.
		    // For the command line only CTRL-C always breaks it.
		    // For the cmdline window: Alternate between ESC and
		    // CTRL-C: ESC for most situations and CTRL-C to close the
		    // cmdline window.
		    if (p_im && (State & MODE_INSERT))
			c = Ctrl_L;
#ifdef FEAT_TERMINAL
		    else if (terminal_is_active())
			c = K_CANCEL;
#endif
		    else if ((State & MODE_CMDLINE)
					     || (cmdwin_type > 0 && tc == ESC))
			c = Ctrl_C;
		    else
			c = ESC;
		    tc = c;
		    // set a flag to indicate this wasn't a normal char
		    if (advance)
			typebuf_was_empty = TRUE;

		    // return from main_loop()
		    if (pending_exmode_active)
			exmode_active = EXMODE_NORMAL;

		    // no chars to block abbreviation for
		    typebuf.tb_no_abbr_cnt = 0;

		    break;
		}

/*
 * get a character: 3. from the user - update display
 */
		// In insert mode a screen update is skipped when characters
		// are still available.  But when those available characters
		// are part of a mapping, and we are going to do a blocking
		// wait here.  Need to update the screen to display the
		// changed text so far. Also for when 'lazyredraw' is set and
		// redrawing was postponed because there was something in the
		// input buffer (e.g., termresponse).
		if (((State & MODE_INSERT) != 0 || p_lz)
			&& (State & MODE_CMDLINE) == 0
			&& advance && must_redraw != 0 && !need_wait_return)
		{
		    update_screen(0);
		    setcursor(); // put cursor back where it belongs
		}

		/*
		 * If we have a partial match (and are going to wait for more
		 * input from the user), show the partially matched characters
		 * to the user with showcmd.
		 */
		showcmd_idx = 0;
		int showing_partial = FALSE;
		if (typebuf.tb_len > 0 && advance && !exmode_active)
		{
		    if (((State & (MODE_NORMAL | MODE_INSERT))
						      || State == MODE_LANGMAP)
			    && State != MODE_HITRETURN)
		    {
			// this looks nice when typing a dead character map
			if (State & MODE_INSERT
			    && ptr2cells(typebuf.tb_buf + typebuf.tb_off
						   + typebuf.tb_len - 1) == 1)
			{
			    edit_putchar(typebuf.tb_buf[typebuf.tb_off
						+ typebuf.tb_len - 1], FALSE);
			    setcursor(); // put cursor back where it belongs
			    showing_partial = TRUE;
			}
			// need to use the col and row from above here
			old_wcol = curwin->w_wcol;
			old_wrow = curwin->w_wrow;
			curwin->w_wcol = new_wcol;
			curwin->w_wrow = new_wrow;
			push_showcmd();
			if (typebuf.tb_len > SHOWCMD_COLS)
			    showcmd_idx = typebuf.tb_len - SHOWCMD_COLS;
			while (showcmd_idx < typebuf.tb_len)
			    add_byte_to_showcmd(
			       typebuf.tb_buf[typebuf.tb_off + showcmd_idx++]);
			curwin->w_wcol = old_wcol;
			curwin->w_wrow = old_wrow;
		    }

		    // This looks nice when typing a dead character map.
		    // There is no actual command line for get_number().
		    if ((State & MODE_CMDLINE)
			    && get_cmdline_info()->cmdbuff != NULL
#if defined(FEAT_CRYPT) || defined(FEAT_EVAL)
			    && cmdline_star == 0
#endif
			    && ptr2cells(typebuf.tb_buf + typebuf.tb_off
						   + typebuf.tb_len - 1) == 1)
		    {
			putcmdline(typebuf.tb_buf[typebuf.tb_off
						+ typebuf.tb_len - 1], FALSE);
			showing_partial = TRUE;
		    }
		}

/*
 * get a character: 3. from the user - get it
 */
		if (typebuf.tb_len == 0)
		    // timedout may have been set if a mapping with empty RHS
		    // fully matched while longer mappings timed out.
		    timedout = FALSE;

		{
		    vim_input_wait_T input_wait;

		    vim_input_describe_wait(vim_loop_monotonic_clock(),
					    advance, typebuf.tb_len > 0, keylen,
					    &input_wait);
		    wait_time = input_wait.wait_ms;

		    /* An already-expired finite wait must never yield (which
		     * would restart it): fall through with no wait so the
		     * existing timeout path below applies once.  For a
		     * resumed request this is a past deadline (absolute) or
		     * an immediate (zero-timeout) deadline carried across
		     * the yield; for a fresh read it is an immediate
		     * deadline (zero mapping/keycode timeout), which stays
		     * fully synchronous.  Infinite waits never expire;
		     * they report -1, never <= 0. */
		    if (vim_input_request_is_waiting(&vim_cur_input_request))
			wait_expired = resumed_request
			    && vim_cur_input_request.deadline.kind
						!= VIM_DEADLINE_INFINITE
			    && vim_deadline_time_left(
						vim_loop_monotonic_clock(),
						vim_cur_input_request.deadline)
								    <= 0;
		    else
			wait_expired = input_wait.deadline.kind
						!= VIM_DEADLINE_INFINITE
			    && vim_deadline_time_left(
						vim_loop_monotonic_clock(),
						input_wait.deadline) <= 0;
		    if (wait_expired)
			wait_time = 0;

		    if (!wait_expired
			    && may_yield
			    && vim_input_yield_allowed()
			    && vgetc_busy == 1
			    && !got_typeahead
			    && !input_available()
			    && (!vim_input_request_is_waiting(
					    &vim_cur_input_request)
				|| resumed_request)
			    && vim_input_take_yield_arm())
		    {
			/* Suspend instead of blocking: display already
			 * balanced above, busy stays held, typebuf and
			 * globals stay untouched for resume.  The arm is
			 * consumed here so no other read can spend it.  A
			 * resumed phase may add a nearer sub-wait deadline,
			 * but never extends the logical request's deadline. */
			vgetorpeek_undo_display(showcmd_idx,
							    showing_partial);
			if (!vim_input_request_is_waiting(
						&vim_cur_input_request))
			    vim_cur_input_request.deadline =
							input_wait.deadline;
			else
			    vim_cur_input_request.deadline = vim_deadline_min(
					    vim_loop_monotonic_clock(),
					    vim_cur_input_request.deadline,
					    input_wait.deadline);
			vim_cur_input_request.timedout = timedout;
			vim_cur_input_request.mapdepth = mapdepth;
			vim_cur_input_request.mode_deleted = mode_deleted;
#ifdef FEAT_GUI
			vim_cur_input_request.shape_changed = shape_changed;
#endif
			vim_cur_input_request.phase =
						VIM_INPUT_REQUEST_WAITING;
			return NUL;
		    }
		}

		wait_tb_len = typebuf.tb_len;
		c = inchar(typebuf.tb_buf + typebuf.tb_off + typebuf.tb_len,
			typebuf.tb_buflen - typebuf.tb_off - typebuf.tb_len - 1,
			wait_time);

		vgetorpeek_undo_display(showcmd_idx, showing_partial);

		if (c < 0)
		    continue;		// end of input script reached
		if (c == NUL)		// no character available
		{
		    if (!advance)
			break;
		    if (wait_tb_len > 0)	// timed out
		    {
			timedout = TRUE;
			continue;
		    }
		}
		else
		{	    // allow mapping for just typed characters
		    while (typebuf.tb_buf[typebuf.tb_off
						     + typebuf.tb_len] != NUL)
			typebuf.tb_noremap[typebuf.tb_off
						 + typebuf.tb_len++] = RM_YES;
#ifdef HAVE_INPUT_METHOD
		    // Get IM status right after getting keys, not after the
		    // timeout for a mapping (focus may be lost by then).
		    vgetc_im_active = im_get_status();
#endif
		}
	    }	    // for (;;)
	}	// if (!character from stuffbuf)

	// if advance is FALSE don't loop on NULs
    } while ((c < 0 && c != K_CANCEL) || (advance && c == NUL));

    /*
     * The "INSERT" message is taken care of here:
     *	 if we return an ESC to exit insert mode, the message is deleted
     *	 if we don't return an ESC but deleted the message before, redisplay it
     */
    if (advance && p_smd && msg_silent == 0 && (State & MODE_INSERT))
    {
	if (c == ESC && !mode_deleted && !no_mapping && mode_displayed)
	{
	    if (typebuf.tb_len && !KeyTyped)
		redraw_cmdline = TRUE;	    // delete mode later
	    else
		unshowmode(FALSE);
	}
	else if (c != ESC && mode_deleted)
	{
	    if (typebuf.tb_len && !KeyTyped)
		redraw_cmdline = TRUE;	    // show mode later
	    else
		showmode();
	}
    }
#ifdef FEAT_GUI
    // may unshow different cursor shape
    if (gui.in_use && shape_changed)
	gui_update_cursor(TRUE, FALSE);
#endif
    if (timedout && c == ESC)
    {
	// When recording there will be no timeout.  Add an <Ignore> after the
	// ESC to avoid that it forms a key code with following characters.
	gotchars_ignore();
    }

    --vgetc_busy;
    if (resumed_request)
	/* A resumed request that runs to completion owns no further
	 * suspension: release it so later reads start fresh.  Fresh
	 * completions never touch another suspension (only the resumer
	 * clears, and only its own). */
	vim_input_request_clear(&vim_cur_input_request);

    typebuf_was_literal = literal;
    mouse_event_unref(mouse_byte_event);
    mouse_link_unref(mouse_byte_link);
    mouse_byte_event = event;
    mouse_byte_link = link;
    return c;
}

/*
 * inchar() - get one character from
 *	1. a scriptfile
 *	2. the keyboard
 *
 *  As many characters as we can get (up to 'maxlen') are put in "buf" and
 *  NUL terminated (buffer length must be 'maxlen' + 1).
 *  Minimum for "maxlen" is 3!!!!
 *
 *  "tb_change_cnt" is the value of typebuf.tb_change_cnt if "buf" points into
 *  it.  When typebuf.tb_change_cnt changes (e.g., when a message is received
 *  from a remote client) "buf" can no longer be used.  "tb_change_cnt" is 0
 *  otherwise.
 *
 *  If we got an interrupt all input is read until none is available.
 *
 *  If wait_time == 0  there is no waiting for the char.
 *  If wait_time == n  we wait for n msec for a character to arrive.
 *  If wait_time == -1 we wait forever for a character to arrive.
 *
 *  Return the number of obtained characters.
 *  Return -1 when end of input script reached.
 */
    static int
inchar(
    char_u	*buf,
    int		maxlen,
    long	wait_time)	    // milliseconds
{
    int		len = 0;	    // init for GCC
    int		retesc = FALSE;	    // return ESC with gotint
    int		script_char;
    int		tb_change_cnt = typebuf.tb_change_cnt;
    typebuf_owner_T *owner = typebuf_owner;
    input_origin_T *origins = NULL;
    int result;

    typebuf_owner_ref(owner);

    if (wait_time == -1L || wait_time > 100L)  // flush output before waiting
    {
	cursor_on();
	out_flush_cursor(FALSE, FALSE);
#if defined(FEAT_GUI) && defined(FEAT_MOUSESHAPE)
	if (gui.in_use && postponed_mouseshape)
	    update_mouseshape(-1);
#endif
    }

    /*
     * Don't reset these when at the hit-return prompt, otherwise a endless
     * recursive loop may result (write error in swapfile, hit-return, timeout
     * on char wait, flush swapfile, write error....).
     */
    if (State != MODE_HITRETURN)
    {
	did_outofmem_msg = FALSE;   // display out of memory message (again)
	did_swapwrite_msg = FALSE;  // display swap file write error again
    }
    undo_off = FALSE;		    // restart undo now

    /*
     * Get a character from a script file if there is one.
     * If interrupted: Stop reading script files, close them all.
     */
    script_char = -1;
    while (scriptin[curscript] != NULL && script_char < 0
#ifdef FEAT_EVAL
	    && !ignore_script
#endif
	    )
    {
#ifdef MESSAGE_QUEUE
	parse_queued_messages();
#endif

	if (got_int || (script_char = getc(scriptin[curscript])) < 0)
	{
	    // Reached EOF.
	    // Careful: closescript() frees typebuf.tb_buf[] and buf[] may
	    // point inside typebuf.tb_buf[].  Don't use buf[] after this!
	    closescript();
	    /*
	     * When reading script file is interrupted, return an ESC to get
	     * back to normal mode.
	     * Otherwise return -1, because typebuf.tb_buf[] has changed.
	     */
	    if (got_int)
		retesc = TRUE;
	    else
	    {
		typebuf_owner_unref(owner);
		return -1;
	    }
	}
	else
	{
	    buf[0] = script_char;
	    len = 1;
	}
    }

    if (script_char < 0)	// did not get a character from script
    {
	/*
	 * If we got an interrupt, skip all previously typed characters and
	 * return TRUE if quit reading script file.
	 * Stop reading typeahead when a single CTRL-C was read,
	 * fill_input_buf() returns this when not able to read from stdin.
	 * Don't use buf[] here, closescript() may have freed typebuf.tb_buf[]
	 * and buf may be pointing inside typebuf.tb_buf[].
	 */
	if (got_int)
	{
#define DUM_LEN (MAXMAPLEN * 3 + 3)
	    char_u	dum[DUM_LEN + 1];

	    for (;;)
	    {
		len = ui_inchar(dum, DUM_LEN, 0L, 0);
		if (len == 0 || (len == 1 && dum[0] == Ctrl_C))
		    break;
	    }
	    typebuf_owner_unref(owner);
	    return retesc;
	}

	/*
	 * Always flush the output characters when getting input characters
	 * from the user and not just peeking.
	 */
	if (wait_time == -1L || wait_time > 10L)
	    out_flush();

	/*
	 * Fill up to a third of the buffer, because each character may be
	 * tripled below.
	 */
	len = ui_inchar(buf, maxlen / 3, wait_time, tb_change_cnt);
    }

    // If the typebuf was changed further down, it is like nothing was added by
    // this call.
    if (owner != typebuf_owner || typebuf_changed(tb_change_cnt))
	{
	typebuf_owner_unref(owner);
	return 0;
	}

    // Note the change in the typeahead buffer, this matters for when
    // vgetorpeek() is called recursively, e.g. using getchar(1) in a timer
    // function.
    if (len > 0 && ++typebuf.tb_change_cnt == 0)
	typebuf.tb_change_cnt = 1;

    if (buf == typebuf.tb_buf + typebuf.tb_off + typebuf.tb_len && len > 0)
    {
	input_origin_T *read_origins = script_char < 0
					       ? ui_input_origins(buf, len) : NULL;
	origins = owner->tbo_origins + typebuf.tb_off + typebuf.tb_len;
	if (read_origins != NULL)
	{
	    mch_memmove(origins, read_origins, len * sizeof(input_origin_T));
	    input_origins_ref(origins, len);
	    ui_input_origins_transferred();
	}
	else
	    input_origin_unknown(origins, len);
    }
    result = fix_input_buffer_origins(buf, len, origins);
    typebuf_owner_unref(owner);
    return result;
}

/*
 * Temporary experiment vehicle (event-core-exp-normal-continuation):
 * block for the next typed input from the outer loop, filling the
 * typebuf tail exactly the way the legacy vgetorpeek() wait site fills
 * it (inchar plus typed-character bookkeeping), so a resumed turn finds
 * genuinely typed input.  The editor C stack stays unwound while this
 * waits; that unwinding is what the experiment proves.
 */
    void
vim_exp_outer_wait(vim_deadline_T deadline)
{
    long	wait_ms = vim_deadline_time_left(vim_loop_monotonic_clock(),
								deadline);
    int		c;

    if (typebuf.tb_len >= typebuf.tb_buflen - 1)
	return;
    c = inchar(typebuf.tb_buf + typebuf.tb_off + typebuf.tb_len,
	    typebuf.tb_buflen - typebuf.tb_off - typebuf.tb_len - 1,
	    wait_ms);
    if (c <= 0)
	return;	    // end of script or nothing arrived before the deadline
    while (typebuf.tb_buf[typebuf.tb_off + typebuf.tb_len] != NUL)
	typebuf.tb_noremap[typebuf.tb_off + typebuf.tb_len++] = RM_YES;
#ifdef HAVE_INPUT_METHOD
    // Get IM status right after getting keys, not after the
    // timeout for a mapping (focus may be lost by then).
    vgetc_im_active = im_get_status();
#endif
}

/*
 * Defined reset path for a suspended logical input request
 * (event-core-exp-normal-continuation): abandon after error unwind or
 * when the outer driver drops the resumption.  Idles the request and
 * releases the single busy count the suspension holds, so the next
 * fresh read starts clean instead of refusing all input.  Drops any
 * stale one-shot arms with it.
 */
    void
vim_input_abandon_suspended(void)
{
    if (vim_input_request_is_waiting(&vim_cur_input_request))
    {
	vim_input_request_clear(&vim_cur_input_request);
	if (vgetc_busy > 0)
	    --vgetc_busy;
    }
    (void)vim_input_take_resume();
    (void)vim_input_take_yield_arm();
}

/*
 * Fix typed characters for use by vgetc() and check_termcode().
 * "buf[]" must have room to triple the number of bytes!
 * Returns the new length.
 */
    int
fix_input_buffer(char_u *buf, int len)
{
    return fix_input_buffer_origins(buf, len, NULL);
}

    static int
fix_input_buffer_origins(char_u *buf, int len, input_origin_T *origins)
{
    int		i;
    char_u	*p = buf;

    /*
     * Two characters are special: NUL and K_SPECIAL.
     * When compiled With the GUI CSI is also special.
     * Replace	     NUL by K_SPECIAL KS_ZERO	 KE_FILLER
     * Replace K_SPECIAL by K_SPECIAL KS_SPECIAL KE_FILLER
     * Replace       CSI by K_SPECIAL KS_EXTRA   KE_CSI
     */
    for (i = len; --i >= 0; ++p)
    {
#ifdef FEAT_GUI
	// When the GUI is used any character can come after a CSI, don't
	// escape it.
	if (gui.in_use && p[0] == CSI && i >= 2)
	{
	    p += 2;
	    i -= 2;
	}
# ifndef MSWIN
	// When not on MS-Windows and the GUI is not used CSI needs to be
	// escaped.
	else if (!gui.in_use && p[0] == CSI)
	{
	    mch_memmove(p + 3, p + 1, (size_t)i);
	    if (origins != NULL)
	    {
		int off = (int)(p - buf);
		mch_memmove(origins + off + 3, origins + off + 1,
						 i * sizeof(input_origin_T));
		origins[off + 1] = origins[off + 2] = origins[off];
		input_origins_ref(origins + off + 1, 2);
		input_origin_identity(origins + off, 3);
	    }
	    *p++ = K_SPECIAL;
	    *p++ = KS_EXTRA;
	    *p = (int)KE_CSI;
	    len += 2;
	}
# endif
	else
#endif
	if (p[0] == NUL || (p[0] == K_SPECIAL
		    // timeout may generate K_CURSORHOLD,
		    // 'autocompletedelay' timeout K_COMPLETE_DELAY
		    && (i < 2 || p[1] != KS_EXTRA
			|| (p[2] != (int)KE_CURSORHOLD
			    && p[2] != (int)KE_COMPLETE_DELAY))
#if defined(MSWIN) && (!defined(FEAT_GUI) || defined(VIMDLL))
		    // Win32 console passes modifiers
		    && (
# ifdef VIMDLL
			gui.in_use ||
# endif
			(i < 2 || p[1] != KS_MODIFIER))
#endif
		    ))
	{
	    mch_memmove(p + 3, p + 1, (size_t)i);
	    if (origins != NULL)
	    {
		int off = (int)(p - buf);
		mch_memmove(origins + off + 3, origins + off + 1,
						 i * sizeof(input_origin_T));
		origins[off + 1] = origins[off + 2] = origins[off];
		input_origins_ref(origins + off + 1, 2);
		input_origin_identity(origins + off, 3);
	    }
	    p[2] = K_THIRD(p[0]);
	    p[1] = K_SECOND(p[0]);
	    p[0] = K_SPECIAL;
	    p += 2;
	    len += 2;
	}
    }
    *p = NUL;		// add trailing NUL
    return len;
}

#if defined(USE_INPUT_BUF)
/*
 * Return TRUE when bytes are in the input buffer or in the typeahead buffer.
 * Normally the input buffer would be sufficient, but the server_to_input_buf()
 * or feedkeys() may insert characters in the typeahead buffer while we are
 * waiting for input to arrive.
 */
    int
input_available(void)
{
    return (!vim_is_input_buf_empty()
# if defined(FEAT_CLIENTSERVER) || defined(FEAT_EVAL)
	    || typebuf_was_filled
# endif
	    );
}
#endif

/*
 * Function passed to do_cmdline() to get the command after a <Cmd> key from
 * typeahead.
 */
    static char_u *
getcmdkeycmd(
	int		promptc UNUSED,
	void		*cookie UNUSED,
	int		indent UNUSED,
	getline_opt_T	do_concat UNUSED)
{
    garray_T	line_ga;
    int		c1 = -1;
    int		c2;
    int		cmod = 0;
    int		aborted = FALSE;

    ga_init2(&line_ga, 1, 32);

    // no mapping for these characters
    no_mapping++;

    got_int = FALSE;
    while (c1 != NUL && !aborted)
    {
	if (ga_grow(&line_ga, 32) == FAIL)
	{
	    aborted = TRUE;
	    break;
	}

	if (vgetorpeek(FALSE, FALSE) == NUL)
	{
	    // incomplete <Cmd> is an error, because there is not much the user
	    // could do in this state.
	    emsg(_(e_cmd_mapping_must_end_with_cr));
	    aborted = TRUE;
	    break;
	}

	// Get one character at a time.
	c1 = vgetorpeek(TRUE, FALSE);

	// Get two extra bytes for special keys
	if (c1 == K_SPECIAL)
	{
	    c1 = vgetorpeek(TRUE, FALSE);
	    c2 = vgetorpeek(TRUE, FALSE);
	    if (c1 == KS_MODIFIER)
	    {
		cmod = c2;
		continue;
	    }
	    c1 = TO_SPECIAL(c1, c2);

	    // K_ESC is used to avoid ambiguity with the single Esc character
	    // that might be the start of an escape sequence.  Convert it back
	    // to a single Esc here.
	    if (c1 == K_ESC)
		c1 = ESC;

#ifdef FEAT_GUI
	    // Translate K_CSI to CSI.  The special key is only used to
	    // avoid it being recognized as the start of a special key.
	    if (c1 == K_CSI)
		c1 = CSI;
#endif
	}

	if (got_int)
	    aborted = TRUE;
	else if (c1 == '\r' || c1 == '\n')
	    c1 = NUL;  // end the line
	else if (c1 == ESC)
	    aborted = TRUE;
	else if (c1 == K_COMMAND || c1 == K_SCRIPT_COMMAND)
	{
	    // give a nicer error message for this special case
	    emsg(_(e_cmd_mapping_must_end_with_cr_before_second_cmd));
	    aborted = TRUE;
	}
	else if (c1 == K_SNR)
	{
	    GA_CONCAT_LITERAL(&line_ga, "<SNR>");
	}
	else
	{
	    if (cmod != 0)
	    {
		ga_append(&line_ga, K_SPECIAL);
		ga_append(&line_ga, KS_MODIFIER);
		ga_append(&line_ga, cmod);
	    }
	    if (IS_SPECIAL(c1))
	    {
		ga_append(&line_ga, K_SPECIAL);
		ga_append(&line_ga, K_SECOND(c1));
		ga_append(&line_ga, K_THIRD(c1));
	    }
	    else
		ga_append(&line_ga, c1);
	}

	cmod = 0;
    }

    no_mapping--;

    if (aborted)
	ga_clear(&line_ga);

    return (char_u *)line_ga.ga_data;
}

#if defined(FEAT_EVAL)
/*
 * If there was a mapping we get its SID.  Otherwise, use "last_used_sid", it
 * is set when redo'ing.
 * Put this SID in the redo buffer, so that "." will use the same script
 * context.
 */
    void
may_add_last_used_map_to_redobuff(void)
{
    char_u  buf[3 + 20];
    int	    buflen;
    int	    sid = -1;

    if (last_used_map != NULL)
	sid = last_used_map->m_script_ctx.sc_sid;
    if (sid < 0)
	sid = last_used_sid;

    if (sid < 0)
	return;

    // <K_SID>{nr};
    buf[0] = K_SPECIAL;
    buf[1] = KS_EXTRA;
    buf[2] = KE_SID;
    buflen = 3;

    buflen += vim_snprintf((char *)buf + 3, 20, "%d;", sid);
    add_buff(&redobuff, buf, (long)buflen);
}
#endif

    int
do_cmdkey_command(int key UNUSED, int flags)
{
    int	    res;
#ifdef FEAT_EVAL
    sctx_T  save_current_sctx = {-1, 0, 0, 0};

    if (key == K_SCRIPT_COMMAND
		  && (last_used_map != NULL || SCRIPT_ID_VALID(last_used_sid)))
    {
	save_current_sctx = current_sctx;
	if (last_used_map != NULL)
	    current_sctx = last_used_map->m_script_ctx;
	else
	{
	    current_sctx.sc_sid = last_used_sid;
	    current_sctx.sc_lnum = 0;
	    current_sctx.sc_version = SCRIPT_ITEM(last_used_sid)->sn_version;
	}
    }
#endif

    res = do_cmdline(NULL, getcmdkeycmd, NULL, flags);

#ifdef FEAT_EVAL
    if (save_current_sctx.sc_sid >= 0)
	current_sctx = save_current_sctx;
#endif

    return res;
}

#if defined(FEAT_EVAL)
    void
reset_last_used_map(mapblock_T *mp)
{
    if (last_used_map != mp)
	return;

    last_used_map = NULL;
    last_used_sid = -1;
}
#endif
