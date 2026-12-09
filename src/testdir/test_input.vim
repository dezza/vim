" Tests for character input and feedkeys() function.

source util/check.vim

func Test_feedkeys_x_with_empty_string()
  new
  call feedkeys("ifoo\<Esc>")
  call assert_equal('', getline('.'))
  call feedkeys('', 'x')
  call assert_equal('foo', getline('.'))

  " check it goes back to normal mode immediately.
  call feedkeys('i', 'x')
  call assert_equal('foo', getline('.'))
  quit!
endfunc

func Test_feedkeys_with_abbreviation()
  new
  inoreabbrev trigger value
  call feedkeys("atrigger ", 'x')
  call feedkeys("atrigger ", 'x')
  call assert_equal('value value ', getline(1))
  bwipe!
  iunabbrev trigger
endfunc

func Test_feedkeys_escape_special()
  nnoremap … <Cmd>let g:got_ellipsis += 1<CR>
  call feedkeys('…', 't')
  call assert_equal('…', getcharstr())
  let g:got_ellipsis = 0
  call feedkeys('…', 'xt')
  call assert_equal(1, g:got_ellipsis)
  unlet g:got_ellipsis
  nunmap …
endfunc

func Test_feedkeys_append_after_async_input()
  CheckFeature timers
  for tail in ['b', repeat('b', 4096)]
    call inputsave()
    let timer = timer_start(0,
          \ {_ -> [feedkeys('a', 'nt'), feedkeys(tail, 'nt')]})
    try
      call assert_equal('a', getcharstr())
      let actual = map(range(strlen(tail)), {_, byte -> getcharstr(0)})
      call assert_equal(tail, join(actual, ''))
    finally
      call timer_stop(timer)
      call inputrestore()
    endtry
  endfor
endfunc

func Test_native_prepare_after_async_input()
  CheckFeature timers
  CheckFeature mouse_xterm
  let ttymouse = &ttymouse
  call inputsave()
  set ttymouse=xterm2
  let prepared = []
  let timer = timer_start(0, {_ -> [feedkeys("\<Esc>[M !!", 't'),
        \ test_override('typebuf_filled', 1),
        \ test_override('mouse_prepare', 0),
        \ add(prepared, test_getvalue('mouse_decode_result'))]})
  try
    call assert_equal("\<LeftMouse>", getcharstr())
    call assert_equal([1], prepared)
  finally
    call timer_stop(timer)
    call inputrestore()
    call test_override('typebuf_filled', 0)
    let &ttymouse = ttymouse
    call test_override('mouse_reset', 1)
  endtry
endfunc

func Test_input_undo_after_async_input()
  CheckFeature timers
  CheckUnix
  call inputsave()
  let timer = timer_start(0, {_ -> [feedkeys('xy', 'nt'),
        \ test_override('input_undo', 2), test_override('input_delete', 2),
        \ feedkeys('z', 'nt')]})
  try
    call assert_equal('z', getcharstr())
    call assert_equal('x', getcharstr(0))
    call assert_equal('y', getcharstr(0))
  finally
    call timer_stop(timer)
    call inputrestore()
  endtry
endfunc

func Test_input_simplify_ctrl_at()
  new
  " feeding unsimplified CTRL-@ should still trigger i_CTRL-@
  call feedkeys("ifoo\<Esc>A\<*C-@>x", 'xt')
  call assert_equal('foofo', getline(1))
  bw!
endfunc

func Test_input_simplify_noremap()
  call feedkeys("i\<*C-M>", 'nx')
  call assert_equal('', getline(1))
  call assert_equal([0, 2, 1, 0, 1], getcurpos())
  bw!
endfunc

func Test_input_simplify_timedout()
  inoremap <C-M>a b
  call feedkeys("i\<*C-M>", 'xt')
  call assert_equal('', getline(1))
  call assert_equal([0, 2, 1, 0, 1], getcurpos())
  iunmap <C-M>a
  bw!
endfunc

" Check that <Ignore> and <MouseMove> are no-op in the middle of various
" commands as they are ignored by plain_vgetc().
func Test_input_noop_keys()
  for key in ["\<Ignore>", "\<MouseMove>"]
    20new
    setlocal scrolloff=0

    let lines = range(1, 100)->mapnew({_, n -> $'line {n}'})
    call setline(1, lines)
    let InsertNoopKeys = {s -> key .. split(s, '\zs')->join(key) .. key}

    call feedkeys(InsertNoopKeys("60z\<CR>\<C-\>\<C-N>"), 'tnix')
    call assert_equal(60, line('w0'))
    call assert_equal('line 60', getline('.'))

    call feedkeys(InsertNoopKeys("gg20ddi\<C-V>x5F\<Esc>"), 'tnix')
    call assert_equal(80, line('$'))
    call assert_equal('_line 21', getline('.'))

    call feedkeys(InsertNoopKeys("fea\<C-K>,.\<C-\>\<C-N>"), 'tnix')
    call assert_equal('_line… 21', getline('.'))

    call feedkeys(InsertNoopKeys("Iabcde\<C-G>ufghij\<Esc>u"), 'tnix')
    call assert_equal('abcde_line… 21', getline('.'))
    call feedkeys("\<C-R>$2Feg~tj", 'tnix')
    call assert_equal('abcdEFGHIj_line… 21', getline('.'))

    let @g = 'FOO'
    call feedkeys(InsertNoopKeys("A\<C-R>g\<C-R>\<C-O>g\<Esc>"), 'tnix')
    call assert_equal('abcdEFGHIj_line… 21FOOFOO', getline('.'))

    call feedkeys(InsertNoopKeys("0v10l\<C-G>\<C-R>g?!!\<Esc>"), 'tnix')
    call assert_equal('abcdEFGHIj_', @g)
    call assert_equal('?!!line… 21FOOFOO', getline('.'))

    let @g = 'BAR'
    call feedkeys(InsertNoopKeys("$:\"abc\<C-R>\<C-R>\<C-W>\<CR>"), 'tnix')
    call assert_equal('"abc21FOOFOO', @:)
    call feedkeys(InsertNoopKeys(":\<C-\>e'\"foo'\<CR>\<C-R>g\<CR>"), 'tnix')
    call assert_equal('"fooBAR', @:)

    call feedkeys(InsertNoopKeys("z10\<CR>"), 'tnix')
    call assert_equal(10, winheight(0))
    call feedkeys(InsertNoopKeys("\<C-W>10+"), 'tnix')
    call assert_equal(20, winheight(0))

    bwipe!
  endfor
endfunc

func Test_typebuf_nested_owners()
  let owner = test_getvalue('typebuf_owner')
  let owner_count = test_getvalue('typebuf_owners')
  let depth = 0
  try
    call feedkeys("a\<F2>β", 'nt')
    call assert_equal(0, inputsave())
    let depth += 1
    let inner = test_getvalue('typebuf_owner')
    call assert_notequal(owner, inner)
    call feedkeys("c\<Left>d", 'nt')
    call assert_equal(0, inputsave())
    let depth += 1
    call assert_notequal(inner, test_getvalue('typebuf_owner'))
    call feedkeys('leaf', 'nt')
    for key in split('leaf', '\zs')
      call assert_equal(key, getcharstr())
    endfor
    call assert_equal(0, inputrestore())
    let depth -= 1
    call assert_equal(inner, test_getvalue('typebuf_owner'))
    for key in ['c', "\<Left>", 'd']
      call assert_equal(key, getcharstr())
    endfor
    call assert_equal(0, inputrestore())
    let depth -= 1
    call assert_equal(owner, test_getvalue('typebuf_owner'))
    for key in ['a', "\<F2>", 'β']
      call assert_equal(key, getcharstr())
    endfor
    call assert_equal(owner_count, test_getvalue('typebuf_owners'))
  finally
    while depth > 0
      call inputrestore()
      let depth -= 1
    endwhile
  endtry
endfunc

func Test_typebuf_save_stack_growth()
  let owner_count = test_getvalue('typebuf_owners')
  let owners = []
  let keys = []
  let depth = 0
  try
    for i in range(0, 63)
      call add(owners, test_getvalue('typebuf_owner'))
      call add(keys, nr2char(0x400 + i))
      call feedkeys(keys[-1], 'nt')
      call assert_equal(0, inputsave())
      let depth += 1
    endfor
    call assert_equal('', getcharstr(0))
    for i in reverse(range(0, 63))
      call assert_equal(0, inputrestore())
      let depth -= 1
      call assert_equal(owners[i], test_getvalue('typebuf_owner'))
      call assert_equal(keys[i], getcharstr())
    endfor
    call assert_equal(owner_count, test_getvalue('typebuf_owners'))
  finally
    while depth > 0
      call inputrestore()
      let depth -= 1
    endwhile
  endtry
endfunc

func Test_typebuf_prepare_failure()
  CheckFeature quickfix
  let owner = test_getvalue('typebuf_owner')
  let owner_count = test_getvalue('typebuf_owners')
  for name in ['typebuf_owner', 'typebuf_buffer', 'typebuf_noremap',
        \ 'typebuf_origins', 'input_save', 'input_save_buffer']
    let id = GetAllocId(name)
    call feedkeys('keep', 'nt')
    call test_alloc_fail(id, 0, 0)
    let g:typebuf_save_result = -1
    call assert_fails('let g:typebuf_save_result = inputsave()', 'E342:')
    call assert_equal(1, g:typebuf_save_result, name)
    call assert_equal(owner, test_getvalue('typebuf_owner'), name)
    call assert_equal(owner_count, test_getvalue('typebuf_owners'), name)
    for key in split('keep', '\zs')
      call assert_equal(key, getcharstr(), name)
    endfor
  endfor
  unlet g:typebuf_save_result
endfunc

func Test_typebuf_owner_storage_growth()
  let owner = test_getvalue('typebuf_owner')
  let owner_count = test_getvalue('typebuf_owners')
  let saved = 0
  try
    call assert_equal(0, inputsave())
    let saved = 1
    let inner = test_getvalue('typebuf_owner')
    call test_override('typebuf_owner_ref', 1)
    call feedkeys(repeat('k', 5000), 'nt')
    call assert_equal(inner, test_getvalue('typebuf_owner'))
    call assert_equal(2, test_getvalue('typebuf_owner_refs'))
    for i in range(0, 4999)
      call assert_equal('k', getcharstr())
    endfor
    call assert_equal('', getcharstr(0))
    call assert_equal(0, inputrestore())
    let saved = 0
    call assert_equal(owner, test_getvalue('typebuf_owner'))
    call assert_equal(1, test_getvalue('typebuf_held_closed'))
    call assert_equal(0, test_getvalue('typebuf_held_buflen'))
    call test_override('typebuf_owner_ref', 0)
    call assert_equal(owner_count, test_getvalue('typebuf_owners'))
  finally
    if saved
      call inputrestore()
    endif
    call test_override('typebuf_owner_ref', 0)
  endtry
endfunc

func Test_typebuf_mapping_flags()
  new
  let saved = 0
  try
    call setline(1, 'abc')
    nnoremap x iM<Esc>
    call feedkeys('x', 'nt')
    call feedkeys('x', 'mi')
    call assert_equal(0, inputsave())
    let saved = 1
    call feedkeys("iBAD\<Esc>", 'nt')
    call assert_equal(0, inputrestore())
    let saved = 0
    call feedkeys('', 'x')
    " The remappable x inserts M; the non-remappable x deletes that M.
    call assert_equal('abc', getline(1))
  finally
    if saved
      call inputrestore()
    endif
    nunmap x
    bwipe!
  endtry
endfunc

func Test_typebuf_prepare_recovery_mutation()
  CheckFeature quickfix
  let id = GetAllocId('typebuf_buffer')
  let owner = test_getvalue('typebuf_owner')
  let owner_count = test_getvalue('typebuf_owners')
  let saved = 0
  try
    " Simulate the same prefix flush as allocation-recovery error reporting.
    call feedkeys('p', 'nt')
    call feedkeys('x', 'mi')
    call test_override('typebuf_prepare_flush', 1)
    call assert_equal(0, inputsave())
    let saved = 1
    call assert_equal(0, inputrestore())
    let saved = 0
    call assert_equal(owner, test_getvalue('typebuf_owner'))
    call assert_equal('p', getcharstr())
    call assert_equal('', getcharstr(0))

    call feedkeys('p', 'nt')
    call feedkeys('x', 'mi')
    call test_override('typebuf_prepare_flush', 1)
    call test_alloc_fail(id, 0, 0)
    let g:typebuf_save_result = -1
    call assert_fails('let g:typebuf_save_result = inputsave()', 'E342:')
    call assert_equal(1, g:typebuf_save_result)
    call assert_equal(owner, test_getvalue('typebuf_owner'))
    call assert_equal('p', getcharstr())
    call assert_equal('', getcharstr(0))
    call assert_equal(owner_count, test_getvalue('typebuf_owners'))
  finally
    if saved
      call inputrestore()
    endif
    call test_override('typebuf_prepare_flush', 0)
    unlet! g:typebuf_save_result
  endtry
endfunc

func Test_typebuf_script_activation_failure()
  CheckFeature quickfix
  let id = GetAllocId('typebuf_noremap')
  let owner = test_getvalue('typebuf_owner')
  let owner_count = test_getvalue('typebuf_owners')
  call writefile([], 'XtypebufScript', 'D')
  try
    call feedkeys('p', 'nt')
    call feedkeys('x', 'mi')
    call test_override('typebuf_prepare_flush', 1)
    call test_alloc_fail(id, 0, 0)
    call assert_fails('source! XtypebufScript', 'E342:')
    call assert_equal(owner, test_getvalue('typebuf_owner'))
    call assert_equal(owner_count, test_getvalue('typebuf_owners'))
    call assert_equal('p', getcharstr())
    call assert_equal('', getcharstr(0))
  finally
    call test_override('typebuf_prepare_flush', 0)
  endtry
endfunc

func Test_typebuf_owner_reference_lifetime()
  let owner = test_getvalue('typebuf_owner')
  let owner_count = test_getvalue('typebuf_owners')
  let saved = 0
  try
    call assert_equal(0, inputsave())
    let saved = 1
    call test_override('typebuf_owner_ref', 1)
    call assert_equal(2, test_getvalue('typebuf_owner_refs'))
    call feedkeys('discarded', 'nt')
    call assert_equal(0, inputrestore())
    let saved = 0
    call assert_equal(owner, test_getvalue('typebuf_owner'))
    call assert_equal(1, test_getvalue('typebuf_held_closed'))
    call assert_equal(0, test_getvalue('typebuf_held_buflen'))
    call assert_equal(owner_count + 1, test_getvalue('typebuf_owners'))
    call test_override('typebuf_owner_ref', 0)
    call assert_equal(owner_count, test_getvalue('typebuf_owners'))
    call assert_equal('', getcharstr(0))
  finally
    if saved
      call inputrestore()
    endif
    call test_override('typebuf_owner_ref', 0)
  endtry
endfunc

func Test_typebuf_repeated_save_restore()
  let owner_count = test_getvalue('typebuf_owners')
  let depth = 0
  try
    for i in range(0, 99)
      call assert_equal(0, inputsave())
      let depth += 1
      call feedkeys('a', 'nt')
      call assert_equal(0, inputsave())
      let depth += 1
      call feedkeys('discarded', 'nt')
      call assert_equal(0, inputrestore())
      let depth -= 1
      call assert_equal('a', getcharstr())
      call assert_equal(0, inputrestore())
      let depth -= 1
      call assert_equal(owner_count, test_getvalue('typebuf_owners'))
    endfor
  finally
    while depth > 0
      call inputrestore()
      let depth -= 1
    endwhile
  endtry
endfunc

func Test_native_ancestry_movement_and_saved_input()
  let depth = 0
  try
    call inputsave()
    let depth = 1
    call test_feedinput("a\x80\x9bb")
    call test_override('input_read', 1)
    let origins = test_getvalue('input_origins')
    call assert_equal(10, len(origins))
    call assert_equal(origins[1][0 : 1], origins[2][0 : 1])
    call assert_equal(origins[1][0 : 1], origins[3][0 : 1])
    for i in range(5, 8)
      call assert_equal(origins[4][0 : 1], origins[i][0 : 1])
    endfor
    call assert_equal(origins[0][0] + 3, origins[9][0])
    call feedkeys(repeat('x', 5000), 'ni')
    call assert_equal(origins, test_getvalue('input_origins')[-10 :])
    call test_override('input_delete', 5000)
    call inputsave()
    let depth += 1
    call test_feedinput('saved raw')
    call inputsave()
    let depth += 1
    for i in range(64)
      call inputsave()
      let depth += 1
    endfor
    for i in range(64)
      call inputrestore()
      let depth -= 1
    endfor
    call inputrestore()
    let depth -= 1
    call test_override('input_read', 1)
    let saved_origins = test_getvalue('input_origins')
    call assert_equal(9, len(saved_origins))
    call assert_equal(origins[-1][1] + 1, saved_origins[0][0])
    call assert_equal(origins[-1][1] + 9, saved_origins[-1][1])
    call inputrestore()
    let depth -= 1
    call assert_equal(origins, test_getvalue('input_origins'))
    call test_override('input_delete', 1)
    call assert_equal(origins[1 :], test_getvalue('input_origins'))
  finally
    while depth > 0
      call inputrestore()
      let depth -= 1
    endwhile
  endtry
endfunc

func Test_native_conversion_ancestry()
  call inputsave()
  try
    call test_override('input_conversion', 1)
    call test_feedinput("\xe9a")
    call test_override('input_read', 1)
    let origins = test_getvalue('input_origins')
    call assert_equal(3, len(origins))
    call assert_equal(origins[0][0 : 1], origins[1][0 : 1])
    call assert_notequal(origins[0][2], origins[1][2])
    call assert_equal(origins[0][0] + 1, origins[2][0])
    call test_override('input_delete', 3)

    call test_override('input_conversion', 2)
    call test_feedinput("x\xc3")
    call test_override('input_read', 1)
    let first = test_getvalue('input_origins')[0][0]
    call assert_equal(1, len(test_getvalue('input_origins')))
    call test_feedinput("\xa9y")
    call test_override('input_read', 1)
    let origins = test_getvalue('input_origins')
    call assert_equal(3, len(origins))
    call assert_equal([first + 1, first + 2], origins[1][0 : 1])
    call assert_equal([first + 3, first + 3], origins[2][0 : 1])
    call test_override('input_delete', 3)

    " A deleted composing character leaves a gap, not a false contiguous span.
    call test_feedinput("a\xcc\x81b")
    call test_override('input_read', 1)
    let origins = test_getvalue('input_origins')
    call assert_equal(2, len(origins))
    call assert_equal(origins[0][0] + 3, origins[1][0])
    if has('iconv')
      call test_override('input_delete', 2)
      call test_override('input_conversion', 3)
      call test_feedinput('x')
      call test_override('input_read', 1)
      let origins = test_getvalue('input_origins')
      call assert_equal([0, 0], origins[0][0 : 1])
      call assert_true(origins[0][2] > 0)
      call assert_equal('x', test_getvalue('input_bytes'))
    endif
  finally
    call test_override('input_conversion', 0)
    call inputrestore()
  endtry
endfunc

func Test_native_mouse_packet_boundaries()
  CheckFeature mouse_xterm
  let save_ttymouse = &ttymouse
  let save_mousetime = &mousetime
  let save_term = &term
  call inputsave()
  try
    set term=xterm ttymouse=xterm2 mousetime=0
    call test_override('mouse_carrier_hold', 1)
    " Establish held-left state before interpreting ambiguous 0x24.
    call test_feedinput("\e[M !!")
    call test_override('input_read', 1)
    call test_override('mouse_decode', 1)
    call assert_equal("\<LeftMouse>", getcharstr())

    call test_feedinput("\e[M$!!\e[M$\"\"")
    call test_override('input_read', 1)
    let origins = test_getvalue('input_origins')
    call test_override('mouse_decode', 1)
    let carrier = test_getvalue('mouse_carrier')
    call assert_equal([[0, 6, origins[0][0], origins[5][1], origins[0][2]],
          \ [6, 6, origins[6][0], origins[11][1], origins[6][2]]], carrier.packets)
    call assert_equal(12, carrier.consumed)
    call assert_equal(1, carrier.complete)
    call assert_equal(-1, carrier.incomplete)
    call assert_equal(0, carrier.malformed)
    call assert_equal(1, carrier.survivor)
    " The source span remains 12 bytes; the materialized view is six bytes.
    call assert_equal(6, carrier.coverage)
    call assert_equal(2, carrier.state)
    call assert_true(carrier.result_capacity >= 6)
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_equal(2, getmousepos().screenrow)
    call assert_equal(2, getmousepos().screencol)
  finally
    call test_override('mouse_carrier_hold', 0)
    call inputrestore()
    let &term = save_term
    let &ttymouse = save_ttymouse
    let &mousetime = save_mousetime
  endtry
endfunc

func Test_native_mouse_incomplete_coalescing()
  CheckFeature mouse_xterm
  let save_ttymouse = &ttymouse
  let save_term = &term
  call inputsave()
  try
    set term=xterm ttymouse=xterm2
    call test_override('mouse_carrier_hold', 1)
    call test_feedinput("\e[M$!!\e[M$\x80")
    call test_override('input_read', 1)
    let origins = test_getvalue('input_origins')
    call test_override('mouse_decode', 1)
    let carrier = test_getvalue('mouse_carrier')
    call assert_equal(-1, test_getvalue('mouse_decode_result'))
    call assert_equal([[0, 6, origins[0][0], origins[5][1], origins[0][2]]], carrier.packets)
    call assert_equal(6, carrier.consumed)
    call assert_equal(6, carrier.incomplete)
    call assert_equal(0, carrier.complete)
    call assert_equal(0, carrier.damaged)
    call assert_equal(-1, carrier.survivor)
    " Legacy coordinates from the completed first packet are still visible.
    call assert_equal(1, getmousepos().screenrow)
    call assert_equal(1, getmousepos().screencol)
    call test_feedinput('"')
    call test_override('input_read', 1)
    call test_override('mouse_decode', 1)
    let carrier = test_getvalue('mouse_carrier')
    call assert_equal(2, len(carrier.packets))
    call assert_equal([0, 6], carrier.packets[0][0 : 1])
    call assert_equal([6, 8], carrier.packets[1][0 : 1])
    call assert_equal(origins[0][0], carrier.packets[0][2])
    call assert_equal(origins[0][2], carrier.packets[0][4])
    call assert_equal(1, carrier.complete)
  finally
    call test_override('mouse_carrier_hold', 0)
    call inputrestore()
    let &term = save_term
    let &ttymouse = save_ttymouse
  endtry
endfunc

func Test_native_carrier_mutation_and_close()
  let carrier_count = test_getvalue('mouse_carriers')
  call inputsave()
  let depth = 1
  try
    call test_feedinput('packet')
    call test_override('input_read', 1)
    call test_override('mouse_carrier_hold', 1)
    call test_override('mouse_prepare', 0)
    let owner = test_getvalue('typebuf_owner')
    call assert_equal(1, test_getvalue('typebuf_owner_refs'))
    call feedkeys('x', 'ni')
    call assert_equal(1, test_getvalue('mouse_carrier').offset)
    call test_override('input_delete', 1)
    call assert_equal(0, test_getvalue('mouse_carrier').offset)
    for i in range(64)
      call inputsave()
      let depth += 1
    endfor
    call assert_equal(owner, test_getvalue('mouse_carrier').owner)
    for i in range(64)
      call inputrestore()
      let depth -= 1
    endfor
    call test_override('input_delete', 1)
    call assert_equal(1, test_getvalue('mouse_carrier').damaged)
    call assert_equal(-1, test_getvalue('mouse_carrier').owner)
    call test_override('mouse_prepare', 0)
    call inputrestore()
    let depth = 0
    call assert_equal(1, test_getvalue('mouse_carrier').dropped)
    call assert_equal(-1, test_getvalue('mouse_carrier').owner)
  finally
    call test_override('mouse_carrier_hold', 0)
    while depth > 0
      call inputrestore()
      let depth -= 1
    endwhile
    call assert_equal(carrier_count, test_getvalue('mouse_carriers'))
  endtry
endfunc

func Test_native_carrier_prepare_failure()
  CheckFeature quickfix
  call inputsave()
  let carrier_count = test_getvalue('mouse_carriers')
  try
    call test_override('mouse_carrier_hold', 1)
    for name in ['mouse_carrier', 'mouse_carrier_bytes',
          \ 'mouse_carrier_origins', 'mouse_carrier_packets']
      call test_feedinput('packet')
      call test_override('input_read', 1)
      let origins = test_getvalue('input_origins')
      call test_alloc_fail(GetAllocId(name), 0, 0)
      call assert_fails("call test_override('mouse_prepare', 0)", 'E342:')
      call assert_equal(0, test_getvalue('mouse_decode_result'))
      call assert_equal(origins, test_getvalue('input_origins'))
      call test_override('input_delete', 6)
    endfor
    call test_feedinput('packet')
    call test_override('input_read', 1)
    call feedkeys('x', 'mi')
    let origins = test_getvalue('input_origins')[1 :]
    call test_override('mouse_prepare_flush', 1)
    call test_override('mouse_prepare', 1)
    call assert_equal(0, test_getvalue('mouse_decode_result'))
    call assert_equal(origins, test_getvalue('input_origins'))
    call assert_equal({}, test_getvalue('mouse_carrier'))
    call test_override('mouse_prepare', 0)
    let owner = test_getvalue('typebuf_owner')
    call test_alloc_fail(GetAllocId('typebuf_origins'), 0, 0)
    call assert_fails("call feedkeys(repeat('x', 5000), 'ni')", 'E342:')
    call assert_equal(origins, test_getvalue('input_origins'))
    call assert_equal(owner, test_getvalue('mouse_carrier').owner)
    call assert_equal(0, test_getvalue('mouse_carrier').damaged)
    call assert_equal(0, test_getvalue('mouse_carrier').dropped)
  finally
    call test_override('mouse_prepare_flush', 0)
    call test_override('mouse_carrier_hold', 0)
    call inputrestore()
    call assert_equal(carrier_count, test_getvalue('mouse_carriers'))
  endtry
endfunc

func Test_native_mouse_malformed_and_ignored()
  CheckFeature mouse_netterm
  CheckFeature mouse_xterm
  let save_ttymouse = &ttymouse
  let save_term = &term
  let save_mousetime = &mousetime
  call inputsave()
  try
    set term=xterm ttymouse=netterm
    call test_override('mouse_carrier_hold', 1)
    call test_feedinput("\e}6:45\r")
    call test_override('input_read', 1)
    call test_override('mouse_decode', 1)
    let carrier = test_getvalue('mouse_carrier')
    call assert_equal(1, carrier.malformed)
    call assert_equal(0, carrier.complete)
    call assert_equal([], carrier.packets)
    call test_override('input_delete', 7)
    call assert_equal(1, test_getvalue('mouse_carrier').dropped)

    set ttymouse=xterm2 mousetime=0
    call test_feedinput("\e[M !!\e[M#!!")
    call test_override('input_read', 1)
    call test_override('mouse_decode', 1)
    call assert_equal("\<LeftMouse>", getcharstr())
    call test_override('mouse_decode', 1)
    call assert_equal("\<LeftRelease>", getcharstr())
    call test_override('mouse_reset', 1)
    call test_feedinput("\e[M$!!")
    call test_override('input_read', 1)
    call test_override('mouse_decode', 1)
    call assert_equal("\<S-ScrollWheelDown>", getcharstr())

    " Clear inherited click modifiers using real unmodified press/release.
    call test_feedinput("\e[M !!\e[M#!!")
    call test_override('input_read', 1)
    call test_override('mouse_decode', 1)
    call assert_equal("\<LeftMouse>", getcharstr())
    call test_override('mouse_decode', 1)
    call assert_equal("\<LeftRelease>", getcharstr())

    " A synthetic explicit orphan release is ignored, with unknown ancestry.
    set ttymouse=sgr
    call feedkeys("\e[<0;1;1m", 'nt')
    call test_override('mouse_decode', 1)
    let carrier = test_getvalue('mouse_carrier')
    call assert_equal(1, carrier.complete)
    call assert_equal(1, carrier.dropped)
    call assert_equal(0, carrier.malformed)
    call assert_equal([0, 0], carrier.packets[0][2 : 3])
    call assert_true(carrier.packets[0][4] > 0)
    call assert_equal('', test_getvalue('input_bytes'))
  finally
    call test_override('mouse_carrier_hold', 0)
    call inputrestore()
    let &term = save_term
    let &ttymouse = save_ttymouse
    let &mousetime = save_mousetime
  endtry
endfunc

func Test_native_ancestry_input_undo()
  CheckFeature gui
  call inputsave()
  try
    call test_feedinput('undo')
    call test_override('input_read', 1)
    let origins = test_getvalue('input_origins')
    call test_override('input_undo', 4)
    call test_override('input_delete', 4)
    call test_override('input_read', 1)
    call assert_equal(origins, test_getvalue('input_origins'))
  finally
    call inputrestore()
  endtry
endfunc

func Test_native_mouse_prepare_term_change()
  CheckFeature mouse_xterm
  let save_ttymouse = &ttymouse
  let save_term = &term
  call inputsave()
  try
    set term=xterm ttymouse=xterm2
    call test_feedinput("\e[M$!!")
    call test_override('input_read', 1)
    let bytes = test_getvalue('input_bytes')
    let origins = test_getvalue('input_origins')
    call test_override('mouse_carrier_hold', 1)
    call test_override('mouse_prepare_term', 1)
    call test_override('mouse_decode', 1)
    call assert_equal('', &ttymouse)
    call assert_true(test_getvalue('mouse_decode_result') <= 0)
    call assert_equal(bytes, test_getvalue('input_bytes'))
    call assert_equal(origins, test_getvalue('input_origins'))
    call assert_equal([], test_getvalue('mouse_carrier').packets)
    call assert_equal(-1, test_getvalue('mouse_carrier').survivor)
  finally
    call test_override('mouse_prepare_term', 0)
    call test_override('mouse_carrier_hold', 0)
    call inputrestore()
    let &term = save_term
    let &ttymouse = save_ttymouse
  endtry
endfunc

func s:NativeCacheStart()
  let saved = {'term': &term, 'ttymouse': &ttymouse, 'mousetime': &mousetime,
        \ 'carriers': test_getvalue('mouse_carriers'),
        \ 'owners': test_getvalue('typebuf_owners')}
  call inputsave()
  set term=xterm ttymouse=xterm2 mousetime=0
  call test_override('mouse_term8', 1)
  call test_override('input_native', 1)
  call test_override('mouse_carrier_hold', 1)
  " Already-normalized five-byte xterm input, also on GUI-enabled builds.
  call test_feedinput("\x9bM !!")
  call test_override('mouse_decode', 1)
  call assert_equal("\<LeftMouse>", getcharstr())
  return saved
endfunc

func s:NativeCacheEnd(saved)
  call test_override('mouse_cache_only', 0)
  call test_override('mouse_publish_force', 0)
  call test_override('mouse_publish_flush', 0)
  call test_override('mouse_publish_callback', 0)
  call test_override('input_native', 0)
  call test_override('mouse_carrier_hold', 0)
  call inputrestore()
  let &term = a:saved.term
  let &ttymouse = a:saved.ttymouse
  let &mousetime = a:saved.mousetime
  call test_override('mouse_term8', 0)
  call assert_equal(a:saved.carriers, test_getvalue('mouse_carriers'))
  call assert_equal(a:saved.owners, test_getvalue('typebuf_owners'))
endfunc

func Test_native_cache_recovery_rebases()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  try
    call test_override('input_native', 2)
    call test_feedinput("\x9bM$!!\x9bM\"\"\"")
    call feedkeys('x', 'mi')
    let origins = test_getvalue('input_origins')
    let flags = test_getvalue('input_flags')
    let change = test_getvalue('input_change')
    let decodes = test_getvalue('mouse_decodes')
    let publications = test_getvalue('mouse_publications')
    call test_override('mouse_publish_flush', 1)
    call test_override('mouse_decode', 2)
    let carrier = test_getvalue('mouse_carrier')
    call assert_equal(2, carrier.state)
    call assert_equal(5, carrier.consumed)
    call assert_equal(6, carrier.result_len)
    call assert_equal("\<S-LeftMouse>", carrier.result)
    call assert_equal(0, carrier.offset)
    call assert_equal(1, carrier.clicks)
    call assert_equal(1, carrier.is_click)
    call assert_equal("\<S-LeftMouse>\x9bM\"\"\"", test_getvalue('input_bytes'))
    call assert_equal(origins[6 :], test_getvalue('input_origins')[6 :])
    call assert_equal([0] + flags[1 :], test_getvalue('input_flags'))
    call assert_equal(0, test_getvalue('input_maplen'))
    call assert_equal(change + 2, test_getvalue('input_change'))
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
    call assert_equal(publications + 1, test_getvalue('mouse_publications'))
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
    call assert_equal("\<RightMouse>", getcharstr())
  finally
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_failed_preparation()
  CheckFeature mouse_xterm
  CheckFeature quickfix
  let saved = s:NativeCacheStart()
  try
    for name in ['mouse_publish_bytes', 'mouse_publish_flags', 'mouse_publish_origins']
      call test_feedinput("\x9bM$!!")
      let raw = test_getvalue('input_bytes')
      let origins = test_getvalue('input_origins')
      let decodes = test_getvalue('mouse_decodes')
      let publications = test_getvalue('mouse_publications')
      call test_override('mouse_cache_only', 1)
      call test_override('mouse_decode', 1)
      call assert_equal(1, test_getvalue('mouse_carrier').state)
      call test_override('mouse_publish_force', 1)
      call test_alloc_fail(GetAllocId(name), 0, 0)
      call assert_fails("call test_override('mouse_publish', 1)", 'E342:')
      let carrier = test_getvalue('mouse_carrier')
      call assert_equal(1, carrier.state)
      call assert_equal(1, carrier.result_valid)
      call assert_equal("\<S-LeftMouse>", carrier.result)
      call assert_equal(1, carrier.clicks)
      call assert_equal(raw, test_getvalue('input_bytes'))
      call assert_equal(origins, test_getvalue('input_origins'))
      call assert_equal(repeat([1], 5), test_getvalue('input_spent'))
      call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
      call assert_equal(publications, test_getvalue('mouse_publications'))
      call assert_equal(1, test_getvalue('typebuf_owner_refs'))
      call assert_equal(2, carrier.refs)
      call test_override('mouse_cache_only', 0)
      call test_override('mouse_publish', 1)
      call assert_equal("\<S-LeftMouse>", test_getvalue('input_bytes'))
      call assert_equal("\<S-LeftMouse>", getcharstr())
      call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
      call assert_equal(publications + 1, test_getvalue('mouse_publications'))
      call test_override('mouse_publish', 1)
      call assert_equal(publications + 1, test_getvalue('mouse_publications'))
      call assert_equal(2, test_getvalue('mouse_carrier').state)
    endfor
  finally
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_reader_normalization()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  try
    call test_feedinput("\x9bM$!!\x9bM\"\"\"")
    let decodes = test_getvalue('mouse_decodes')
    let publications = test_getvalue('mouse_publications')
    call test_override('mouse_cache_only', 1)
    call test_override('mouse_decode', 1)
    call assert_equal(1, test_getvalue('mouse_carrier').state)
    call assert_equal(0x80, getchar(1))
    call assert_equal(2, test_getvalue('mouse_carrier').state)
    call assert_equal("\<S-LeftMouse>\x9bM\"\"\"", test_getvalue('input_bytes'))
    call assert_equal(publications + 1, test_getvalue('mouse_publications'))
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
    call assert_equal(1, getmousepos().screenrow)
    call assert_equal("\<RightMouse>", getcharstr())
    call assert_equal(decodes + 2, test_getvalue('mouse_decodes'))
  finally
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_reentrant_getchar()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  func NativePublishCallback()
    let g:cache_before = test_getvalue('mouse_carrier').state
    let g:cache_key = getcharstr()
    let g:cache_after = test_getvalue('mouse_carrier')
  endfunc
  try
    call test_feedinput("\x9bM$!!\x9bM\"\"\"")
    let decodes = test_getvalue('mouse_decodes')
    let publications = test_getvalue('mouse_publications')
    call test_override('mouse_publish_force', 1)
    call test_override('mouse_publish_callback', 1)
    call test_override('mouse_decode', 1)
    call assert_equal(1, g:cache_before)
    call assert_equal("\<S-LeftMouse>", g:cache_key)
    call assert_equal(2, g:cache_after.state)
    call assert_equal(-1, g:cache_after.owner)
    call assert_equal(1, g:cache_after.clicks)
    call assert_equal("\x9bM\"\"\"", test_getvalue('input_bytes'))
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
    call assert_equal(publications + 1, test_getvalue('mouse_publications'))
    call assert_equal("\<RightMouse>", getcharstr())
  finally
    delfunc NativePublishCallback
    unlet! g:cache_before g:cache_key g:cache_after
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_mapping_and_normal()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  let g:cache_exec = 0
  nnoremap <S-LeftMouse> <Cmd>let g:cache_exec += 1<CR>
  func NativePublishCallback()
    call feedkeys('', 'x')
  endfunc
  try
    call test_feedinput("\x9bM$!!")
    let decodes = test_getvalue('mouse_decodes')
    let publications = test_getvalue('mouse_publications')
    call test_override('mouse_publish_force', 1)
    call test_override('mouse_publish_callback', 1)
    call test_override('mouse_decode', 1)
    call assert_equal(1, g:cache_exec)
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
    call assert_equal(publications + 1, test_getvalue('mouse_publications'))
    call assert_equal('', test_getvalue('input_bytes'))

    call test_feedinput("\x9bM$!!")
    call test_override('mouse_cache_only', 1)
    call test_override('mouse_decode', 1)
    let owner = test_getvalue('mouse_carrier').owner
    normal! l
    call assert_equal(owner, test_getvalue('mouse_carrier').owner)
    call assert_equal(1, test_getvalue('mouse_carrier').state)
    call feedkeys('', 'x')
    call assert_equal(2, g:cache_exec)
    call assert_equal(publications + 2, test_getvalue('mouse_publications'))
    call assert_equal(decodes + 2, test_getvalue('mouse_decodes'))
  finally
    nunmap <S-LeftMouse>
    delfunc NativePublishCallback
    unlet! g:cache_exec
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_invalidation()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  try
    call test_override('mouse_cache_only', 1)
    call test_feedinput("\x9bM$!!\x9bM\"\"\"")
    call test_override('mouse_decode', 1)
    let decodes = test_getvalue('mouse_decodes')
    call test_override('input_delete_at', 3)
    call assert_equal(3, test_getvalue('mouse_carrier').state)
    call assert_equal(1, test_getvalue('mouse_carrier').disposition)
    call assert_equal([1, 1, 1, 1, 0, 0, 0, 0, 0], test_getvalue('input_spent'))
    call test_override('mouse_publish', 1)
    call assert_equal(0x9b, getchar())
    call assert_equal('M', getcharstr())
    call assert_equal('$', getcharstr())
    call assert_equal('!', getcharstr())
    call assert_equal(decodes, test_getvalue('mouse_decodes'))
    call assert_equal("\<RightMouse>", getcharstr())

    call test_feedinput("\x9bM$!!\x9bM\"\"\"")
    call test_override('mouse_decode', 1)
    call test_override('input_delete', 5)
    call assert_equal(3, test_getvalue('mouse_carrier').state)
    call assert_equal(1, test_getvalue('mouse_carrier').dropped)
    call assert_equal(repeat([0], 5), test_getvalue('input_spent'))
    call assert_equal("\<RightMouse>", getcharstr())

    " A literal UTF-8 lead byte must not absorb the successor's CSI/key.
    call test_feedinput("\x9bM$!\xc3\x9bM\"\"\"")
    call test_override('mouse_decode', 1)
    let decodes = test_getvalue('mouse_decodes')
    call test_override('input_delete', 4)
    call assert_equal(0xc3, getchar())
    call assert_equal("\x9bM\"\"\"", test_getvalue('input_bytes'))
    call assert_equal(decodes, test_getvalue('mouse_decodes'))
    call assert_equal("\<RightMouse>", getcharstr())

    call test_feedinput('raw producer')
    call test_override('mouse_prepare', 0)
    call test_override('input_delete', 12)
    call assert_equal(3, test_getvalue('mouse_carrier').state)
    call assert_equal(0, test_getvalue('mouse_carrier').disposition)
  finally
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_saved_owner()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  let g:cache_depth = 0
  func NativePublishCallback()
    for i in range(64)
      call inputsave()
      let g:cache_depth += 1
    endfor
    call feedkeys('F', 'nt')
    let g:cache_current = test_getvalue('typebuf_owner')
    call test_setmouse(10, 10)
    call test_override('mouse_publish', 1)
    let g:cache_saved = test_getvalue('mouse_carrier')
    call assert_equal('F', test_getvalue('input_bytes'))
    call assert_equal(g:cache_current, test_getvalue('typebuf_owner'))
    call assert_equal(10, getmousepos().screenrow)
  endfunc
  try
    call test_feedinput("\x9bM$!!\x9bM\"\"\"")
    let owner = test_getvalue('typebuf_owner')
    let decodes = test_getvalue('mouse_decodes')
    let publications = test_getvalue('mouse_publications')
    call test_override('mouse_publish_force', 1)
    call test_override('mouse_publish_callback', 1)
    call test_override('mouse_decode', 1)
    call assert_equal(2, g:cache_saved.state)
    call assert_equal(owner, g:cache_saved.owner)
    call assert_equal('F', test_getvalue('input_bytes'))
    while g:cache_depth > 0
      call inputrestore()
      let g:cache_depth -= 1
    endwhile
    call assert_equal(owner, test_getvalue('typebuf_owner'))
    call assert_equal("\<S-LeftMouse>\x9bM\"\"\"", test_getvalue('input_bytes'))
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_equal(1, getmousepos().screenrow)
    call assert_equal(publications + 1, test_getvalue('mouse_publications'))
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
    call assert_equal("\<RightMouse>", getcharstr())
  finally
    while g:cache_depth > 0
      call inputrestore()
      let g:cache_depth -= 1
    endwhile
    delfunc NativePublishCallback
    unlet! g:cache_depth g:cache_current g:cache_saved
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_coalesced_ambiguous()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  try
    call test_override('mouse_cache_only', 1)
    call test_feedinput("\x9bM$!!\x9bM$\"\"")
    let origins = test_getvalue('input_origins')
    let decodes = test_getvalue('mouse_decodes')
    call test_override('mouse_decode', 1)
    let carrier = test_getvalue('mouse_carrier')
    call assert_equal(1, carrier.state)
    call assert_equal(10, carrier.consumed)
    call assert_equal(1, carrier.survivor)
    call assert_equal("\<S-LeftMouse>", carrier.result)
    call assert_equal(1, carrier.clicks)
    call test_override('mouse_publish', 1)
    let projected = test_getvalue('input_origins')
    for origin in projected
      call assert_equal([origins[5][0], origins[9][1]], origin[0 : 1])
    endfor
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_equal(2, getmousepos().screenrow)
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))

    call test_override('mouse_reset', 1)
    call test_feedinput("\x9bM$!!\x9bM$\"\"")
    call test_override('mouse_decode', 1)
    call assert_equal("\<S-ScrollWheelDown>", test_getvalue('mouse_carrier').result)
    call assert_equal(0, test_getvalue('mouse_carrier').is_click)
    call assert_equal("\<S-ScrollWheelDown>", getcharstr())
  finally
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_owner_close()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  let nested = 0
  try
    call inputsave()
    let nested = 1
    call test_feedinput("\x9bM$!!")
    call test_override('mouse_cache_only', 1)
    call test_override('mouse_decode', 1)
    call test_override('typebuf_owner_ref', 1)
    call inputrestore()
    let nested = 0
    let carrier = test_getvalue('mouse_carrier')
    call assert_equal(3, carrier.state)
    call assert_equal(1, carrier.disposition)
    call assert_equal(1, carrier.result_valid)
    call assert_equal(-1, carrier.owner)
    call assert_equal(1, carrier.refs)
    call assert_equal(1, test_getvalue('typebuf_held_closed'))
    call test_override('mouse_publish', 1)
    call assert_equal('', test_getvalue('input_bytes'))
    call test_override('typebuf_owner_ref', 0)
  finally
    if nested
      call inputrestore()
    endif
    call test_override('typebuf_owner_ref', 0)
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_capacity_reprepare()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  let g:cache_grows = 0
  let g:cache_always = 0
  func NativePublishCallback()
    let g:cache_grows += 1
    call feedkeys(repeat('S', 6000), 'nt')
    if g:cache_always
      call test_override('mouse_publish_callback', 1)
    endif
  endfunc
  try
    call test_feedinput("\x9bM$!!")
    let decodes = test_getvalue('mouse_decodes')
    let publications = test_getvalue('mouse_publications')
    call test_override('mouse_publish_force', 1)
    call test_override('mouse_publish_callback', 1)
    call test_override('mouse_decode', 1)
    call assert_equal(1, g:cache_grows)
    call assert_equal(printf('%s%s', "\<S-LeftMouse>", repeat('S', 6000)),
          \ test_getvalue('input_bytes'))
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call test_override('input_delete', 6000)
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
    call assert_equal(publications + 1, test_getvalue('mouse_publications'))

    let g:cache_always = 1
    call test_feedinput("\x9bM$!!")
    call test_override('mouse_publish_callback', 1)
    call test_override('mouse_decode', 1)
    call assert_equal(3, g:cache_grows)
    call assert_equal(-4, test_getvalue('mouse_decode_result'))
    call assert_equal(1, test_getvalue('mouse_carrier').state)
    call assert_equal(publications + 1, test_getvalue('mouse_publications'))
    let g:cache_always = 0
    call test_override('mouse_publish_callback', 0)
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_equal(repeat('S', 12000), test_getvalue('input_bytes'))
    call assert_equal(decodes + 2, test_getvalue('mouse_decodes'))
    call assert_equal(publications + 2, test_getvalue('mouse_publications'))
  finally
    delfunc NativePublishCallback
    unlet! g:cache_grows g:cache_always
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_read_failure_terminates()
  CheckFeature mouse_xterm
  CheckFeature quickfix
  let saved = s:NativeCacheStart()
  try
    call test_feedinput("\x9bM$!!")
    let raw = test_getvalue('input_bytes')
    let decodes = test_getvalue('mouse_decodes')
    call test_override('mouse_cache_only', 1)
    call test_override('mouse_decode', 1)
    call test_override('mouse_publish_force', 1)
    call test_alloc_fail(GetAllocId('mouse_publish_bytes'), 0, 0)
    call assert_fails('call getchar(1)', 'E342:')
    call assert_equal(raw, test_getvalue('input_bytes'))
    call assert_equal(1, test_getvalue('mouse_carrier').state)
    call test_alloc_fail(GetAllocId('mouse_publish_bytes'), 0, 0)
    call assert_fails('let g:cache_failed_key = getcharstr()', 'E342:')
    " Explicit read cancellation, rather than raw bytes or an incomplete key.
    call assert_equal("\x80\xfd\x66", g:cache_failed_key)
    call assert_equal(raw, test_getvalue('input_bytes'))
    call assert_equal(1, test_getvalue('mouse_carrier').state)
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
  finally
    unlet! g:cache_failed_key
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_click_accounting()
  CheckFeature mouse_xterm
  CheckFeature quickfix
  let saved = s:NativeCacheStart()
  try
    set mousetime=60000
    call test_feedinput("\x9bM$!!")
    let decodes = test_getvalue('mouse_decodes')
    call test_override('mouse_cache_only', 1)
    call test_override('mouse_decode', 1)
    call test_override('mouse_publish_force', 1)
    call test_alloc_fail(GetAllocId('mouse_publish_bytes'), 0, 0)
    call assert_fails("call test_override('mouse_publish', 1)", 'E342:')
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_equal(1, test_getvalue('mouse_carrier').clicks)
    call test_feedinput("\x9bM$!!")
    call test_override('mouse_decode', 1)
    call assert_equal(2, test_getvalue('mouse_carrier').clicks)
    call assert_equal("\<2-S-LeftMouse>", getcharstr())
    call assert_equal(decodes + 2, test_getvalue('mouse_decodes'))
  finally
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_native_cache_preparation_invalidation()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  let g:cache_cut = 0
  let g:cache_nested = 0
  func NativePublishCallback()
    if g:cache_cut == 0
      call test_override('input_delete', 5)
    elseif g:cache_cut == 1
      call test_override('input_delete_at', 3)
    else
      call inputrestore()
      let g:cache_nested = 0
    endif
  endfunc
  try
    call test_override('mouse_publish_force', 1)
    for cut in [0, 1]
      let g:cache_cut = cut
      call test_feedinput("\x9bM$!!\x9bM\"\"\"")
      let decodes = test_getvalue('mouse_decodes')
      let publications = test_getvalue('mouse_publications')
      call test_override('mouse_publish_callback', 1)
      call test_override('mouse_decode', 1)
      call assert_equal(3, test_getvalue('mouse_carrier').state)
      call assert_equal(1, test_getvalue('mouse_carrier').disposition)
      call assert_equal(decodes + 1, test_getvalue('mouse_decodes'))
      call assert_equal(publications, test_getvalue('mouse_publications'))
      if cut == 1
        call assert_equal("\x9bM$!\x9bM\"\"\"", test_getvalue('input_bytes'))
        call test_override('input_delete', 4)
      endif
      call assert_equal("\x9bM\"\"\"", test_getvalue('input_bytes'))
      call assert_equal("\<RightMouse>", getcharstr())
    endfor

    call feedkeys('F', 'nt')
    call inputsave()
    let g:cache_nested = 1
    let g:cache_cut = 2
    call test_feedinput("\x9bM$!!")
    let publications = test_getvalue('mouse_publications')
    call test_override('mouse_publish_callback', 1)
    call test_override('mouse_decode', 1)
    call assert_equal(3, test_getvalue('mouse_carrier').state)
    call assert_equal(-1, test_getvalue('mouse_carrier').owner)
    call assert_equal(1, test_getvalue('mouse_carrier').result_valid)
    call assert_equal(publications, test_getvalue('mouse_publications'))
    call assert_equal('F', test_getvalue('input_bytes'))
  finally
    if g:cache_nested
      call inputrestore()
    endif
    delfunc NativePublishCallback
    unlet! g:cache_cut g:cache_nested
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func s:EpisodeSetup()
  let saved = {'mouse': &mouse, 'mousemodel': &mousemodel,
        \ 'mousetime': &mousetime, 'clipboard': &clipboard}
  call inputsave()
  new
  call setline(1, 'abcdef')
  set mouse=a mousemodel=extend mousetime=0 clipboard=
  let saved.row = win_screenpos(win_getid())[0]
  call test_setmouse(saved.row, 1)
  execute "normal! \<LeftMouse>"
  call assert_true(test_getvalue('mouse_accepted_episode') > 0)
  return saved
endfunc

func s:EpisodeEnd(saved)
  call test_override('mouse_capture', 1)
  bwipe!
  call inputrestore()
  let &mouse = a:saved.mouse
  let &mousemodel = a:saved.mousemodel
  let &mousetime = a:saved.mousetime
  let &clipboard = a:saved.clipboard
endfunc

func Test_mouse_episode_mapping_rhs()
  let saved = s:EpisodeSetup()
  let g:episode_row = saved.row
  func EpisodeRhs()
    call test_setmouse(g:episode_row, 1)
    call feedkeys("\<LeftMouse>", 'nt')
    call assert_equal("\<LeftMouse>", getcharstr())
    call test_override('mouse_dispatch', 1)
    let g:episode_fresh = test_getvalue('mouse_accepted_episode')
    call test_setmouse(g:episode_row, 4)
    return "\<RightDrag>"
  endfunc
  nnoremap <expr> x EpisodeRhs()
  try
    let old = test_getvalue('mouse_accepted_episode')
    call feedkeys('x', 'tx')
    call assert_notequal(old, g:episode_fresh)
    call assert_equal(g:episode_fresh, test_getvalue('mouse_accepted_episode'))
    call assert_equal(1, col('.'))
    call assert_equal('n', mode())
    call test_setmouse(saved.row, 4)
    call feedkeys("\<RightDrag>", 'ntx')
    call assert_equal(4, col('.'))
  finally
    nunmap x
    delfunc EpisodeRhs
    unlet! g:episode_row g:episode_fresh
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_mapped_press_followup()
  let saved = s:EpisodeSetup()
  func EpisodeMappedMouse(row, col, key)
    call test_setmouse(a:row, a:col)
    return a:key
  endfunc
  try
    execute $'nnoremap <expr> <F2> EpisodeMappedMouse({saved.row}, 1, "\<LeftMouse>")'
    execute $'nnoremap <expr> <F3> EpisodeMappedMouse({saved.row}, 5, "\<LeftDrag>")'
    nmap <F4> <F2>
    for flags in ['xt', 'x']
      for press in ["\<F2>", "\<F4>"]
        call feedkeys(printf('%s%s', press, "\<F3>"), flags)
        call assert_equal(5, col('.'), string([flags, press]))
        call assert_equal('v', mode(), string([flags, press]))
        execute "normal! \<Esc>"
      endfor
    endfor
  finally
    silent! nunmap <F2>
    silent! nunmap <F3>
    silent! nunmap <F4>
    delfunc EpisodeMappedMouse
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_unget_stuffed()
  let saved = s:EpisodeSetup()
  try
    call feedkeys("\<LeftMouse>", 'nt')
    call assert_equal("\<LeftMouse>", getcharstr())
    call test_override('mouse_dispatch', 1)
    let original = test_getvalue('mouse_input_episode')
    call test_override('mouse_unget', 1)
    call test_setmouse(saved.row, 1)
    execute "normal! \<LeftMouse>"
    let fresh = test_getvalue('mouse_accepted_episode')
    call assert_notequal(original, fresh)
    call assert_equal("\<LeftMouse>", getcharstr())
    call assert_equal(original, test_getvalue('mouse_input_episode'))
    call assert_equal(2, test_getvalue('mouse_input_episode_state'))
    call test_override('mouse_stuff_drag', 1)
    call assert_equal("\<RightDrag>", getcharstr())
    call assert_equal(original, test_getvalue('mouse_input_episode'))
    call test_setmouse(saved.row, 5)
    call test_override('mouse_dispatch', 1)
    call assert_equal(1, col('.'))
    call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    call feedkeys("\<RightDrag>", 'nt')
    call assert_equal("\<RightDrag>", getcharstr())
    call assert_equal(fresh, test_getvalue('mouse_input_episode'))
    call test_override('mouse_dispatch', 1)
    call assert_equal(5, col('.'))
  finally
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_register_replay()
  let saved = s:EpisodeSetup()
  let reg = getreginfo('r')
  try
    call setreg('r', '')
    normal! qr
    call test_setmouse(saved.row, 1)
    call feedkeys("\<LeftMouse>q", 'ntx')
    let recorded = test_getvalue('mouse_accepted_episode')
    call assert_equal("\<LeftMouse>", getreg('r'))
    call test_setmouse(saved.row, 1)
    execute "normal! \<LeftMouse>"
    let fresh = test_getvalue('mouse_accepted_episode')
    call assert_notequal(recorded, fresh)
    call test_setmouse(saved.row, 5)
    normal! @r
    call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    call assert_equal(1, col('.'))
    call feedkeys("\<RightDrag>", 'ntx')
    call assert_equal(5, col('.'))
  finally
    call setreg('r', reg)
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_orphan_unknown()
  let saved = s:EpisodeSetup()
  try
    let fresh = test_getvalue('mouse_accepted_episode')
    for kind in [1, 0]
      call test_override('mouse_capture', kind)
      call feedkeys("\<RightDrag>", 'nt')
      call assert_equal("\<RightDrag>", getcharstr())
      call assert_equal(kind, test_getvalue('mouse_input_provenance'))
      call assert_equal(0, test_getvalue('mouse_input_episode'))
      call assert_equal(-1, test_getvalue('mouse_input_episode_state'))
      call test_setmouse(saved.row, 5)
      call test_override('mouse_dispatch', 1)
      call assert_equal(1, col('.'))
      call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    endfor
  finally
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_native_discarded_predecessor()
  CheckFeature mouse_xterm
  let saved = s:EpisodeSetup()
  let ttymouse = &ttymouse
  try
    set ttymouse=xterm2
    call test_override('mouse_term8', 1)
    call test_override('input_native', 1)
    call test_feedinput("\x9bM !!")
    call test_override('mouse_decode', 1)
    call assert_equal("\<LeftMouse>", getcharstr())
    call test_override('mouse_dispatch', 1)
    call test_feedinput("\x9bM !!\x9bM@!!")
    call test_setmouse(saved.row, 1)
    execute "normal! \<LeftMouse>"
    let fresh = test_getvalue('mouse_accepted_episode')
    call test_override('input_delete', 5)
    call assert_equal("\<LeftDrag>", getcharstr())
    call assert_equal(1, test_getvalue('mouse_input_provenance'))
    call test_setmouse(saved.row, 5)
    call test_override('mouse_dispatch', 1)
    call assert_equal(1, col('.'))
    call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
  finally
    call test_override('input_native', 0)
    let &ttymouse = ttymouse
    call test_override('mouse_term8', 0)
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_native_kind_coalescing()
  CheckFeature mouse_xterm
  let saved = s:NativeCacheStart()
  try
    call test_feedinput("\x9bM$!!\x9bM$\"\"")
    call test_override('mouse_decode', 1)
    call assert_equal("\<S-LeftMouse>", getcharstr())
    call assert_true(test_getvalue('mouse_input_episode') > 0)
    call assert_equal(0, test_getvalue('mouse_input_episode_state'))
    call test_override('mouse_reset', 1)
    let episodes = test_getvalue('mouse_episodes')
    call test_feedinput("\x9bM$!!")
    call test_override('mouse_decode', 1)
    call assert_equal("\<S-ScrollWheelDown>", getcharstr())
    call assert_equal(0, test_getvalue('mouse_input_episode'))
    call assert_equal(1, test_getvalue('mouse_input_provenance'))
    call assert_true(test_getvalue('mouse_episodes') <= episodes)
  finally
    call s:NativeCacheEnd(saved)
  endtry
endfunc

func Test_mouse_episode_saved_owner()
  let saved = s:EpisodeSetup()
  let depth = 0
  try
    let original = test_getvalue('mouse_accepted_episode')
    call feedkeys("\<RightDrag>", 'nt')
    for i in range(64)
      call inputsave()
      let depth += 1
    endfor
    call test_setmouse(saved.row, 1)
    execute "normal! \<LeftMouse>"
    let fresh = test_getvalue('mouse_accepted_episode')
    while depth > 0
      call inputrestore()
      let depth -= 1
    endwhile
    call assert_equal("\<RightDrag>", getcharstr())
    call assert_equal(original, test_getvalue('mouse_input_episode'))
    call test_setmouse(saved.row, 4)
    call test_override('mouse_dispatch', 1)
    call assert_equal(1, col('.'))
    call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    call feedkeys("\<RightDrag>", 'ntx')
    call assert_equal(4, col('.'))
  finally
    while depth > 0
      call inputrestore()
      let depth -= 1
    endwhile
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_register_append()
  let saved = s:EpisodeSetup()
  let reg = getreginfo('r')
  try
    call setreg('r', '')
    normal! qr
    call test_setmouse(saved.row, 1)
    call feedkeys("\<LeftMouse>q", 'ntx')
    normal! qR
    call feedkeys("\<LeftMouse>q", 'ntx')
    call assert_equal("\<LeftMouse>\<LeftMouse>", getreg('r'))
    execute "normal! \<LeftMouse>"
    let fresh = test_getvalue('mouse_accepted_episode')
    call test_setmouse(saved.row, 5)
    normal! @r
    call assert_equal(1, col('.'))
    call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    call feedkeys("\<RightDrag>", 'ntx')
    call assert_equal(5, col('.'))
  finally
    call setreg('r', reg)
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_bounded_history()
  let saved = s:EpisodeSetup()
  try
    let episodes = test_getvalue('mouse_episodes')
    let links = test_getvalue('mouse_links')
    let events = test_getvalue('mouse_events')
    for round in range(4)
      call test_feedinput(repeat('a', 2000))
      for i in range(2000)
        call assert_equal('a', getcharstr())
      endfor
      call test_override('input_read', 1)
      call assert_true(test_getvalue('mouse_links') <= links + 2)
      call assert_true(test_getvalue('mouse_episodes') <= episodes)
      call assert_true(test_getvalue('mouse_events') <= events)
    endfor
  finally
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_prepare_failure()
  CheckFeature quickfix
  let saved = s:EpisodeSetup()
  try
    for name in ['mouse_event_plan', 'mouse_event', 'mouse_episode']
      call test_setmouse(saved.row, 1)
      execute "normal! \<LeftMouse>"
      let fresh = test_getvalue('mouse_accepted_episode')
      call feedkeys("\<RightDrag>", 'nt')
      let queued = test_getvalue('input_bytes')
      call test_alloc_fail(GetAllocId(name), 0, 0)
      call assert_fails("call feedkeys(\"\\<LeftMouse>\", 'nt')", 'E342:')
      call assert_equal(queued, test_getvalue('input_bytes'))
      call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
      call assert_equal("\<RightDrag>", getcharstr())
      call assert_equal(fresh, test_getvalue('mouse_input_episode'))
      call test_setmouse(saved.row, 3)
      call test_override('mouse_dispatch', 1)
      call assert_equal(3, col('.'))
      execute "normal! \<Esc>"
    endfor
  finally
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_literal_consumption()
  let saved = s:EpisodeSetup()
  try
    call test_override('input_native', 2)
    for sequence in ["\<Esc>[88;5u", "\<Esc>[27;5;88~"]
      for round in range(6)
        call setline(1, '')
        call test_feedinput(printf("a\<C-V>%s\<Esc>", sequence))
        call feedkeys('', 'x')
        call assert_equal("\<C-X>", getline(1))
        " Redo and old-redo retain the two most recent insertion receipts.
        if round == 1
          let links = test_getvalue('mouse_links')
        elseif round > 1
          call assert_true(test_getvalue('mouse_links') <= links)
        endif
      endfor
    endfor
  finally
    call test_override('input_native', 0)
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_register_multiline_append()
  let saved = s:EpisodeSetup()
  let reg = getreginfo('r')
  try
    call setreg('r', ['', ''], 'c')
    normal! qR
    call feedkeys("\<LeftMouse>q", 'ntx')
    call assert_equal(['', "\<LeftMouse>"], getreg('r', 1, 1))
    execute "normal! \<LeftMouse>"
    let fresh = test_getvalue('mouse_accepted_episode')
    call test_setmouse(saved.row, 5)
    normal! @r
    call assert_equal(1, col('.'))
    call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    call feedkeys("\<RightDrag>", 'ntx')
    call assert_equal(5, col('.'))
  finally
    call setreg('r', reg)
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_recording_failure()
  CheckFeature quickfix
  let saved = s:EpisodeSetup()
  let reg = getreginfo('r')
  try
    call setreg('r', 'preserved')
    normal! qr
    call feedkeys("\<LeftMouse>", 'ntx')
    call test_alloc_fail(GetAllocId('mouse_string'), 0, 0)
    call assert_fails("call feedkeys('q', 'ntx')", 'E342:')
    call assert_equal('', reg_recording())
    call assert_equal('preserved', getreg('r'))
  finally
    if reg_recording() != ''
      normal! q
    endif
    call setreg('r', reg)
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_native_canceled_press()
  CheckFeature mouse_xterm
  let saved = s:EpisodeSetup()
  let ttymouse = &ttymouse
  try
    set ttymouse=xterm2
    call test_override('mouse_term8', 1)
    call test_override('input_native', 1)
    call test_override('mouse_carrier_hold', 1)
    for partial in [0, 1]
      call assert_equal('', test_getvalue('input_bytes'), $'partial={partial}')
      call test_override('mouse_cache_only', 1)
      call test_feedinput("\x9bM !!\x9bM@!!")
      call test_override('mouse_decode', 1)
      let pending = test_getvalue('mouse_carrier')
      call assert_equal(1, pending.state)
      call assert_equal(0, pending.episode_state)
      call assert_true(pending.episode > 0)
      call test_setmouse(saved.row, 1)
      execute "normal! \<LeftMouse>"
      let fresh = test_getvalue('mouse_accepted_episode')
      call assert_notequal(pending.episode, fresh)
      if partial
        call test_override('input_delete_at', 3)
      else
        call test_override('input_delete', 5)
      endif
      call assert_equal(3, test_getvalue('mouse_carrier').state)
      call assert_equal(2, test_getvalue('mouse_carrier').episode_state)
      call test_override('mouse_cache_only', 0)
      if partial
        for byte in [0x9b, char2nr('M'), char2nr(' '), char2nr('!')]
          call assert_equal(byte, getchar())
        endfor
      endif
      call assert_equal("\<LeftDrag>", getcharstr())
      call assert_equal(pending.episode, test_getvalue('mouse_input_episode'))
      call assert_equal(2, test_getvalue('mouse_input_episode_state'))
      call test_setmouse(saved.row, 5)
      call test_override('mouse_dispatch', 1)
      call assert_equal(1, col('.'))
      call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
      call feedkeys("\<RightDrag>", 'ntx')
      call assert_equal(5, col('.'))
      call feedkeys("\<Esc>", 'ntx')
    endfor
  finally
    call test_override('mouse_cache_only', 0)
    call test_override('mouse_carrier_hold', 0)
    call test_override('input_native', 0)
    let &ttymouse = ttymouse
    call test_override('mouse_term8', 0)
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_terminal_restuff()
  CheckFeature terminal
  let saved = s:EpisodeSetup()
  let normal_win = win_getid()
  let original = test_getvalue('mouse_accepted_episode')
  let terminal_buf = term_start('NONE', {'term_rows': 3})
  let terminal_win = win_getid()
  let g:episode_receipts = []
  func EpisodeTerminalReceipt()
    if v:char == "\<RightDrag>"
      call add(g:episode_receipts, test_getvalue('mouse_input_episode'))
    endif
  endfunc
  augroup EpisodeTerminal
    autocmd!
    autocmd KeyInputPre * call EpisodeTerminalReceipt()
  augroup END
  try
    call feedkeys("\<C-W>\<RightDrag>", 'nt')
    call win_gotoid(normal_win)
    call test_setmouse(win_screenpos(normal_win)[0], 1)
    execute "normal! \<LeftMouse>"
    let fresh = test_getvalue('mouse_accepted_episode')
    call win_gotoid(terminal_win)
    call feedkeys('', 'x')
    call assert_equal([original, original], g:episode_receipts)
    call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    call win_gotoid(normal_win)
    call test_setmouse(win_screenpos(normal_win)[0], 5)
    call feedkeys("\<RightDrag>", 'ntx')
    call assert_equal(5, col('.'))
  finally
    augroup EpisodeTerminal
      autocmd!
    augroup END
    augroup! EpisodeTerminal
    delfunc EpisodeTerminalReceipt
    unlet! g:episode_receipts
    execute $'bwipe! {terminal_buf}'
    call win_gotoid(normal_win)
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_null_capture()
  let saved = s:EpisodeSetup()
  try
    let fresh = test_getvalue('mouse_accepted_episode')
    call test_override('input_untracked', char2nr('x'))
    call assert_equal('x', getcharstr())
    call assert_equal(0, test_getvalue('mouse_input_provenance'))
    call assert_equal(0, test_getvalue('mouse_input_episode'))
    call test_override('mouse_stuff_drag', 1)
    call assert_equal("\<RightDrag>", getcharstr())
    call assert_equal(0, test_getvalue('mouse_input_provenance'))
    call test_setmouse(saved.row, 5)
    call test_override('mouse_dispatch', 1)
    call assert_equal(1, col('.'))
    call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    call feedkeys("\<RightDrag>", 'ntx')
    call assert_equal(5, col('.'))
  finally
    call s:EpisodeEnd(saved)
  endtry
endfunc

func Test_mouse_episode_register_viminfo_overwrite()
  CheckFeature viminfo
  let saved = s:EpisodeSetup()
  let reg = getreginfo('r')
  try
    for lines in [["\"r\tCHAR", "\t0"],
          \ ['|1,4', '|3,0,27,0,1,0,0,"0"']]
      normal! qr
      call test_setmouse(saved.row, 1)
      call feedkeys("\<LeftMouse>q", 'ntx')
      call test_setmouse(saved.row, 5)
      execute "normal! \<LeftMouse>"
      let fresh = test_getvalue('mouse_accepted_episode')
      call writefile(lines, 'Xepisodeviminfo', 'D')
      rviminfo! Xepisodeviminfo
      call assert_equal('0', getreg('r'))
      normal! @r
      call assert_equal(1, col('.'))
      call assert_equal(fresh, test_getvalue('mouse_accepted_episode'))
    endfor
  finally
    call setreg('r', reg)
    call s:EpisodeEnd(saved)
  endtry
endfunc

" vim: shiftwidth=2 sts=2 expandtab
