" Temporary experiment vehicle for event-core-exp-normal-continuation.
" Proves one real mid-command Normal-mode input wait yields completely out
" of vim_editor_turn() (EXP WAIT observed in the outer loop) and resumes on
" a later turn to execute exactly once (single EXP EXEC plus the real gJ
" buffer effect).

source util/term_util.vim

" Synchronized callback installation for the target Vim.  Fixed-delay
" timers raced the suspend (the callback could fire before the WAIT);
" these gates poll the experiment log from inside the target and only
" mutate once a wait is actually outstanding: every WAIT is followed
" by exactly one RESUME authorizing its release turn (a rejection logs
" RESUME before ABANDON on that same turn), so WAIT lines exceeding
" RESUME lines means a wait is outstanding right now.  ABANDON lines
" are deliberately not subtracted: one rejection emits both, which
" would mask the next wait.  (A dropped dead wait with no RESUME reads
" as outstanding; no gated test uses the drop path.)  The CB marker is
" written after the mutation, so its presence proves the mutation ran
" while WAITed.  Re-arming stops as soon as the marker exists.
func s:GateWaitKeys(log, cb, mut)
  return ":let g:GateW = {t -> filereadable('" .. a:cb .. "') ? 0 : ("
        \ .. "filereadable('" .. a:log .. "') && ("
        \ .. "len(filter(readfile('" .. a:log .. "'), 'v:val =~# \"EXP WAIT\"'))"
        \ .. " > len(filter(readfile('" .. a:log .. "'), 'v:val =~# \"EXP RESUME\"')))"
        \ .. " ? execute(\"" .. a:mut .. " | call writefile(['CB'], '" .. a:cb .. "')\")"
        \ .. " : timer_start(100, g:GateW))}"
        \ .. " | call timer_start(100, g:GateW)\<CR>"
endfunc

" Like GateWaitKeys(), but fire only when the requested WAIT count is
" outstanding.  Used to inject a key at a later phase of a repeated
" NCHAR/EXTRA read without racing the first WAIT.
func s:GateWaitCountKeys(log, cb, count, mut)
  return ":let g:GateC = {t -> filereadable('" .. a:cb .. "') ? 0 : ("
        \ .. "filereadable('" .. a:log .. "')"
        \ .. " && len(filter(readfile('" .. a:log .. "'), 'v:val =~# \"EXP WAIT\"')) >= " .. string(a:count)
        \ .. " && len(filter(readfile('" .. a:log .. "'), 'v:val =~# \"EXP WAIT\"')) > "
        \ .. "len(filter(readfile('" .. a:log .. "'), 'v:val =~# \"EXP RESUME\"'))"
        \ .. " ? execute(\"" .. a:mut .. " | call writefile(['CB'], '" .. a:cb .. "')\")"
        \ .. " : timer_start(100, g:GateC))}"
        \ .. " | call timer_start(100, g:GateC)\<CR>"
endfunc

func s:GateAbandonKeys(log, cb, mut)
  return ":let g:GateA = {t -> filereadable('" .. a:cb .. "') ? 0 : ("
        \ .. "filereadable('" .. a:log .. "') && ("
        \ .. "len(filter(readfile('" .. a:log .. "'), 'v:val =~# \"EXP ABANDON\"')) >= 1)"
        \ .. " ? execute(\"" .. a:mut .. " | call writefile(['CB'], '" .. a:cb .. "')\")"
        \ .. " : timer_start(100, g:GateA))}"
        \ .. " | call timer_start(100, g:GateA)\<CR>"
endfunc

" Every vgrx layout must leave the same state after the committed x has
" been consumed and one unrelated fresh x has deleted exactly one 'q'.
" Check the complete event sequence, collapsing only the additional
" WAIT/COUNTERS/RESUME triplet caused by the split nchar/extra read.
func s:VgrxStateKeys(path)
  return ":call writefile([string(getchar(1)), mode(1), "
        \ .. "string(getpos('.')), string(getreg('a')), "
        \ .. "string(getreg(nr2char(34)))], '" .. a:path .. "')\<CR>"
endfunc


func Test_normal_yield_two_turn()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_yield_' .. getpid() .. '.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_yield_in_' .. getpid() .. '.txt')
  call delete('Xexp_yield_out_' .. getpid() .. '.txt')
  call delete('.Xexp_yield_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_yield_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " Turn 1: only the 'g' prefix.  The mid-command wait must suspend out
  " to the outer loop instead of blocking inside the editor turn.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  let lines = readfile(log)
  call assert_match('^EXP WAIT', lines[0])
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'))
  " deadline for a bare 'g' wait is infinite (never restarted later)
  call assert_match('deadline=1$', lines[0])

  " Turn 2: supply the second key; the resumed command must run once.
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_equal(1,
        \ len(filter(readfile(log), 'v:val =~# "^EXP EXEC"')))})
  let lines = readfile(log)
  call assert_match('^EXP EXEC cmd=103 nchar=74 extra=0$', lines[-1])

  " The real command effect happened: join lines and write the result.
  call term_sendkeys(buf, ":w! " .. "Xexp_yield_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_yield_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_yield_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete('Xexp_yield_in_' .. getpid() .. '.txt')
  call delete('Xexp_yield_out_' .. getpid() .. '.txt')
  call delete('.Xexp_yield_in_' .. getpid() .. '.txt.swp')
endfunc

" Cancelling a suspended wait with CTRL-C must abort the command, release
" the continuation slots, and leave the editor reusable: a following gJ
" still suspends, resumes and executes exactly once.
func Test_normal_yield_cancel_reuse()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_cancel_' .. getpid() .. '.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_cancel_in_' .. getpid() .. '.txt')
  call delete('Xexp_cancel_out_' .. getpid() .. '.txt')
  call delete('.Xexp_cancel_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_cancel_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT', readfile(log)[0])

  " The CTRL-C arrives as the recorded nchar (g CTRL-C beeps and
  " completes): wait for that EXEC before reusing, instead of racing a
  " fixed delay against the pending got_int flush, which would eat the
  " next 'g' on a loaded machine.
  " Vim is still alive and back in Normal mode: a fresh gJ works.
  call term_sendkeys(buf, "\<C-C>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=3"')) == 1)})
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(readfile(log)) >= 2)})
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=74"')) == 1)})

  call term_sendkeys(buf, ":w! " .. "Xexp_cancel_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_cancel_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " Exactly one join: the cancelled 'g' did nothing, the second gJ joined.
  call assert_equal(['aaabbb'], readfile('Xexp_cancel_out_' .. getpid() .. '.txt'))
  " Full marker dance, in order (COUNTERS probe rides each WAIT).
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME',
        \ 'EXP EXEC cmd=103 nchar=3 extra=0',
        \ 'EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME',
        \ 'EXP EXEC cmd=103 nchar=74 extra=0'],
        \ readfile(log))

  only!
  call delete(log)
  call delete('Xexp_cancel_in_' .. getpid() .. '.txt')
  call delete('Xexp_cancel_out_' .. getpid() .. '.txt')
  call delete('.Xexp_cancel_in_' .. getpid() .. '.txt.swp')
endfunc

" A partial mapping waits with a finite absolute deadline. Count reads
" allow mappings, so with "xb" mapped, "1x" suspends the count wait with
" WAIT(deadline=ABSOLUTE); when nothing else arrives the resume applies
" mapping-timeout semantics and the literal 'x' deletes one character.
func Test_normal_yield_mapping_timeout()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_map.log'
  call delete(log)
  call writefile(['aaa', 'bbb', 'ccc'], 'Xexp_map_in.txt')
  call delete('Xexp_map_out.txt')
  call delete('.Xexp_map_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_map_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":set timeoutlen=250\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":nmap xb j\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, '1x')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT deadline=2$', readfile(log)[0])

  " No second key: the outer wait expires, the resume times the mapping
  " out and uses the literal 'x'.
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_match('^EXP EXEC .*cmd=120 nchar=0 extra=0$',
        \ readfile(log)[-1])
  call term_sendkeys(buf, ":w! Xexp_map_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_map_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aa', 'bbb', 'ccc'], readfile('Xexp_map_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_map_in.txt')
  call delete('Xexp_map_out.txt')
  call delete('.Xexp_map_in.txt.swp')
endfunc

" Resuming before the mapping deadline completes the mapping instead of
" timing out: "1x" suspends, fast 'b' resumes with the mapped 'j', so the
" cursor moves down one line and the buffer is unchanged.
func Test_normal_yield_mapping_complete()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_map2.log'
  call delete(log)
  call writefile(['aaa', 'bbb', 'ccc'], 'Xexp_map2_in.txt')
  call delete('Xexp_map2_pos.txt')
  call delete('.Xexp_map2_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_map2_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":set timeoutlen=250\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":nmap xb j\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, '1x')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT deadline=2$', readfile(log)[0])

  call term_sendkeys(buf, 'b')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_match('^EXP EXEC .*cmd=106 nchar=0 extra=0$',
        \ readfile(log)[-1])
  call term_sendkeys(buf, ":call writefile([string(line('.')) . ':' . string(col('.'))], 'Xexp_map2_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_map2_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['2:1'], readfile('Xexp_map2_pos.txt'))

  only!
  call delete(log)
  call delete('Xexp_map2_in.txt')
  call delete('Xexp_map2_pos.txt')
  call delete('.Xexp_map2_in.txt.swp')
endfunc

" A timed-out short <Nop> mapping ends its finite sub-wait. The same
" resumed count must return to the outer driver for an INFINITE wait,
" rather than spin in repeated zero-time probes with the old deadline.
func Test_normal_yield_mapping_empty_rhs_next_wait()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_map_nop.log'
  let mapstate = 'Xexp_map_nop_mapstate.txt'
  call delete(log)
  call delete(mapstate)
  call writefile(['aaa', 'bbb'], 'Xexp_map_nop_in.txt')
  call writefile(['set timeout timeoutlen=200',
        \ 'nnoremap x <Nop>', 'nnoremap xb j',
        \ "call writefile([string(&timeout), string(&timeoutlen), string(maparg('x', 'n', 0, 1)), string(maparg('xb', 'n', 0, 1))], '" .. mapstate .. "')"],
        \ 'Xexp_map_nop.vim')
  call delete('Xexp_map_nop_pos.txt')
  call delete('.Xexp_map_nop_in.txt.swp')

  let buf = RunVimInTerminal('-n -S Xexp_map_nop.vim Xexp_map_nop_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call WaitForAssert({-> assert_true(filereadable(mapstate))})
  let maps = readfile(mapstate)
  call assert_equal('1', maps[0])
  call assert_equal('200', maps[1])
  call assert_match("'rhs': '<Nop>'", maps[2])
  call assert_match("'nowait': 0", maps[2])
  call assert_match("'lhs': 'xb'", maps[3])

  call term_sendkeys(buf, '1x')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  call assert_equal('EXP WAIT deadline=2', readfile(log)[0])

  " Expiry selects the short empty RHS. That completed mapping clears
  " its sub-wait deadline, so the count's next key suspends indefinitely.
  call WaitForAssert({-> assert_equal(2,
        \ len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')))})
  call assert_equal(['EXP WAIT deadline=2', 'EXP WAIT deadline=1'],
        \ filter(readfile(log), 'v:val =~# "^EXP WAIT"'))

  call term_sendkeys(buf, 'j')
  call WaitForAssert({-> assert_equal(1,
        \ len(filter(readfile(log), 'v:val =~# "^EXP EXEC"')))})
  call term_sendkeys(buf, ":call writefile([string(line('.'))], 'Xexp_map_nop_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_map_nop_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['2'], readfile('Xexp_map_nop_pos.txt'))
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  only!
  call delete(log)
  call delete(mapstate)
  call delete('Xexp_map_nop_in.txt')
  call delete('Xexp_map_nop.vim')
  call delete('Xexp_map_nop_pos.txt')
  call delete('.Xexp_map_nop_in.txt.swp')
endfunc

" Expression mappings with an empty result also consume their prefix and
" must retire the same finite mapping deadline.
func Test_normal_yield_mapping_empty_expr_next_wait()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_map_expr.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_map_expr_in.txt')
  call writefile(['set timeout timeoutlen=200',
        \ 'func EmptyExprMap()',
        \ "  return ''",
        \ 'endfunc',
        \ 'nnoremap <expr> x EmptyExprMap()',
        \ 'nnoremap xb j'], 'Xexp_map_expr.vim')
  call delete('Xexp_map_expr_pos.txt')
  call delete('.Xexp_map_expr_in.txt.swp')

  let buf = RunVimInTerminal('-n -S Xexp_map_expr.vim Xexp_map_expr_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, '1x')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 2)})
  call assert_equal(['EXP WAIT deadline=2', 'EXP WAIT deadline=1'],
        \ filter(readfile(log), 'v:val =~# "^EXP WAIT"'))

  call term_sendkeys(buf, 'j')
  call WaitForAssert({-> assert_equal(1,
        \ len(filter(readfile(log), 'v:val =~# "^EXP EXEC"')))})
  call term_sendkeys(buf, ":call writefile([string(line('.'))], 'Xexp_map_expr_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_map_expr_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['2'], readfile('Xexp_map_expr_pos.txt'))
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  only!
  call delete(log)
  call delete('Xexp_map_expr_in.txt')
  call delete('Xexp_map_expr.vim')
  call delete('Xexp_map_expr_pos.txt')
  call delete('.Xexp_map_expr_in.txt.swp')
endfunc

" A handler-level wait suspends past dispatch: "zu" parks in the spell
" granularity read with WAIT, ESC aborts it, and the editor stays usable.
func Test_normal_yield_zgranularity()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_zgran.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_zgran_in.txt')
  call delete('Xexp_zgran_pos.txt')
  call delete('.Xexp_zgran_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_zgran_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'zu')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT', readfile(log)[0])
  call assert_equal([], filter(copy(readfile(log)), 'v:val =~# "^EXP EXEC"'))

  " Any granularity char outside gGwW aborts the command; the editor
  " stays usable.
  call term_sendkeys(buf, 'z')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_match('^EXP EXEC .*cmd=122 nchar=117 extra=0$',
        \ readfile(log)[-1])
  call term_sendkeys(buf, 'j')
  call term_sendkeys(buf, ":call writefile([string(line('.')) . ':' . string(col('.'))], 'Xexp_zgran_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_zgran_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['2:1'], readfile('Xexp_zgran_pos.txt'))

  only!
  call delete(log)
  call delete('Xexp_zgran_in.txt')
  call delete('Xexp_zgran_pos.txt')
  call delete('.Xexp_zgran_in.txt.swp')
endfunc

" A nested synchronous Normal command must not inherit the suspended
" handler's WAIT return status. Its deletion is observable before the
" outer CTRL-G-style handler receives its next key.
func Test_normal_yield_nested_normal_during_handler_wait()
  CheckRunVimInTerminal
  CheckFeature spell

  let log = getcwd() .. '/Xexp_nested_handler.log'
  let cb = getcwd() .. '/Xexp_nested_handler.cb'
  let trace = getcwd() .. '/Xexp_nested_handler.trace'
  call delete(log)
  call delete(cb)
  call delete(trace)
  call writefile(['abcdef', 'second'], 'Xexp_nested_handler_in.txt')
  call delete('Xexp_nested_handler_out.txt')
  call delete('.Xexp_nested_handler_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_nested_handler_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('abcdef', term_getline(buf, 1))})

  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "call writefile(['before'], '" .. trace .. "') | execute('normal! dl') | call writefile(['after', getline(1)], '" .. trace .. "', 'a')"))
  call term_sendkeys(buf, 'zu')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  call WaitForAssert({-> assert_true(filereadable(cb))})
  call assert_equal(['before', 'after', 'bcdef'], readfile(trace))
  call assert_equal(['CB'], readfile(cb))
  call assert_equal('bcdef', term_getline(buf, 1))
  call assert_equal(1, len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')))

  " Finish the outer granularity read and prove nested and outer dispatches
  " each completed without ABANDON or a stolen suspension flag.
  call term_sendkeys(buf, 'z')
  call WaitForAssert({-> assert_equal(1,
        \ len(filter(readfile(log), 'v:val =~# "^EXP EXEC"')))})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))
  call term_sendkeys(buf, 'j')
  call term_sendkeys(buf, ":w! Xexp_nested_handler_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_nested_handler_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['bcdef', 'second'], readfile('Xexp_nested_handler_out.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(trace)
  call delete('Xexp_nested_handler_in.txt')
  call delete('Xexp_nested_handler_out.txt')
  call delete('.Xexp_nested_handler_in.txt.swp')
endfunc

" Multi-digit z-counts accumulate across the yield: "z12" suspends with
" WAIT, CR resumes with the full height instead of re-deriving it.
func Test_normal_yield_zcount()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_zcount.log'
  call delete(log)
  call writefile(['aaa', 'bbb', 'ccc'], 'Xexp_zcount_in.txt')
  call delete('Xexp_zcount_pos.txt')
  call delete('.Xexp_zcount_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_zcount_in.txt',
        \ #{rows: 20,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'z12')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT', readfile(log)[0])
  call assert_equal([], filter(copy(readfile(log)), 'v:val =~# "^EXP EXEC"'))

  call term_sendkeys(buf, "\<CR>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_match('^EXP EXEC .*cmd=122 nchar=49 extra=0$',
        \ readfile(log)[-1])
  call term_sendkeys(buf, ":call writefile([string(winheight(0))], 'Xexp_zcount_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_zcount_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['12'], readfile('Xexp_zcount_pos.txt'))

  only!
  call delete(log)
  call delete('Xexp_zcount_in.txt')
  call delete('Xexp_zcount_pos.txt')
  call delete('.Xexp_zcount_in.txt.swp')
endfunc

" Select-mode register input suspends and resumes; a later gJ reuses a
" fresh continuation.
func Test_normal_yield_select_register()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_selreg.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_selreg_in.txt')
  call delete('Xexp_selreg_out.txt')
  call delete('.Xexp_selreg_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_selreg_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'v')
  call TermWait(buf, 200)
  call term_sendkeys(buf, "\<C-G>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, "\<C-R>")
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT', readfile(log)[0])

  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_match('^EXP EXEC .*cmd=18 nchar=0 extra=0$',
        \ readfile(log)[-1])
  call term_sendkeys(buf, "\<ESC>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(readfile(log)) >= 4)})
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC .*cmd=103 nchar=74"')) == 1)})
  call term_sendkeys(buf, ":w! Xexp_selreg_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_selreg_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_selreg_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_selreg_in.txt')
  call delete('Xexp_selreg_out.txt')
  call delete('.Xexp_selreg_in.txt.swp')
endfunc

" The CTRL-\\ key-name poll suspends with an absolute deadline instead of
" spinning in bounded sleep slices; expiry takes the normal timeout path.
func Test_normal_yield_ctrlbsl_timeout()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ctrlbsl.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_ctrlbsl_in.txt')
  call delete('Xexp_ctrlbsl_pos.txt')
  call delete('.Xexp_ctrlbsl_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ctrlbsl_in.txt',
	\ #{rows: 10,
	\   env: #{VIM_EXP_NORMAL_YIELD: '1',
	\          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":set timeoutlen=300\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, 'f' .. nr2char(28))
  call WaitForAssert({-> assert_true(filereadable(log)
	\ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT deadline=2$', readfile(log)[0])

  " No following key: expiry resumes into the timeout path and leaves
  " the editor usable.
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
	\ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_match('^EXP EXEC .*cmd=102 nchar=28 extra=0$',
	\ readfile(log)[-1])
  call term_sendkeys(buf, ":call writefile([string(line('.')) . ':' . string(col('.'))], 'Xexp_ctrlbsl_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ctrlbsl_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['1:1'], readfile('Xexp_ctrlbsl_pos.txt'))

  only!
  call delete(log)
  call delete('Xexp_ctrlbsl_in.txt')
  call delete('Xexp_ctrlbsl_pos.txt')
  call delete('.Xexp_ctrlbsl_in.txt.swp')
endfunc

" CTRL-N completes the key-name poll before its deadline and aborts the
" pending find command exactly once.
func Test_normal_yield_ctrlbsl_ctrl_n()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ctrlbsl_n.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_ctrlbsl_n_in.txt')
  call delete('Xexp_ctrlbsl_n_pos.txt')
  call delete('.Xexp_ctrlbsl_n_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ctrlbsl_n_in.txt',
	\ #{rows: 10,
	\   env: #{VIM_EXP_NORMAL_YIELD: '1',
	\          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":set timeoutlen=1000\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'f' .. nr2char(28))
  call WaitForAssert({-> assert_true(filereadable(log)
	\ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT deadline=2$', readfile(log)[0])

  call term_sendkeys(buf, "\<C-N>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
	\ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_match('^EXP EXEC .*cmd=28 nchar=14 extra=0$',
	\ readfile(log)[-1])
  call term_sendkeys(buf, 'j')
  call term_sendkeys(buf, ":call writefile([string(line('.')) . ':' . string(col('.'))], 'Xexp_ctrlbsl_n_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ctrlbsl_n_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['2:1'], readfile('Xexp_ctrlbsl_n_pos.txt'))

  only!
  call delete(log)
  call delete('Xexp_ctrlbsl_n_in.txt')
  call delete('Xexp_ctrlbsl_n_pos.txt')
  call delete('.Xexp_ctrlbsl_n_in.txt.swp')
endfunc

" Abandoning a suspended CTRL-\\ poll unwinds mapping policy exactly once.
func Test_normal_yield_ctrlbsl_abandon_keeps_mapping()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_bsl_abandon.log'
  call delete(log)
  call writefile(['aaaaa', 'bbbbb', 'ccccc', 'ddddd', 'eeeee'],
	\ 'Xexp_bsl_abandon_in.txt')
  call delete('Xexp_bsl_abandon_pos.txt')
  call delete('.Xexp_bsl_abandon_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_bsl_abandon_in.txt',
	\ #{rows: 10,
	\   env: #{VIM_EXP_NORMAL_YIELD: '1',
	\          VIM_EXP_DROP_RESUME: '1',
	\          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaaaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":nnoremap <F2> j\<CR>")
  call term_sendkeys(buf, ":call writefile(['ready'], 'Xexp_bsl_abandon_ready.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_bsl_abandon_ready.txt'))})
  call delete('Xexp_bsl_abandon_ready.txt')
  call delete(log)

  call term_sendkeys(buf, 'f' .. nr2char(28))
  call WaitForAssert({-> assert_true(filereadable(log)
	\ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  call assert_equal(['EXP COUNTERS no_mapping=0 allow_keys=0'],
	\ filter(readfile(log), 'v:val =~# "^EXP COUNTERS"'))

  " DROP_RESUME forces the fresh-turn cancellation path before the next
  " key.  F2 must still map after the abandoned poll.
  call term_sendkeys(buf, "\<F2>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
	\ 'v:val =~# "^EXP ABANDON"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP RESUME"'))
  call term_sendkeys(buf, ":call writefile([string(line('.'))], 'Xexp_bsl_abandon_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_bsl_abandon_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['2'], readfile('Xexp_bsl_abandon_pos.txt'))

  only!
  call delete(log)
  call delete('Xexp_bsl_abandon_in.txt')
  call delete('Xexp_bsl_abandon_pos.txt')
  call delete('Xexp_bsl_abandon_ready.txt')
  call delete('.Xexp_bsl_abandon_in.txt.swp')
endfunc

func Test_normal_yield_disabled_legacy()
  CheckRunVimInTerminal

  " Without the experiment environment the same keys behave exactly as
  " legacy blocking input: no markers, command still executes.
  call writefile(['aaa', 'bbb'], 'Xexp_legacy_in_' .. getpid() .. '.txt')
  call delete('Xexp_legacy_out_' .. getpid() .. '.txt')
  call delete('.Xexp_legacy_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_legacy_in_' .. getpid() .. '.txt', #{rows: 10})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, 'gJ')
  call WaitForAssert({-> assert_match('aaabbb', term_getline(buf, 1))})
  call term_sendkeys(buf, ":w! " .. "Xexp_legacy_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_legacy_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_legacy_out_' .. getpid() .. '.txt'))

  only!
  call delete('Xexp_legacy_in_' .. getpid() .. '.txt')
  call delete('Xexp_legacy_out_' .. getpid() .. '.txt')
  call delete('.Xexp_legacy_in_' .. getpid() .. '.txt.swp')
endfunc

" A1 regression: a continuation-resume turn must dispatch before
" fresh-turn policy.  Legacy never fires SafeState mid-command (no main
" loop iteration runs between the keys); the resume turn must not fire
" it either.  Before the fix the resume turn ran fresh policy first and
" SafeState fired between WAIT and EXEC.
func Test_normal_yield_no_safestate_on_resume()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_safestate_' .. getpid() .. '.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_safestate_in_' .. getpid() .. '.txt')
  call delete('Xexp_safestate_out_' .. getpid() .. '.txt')
  call delete('.Xexp_safestate_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_safestate_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " SafeState logging via autocmd (fires only through fresh-turn policy).
  call term_sendkeys(buf, printf(":autocmd SafeState * call writefile(['SAFE'], %s, 'a')\<CR>", string(log)))
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && index(readfile(log), 'SAFE') >= 0)})

  " Suspend mid-command, then complete: no SAFE may appear between the
  " WAIT and its matching EXEC.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  let lines = readfile(log)
  let wait_idx = index(map(copy(lines), 'v:val =~# "^EXP WAIT"'), 1)
  let exec_idx = index(map(copy(lines), 'v:val =~# "^EXP EXEC"'), 1)
  call assert_true(wait_idx >= 0 && exec_idx > wait_idx)
  call assert_equal([], filter(lines[wait_idx + 1 : exec_idx - 1],
        \ 'v:val ==# "SAFE"'))

  call term_sendkeys(buf, ":w! " .. "Xexp_safestate_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_safestate_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_safestate_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete('Xexp_safestate_in_' .. getpid() .. '.txt')
  call delete('Xexp_safestate_out_' .. getpid() .. '.txt')
  call delete('.Xexp_safestate_in_' .. getpid() .. '.txt.swp')
endfunc

" C6 regression: bind the yield permission to the intended read.  The
" nchar read arms; K_PS arrives synchronously with the pasted text, so
" the nested legacy-only paste must complete synchronously (blocking
" for its marker like legacy) rather than suspending ownerless.  The
" paste supplies 'J': exactly one WAIT (the nchar read) then one EXEC.
func Test_normal_yield_nested_paste_no_arm_leak()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_pastearm_' .. getpid() .. '.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_pastearm_in_' .. getpid() .. '.txt')
  call delete('Xexp_pastearm_out_' .. getpid() .. '.txt')
  call delete('.Xexp_pastearm_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_pastearm_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " 'g' suspends at the nchar read (WAIT#1).
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT', readfile(log)[0])

  " Bracketed paste split across turns: start + 'J' first (paste data
  " ends before the marker arrives).  The nested legacy-only paste must
  " keep legacy behavior (block for its marker) rather than suspending
  " ownerless: no second WAIT may appear.  Before the fix the inner
  " read spent the outer arm and suspended with no continuation (extra
  " WAIT, lost paste state, corrupted nchar).
  call term_sendkeys(buf, "\<Esc>[200~J")
  call TermWait(buf, 500)
  call assert_equal(1, len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')))
  " The end marker completes the nested paste synchronously: 'J'
  " becomes nchar, gJ executes exactly once, still a single WAIT.
  call term_sendkeys(buf, "\<Esc>[201~")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_match('^EXP EXEC cmd=103 nchar=74 extra=0$',
        \ readfile(log)[-1])
  call assert_equal(1, len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_pastearm_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_pastearm_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_pastearm_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete('Xexp_pastearm_in_' .. getpid() .. '.txt')
  call delete('Xexp_pastearm_out_' .. getpid() .. '.txt')
  call delete('.Xexp_pastearm_in_' .. getpid() .. '.txt.swp')
endfunc

" Suspended operator-pending read ('df') with a callback that corrupts
" the globals the resume contract must reconstruct: feedkeys()
" execute-mode runs exec_normal(), which unconditionally clears the
" global finish_op at entry and never restores it, so the suspended
" operator's finish_op stays FALSE after the callback returns.  (A
" nested :normal cannot be the mutation: ex_normal() saves and restores
" finish_op around the nested command.)  The resume must rebuild
" finish_op from the live operator state or dfx never runs
" do_pending_operator and the delete is lost.  The session stays valid
" and the operator completes exactly once.
func Test_normal_yield_df_callback_corrupts_finish_op()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_df_' .. getpid() .. '.log'
  let cb = 'Xexp_df_cb_' .. getpid() .. '.txt'
  let ready = getcwd() .. '/Xexp_df_ready_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(ready)
  call writefile(['xaxbxc'], 'Xexp_df_in_' .. getpid() .. '.txt')
  call delete('Xexp_df_out_' .. getpid() .. '.txt')
  call delete('.Xexp_df_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_df_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('xaxbxc', term_getline(buf, 1))})

  " 'd' pends the operator, 'f' suspends at the nchar read (WAIT#1).
  " The gate fires feedkeys() execute-mode only after the WAIT is
  " logged, so the finish_op corruption happens while WAITed: Esc is
  " drained synchronously (no wedge), finish_op stays FALSE after the
  " callback, and the typebuf is empty again for the release.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "call feedkeys(nr2char(27), 'x')"))
  call term_sendkeys(buf, ":call writefile(['GATE'], '"
        \ .. ready .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(ready))})
  call term_sendkeys(buf, 'df')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  " The marker proves the nested normal ran before the release.
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Supply the search char: dfx deletes through the first 'x' only if
  " finish_op was reconstructed for the resume.
  call term_sendkeys(buf, 'x')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  call term_sendkeys(buf, ":w! " .. "Xexp_df_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_df_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['bxc'], readfile('Xexp_df_out_' .. getpid() .. '.txt'),
        \ 'LOG:' .. string(readfile(log)))

  only!
  call delete(log)
  call delete(cb)
  call delete(ready)
  call delete('Xexp_df_in_' .. getpid() .. '.txt')
  call delete('Xexp_df_out_' .. getpid() .. '.txt')
  call delete('.Xexp_df_in_' .. getpid() .. '.txt.swp')
endfunc

" Repeated suspension within one logical command: 'g' suspends at the
" nchar read (WAIT#1), the resumed 'r' needs a third character and
" suspends again (WAIT#2), then 'x' completes grx.  The second suspend
" must persist the progressed read, not the first one.
func Test_normal_yield_grx_two_waits()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_grx_' .. getpid() .. '.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_grx_in_' .. getpid() .. '.txt')
  call delete('Xexp_grx_out_' .. getpid() .. '.txt')
  call delete('.Xexp_grx_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_grx_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call term_sendkeys(buf, 'r')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, 'x')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))
  call assert_match('^EXP EXEC cmd=103 nchar=114 extra=120$',
        \ readfile(log)[-1])

  call term_sendkeys(buf, ":w! " .. "Xexp_grx_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_grx_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['xaa', 'bbb'], readfile('Xexp_grx_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete('Xexp_grx_in_' .. getpid() .. '.txt')
  call delete('Xexp_grx_out_' .. getpid() .. '.txt')
  call delete('.Xexp_grx_in_' .. getpid() .. '.txt.swp')
endfunc

" Replace/Langmap setup rebuilds from current options: suspend 'r' with
" langmap active, have the callback switch 'iminsert' off, then resume.
" The read must come out literal, and the mapping counters must return
" to baseline (no leaked setup application).
func Test_normal_yield_langmap_iminsert_change()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_langmap_' .. getpid() .. '.log'
  let cb = 'Xexp_langmap_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['xyz', 'qqq'], 'Xexp_langmap_in_' .. getpid() .. '.txt')
  call delete('Xexp_langmap_out_' .. getpid() .. '.txt')
  call delete('.Xexp_langmap_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_langmap_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('xyz', term_getline(buf, 1))})

  call term_sendkeys(buf, ":lmap a b\<CR>")
  call TermWait(buf, 300)
  call term_sendkeys(buf, ":setlocal iminsert=1\<CR>")
  call TermWait(buf, 300)

  " Suspend the replace-char read (WAIT#1, counters unwound to baseline).
  " The gated iminsert-flipping timer mutates only after the WAIT is
  " logged; keys typed during a wait would release it instead.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ 'setlocal iminsert=0'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'r')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call assert_match('^EXP COUNTERS no_mapping=0 allow_keys=0$',
        \ readfile(log)[1])

  " Callback switches langmap off (marker proves it fired while WAITed);
  " resume must then read literally.
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  " A later suspend must still observe the idle baseline: no leaked
  " no_mapping/allow_keys from a stale langmap setup application.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  let counters = filter(readfile(log), 'v:val =~# "^EXP COUNTERS"')
  call assert_equal(2, len(counters))
  call assert_match('^EXP COUNTERS no_mapping=0 allow_keys=0$', counters[-1])
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 2)})

  call term_sendkeys(buf, ":w! " .. "Xexp_langmap_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_langmap_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['ayzqqq'], readfile('Xexp_langmap_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_langmap_in_' .. getpid() .. '.txt')
  call delete('Xexp_langmap_out_' .. getpid() .. '.txt')
  call delete('.Xexp_langmap_in_' .. getpid() .. '.txt.swp')
endfunc

" Suspension through a mapping, plus nested-:normal non-interference:
" ':normal! gJ' completes synchronously without touching the slots
" before any suspension, and a mapping whose expansion suspends
" mid-mapping ('Q' -> 'g') survives a second nested ':normal! gJ'
" running while WAITed, then resumes and executes, leaving the
" mapping bookkeeping reusable.
func Test_normal_yield_nested_normal_and_mapping()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_nestmap_' .. getpid() .. '.log'
  let cb = 'Xexp_nestmap_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['a', 'b', 'c'], 'Xexp_nestmap_in_' .. getpid() .. '.txt')
  call delete('Xexp_nestmap_out_' .. getpid() .. '.txt')
  call delete('.Xexp_nestmap_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_nestmap_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('^a$', term_getline(buf, 1))})

  " Session A: nested ':normal! gJ' runs synchronously (nested reads
  " never suspend: they keep legacy blocking).  No WAIT may appear and
  " no continuation slot may be left behind.
  call term_sendkeys(buf, ":normal! gJ\<CR>")
  call TermWait(buf, 500)
  call assert_true(!filereadable(log)
        \ || [] == filter(readfile(log), 'v:val =~# "^EXP WAIT"'))
  call WaitForAssert({-> assert_match('^ab$', term_getline(buf, 1))})

  " Session B: a mapping whose expansion suspends mid-mapping (the
  " mapped keys are exhausted at the 'g' second key, with mapping
  " restart state held).  The gate runs a nested ':normal! gJ' while
  " WAITed: the nested entry runs with its own operator state, so the
  " resume must restore the recorded prelude instead of inheriting the
  " callback's values, and the nested normal must not release or
  " clobber the standing continuation record.  (With restart_edit == 0
  " the static mapping length stays 0 throughout here; nonzero
  " old_mapped_len restore is covered separately below.)
  call term_sendkeys(buf, ":nnoremap Q g\<CR>")
  call TermWait(buf, 300)
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "execute('normal! gJ')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'Q')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=74"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  " Reuse: the mapping bookkeeping survived (Q works again).
  call term_sendkeys(buf, 'Q')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, 'k')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 2)})

  call term_sendkeys(buf, ":w! " .. "Xexp_nestmap_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_nestmap_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['abc'], readfile('Xexp_nestmap_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_nestmap_in_' .. getpid() .. '.txt')
  call delete('Xexp_nestmap_out_' .. getpid() .. '.txt')
  call delete('.Xexp_nestmap_in_' .. getpid() .. '.txt.swp')
endfunc

" A partial language mapping combines typed and raw input on one resumed
" read.  Its status callback may expose nested-command counts, but the mapping
" must still see the resumed command's counts before choosing its result.
func Test_normal_yield_imstatus_count_mapping()
  CheckRunVimInTerminal
  CheckFeature xim
  CheckUnix

  let prefix = 'Xexp_imcount_' .. getpid()
  let log = getcwd() .. '/' .. prefix .. '.log'
  let trace = getcwd() .. '/' .. prefix .. '_trace.txt'
  let cb = getcwd() .. '/' .. prefix .. '_cb.txt'
  let script = prefix .. '_setup.vim'
  call delete(log)
  call delete(trace)
  call delete(cb)
  let lines = [
        \ 'let g:trace = ' .. string(trace),
        \ 'let g:log = ' .. string(log),
        \ 'let g:status_done = 0',
        \ 'let g:count_keys = "\<Ignore>x"',
        \ 'call setline(1, ''aaa'')',
        \ 'func CountStatus()',
        \ '  if !g:status_done && filereadable(g:log)',
        \ '    let events = readfile(g:log)',
        \ '    if len(filter(copy(events), ''v:val ==# "EXP RESUME"'')) == 1',
        \ '      let g:status_done = 1',
        \ '      call writefile([printf("STATUS before %d,%d,%d", v:count, v:count1, v:prevcount), string(events)], g:trace)',
        \ '      let pos = getpos(''.'')',
        \ '      normal! 5w',
        \ '      call setpos(''.'', pos)',
        \ '      call writefile([printf("STATUS after %d,%d,%d", v:count, v:count1, v:prevcount)], g:trace, ''a'')',
        \ '    endif',
        \ '  endif',
        \ '  return 0',
        \ 'endfunc',
        \ 'func CountReplacement()',
        \ '  call writefile([printf("MAP %d,%d,%d", v:count, v:count1, v:prevcount), string(readfile(g:log))], g:trace, ''a'')',
        \ '  return v:count == 3 ? ''z'' : ''x''',
        \ 'endfunc',
        \ 'set imstatusfunc=CountStatus',
        \ 'lnoremap <expr> xy CountReplacement()']
  call writefile(lines, script, 'D')
  let buf = RunVimInTerminal('-n -S ' .. script,
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " One callback queues a typed partial mapping and its raw completion.
  " Both are available on resume, so there must be no intervening WAIT.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "setlocal iminsert=1 | call feedkeys(g:count_keys, 't') | call feedkeys('y', 'L')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, '3r')
  call WaitForAssert({-> assert_true(filereadable(trace)
        \ && len(readfile(trace)) == 5)})
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP EXEC"')) == 1)})
  let events = ['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME']
  call assert_true(filereadable(trace), string(filereadable(log) ? readfile(log) : [])
        \ .. ' cb=' .. string(filereadable(cb)) .. ' screen=' .. string(term_getline(buf, 1)))
  if !filereadable(trace)
    call StopVimInTerminal(buf)
    return
  endif
  call assert_equal(['STATUS before 3,3,0', string(events),
        \ 'STATUS after 5,5,3', 'MAP 3,3,0', string(events)], readfile(trace))
  call assert_equal(events + ['EXP EXEC cmd=114 nchar=122 extra=0'], readfile(log))
  call WaitForAssert({-> assert_equal('zzz', term_getline(buf, 1))})
  call StopVimInTerminal(buf)
  only!
  call delete(log)
  call delete(trace)
  call delete(cb)
endfunc

func Test_normal_yield_count_preserved()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_count_' .. getpid() .. '.log'
  let cb = 'Xexp_count_cb_' .. getpid() .. '.txt'
  let mid = 'Xexp_count_mid_' .. getpid() .. '.txt'
  let post = 'Xexp_count_post_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(mid)
  call delete(post)
  call writefile(['xaxbxc'], 'Xexp_count_in_' .. getpid() .. '.txt')
  call delete('Xexp_count_out_' .. getpid() .. '.txt')
  call delete('.Xexp_count_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_count_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('xaxbxc', term_getline(buf, 1))})

  " Observation vehicles: InsertEnter records the counts it sees, which
  " the callback triggers after its nested normal corrupted them.
  call term_sendkeys(buf, ":autocmd InsertEnter * call writefile("
        \ .. "[string(v:count) .. ',' .. string(v:count1)], '"
        \ .. getcwd() .. "/" .. mid .. "')\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "execute('normal! 5h') | doautocmd InsertEnter"))
  call TermWait(buf, 200)

  call term_sendkeys(buf, '2df')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  " The gate ran the nested normal and the observation while WAITed.
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call assert_equal(['5,5'], readfile(mid),
        \ 'MID:' .. string(readfile(mid)))

  call term_sendkeys(buf, 'x')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  " The next fresh command reads all three exposed count variables
  " directly, outside any callback.  v:prevcount chains from the
  " recorded count through the pending-count state whether or not the
  " exposed variables were restored.  This documents count chaining;
  " the status-callback language mapping test proves the restore itself.
  call term_sendkeys(buf, ":call writefile([string(v:count) .. ','"
        \ .. " .. string(v:count1) .. ',' .. string(v:prevcount)], '"
        \ .. getcwd() .. "/" .. post .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(post))})
  call assert_equal(['0,1,2'], readfile(post),
        \ 'POST:' .. string(readfile(post)))

  call term_sendkeys(buf, ":w! " .. "Xexp_count_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_count_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['c'], readfile('Xexp_count_out_' .. getpid() .. '.txt'),
        \ 'LOG:' .. string(readfile(log)))

  only!
  call delete(log)
  call delete(cb)
  call delete(mid)
  call delete(post)
  call delete('Xexp_count_in_' .. getpid() .. '.txt')
  call delete('Xexp_count_out_' .. getpid() .. '.txt')
  call delete('.Xexp_count_in_' .. getpid() .. '.txt.swp')
endfunc

" Selection-independent 'g' suffix resumes without the selection:
" suspend visual-'g' (suffix undecided at the first wait), have the
" callback switch buffers (which stops Visual mode), then release 'a'.
" 'ga' only displays a character: the operation never applied the
" selection, so the resume stays valid, executes exactly once, and the
" releasing key is consumed as the recorded nchar (not run fresh).
func Test_normal_yield_vga_visual_loss_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vga_' .. getpid() .. '.log'
  let cb = 'Xexp_vga_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['qqq', 'www'], 'Xexp_vga_f1_' .. getpid() .. '.txt')
  call writefile(['aaa', 'bbb'], 'Xexp_vga_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vga_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vga_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vga_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vga_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('qqq', term_getline(buf, 1))})
  call term_sendkeys(buf, ":e " .. "Xexp_vga_f2_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " Select a char, then suspend at the 'g' second key with Visual active.
  " The gated buffer-switching timer fires only while WAITed; keys typed
  " during a wait would release it instead.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vg')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)

  " Timer switches buffer: Visual mode stops, selection is gone.  The
  " marker proves it fired while WAITed.
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release 'a': the undecided 'g' prerequisite allows the resume, the
  " key completes 'ga' (EXEC cmd=103 nchar=97), nothing cancels, and no
  " fresh command runs afterwards.
  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=97"')) == 1)})
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_vga_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vga_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " ga displays only: buffer 1 (where the resume ran) is unchanged.
  call assert_equal(['qqq', 'www'], readfile('Xexp_vga_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vga_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vga_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vga_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vga_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vga_f2_' .. getpid() .. '.txt.swp')
endfunc

" Pending operator with an emptied buffer: the callback deletes every
" line, so the resumed 'dfx' finds no target.  It must complete (not
" cancel) as a harmless no-op, never acting on a stale start position.
func Test_normal_yield_operator_emptied_buffer()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_opempty_' .. getpid() .. '.log'
  let cb = 'Xexp_opempty_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['xaxc'], 'Xexp_opempty_in_' .. getpid() .. '.txt')
  call delete('Xexp_opempty_out_' .. getpid() .. '.txt')
  call delete('.Xexp_opempty_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_opempty_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('xaxc', term_getline(buf, 1))})

  " Empty the buffer while the delete-to-char pends.  The gate empties
  " only after the WAIT is logged.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, '%d _'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'df')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  call term_sendkeys(buf, 'x')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  call term_sendkeys(buf, ":w! " .. "Xexp_opempty_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_opempty_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The emptied buffer writes as an empty file: nothing was deleted from
  " a stale start, the operator simply found no target.
  call assert_equal([], readfile('Xexp_opempty_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_opempty_in_' .. getpid() .. '.txt')
  call delete('Xexp_opempty_out_' .. getpid() .. '.txt')
  call delete('.Xexp_opempty_in_' .. getpid() .. '.txt.swp')
endfunc

" A pending operator owns the buffer it started in: switching away with a
" gated :bnext while the delete-to-char pends must cancel the resume
" (ABANDON, no EXEC) and leave both buffers untouched.
func Test_normal_yield_op_buffer_switch_cancels()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_opsw_' .. getpid() .. '.log'
  let cb = 'Xexp_opsw_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['one', 'two'], 'Xexp_opsw_f1_' .. getpid() .. '.txt')
  call writefile(['axb', 'four'], 'Xexp_opsw_f2_' .. getpid() .. '.txt')
  call delete('Xexp_opsw_o1_' .. getpid() .. '.txt')
  call delete('Xexp_opsw_o2_' .. getpid() .. '.txt')
  call delete('.Xexp_opsw_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_opsw_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_opsw_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('one', term_getline(buf, 1))})

  " Make f2 the next buffer without leaving f1.
  call term_sendkeys(buf, ":badd " .. "Xexp_opsw_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  " Pending delete-to-char on f1 suspends; the gate runs :bnext only
  " after the WAIT is logged.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'df')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  " The gate really switched buffers while the operator was pending.
  call WaitForAssert({-> assert_match('axb', term_getline(buf, 1))})

  " Release with 'x': buffer 2 holds a successful search target, so only
  " the cancellation (not a failed search) can keep A's operator out of
  " B.  The validator must reject the operator's stale buffer before any
  " dispatch (exactly one ABANDON, zero EXEC), then the key deletes one
  " char fresh in buffer 2: a stale 'dfx' would delete through 'x'
  " instead.
  call term_sendkeys(buf, 'x')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'))
  " The release turn is always authorized first (RESUME); validation
  " then rejects the stale buffer (ABANDON) before any dispatch.
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))
  call assert_true(index(lines, 'EXP ABANDON')
        \ > index(lines, 'EXP RESUME'))

  " Both buffers keep their contents apart from the single fresh 'x':
  " buffer 2 lost only its first char ('axb' -> 'xb'), proving the
  " stale 'dfx' never ran there despite the successful target.
  call term_sendkeys(buf,
        \ ":call writefile(getline(1, '$'), \"" .. "Xexp_opsw_o2_" .. getpid() .. ".txt\")" . "\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_opsw_o2_' .. getpid() .. '.txt'))})
  call term_sendkeys(buf, ":b! " .. "Xexp_opsw_f1_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf,
        \ ":call writefile(getline(1, '$'), \"" .. "Xexp_opsw_o1_" .. getpid() .. ".txt\")" . "\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_opsw_o1_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['xb', 'four'], readfile('Xexp_opsw_o2_' .. getpid() .. '.txt'))
  call assert_equal(['one', 'two'], readfile('Xexp_opsw_o1_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_opsw_f1_' .. getpid() .. '.txt')
  call delete('Xexp_opsw_f2_' .. getpid() .. '.txt')
  call delete('Xexp_opsw_o1_' .. getpid() .. '.txt')
  call delete('Xexp_opsw_o2_' .. getpid() .. '.txt')
  call delete('.Xexp_opsw_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_opsw_f2_' .. getpid() .. '.txt.swp')
endfunc

" Wiping the operator's buffer while the delete-to-char pends must cancel
" the resume instead of applying the operator somewhere stale.
func Test_normal_yield_op_buffer_wipe_cancels()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_opwipe_' .. getpid() .. '.log'
  let cb = 'Xexp_opwipe_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['one', 'two'], 'Xexp_opwipe_in_' .. getpid() .. '.txt')
  call delete('Xexp_opwipe_out_' .. getpid() .. '.txt')
  call delete('.Xexp_opwipe_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_opwipe_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('one', term_getline(buf, 1))})

  " Pending delete-to-char suspends; the gate wipes the buffer only
  " after the WAIT is logged.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bwipeout'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'df')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release: resume validation must reject the wiped buffer.
  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'))
  " Authorized (RESUME) then rejected (ABANDON): never dispatched.
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))
  call assert_true(index(lines, 'EXP ABANDON')
        \ > index(lines, 'EXP RESUME'))

  " The wiped buffer is gone and the on-disk file never changed.
  call term_sendkeys(buf,
        \ ":call writefile([string(bufexists(\"" .. "Xexp_opwipe_in_" .. getpid() .. ".txt\"))],"
        \ .. " \"" .. "Xexp_opwipe_out_" .. getpid() .. ".txt\")" . "\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_opwipe_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['0'], readfile('Xexp_opwipe_out_' .. getpid() .. '.txt'))
  call assert_equal(['one', 'two'], readfile('Xexp_opwipe_in_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_opwipe_in_' .. getpid() .. '.txt')
  call delete('Xexp_opwipe_out_' .. getpid() .. '.txt')
  call delete('.Xexp_opwipe_in_' .. getpid() .. '.txt.swp')
endfunc

" A mid-command wait inside the command-line window must resume and
" execute there: no state moved, no buffer switched, so validation
" accepts the continuation (RESUME + EXEC, no ABANDON).
func Test_normal_yield_cmdwin_df_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_cmdwin_' .. getpid() .. '.log'
  call delete(log)
  call delete('Xexp_cmdwin_out_' .. getpid() .. '.txt')

  " -i NONE keeps viminfo out of it; history must be enabled explicitly
  " (it is 0 under these test settings) so the cmdwin shows exactly the
  " one entry created below.
  let buf = RunVimInTerminal('-n -i NONE',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":set history=100\<CR>")
  call TermWait(buf, 200)

  " Create one cmdline-history entry, then open the command-line window.
  call term_sendkeys(buf, ":echo \"one\"\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'q:')
  " defaults.vim's CmdWinEnter autocmd echoes a welcome message and waits
  " for a key; dismiss the prompt so the window content is visible.
  call term_sendkeys(buf, "\<CR>")
  call TermWait(buf, 200)
  call WaitForAssert({-> assert_true(len(filter(
        \ map(range(1, 10), {_, i -> term_getline(buf, i)}),
        \ 'v:val =~# ''echo "one"''')) == 1)})

  " delete-to-char inside the cmdwin suspends; release the target char.
  " Line 1 is 'set history=100' (no quote); operate on line 2.
  call term_sendkeys(buf, 'ggjdf')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call term_sendkeys(buf, '"')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  " The history line was edited in place: 'echo "' is gone.
  call WaitForAssert({-> assert_true(len(filter(
        \ map(range(1, 10), {_, i -> term_getline(buf, i)}),
        \ 'v:val =~# ''one"''')) == 1)})
  call assert_equal(0, len(filter(
        \ map(range(1, 10), {_, i -> term_getline(buf, i)}),
        \ 'v:val =~# ''echo''')))

  call term_sendkeys(buf, "\<C-C>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":call writefile(['ok'], \"" .. "Xexp_cmdwin_out_" .. getpid() .. ".txt\")" . "\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_cmdwin_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)

  only!
  call delete(log)
  call delete('Xexp_cmdwin_out_' .. getpid() .. '.txt')
endfunc

" vi\" commits to the Visual selection: a gated buffer switch drops
" Visual, then the released quote is consumed by the committed read
" and the text-object branch declines (ABANDON once, zero EXEC).
" There is no fresh reuse: the release was consumed, not left over.
func Test_normal_yield_vi_quote_visual_loss_cancels()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_viq_' .. getpid() .. '.log'
  let cb = 'Xexp_viq_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa "bbb" ccc'], 'Xexp_viq_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_viq_f2_' .. getpid() .. '.txt')
  call delete('Xexp_viq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_viq_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_viq_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_viq_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('bbb', term_getline(buf, 1))})

  " Make f2 the next buffer so the gated :bnext really switches away
  " (and thereby drops Visual).
  call term_sendkeys(buf, ":badd " .. "Xexp_viq_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  " v selects Visual; i then waits for the text-object character.
  call term_sendkeys(buf, 'vi')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the text-object char: consumed by the committed read, then
  " the branch declines before any effect (exactly one ABANDON, zero
  " EXEC, no second WAIT).
  call term_sendkeys(buf, '"')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)})
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP WAIT"')))
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))
  call assert_true(index(lines, 'EXP ABANDON')
        \ > index(lines, 'EXP RESUME'))

  call term_sendkeys(buf, ":b " .. "Xexp_viq_in_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":w! " .. "Xexp_viq_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_viq_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " Nothing was deleted: the declined vi" never consumed the selection.
  call assert_equal(['aaa "bbb" ccc'], readfile('Xexp_viq_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_viq_in_' .. getpid() .. '.txt')
  call delete('Xexp_viq_f2_' .. getpid() .. '.txt')
  call delete('Xexp_viq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_viq_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_viq_f2_' .. getpid() .. '.txt.swp')
endfunc

" v\" (register prefix) does not consume the Visual selection: the record
" excludes it from the Visual prerequisite, so the resume stays valid
" even though a gated :bnext dropped Visual meanwhile.
func Test_normal_yield_v_quote_register_valid()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vquote_' .. getpid() .. '.log'
  let cb = 'Xexp_vquote_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa "bbb" ccc'], 'Xexp_vquote_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vquote_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vquote_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vquote_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vquote_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vquote_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('bbb', term_getline(buf, 1))})

  " Make f2 the next buffer so the gated :bnext really switches away
  " (and thereby drops Visual).
  call term_sendkeys(buf, ":badd " .. "Xexp_vquote_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  " v selects Visual; " then waits for the register name.
  call term_sendkeys(buf, 'v"')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the register name: no Visual prerequisite was recorded, so
  " the resume is accepted despite Visual being gone.
  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=34 "')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":b " .. "Xexp_vquote_in_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":w! " .. "Xexp_vquote_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vquote_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The register selection ran in Normal mode (Visual was dropped), so it
  " only switched the current register: the text is unchanged.
  call assert_equal(['aaa "bbb" ccc'], readfile('Xexp_vquote_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vquote_in_' .. getpid() .. '.txt')
  call delete('Xexp_vquote_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vquote_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vquote_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vquote_f2_' .. getpid() .. '.txt.swp')
endfunc

" '@' under Visual keeps no selection state: the register read resumes
" after Visual loss and executes (empty register beeps, still EXEC).
func Test_normal_yield_v_at_visual_loss_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vat_' .. getpid() .. '.log'
  let cb = 'Xexp_vat_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa'], 'Xexp_vat_f1_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vat_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vat_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vat_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vat_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vat_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vat_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'v@')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=64 nchar=97"')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":b " .. "Xexp_vat_f1_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":w! " .. "Xexp_vat_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vat_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaa'], readfile('Xexp_vat_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vat_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vat_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vat_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vat_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vat_f2_' .. getpid() .. '.txt.swp')
endfunc

" CTRL-\ under Visual ends Visual mode itself: no selection is
" consumed, so the read resumes after Visual loss and executes.
func Test_normal_yield_v_ctrl_bsl_visual_loss_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vbsl_' .. getpid() .. '.log'
  let cb = 'Xexp_vbsl_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa'], 'Xexp_vbsl_f1_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vbsl_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vbsl_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vbsl_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vbsl_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vbsl_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vbsl_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'v')
  call TermWait(buf, 200)
  " Queue the CTRL-\ through the command line: a raw CTRL-\ byte on
  " the pty is the QUIT character (SIGQUIT) and would kill the target.
  call term_sendkeys(buf, ":call feedkeys(\"\\<C-\\>\", 'n')\<CR>")
  call TermWait(buf, 200)
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  call term_sendkeys(buf, "\<C-N>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=28 nchar=14"')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":b " .. "Xexp_vbsl_f1_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":w! " .. "Xexp_vbsl_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vbsl_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaa'], readfile('Xexp_vbsl_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vbsl_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vbsl_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vbsl_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vbsl_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vbsl_f2_' .. getpid() .. '.txt.swp')
endfunc

" Visual replace commits to the selection: ending Visual while 'vr'
" waits must cancel the resume; the released key runs fresh instead.
func Test_normal_yield_vr_visual_loss_cancels()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vr_' .. getpid() .. '.log'
  let cb = 'Xexp_vr_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_vr_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vr_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vr_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vr_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vr_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vr_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vr_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  " A nested :normal cannot reliably mutate Visual from a timer while
  " WAITed, so the loss comes from a buffer switch (same evidence: a
  " committed selection-consuming read resumes against a gone
  " selection).
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vr')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the replace char: Visual is gone, so resume must cancel.
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))
  call assert_true(index(lines, 'EXP ABANDON')
        \ > index(lines, 'EXP RESUME'))

  call term_sendkeys(buf, ":w! " .. "Xexp_vr_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vr_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The cancelled replace never touched either buffer (the fresh 'w'
  " only moved in buffer 2, where the resume ran).
  call assert_equal(['FFF'], readfile('Xexp_vr_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vr_in_' .. getpid() .. '.txt')
  call delete('Xexp_vr_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vr_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vr_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vr_f2_' .. getpid() .. '.txt.swp')
endfunc

" A Visual character search is a cursor motion: ending Visual while
" 'vf' waits does not stop the resumed search, which runs plain
" without the selection and beeps on failure.
func Test_normal_yield_vf_visual_loss_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vf_' .. getpid() .. '.log'
  let cb = 'Xexp_vf_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_vf_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vf_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vf_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vf_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vf_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vf_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vf_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  " A nested :normal cannot reliably mutate Visual from a timer while
  " WAITed, so the loss comes from a buffer switch (same evidence: a
  " selection-extending read resumes against a gone selection).
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vf')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the search char: the motion resumes and completes
  " (EXEC cmd=102 nchar=119) without the selection; nothing cancels.
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=102 nchar=119"')) == 1)})
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_vf_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vf_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The plain search found no 'w' and changed nothing.
  call assert_equal(['FFF'], readfile('Xexp_vf_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vf_in_' .. getpid() .. '.txt')
  call delete('Xexp_vf_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vf_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vf_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vf_f2_' .. getpid() .. '.txt.swp')
endfunc

" A selection-independent 'z' scroll suffix resumes without the
" selection: suspend 'vz', drop Visual, release 't'.  The scroll runs
" without cancelling.
func Test_normal_yield_vz_visual_loss_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vz_' .. getpid() .. '.log'
  let cb = 'Xexp_vz_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_vz_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vz_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vz_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vz_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vz_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vz_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vz_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vz')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the scroll char: the undecided 'z' prerequisite allows the
  " resume (EXEC cmd=122 nchar=116), nothing cancels.
  call term_sendkeys(buf, 't')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=122 nchar=116"')) == 1)})
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_vz_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vz_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " zt scrolls only: the text is unchanged.
  call assert_equal(['FFF'], readfile('Xexp_vz_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vz_in_' .. getpid() .. '.txt')
  call delete('Xexp_vz_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vz_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vz_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vz_f2_' .. getpid() .. '.txt.swp')
endfunc

" A bracket motion is a cursor motion: suspend 'v[', drop Visual via
" buffer switch, release '('.  The motion completes plain without the
" selection; nothing cancels.
func Test_normal_yield_v_bracket_visual_loss_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vbr_' .. getpid() .. '.log'
  let cb = 'Xexp_vbr_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_vbr_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vbr_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vbr_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vbr_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vbr_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vbr_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vbr_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'v[')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the bracket char: the motion resumes and completes
  " (EXEC cmd=91 nchar=40) without the selection; nothing cancels.
  call term_sendkeys(buf, '(')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=91 nchar=40"')) == 1)})
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_vbr_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vbr_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " [( only moves: the text is unchanged.
  call assert_equal(['FFF'], readfile('Xexp_vbr_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vbr_in_' .. getpid() .. '.txt')
  call delete('Xexp_vbr_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vbr_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vbr_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vbr_f2_' .. getpid() .. '.txt.swp')
endfunc

" A re-yielded mark motion is still a cursor motion: suspend 'vg'
" with Visual loss (first wait allows the resume), deliver the quote
" as the second character so 'g''' re-suspends for the mark, then
" release.  The plain jump completes without the selection.
func Test_normal_yield_vg_quote_reyield_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vgq_' .. getpid() .. '.log'
  let cb = 'Xexp_vgq_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['qqq', 'www'], 'Xexp_vgq_f1_' .. getpid() .. '.txt')
  call writefile(['aaa', 'bbb'], 'Xexp_vgq_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgq_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgq_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vgq_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('qqq', term_getline(buf, 1))})
  call term_sendkeys(buf, ":e " .. "Xexp_vgq_f2_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vg')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the quote: the committed read takes the second character,
  " then re-suspends for the mark (WAIT#2).  This motion needs no
  " selection, even though Visual was active when it started.
  call term_sendkeys(buf, "'")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)}, 15000)
  call TermWait(buf, 300)
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  " Release the mark character: the motion completes
  " (EXEC cmd=103 nchar=39) without the selection; nothing cancels.
  " ('w' is a valid mark name, and would run fresh as a harmless
  " motion if anything were left over.)
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=39"')) == 1)}, 15000)
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(2, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_vgq_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vgq_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The plain mark jump (unset mark beeps) changed nothing.
  call assert_equal(['qqq', 'www'], readfile('Xexp_vgq_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vgq_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vgq_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgq_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgq_f2_' .. getpid() .. '.txt.swp')
endfunc

" Segmentation invariance for vgrx with Visual loss.  Runs the three
" layouts back-to-back in one test: vg | r | x (split), vg | rx-queued
" (the gate queues both suffix keys while WAITed), and vgr | x (the gate
" queues atomically so the first suspension is at the third-char read).
" All three must end in the same observable state: line 1 becomes "qq"
" (exactly one q deleted by the fresh x), line 2 stays "www", the
" replacement buffer is untouched, no committed-x leaked early, the
" unnamed register is empty, and the gate-timer event ordering is
" identical up to the WAIT-count prefix.  A single shared helper per
" layout drives setup + run + collect; the comparison runs once at
" the end so the assertions are not order-dependent.
func s:VgrxLayoutSnapshot(layout)
  let pid = getpid()
  let log = getcwd() .. '/Xexp_vgrx_' .. a:layout .. '_' .. pid .. '.log'
  let cb = 'Xexp_vgrx_' .. a:layout .. '_cb_' .. pid .. '.txt'
  let state = getcwd() .. '/Xexp_vgrx_' .. a:layout .. '_state_' .. pid .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(state)
  call writefile(['qqq', 'www'], 'Xexp_vgrx_' .. a:layout .. '_f1_' .. pid .. '.txt')
  call writefile(['aaa', 'bbb'], 'Xexp_vgrx_' .. a:layout .. '_f2_' .. pid .. '.txt')
  call delete('Xexp_vgrx_' .. a:layout .. '_out_' .. pid .. '.txt')
  call delete('.Xexp_vgrx_' .. a:layout .. '_f1_' .. pid .. '.txt.swp')
  call delete('.Xexp_vgrx_' .. a:layout .. '_f2_' .. pid .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vgrx_' .. a:layout .. '_f1_' .. pid .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('qqq', term_getline(buf, 1))})
  call term_sendkeys(buf, ":e Xexp_vgrx_" .. a:layout .. "_f2_" .. pid .. ".txt\<CR>")
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":let @a = 'sentinel'\<CR>")
  if a:layout == 'split'
    " The gate only kills Visual and switches buffers; the suffix
    " arrives one key at a time after each WAIT.
    call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
    call TermWait(buf, 200)
    call term_sendkeys(buf, 'v"ag')
    call WaitForAssert({-> assert_true(filereadable(log)
          \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
    call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
    call term_sendkeys(buf, 'r')
    call WaitForAssert({-> assert_true(len(filter(readfile(log),
          \ 'v:val =~# "^EXP WAIT"')) == 2)}, 15000)
    call term_sendkeys(buf, 'x')
  elseif a:layout == 'queued'
    " The gate queues both suffix keys while WAITed so the resume
    " consumes them without re-suspending.
    call term_sendkeys(buf, s:GateWaitKeys(log, cb,
          \ "bnext | call feedkeys('rx', 'n')"))
    call TermWait(buf, 200)
    call term_sendkeys(buf, 'v"ag')
    call WaitForAssert({-> assert_true(filereadable(log)
          \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
    call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
    call term_sendkeys(buf, 'x')
  elseif a:layout == 'extra'
    " The gate queues 'v"agr' atomically so the first (and only)
    " suspension waits for the third char; the trailing x completes
    " the declined suffix.
    call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
    call TermWait(buf, 200)
    call term_sendkeys(buf, ":call feedkeys('v\"agr', 'n')\<CR>")
    call WaitForAssert({-> assert_true(filereadable(log)
          \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
    call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
    call term_sendkeys(buf, 'x')
  endif
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)}, 15000)
  if a:layout != 'queued'
    " In split and extra-first layouts this x is deliberately fresh,
    " after the committed x was declined.  In the queued layout the
    " wake x sent above remains fresh after the queued rx suffix.
    call term_sendkeys(buf, 'x')
  endif
  call WaitForAssert({-> assert_match('^qq\s*$', term_getline(buf, 1))})
  call term_sendkeys(buf, s:VgrxStateKeys(state))
  call WaitForAssert({-> assert_true(filereadable(state))})
  call term_sendkeys(buf, ":w! Xexp_vgrx_" .. a:layout .. "_out_" .. pid .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vgrx_' .. a:layout .. '_out_' .. pid .. '.txt'))})
  call StopVimInTerminal(buf)

  let log_lines = readfile(log)
  let out_lines = readfile('Xexp_vgrx_' .. a:layout .. '_out_' .. pid .. '.txt')
  let repl_lines = readfile('Xexp_vgrx_' .. a:layout .. '_f2_' .. pid .. '.txt')
  let state_lines = readfile(state)
  only!
  return [log_lines, out_lines, repl_lines, state_lines]
endfunc

func s:VgrxAssertSnapshotCommon(log_lines, out_lines,
      \ repl_lines, state_lines)
  " The split layout re-yields once (WAIT#2 before the replace char
  " arrives), the queued and extra layouts consume the whole suffix
  " in one resume (single WAIT).  The first WAIT/COUNTERS/RESUME
  " triplet is the prefix 'v' abandonment; the event surface under
  " test (the resumed-read slice) is what each layout must match.
  call assert_equal(['qq', 'www'], a:out_lines)
  call assert_equal(['aaa', 'bbb'], a:repl_lines)
  " getchar(1): the committed x was consumed by the dispatch that
  " declined; no input pending.  mode(1): no leftover operator or
  " Visual.  @a sentinel preserved.
  call assert_equal('0', a:state_lines[0])
  call assert_equal('n', a:state_lines[1])
  call assert_equal("'sentinel'", a:state_lines[3])
  call assert_equal('EXP WAIT deadline=1', a:log_lines[0])
  call assert_equal(1, len(filter(copy(a:log_lines),
        \ 'v:val =~# "^EXP ABANDON"')))
endfunc

func Test_normal_yield_vgrx_segmented_equivalence()
  CheckRunVimInTerminal

  " Run the three layouts sequentially in one test body.  Each layout
  " runs in its own RunVimInTerminal instance with its own log/cb/state
  " files; per-layout post-conditions are checked individually, then
  " the event slices are compared.  The split layout's log has an
  " extra WAIT/COUNTERS/RESUME triplet for the r read; strip that
  " triplet so the comparison surface is the resumed-read slice.
  let [log1, out1, repl1, state1] = s:VgrxLayoutSnapshot('split')
  let [log2, out2, repl2, state2] = s:VgrxLayoutSnapshot('queued')
  let [log3, out3, repl3, state3] = s:VgrxLayoutSnapshot('extra')

  call s:VgrxAssertSnapshotCommon(log1, out1, repl1, state1)
  call s:VgrxAssertSnapshotCommon(log2, out2, repl2, state2)
  call s:VgrxAssertSnapshotCommon(log3, out3, repl3, state3)

  " Equivalence: under each layout's prefix WAIT the resumed-read
  " event slice must match exactly.  The split layout's extra
  " triplet precedes the resumed-read slice.
  let split_tail = log1[3 :]
  let queued_tail = log2
  let extra_tail = log3
  call assert_equal(state1, state2,
        \ 'split/queued state mismatch: '
        \ .. string(state1) .. ' vs ' .. string(state2))
  call assert_equal(state1, state3,
        \ 'split/extra state mismatch: '
        \ .. string(state1) .. ' vs ' .. string(state3))
  call assert_equal(out1, out2)
  call assert_equal(out1, out3)
  call assert_equal(repl1, repl2)
  call assert_equal(repl1, repl3)
  call assert_equal(split_tail, queued_tail,
        \ 'split/queued event tail mismatch: '
        \ .. string(split_tail) .. ' vs ' .. string(queued_tail))
  call assert_equal(split_tail, extra_tail,
        \ 'split/extra event tail mismatch: '
        \ .. string(split_tail) .. ' vs ' .. string(extra_tail))

  call delete('Xexp_vgrx_split_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vgrx_split_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgrx_split_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgrx_split_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgrx_split_f2_' .. getpid() .. '.txt.swp')
  call delete('Xexp_vgrx_queued_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vgrx_queued_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgrx_queued_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgrx_queued_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgrx_queued_f2_' .. getpid() .. '.txt.swp')
  call delete('Xexp_vgrx_extra_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vgrx_extra_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgrx_extra_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgrx_extra_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgrx_extra_f2_' .. getpid() .. '.txt.swp')
endfunc

" 'va' commits to the selection like 'vi': ending Visual while the
" text-object read waits must cancel the resume.
func Test_normal_yield_va_visual_loss_cancels()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_va_' .. getpid() .. '.log'
  let cb = 'Xexp_va_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_va_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_va_f2_' .. getpid() .. '.txt')
  call delete('Xexp_va_out_' .. getpid() .. '.txt')
  call delete('.Xexp_va_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_va_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_va_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_va_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'va')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the object char: Visual is gone, so resume must cancel.
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))
  call assert_true(index(lines, 'EXP ABANDON')
        \ > index(lines, 'EXP RESUME'))

  call term_sendkeys(buf, ":w! " .. "Xexp_va_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_va_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The cancelled text object never consumed anything.
  call assert_equal(['FFF'], readfile('Xexp_va_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_va_in_' .. getpid() .. '.txt')
  call delete('Xexp_va_f2_' .. getpid() .. '.txt')
  call delete('Xexp_va_out_' .. getpid() .. '.txt')
  call delete('.Xexp_va_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_va_f2_' .. getpid() .. '.txt.swp')
endfunc

" A Visual mark motion is a cursor motion: ending Visual while
" 'v''' waits does not stop the resumed jump, which runs plain.
func Test_normal_yield_v_mark_visual_loss_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vtick_' .. getpid() .. '.log'
  let cb = 'Xexp_vtick_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_vtick_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vtick_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vtick_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vtick_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vtick_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vtick_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vtick_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, "v'")
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the mark name: the motion resumes and completes
  " (EXEC cmd=39 nchar=119) without the selection; nothing cancels.
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=39 nchar=119"')) == 1)})
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_vtick_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vtick_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The plain mark jump (unset mark beeps) changed nothing.
  call assert_equal(['FFF'], readfile('Xexp_vtick_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vtick_in_' .. getpid() .. '.txt')
  call delete('Xexp_vtick_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vtick_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vtick_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vtick_f2_' .. getpid() .. '.txt.swp')
endfunc

" A command committed to a Visual selection at the operator-start
" branch: suspend 'vgq', the callback ends Visual and switches to a
" replacement buffer, and the released 'q' must decline before any
" operator state is established (else the later motion would format
" unrelated text).  The fresh motion proves no operator leaked, and
" the replacement buffer's LIVE state is unchanged.
func Test_normal_yield_vgq_visual_loss_declines()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vgqq_' .. getpid() .. '.log'
  let cb = 'Xexp_vgqq_cb_' .. getpid() .. '.txt'
  let state = 'Xexp_vgqq_state_' .. getpid() .. '.txt'
  let live = 'Xexp_vgqq_live_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call writefile(['aaaa bbbb cccc', 'dddd eeee ffff'],
	    \ 'Xexp_vgqq_f1_' .. getpid() .. '.txt')
  call writefile(['aaaa bbbb cccc'],
	    \ 'Xexp_vgqq_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgqq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgqq_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgqq_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vgqq_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaaa bbbb cccc', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vgqq_f2_" .. getpid() .. ".txt\<CR>")
  call term_sendkeys(buf, ":set textwidth=10\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | call writefile([mode(1), "
        \ .. "string(getbufline(bufnr('%'), 1, '$'))], '" .. state .. "')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vg')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " The callback really ended Visual and switched to the live
  " replacement buffer before the resume.
  call assert_equal(['n', "['aaaa bbbb cccc']"], readfile(state))

  " Release 'q': the committed Visual context vanished, so the
  " format operator must not pend.
  call term_sendkeys(buf, 'q')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)}, 15000)
  call TermWait(buf, 300)
  let lines = readfile(log)
  " Correct order, exactly once, no executing marker.
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', 'EXP ABANDON'], lines)

  " The fresh motion proves no leaked operator: a format over the
  " motion would visibly rewrap the replacement buffer.
  call term_sendkeys(buf, 'w')
  call TermWait(buf, 500)
  call term_sendkeys(buf, ":call writefile([string(getbufline("
        \ .. "bufnr('Xexp_vgqq_f2_" .. getpid() .. ".txt'), 1, '$'))], '"
        \ .. live .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(live))})
  call assert_equal("['aaaa bbbb cccc']", readfile(live)[0])

  call term_sendkeys(buf, ":w! " .. "Xexp_vgqq_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vgqq_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaaa bbbb cccc'],
	    \ readfile('Xexp_vgqq_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call delete('Xexp_vgqq_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vgqq_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgqq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgqq_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgqq_f2_' .. getpid() .. '.txt.swp')
endfunc

" A live committed Visual operator still executes against its
" selection: suspend 'Vgq' with an intact selection, release 'q',
" and the format runs immediately over the linewise selection.
func Test_normal_yield_vgq_visual_loss_valid_executes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vgqv_' .. getpid() .. '.log'
  let cb = 'Xexp_vgqv_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaaa bbbb cccc', 'dddd eeee ffff'],
	    \ 'Xexp_vgqv_in_' .. getpid() .. '.txt')
  call delete('Xexp_vgqv_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgqv_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vgqv_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaaa bbbb cccc', term_getline(buf, 1))})
  call term_sendkeys(buf, ":set textwidth=10\<CR>")
  call TermWait(buf, 200)

  " Harmless mutation: the selection stays live.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "call writefile(['CB'], '" .. cb .. "')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'Vg')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  call term_sendkeys(buf, 'q')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=113"')) == 1)}, 15000)
  call TermWait(buf, 500)

  call term_sendkeys(buf, ":w! " .. "Xexp_vgqv_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vgqv_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The selection's line wrapped at textwidth 10; the unaffected
  " following line stays untouched.
  call assert_equal(['aaaa bbbb', 'cccc', 'dddd eeee ffff'],
	    \ readfile('Xexp_vgqv_out_' .. getpid() .. '.txt'))
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vgqv_in_' .. getpid() .. '.txt')
  call delete('Xexp_vgqv_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgqv_in_' .. getpid() .. '.txt.swp')
endfunc

" 'gw' is the same operator-start shape as 'gq': the vanished Visual
" context must decline before pending OP_FORMAT2 on unrelated text.
func Test_normal_yield_vgw_visual_loss_declines()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vgw_' .. getpid() .. '.log'
  let cb = 'Xexp_vgw_cb_' .. getpid() .. '.txt'
  let state = 'Xexp_vgw_state_' .. getpid() .. '.txt'
  let live = 'Xexp_vgw_live_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call writefile(['aaaa bbbb cccc', 'dddd eeee ffff'],
	    \ 'Xexp_vgw_f1_' .. getpid() .. '.txt')
  call writefile(['aaaa bbbb cccc'],
	    \ 'Xexp_vgw_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgw_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgw_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgw_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vgw_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaaa bbbb cccc', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vgw_f2_" .. getpid() .. ".txt\<CR>")
  call term_sendkeys(buf, ":set textwidth=10\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | call writefile([mode(1), "
        \ .. "string(getbufline(bufnr('%'), 1, '$'))], '" .. state .. "')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vg')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call assert_equal(['n', "['aaaa bbbb cccc']"], readfile(state))

  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)}, 15000)
  call TermWait(buf, 300)
  let lines = readfile(log)
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', 'EXP ABANDON'], lines)

  call term_sendkeys(buf, 'w')
  call TermWait(buf, 500)
  call term_sendkeys(buf, ":call writefile([string(getbufline("
        \ .. "bufnr('Xexp_vgw_f2_" .. getpid() .. ".txt'), 1, '$'))], '"
        \ .. live .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(live))})
  call assert_equal("['aaaa bbbb cccc']", readfile(live)[0])

  call term_sendkeys(buf, ":w! " .. "Xexp_vgw_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vgw_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaaa bbbb cccc'],
	    \ readfile('Xexp_vgw_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call delete('Xexp_vgw_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vgw_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgw_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgw_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgw_f2_' .. getpid() .. '.txt.swp')
endfunc

" 'g@' with a recording 'operatorfunc': after the committed selection
" is dropped, the invocation never runs anywhere, and the motion
" proves no operator was left pending.
func Test_normal_yield_vgat_visual_loss_declines()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vgat_' .. getpid() .. '.log'
  let cb = 'Xexp_vgat_cb_' .. getpid() .. '.txt'
  let state = 'Xexp_vgat_state_' .. getpid() .. '.txt'
  let live = 'Xexp_vgat_live_' .. getpid() .. '.txt'
  let oprec = 'Xexp_vgat_oprec_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call delete(oprec)
  call writefile(['aaaa bbbb cccc', 'dddd eeee ffff'],
	    \ 'Xexp_vgat_f1_' .. getpid() .. '.txt')
  call writefile(['aaaa bbbb cccc'],
	    \ 'Xexp_vgat_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgat_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgat_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgat_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vgat_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaaa bbbb cccc', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vgat_f2_" .. getpid() .. ".txt\<CR>")
  call term_sendkeys(buf, ":function! g:Oprec_" .. getpid()
        \ .. "(...) | call writefile([string(bufnr('%')), "
        \ .. "string(getpos('.'))], '" .. oprec .. "') | endfunction\<CR>")
  call term_sendkeys(buf, ":set operatorfunc=g:Oprec_" .. getpid() .. "\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | call writefile([mode(1), "
        \ .. "string(getbufline(bufnr('%'), 1, '$'))], '" .. state .. "')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vg')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call assert_equal(['n', "['aaaa bbbb cccc']"], readfile(state))

  call term_sendkeys(buf, '@')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)}, 15000)
  call TermWait(buf, 300)
  let lines = readfile(log)
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', 'EXP ABANDON'], lines)

  " The motion proves no operator leaked: the operatorfunc would
  " record its invocation (buffer and range).
  call term_sendkeys(buf, 'w')
  call TermWait(buf, 500)
  call assert_false(filereadable(oprec), 'operatorfunc invoked')
  call term_sendkeys(buf, ":call writefile([string(getbufline("
        \ .. "bufnr('Xexp_vgat_f2_" .. getpid() .. ".txt'), 1, '$'))], '"
        \ .. live .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(live))})
  call assert_equal("['aaaa bbbb cccc']", readfile(live)[0])

  call term_sendkeys(buf, ":w! " .. "Xexp_vgat_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vgat_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaaa bbbb cccc'],
	    \ readfile('Xexp_vgat_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call delete(oprec)
  call delete('Xexp_vgat_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vgat_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vgat_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vgat_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vgat_f2_' .. getpid() .. '.txt.swp')
endfunc

" 'zy' pends a yank: the vanished Visual context must decline before
" the operator would yank unrelated text into the unnamed register.
func Test_normal_yield_vzy_visual_loss_declines()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vzy_' .. getpid() .. '.log'
  let cb = 'Xexp_vzy_cb_' .. getpid() .. '.txt'
  let state = 'Xexp_vzy_state_' .. getpid() .. '.txt'
  let live = 'Xexp_vzy_live_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call writefile(['aaa', 'bbb'], 'Xexp_vzy_f1_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vzy_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vzy_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vzy_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vzy_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vzy_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vzy_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | call writefile([mode(1), "
        \ .. "string(getreg(nr2char(34))), "
        \ .. "string(getbufline(bufnr('%'), 1, '$'))], '" .. state .. "')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vz')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  " Replacement buffer live, Normal mode, empty unnamed register.
  call assert_equal(['n', "''", "['FFF']"], readfile(state))

  call term_sendkeys(buf, 'y')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)}, 15000)
  call TermWait(buf, 300)
  let lines = readfile(log)
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', 'EXP ABANDON'], lines)

  " The motion proves no leaked yank: the unnamed register must not
  " have picked up the replacement buffer's text.
  call term_sendkeys(buf, 'w')
  call TermWait(buf, 500)
  call term_sendkeys(buf, ":call writefile([string(getreg(nr2char(34))), "
        \ .. "string(getbufline(bufnr('Xexp_vzy_f2_"
        \ .. getpid() .. ".txt'), 1, '$'))], '" .. live .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(live))})
  call assert_equal(["''", "['FFF']"], readfile(live))

  call term_sendkeys(buf, ":w! " .. "Xexp_vzy_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vzy_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['FFF'],
	    \ readfile('Xexp_vzy_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call delete('Xexp_vzy_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vzy_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vzy_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vzy_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vzy_f2_' .. getpid() .. '.txt.swp')
endfunc

" Escape rewrite completes before semantic validation: suspend 'vr',
" lose Visual, deliver CTRL-\ (queued, avoiding the pty QUIT byte)
" then CTRL-N.  The committed read completes far enough to rewrite to
" CTRL-\ CTRL-N, a selection-independent operation, which executes.
" No earlier guessed state may prevent that discovery.
func Test_normal_yield_vr_esc_rewrite_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vresc_' .. getpid() .. '.log'
  let cb = 'Xexp_vresc_cb_' .. getpid() .. '.txt'
  let ready = getcwd() .. '/Xexp_vresc_ready_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(ready)
  call writefile(['aaa', 'bbb'], 'Xexp_vresc_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vresc_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vresc_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vresc_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vresc_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vresc_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vresc_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  " The gate kills Visual and queues both rewrite characters; the
  " subsequent key wakes the wait if the queue did not.
  " The install writes a ready marker first, so the suspending keys
  " are never typed into a still-open command line on slow machines.
  call term_sendkeys(buf, ":call writefile(['READY'], '"
        \ .. ready .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(ready))})
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | call feedkeys(nr2char(28) .. nr2char(14), 'n')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vr')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  call term_sendkeys(buf, 'l')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=28 nchar=14"')) == 1)}, 15000)
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_vresc_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vresc_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " Ending Visual mode changes no text.
  call assert_equal(['FFF'], readfile('Xexp_vresc_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(ready)
  call delete('Xexp_vresc_in_' .. getpid() .. '.txt')
  call delete('Xexp_vresc_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vresc_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vresc_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vresc_f2_' .. getpid() .. '.txt.swp')
endfunc

" Same rewrite shape with CTRL-G, which also ends Visual mode.
func Test_normal_yield_vr_escg_rewrite_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vrescg_' .. getpid() .. '.log'
  let cb = 'Xexp_vrescg_cb_' .. getpid() .. '.txt'
  let ready = getcwd() .. '/Xexp_vrescg_ready_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(ready)
  call writefile(['aaa', 'bbb'], 'Xexp_vrescg_in_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vrescg_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vrescg_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vrescg_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vrescg_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vrescg_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vrescg_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, ":call writefile(['READY'], '"
        \ .. ready .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(ready))})
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | call feedkeys(nr2char(28) .. nr2char(7), 'n')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vr')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  call term_sendkeys(buf, 'l')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=28 nchar=7"')) == 1)}, 15000)
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_vrescg_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vrescg_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['FFF'], readfile('Xexp_vrescg_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(ready)
  call delete('Xexp_vrescg_in_' .. getpid() .. '.txt')
  call delete('Xexp_vrescg_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vrescg_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vrescg_in_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vrescg_f2_' .. getpid() .. '.txt.swp')
endfunc

" Legitimate live geometry stays valid: suspend 'viw', move the cursor
" inside the still-live Visual selection while WAITed (no loss, no
" substitution), then release.  The resume must accept and execute
" against the moved selection; exact-coordinate snapshots would wrongly
" cancel here.
func Test_normal_yield_vi_live_move_resumes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vimove_' .. getpid() .. '.log'
  let cb = 'Xexp_vimove_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaxbbxcc', 'ddeexff'], 'Xexp_vimove_in_' .. getpid() .. '.txt')
  call delete('Xexp_vimove_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vimove_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vimove_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaxbbxcc', term_getline(buf, 1))})

  " The gated cursor move fires only while WAITed and keeps Visual
  " alive in the same buffer.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ 'call cursor(1, 3)'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vi')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the object char: same live session, moved geometry, same
  " buffer, so the resume is accepted and the text object executes.
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=105 nchar=119"')) == 1)})
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  " Leave Visual (the text object keeps it active) so :w! writes the
  " whole buffer instead of the selected range.
  call term_sendkeys(buf, "\<Esc>")
  call TermWait(buf, 300)
  call term_sendkeys(buf, ":w! " .. "Xexp_vimove_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vimove_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " Selecting the inner word changes no text.
  call assert_equal(['aaxbbxcc', 'ddeexff'],
        \ readfile('Xexp_vimove_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vimove_in_' .. getpid() .. '.txt')
  call delete('Xexp_vimove_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vimove_in_' .. getpid() .. '.txt.swp')
endfunc

" Cross-buffer substitution cannot impersonate the committed selection:
" suspend 'viw', switch buffers and start a new selection there while
" WAITed, then release.  Visual is active but it is not the committed
" buffer's, so the resume must cancel.
func Test_normal_yield_visual_substitution_declines()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_vsub_' .. getpid() .. '.log'
  let cb = 'Xexp_vsub_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa'], 'Xexp_vsub_f1_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_vsub_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vsub_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vsub_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vsub_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_vsub_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_vsub_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  " Switch away (Visual dies with the buffer) and start a new
  " selection in the other buffer, all while WAITed.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | call feedkeys('v', 'x')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vi')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release the object char: a selection is active, but in a buffer
  " whose identity does not match the committed one.
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)})
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'))
  " At least one authorized resume precedes the cancel; a second one
  " may legitimately appear if the release loses a pty race with the
  " resumed read and the phase re-waits for it.
  call assert_true(len(filter(copy(lines), 'v:val =~# "^EXP RESUME"'))
        \ >= 1)
  call assert_true(index(lines, 'EXP ABANDON')
        \ > index(lines, 'EXP RESUME'))

  call term_sendkeys(buf, ":w! " .. "Xexp_vsub_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_vsub_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " Neither selection was consumed; the fresh 'w' only moved.
  call assert_equal(['FFF'], readfile('Xexp_vsub_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_vsub_f1_' .. getpid() .. '.txt')
  call delete('Xexp_vsub_f2_' .. getpid() .. '.txt')
  call delete('Xexp_vsub_out_' .. getpid() .. '.txt')
  call delete('.Xexp_vsub_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_vsub_f2_' .. getpid() .. '.txt.swp')
endfunc

" The test-only drop path (VIM_EXP_DROP_RESUME) skips resumption: the
" records stay active, the next turn cancels exactly once through the
" shared helper (ABANDON, never RESUME), and a gated callback removes
" the env var so later input resumes normally again.  The dropped
" continuation holds a pending operator plus a register prefix, so the
" cancellation must also clear that driver state: afterwards a fresh
" 'x' deletes exactly one char (a stale 'dfx' would delete through
" 'x'), and a fresh register-using sequence observes no stale
" register.
func Test_normal_yield_drop_env_abandons_then_reuses()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_drop_' .. getpid() .. '.log'
  let cb = 'Xexp_drop_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['axa', 'bbb'], 'Xexp_drop_in_' .. getpid() .. '.txt')
  call delete('Xexp_drop_out_' .. getpid() .. '.txt')
  call delete('.Xexp_drop_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_drop_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log,
        \          VIM_EXP_DROP_RESUME: '1'}})
  call WaitForAssert({-> assert_match('axa', term_getline(buf, 1))})

  " The gate clears the drop env only after the ABANDON was logged.
  call term_sendkeys(buf, s:GateAbandonKeys(log, cb,
        \ 'unlet $VIM_EXP_DROP_RESUME'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, '"adf')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  " Any fresh key makes the next turn cancel the dropped continuation.
  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  let lines = readfile(log)
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP ABANDON"')))
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP RESUME"'))
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'))

  " Fresh reuse with the drop env gone: 'x' deletes one char only.  A
  " surviving stale operator would finish 'dfx' through 'x' instead.
  call term_sendkeys(buf, 'x')
  call TermWait(buf, 300)
  " Yank line 1 into 'a', delete line 2, paste 'a': with the stale
  " register cleared the paste brings back line 1 ('xa'); a lingering
  " 'a' would have caught the delete instead ('bbb').
  call term_sendkeys(buf, '"ayy')
  call TermWait(buf, 300)
  call term_sendkeys(buf, 'j')
  call TermWait(buf, 300)
  call term_sendkeys(buf, 'dd')
  call TermWait(buf, 300)
  call term_sendkeys(buf, '"ap')
  call TermWait(buf, 300)

  call term_sendkeys(buf, ":w! " .. "Xexp_drop_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_drop_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['xa', 'xa'], readfile('Xexp_drop_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_drop_in_' .. getpid() .. '.txt')
  call delete('Xexp_drop_out_' .. getpid() .. '.txt')
  call delete('.Xexp_drop_in_' .. getpid() .. '.txt.swp')
endfunc

" Harmless context mutation must not over-validate: a callback that only
" runs :let leaves the suspended plain command valid.
func Test_normal_yield_harmless_let_stays_valid()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_harmless_' .. getpid() .. '.log'
  let cb = 'Xexp_harmless_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_harmless_in_' .. getpid() .. '.txt')
  call delete('Xexp_harmless_out_' .. getpid() .. '.txt')
  call delete('.Xexp_harmless_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_harmless_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " The gated :let timer mutates only after the WAIT is logged.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ 'let g:exp_probe = 123'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=74"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  call term_sendkeys(buf, ":w! " .. "Xexp_harmless_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_harmless_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_harmless_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_harmless_in_' .. getpid() .. '.txt')
  call delete('Xexp_harmless_out_' .. getpid() .. '.txt')
  call delete('.Xexp_harmless_in_' .. getpid() .. '.txt.swp')
endfunc

" Buffer switch without a committed dependency stays valid: a plain 'g'
" owns no buffer context, so resuming after :bnext joins in the new
" buffer.  (This shape asserted ABANDON under blanket buffer
" invalidation; the structural contract resumes it.)
func Test_normal_yield_bnext_plain_stays_valid()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_bnext_' .. getpid() .. '.log'
  let cb = 'Xexp_bnext_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['qqq', 'www'], 'Xexp_bnext_f1_' .. getpid() .. '.txt')
  call writefile(['aaa', 'bbb'], 'Xexp_bnext_f2_' .. getpid() .. '.txt')
  call delete('Xexp_bnext_out_' .. getpid() .. '.txt')
  call delete('.Xexp_bnext_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_bnext_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_bnext_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('qqq', term_getline(buf, 1))})
  call term_sendkeys(buf, ":e " .. "Xexp_bnext_f2_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " The gated buffer-switching timer fires only after the WAIT is
  " logged.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Resumes (not abandons) and joins lines in buffer 1.
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=74"')) == 1)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  call term_sendkeys(buf, ":w! " .. "Xexp_bnext_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_bnext_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['qqqwww'], readfile('Xexp_bnext_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_bnext_f1_' .. getpid() .. '.txt')
  call delete('Xexp_bnext_f2_' .. getpid() .. '.txt')
  call delete('Xexp_bnext_out_' .. getpid() .. '.txt')
  call delete('.Xexp_bnext_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_bnext_f2_' .. getpid() .. '.txt.swp')
endfunc

" Callback-queued typeahead survives invalidation exactly once: the
" timer switches buffers (killing the committed Visual selection) and
" queues 'wx' in queue-only mode while WAITed, before any
" cancellation.  The committed read consumes 'w'; after the turn
" cancels, the fresh read consumes the preserved 'x' exactly once (a
" single deletion, no stale command).  Queue-only feedkeys() just
" appends to the typebuf; only execute-mode would disturb the wait.
func Test_normal_yield_typeahead_survives_cancel_once()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_taonce_' .. getpid() .. '.log'
  let cb = 'Xexp_taonce_cb_' .. getpid() .. '.txt'
  let mark = getcwd() .. '/Xexp_taonce_x_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(mark)
  call writefile(['q', 'w', 'e'], 'Xexp_taonce_f1_' .. getpid() .. '.txt')
  call writefile(['aaa', 'bbb'], 'Xexp_taonce_f2_' .. getpid() .. '.txt')
  call delete('Xexp_taonce_out_' .. getpid() .. '.txt')
  call delete('.Xexp_taonce_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_taonce_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_taonce_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('^q$', term_getline(buf, 1))})
  call term_sendkeys(buf, ":e " .. "Xexp_taonce_f2_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  " Deletion observer: the queued 'x' executing fresh fires
  " TextChanged exactly once; the test waits for that event rather
  " than for wall time, so loaded machines cannot outrun it.
  call term_sendkeys(buf, ":autocmd TextChanged * call writefile("
        \ .. "['X'], '" .. mark .. "')\<CR>")
  call TermWait(buf, 200)

  " Queue the committed object character and then one fresh command.
  " The committed read consumes 'w' before the handler can reject the
  " lost Visual selection, leaving 'x' for the next turn.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | call feedkeys('wx', 'n')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vi')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Wake the outer wait: the turn must cancel
  " exactly once (ABANDON, no EXEC of the dead viw), then the fresh
  " read consumes the timer-queued 'x' after the committed 'w'.
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(mark))}, 15000)
  call TermWait(buf, 500)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'),
        \ 'LOG:' .. string(lines))
  call assert_true(index(lines, 'EXP ABANDON')
        \ > index(lines, 'EXP RESUME'))

  call term_sendkeys(buf, ":w! " .. "Xexp_taonce_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_taonce_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " Exactly one queued deletion: the fresh 'x' removed buffer 1's 'q'
  " line content (cursor sat at its start after the wrap), then the
  " wakeup 'w' moved without changing text.  Flushed typeahead would
  " leave 'q' intact; double execution would delete more.
  call assert_equal(['', 'w', 'e'], readfile('Xexp_taonce_out_' .. getpid() .. '.txt'),
        \ 'LOG:' .. string(readfile(log)))

  only!
  call delete(log)
  call delete(cb)
  call delete(mark)
  call delete('Xexp_taonce_f1_' .. getpid() .. '.txt')
  call delete('Xexp_taonce_f2_' .. getpid() .. '.txt')
  call delete('Xexp_taonce_out_' .. getpid() .. '.txt')
  call delete('.Xexp_taonce_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_taonce_f2_' .. getpid() .. '.txt.swp')
endfunc

" Cancellation runs exactly once and leaves reusable state: cancel a
" visual suspension, observe one ABANDON, then a fresh gJ suspends,
" resumes and executes with no second cancellation.
func Test_normal_yield_cancel_exactly_once_then_reuse()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_once_' .. getpid() .. '.log'
  let cb = 'Xexp_once_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['qqq', 'www'], 'Xexp_once_f1_' .. getpid() .. '.txt')
  call writefile(['aaa', 'bbb'], 'Xexp_once_f2_' .. getpid() .. '.txt')
  call delete('Xexp_once_out_' .. getpid() .. '.txt')
  call delete('.Xexp_once_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_once_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_once_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('qqq', term_getline(buf, 1))})
  call term_sendkeys(buf, ":e " .. "Xexp_once_f2_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " The gated buffer-switching timer fires only after the WAIT is
  " logged.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'vi')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  " The text-object read committed to the lost selection: the release
  " cancels, then runs fresh as a harmless motion.
  call term_sendkeys(buf, 'w')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)})
  call TermWait(buf, 500)

  " Fresh cycle back on line 1 (the released 'w' left the cursor on
  " line 2, where gJ has nothing to join): suspends, resumes, joins,
  " and never cancels again.
  call term_sendkeys(buf, 'gg')
  call TermWait(buf, 300)
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  call TermWait(buf, 500)
  call assert_equal(1, len(filter(readfile(log), 'v:val =~# "^EXP ABANDON"')))

  call term_sendkeys(buf, ":w! " .. "Xexp_once_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_once_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['qqqwww'], readfile('Xexp_once_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_once_f1_' .. getpid() .. '.txt')
  call delete('Xexp_once_f2_' .. getpid() .. '.txt')
  call delete('Xexp_once_out_' .. getpid() .. '.txt')
  call delete('.Xexp_once_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_once_f2_' .. getpid() .. '.txt.swp')
endfunc

" A resumed '@=' handler executing must not be advertised as
" abandoned suspended work: the expression prompt opened through
" 'cedit' runs a nested main_loop with its own driver while the
" outer normal_cmd is still on the stack.  No spurious ABANDON, no
" ABANDON+EXEC, and a later suspension still works.
func Test_normal_yield_at_eq_cedit_cmdwin()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ateq_' .. getpid() .. '.log'
  let cb = 'Xexp_ateq_cb_' .. getpid() .. '.txt'
  let cmdwin_state = getcwd() .. '/Xexp_ateq_cmdwin_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(cmdwin_state)
  call writefile(['aaa', 'bbb'], 'Xexp_ateq_in_' .. getpid() .. '.txt')
  call delete('Xexp_ateq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_ateq_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ateq_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  " Set 'cedit' from an expression so the control byte is created
  " inside the target Vim rather than parsed by term_sendkeys.
  call term_sendkeys(buf, ":call execute('set cedit=' .. nr2char(6))\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, ":autocmd CmdwinEnter * let g:cmdwinentered = 1\<CR>")
  call TermWait(buf, 200)

  " Harmless mutation: nothing edits editor state while WAITed.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "call writefile(['CB'], '" .. cb .. "')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, '@')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release '=': the expression prompt opens.  CTRL-F (cedit) then
  " opens the command-line window: a nested main_loop with its own
  " driver runs while the resumed handler is still executing.
  call term_sendkeys(buf, '=')
  call TermWait(buf, 200)
  call term_sendkeys(buf, "\<C-f>")
  call TermWait(buf, 200)
  " Type an expression that evaluates to the macro keys i, X, ESC.
  " It contains no key-notation escapes, so term_sendkeys transmits
  " the expression text literally; the real ESC leaves cmdwin Insert
  " mode, and CR closes the command-line window.
  call term_sendkeys(buf, 'inr2char(105) . nr2char(88) . nr2char(27)' .. "\<Esc>\<CR>")
  call TermWait(buf, 500)
  call term_sendkeys(buf, ":call writefile([string(get(g:, 'cmdwinentered', 0))], '"
        \ .. cmdwin_state .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(cmdwin_state))})
  call assert_equal(['1'], readfile(cmdwin_state))

  " No spurious ABANDON anywhere and exactly one EXEC for the
  " resumed '@='; the expression macro inserted X.
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'),
        \ 'LOG:' .. string(lines))
  call assert_equal(1, len(filter(copy(lines),
        \ 'v:val =~# "^EXP EXEC cmd=64 nchar=61"')), 'LOG:' .. string(lines))
  call assert_true(term_getline(buf, 1) =~# 'Xaaa', 'insertion missing')

  " later suspension still works
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)}, 15000)
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=74"')) == 1)}, 15000)

  call term_sendkeys(buf, ":w! " .. "Xexp_ateq_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ateq_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['Xaaabbb'], readfile('Xexp_ateq_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(cmdwin_state)
  call delete('Xexp_ateq_in_' .. getpid() .. '.txt')
  call delete('Xexp_ateq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_ateq_in_' .. getpid() .. '.txt.swp')
endfunc

" A bracket put's authorization must precede the editor-visible
" coladd clear: 'v[p' commits to the Visual selection, the callback
" establishes a nonzero coladd at the replacement buffer's cursor,
" and the rejected put must leave text and cursor untouched.
func Test_normal_yield_bracket_put_coladd_preserved()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_bput_' .. getpid() .. '.log'
  let cb = 'Xexp_bput_cb_' .. getpid() .. '.txt'
  let state = 'Xexp_bput_state_' .. getpid() .. '.txt'
  let live = 'Xexp_bput_live_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call writefile(['aaa'], 'Xexp_bput_f1_' .. getpid() .. '.txt')
  call writefile(['FFF'], 'Xexp_bput_f2_' .. getpid() .. '.txt')
  call delete('Xexp_bput_out_' .. getpid() .. '.txt')
  call delete('.Xexp_bput_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_bput_f2_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_bput_f1_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":badd " .. "Xexp_bput_f2_" .. getpid() .. ".txt\<CR>")
  call TermWait(buf, 200)

  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "bnext | set virtualedit=all | call setpos('.', [0, 1, 3, 2]) | call writefile([mode(1), "
        \ .. "string(col('.')), string(getpos('.')[3])], '"
        \ .. state .. "')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'v[')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  " Proven before the resume: Normal mode, callback cursor col 3
  " with coladd 2 (virtual past EOL of 'FFF').
  call assert_equal(['n', '3', '2'], readfile(state))

  call term_sendkeys(buf, 'p')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)}, 15000)
  call TermWait(buf, 300)
  let lines = readfile(log)
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', 'EXP ABANDON'], lines)

  " The rejected put preserved the callback cursor exactly.
  call term_sendkeys(buf, ":call writefile([string(col('.')), "
        \ .. "string(getpos('.')[3])], '"
        \ .. live .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(live))})
  call assert_equal(['3', '2'], readfile(live))

  call term_sendkeys(buf, ":w! " .. "Xexp_bput_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_bput_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['FFF'], readfile('Xexp_bput_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(live)
  call delete('Xexp_bput_f1_' .. getpid() .. '.txt')
  call delete('Xexp_bput_f2_' .. getpid() .. '.txt')
  call delete('Xexp_bput_out_' .. getpid() .. '.txt')
  call delete('.Xexp_bput_f1_' .. getpid() .. '.txt.swp')
  call delete('.Xexp_bput_f2_' .. getpid() .. '.txt.swp')
endfunc

" A live committed Visual selection still authorizes the bracket
" put: 'y$' fills the unnamed register, 'v[p' suspends, the harmless
" gate leaves the selection intact, and the put replaces the
" selection with the register text.
func Test_normal_yield_bracket_put_valid_executes()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_bputv_' .. getpid() .. '.log'
  let cb = 'Xexp_bputv_cb_' .. getpid() .. '.txt'
  let state = 'Xexp_bputv_state_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call delete(state)
  call writefile(['abc'], 'Xexp_bputv_in_' .. getpid() .. '.txt')
  call delete('Xexp_bputv_out_' .. getpid() .. '.txt')
  call delete('.Xexp_bputv_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_bputv_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('abc', term_getline(buf, 1))})
  call term_sendkeys(buf, 'y$')
  call TermWait(buf, 200)

  " Harmless mutation: the selection stays live.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "call writefile(['CB'], '" .. cb .. "') | call writefile("
        \ .. "[mode(1)], '" .. state .. "')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'v[')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  " The selection is still active right before the resume.
  call assert_equal('v', readfile(state)[0])

  call term_sendkeys(buf, 'p')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)}, 15000)
  call TermWait(buf, 500)

  call term_sendkeys(buf, ":w! " .. "Xexp_bputv_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_bputv_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The put replaced the selected 'a' with the yanked line.
  call assert_equal(['abcbc'],
        \ readfile('Xexp_bputv_out_' .. getpid() .. '.txt'))
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')))

  only!
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete('Xexp_bputv_in_' .. getpid() .. '.txt')
  call delete('Xexp_bputv_out_' .. getpid() .. '.txt')
  call delete('.Xexp_bputv_in_' .. getpid() .. '.txt.swp')
endfunc

" A bracket middle press consumes a Visual selection, unlike modified
" middle presses, which do_mouse() ignores.  Named register b deliberately
" differs from both the selection and the unnamed register/clipboard.
func Test_normal_yield_bracket_middle_click_visual_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr

  for button in [1, 17]
    let prefix = 'Xexp_bmouse_' .. button .. '_' .. getpid()
    let log = getcwd() .. '/' .. prefix .. '.log'
    let cb = getcwd() .. '/' .. prefix .. '_cb.txt'
    let state = prefix .. '_state.txt'
    let before = prefix .. '_before.txt'
    let script = prefix .. '_setup.vim'
    let file_a = prefix .. '_a.txt'
    let file_b = prefix .. '_b.txt'
    call writefile(['SELECTION_A tail'], file_a, 'D')
    call writefile(['BUFFER_B'], file_b, 'D')
    call delete(log)
    call delete(cb)
    call delete(state)
    call delete(before)
    call writefile([
          \ 'func BeforeFreshMouse()',
          \ '  call writefile([string(getbufline(bufnr(' .. string(file_a) .. '), 1, ''$'')), string(getbufline(bufnr(' .. string(file_b) .. '), 1, ''$'')), string(getreg(''b'')), mode(1)], ' .. string(before) .. ')',
          \ '  return ''x''',
          \ 'endfunc',
          \ 'nnoremap <expr> x BeforeFreshMouse()'], script, 'D')

    let buf = RunVimInTerminal('-n ' .. file_a,
          \ #{rows: 10,
          \   env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
    call WaitForAssert({-> assert_match('SELECTION_A tail', term_getline(buf, 1))})
    call term_sendkeys(buf, ':set hidden mouse=a ttymouse=sgr clipboard='
          \ .. ' | badd ' .. file_b
          \ .. " | call setreg('b', 'REGISTER_B', 'v')"
          \ .. " | call setreg(nr2char(34), 'UNNAMED', 'v')"
          \ .. ' | source ' .. script .. "\<CR>")
    call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
    call TermWait(buf, 200)
    call term_sendkeys(buf, '0v10l"b[')
    call WaitForAssert({-> assert_true(filereadable(log)
          \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
    call WaitForAssert({-> assert_true(filereadable(cb))})

    " SGR button 1 is middle; adding 16 makes it Ctrl-middle.  The x in
    " the same raw packet is unrelated typeahead and must survive decline.
    call ch_sendraw(job_getchannel(term_getjob(buf)),
          \ printf("\<Esc>[<%d;1;1Mx", button))
    call WaitForAssert({-> assert_true(len(filter(readfile(log),
          \ 'v:val =~# "^EXP ABANDON" || v:val =~# "^EXP EXEC"')) == 1)})
    let events = readfile(log)
    call assert_equal(['EXP WAIT deadline=1',
          \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME'], events[:2])
    if button == 1
      call assert_equal(['EXP ABANDON'], events[3:])
    else
      call assert_equal(1, len(filter(copy(events), 'v:val =~# "^EXP EXEC cmd=91 "')))
      call assert_equal([], filter(copy(events), 'v:val =~# "^EXP ABANDON"'))
    endif

    call WaitForAssert({-> assert_true(filereadable(before))})
    call assert_equal(["['SELECTION_A tail']", "['BUFFER_B']",
          \ "'REGISTER_B'", 'n'], readfile(before))

    call term_sendkeys(buf, ":call writefile([string(getbufline(bufnr('"
          \ .. file_a .. "'), 1, '$')), string(getbufline(bufnr('"
          \ .. file_b .. "'), 1, '$')), string(getreg('b')), mode(1), "
          \ .. "string(getchar(1))], '" .. state .. "')\<CR>")
    call WaitForAssert({-> assert_true(filereadable(state))})
    " Only the separate fresh x deleted B's first character.  A put from
    " register b would leave REGISTER_B text and a different cursor/result.
    call assert_equal(["['SELECTION_A tail']", "['UFFER_B']",
          \ "'REGISTER_B'", 'n', '0'], readfile(state))
    call assert_equal(events, readfile(log))
    call StopVimInTerminal(buf)
    only!
    call delete(log)
    call delete(cb)
    call delete(state)
    call delete(before)
  endfor
endfunc

" The file handler shared by [f and gf also consumes selected text; it must
" not switch to the cursor's filename after callback invalidation.
func Test_normal_yield_selected_filename_visual_loss()
  CheckRunVimInTerminal

  for command in ['[', 'g']
    let prefix = 'Xexp_vfname_' .. char2nr(command) .. '_' .. getpid()
    let log = getcwd() .. '/' .. prefix .. '.log'
    let cb = getcwd() .. '/' .. prefix .. '_cb.txt'
    let state = prefix .. '_state.txt'
    let file_a = prefix .. '_a.txt'
    let file_b = prefix .. '_b.txt'
    let selected = prefix .. '_selected.txt'
    let wrong = prefix .. '_wrong.txt'
    call writefile(['SELECTED_FILE'], selected, 'D')
    call writefile(['WRONG_FILE'], wrong, 'D')
    call writefile([selected .. ' tail'], file_a, 'D')
    call writefile([wrong], file_b, 'D')
    call delete(log)
    call delete(cb)
    call delete(state)
    let buf = RunVimInTerminal('-n ' .. file_a,
          \ #{rows: 10,
          \   env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
    call WaitForAssert({-> assert_match(selected, term_getline(buf, 1))})
    call term_sendkeys(buf, ':set hidden | badd ' .. file_b .. "\<CR>")
    call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'bnext'))
    call TermWait(buf, 200)
    call term_sendkeys(buf, '0v' .. (strlen(selected) - 1) .. 'l' .. command)
    call WaitForAssert({-> assert_true(filereadable(log)
          \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
    call WaitForAssert({-> assert_true(filereadable(cb))})
    call term_sendkeys(buf, 'f')
    call WaitForAssert({-> assert_true(len(filter(readfile(log),
          \ 'v:val =~# "^EXP ABANDON" || v:val =~# "^EXP EXEC"')) == 1)})
    let events = ['EXP WAIT deadline=1',
          \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
          \ 'EXP RESUME', 'EXP ABANDON']
    call assert_equal(events, readfile(log))
    call term_sendkeys(buf, ":call writefile([expand('%:t'), "
          \ .. "string(getbufline(bufnr('" .. file_a .. "'), 1, '$')), "
          \ .. "string(getbufline(bufnr('" .. file_b .. "'), 1, '$')), mode(1)], '"
          \ .. state .. "')\<CR>")
    call WaitForAssert({-> assert_true(filereadable(state))})
    call assert_equal([file_b, string([selected .. ' tail']),
          \ string([wrong]), 'n'], readfile(state))
    call assert_equal(events, readfile(log))
    call StopVimInTerminal(buf)
    only!
    call delete(log)
    call delete(cb)
    call delete(state)
  endfor
endfunc

" Common loss fixture for the exhausted selection-text/editing consumers.
" A normal-mode expression mapping snapshots state BEFORE the unrelated x;
" entering Insert/Replace by mistake cannot satisfy that observation.
func s:VisualConsumerLoss(kind, command, suffix)
  let prefix = 'Xexp_vconsumer_' .. a:kind .. '_' .. char2nr(a:suffix[0]) .. '_' .. getpid()
  let log = getcwd() .. '/' .. prefix .. '.log'
  let cb = getcwd() .. '/' .. prefix .. '_cb.txt'
  let ready = getcwd() .. '/' .. prefix .. '_ready.txt'
  let before = prefix .. '_before.txt'
  let after = prefix .. '_after.txt'
  let baseline = prefix .. '_baseline.txt'
  let script = prefix .. '_setup.vim'
  let file_a = prefix .. '_a.txt'
  let file_b = prefix .. '_b.txt'
  let words = prefix .. '_words.txt'
  " Underscores in the output basename denote spell regions (E751).
  let dict = substitute(prefix, '_', '', 'g') .. '.spl'
  let tags = prefix .. '_tags'
  let wanted = prefix .. '_wanted.txt'
  let wrong = prefix .. '_wrong.txt'
  let runtime = prefix .. '_runtime'
  let menu = prefix .. '_menu.txt'
  let selected = a:kind == 'tag' ? 'wanted_tag'
        \ : a:kind =~# '^spell' ? 'alphx' : a:kind == 'addsub' ? '100' : 'AAAA'
  let cursorword = a:kind == 'tag' ? 'other_tag'
        \ : a:kind =~# '^spell' ? 'betx' : a:kind == 'addsub' ? '900' : 'BBBBB'
  let b_lines = [cursorword]
  if a:kind =~# '^at'
    call add(b_lines, 'KEEP_B')
  endif
  call writefile([selected], file_a, 'D')
  call writefile(b_lines, file_b, 'D')
  call delete(log)
  call delete(cb)
  call delete(ready)
  call delete(before)
  call delete(after)
  call delete(baseline)
  call delete(menu)
  let lines = [
        \ 'set hidden',
        \ 'badd ' .. file_b,
        \ 'call bufload(bufnr(' .. string(file_b) .. '))',
        \ 'func ConsumerState()',
        \ '  let state = {''file'': expand(''%:t''), ''a'': getbufline(bufnr(' .. string(file_a) .. '), 1, ''$''), ''b'': getbufline(bufnr(' .. string(file_b) .. '), 1, ''$''), ''mode'': mode(1), ''cursor'': getpos(''.'')}',
        \ a:kind =~# '^spell' ? '  let state.words = [spellbadword(' .. string(selected) .. ')[1], spellbadword(' .. string(cursorword) .. ')[1]]' : '',
        \ index(['gv', 'gn', 'select', 'info', 'atcolon', 'atrepeat'], a:kind) >= 0 || a:kind =~# '^rightmouse_' ? '  let state.pending = getchar(1)' : '',
        \ a:kind == 'info' ? '  let state.message = v:statusmsg' : '',
        \ '  return state',
        \ 'endfunc',
        \ 'func BeforeConsumerX()',
        \ '  call writefile([json_encode(ConsumerState())], ' .. string(before) .. ')',
        \ '  return ''x''',
        \ 'endfunc',
        \ 'nnoremap <expr> x BeforeConsumerX()']
  if a:kind == 'tag'
    call writefile(['WANTED_TARGET'], wanted, 'D')
    call writefile(['WRONG_TARGET'], wrong, 'D')
    call writefile(["!_TAG_FILE_SORTED\t0\t/unsorted/",
          \ "wanted_tag\t" .. wanted .. "\t1",
          \ "other_tag\t" .. wrong .. "\t1"], tags, 'D')
    call add(lines, 'set tags=' .. tags)
  elseif a:kind =~# '^spell'
    call writefile(['alpha', 'beta'], words, 'D')
    call add(lines, 'silent mkspell! ' .. dict .. ' ' .. words)
    call add(lines, 'set spelllang=' .. dict .. ' spellsuggest=best spell')
    call add(lines, 'call setbufvar(bufnr(' .. string(file_b) .. '), ''&spelllang'', ' .. string(dict) .. ')')
    if a:kind == 'spellundo'
      call add(lines, 'silent spellgood! ' .. cursorword)
    endif
  elseif a:kind == 'gi'
    " '^ is read-only to setpos(); establish it through a real no-text
    " Insert session, then restore B's cursor before the pending command.
    call extend(lines, ['buffer ' .. file_b,
          \ 'execute "normal! 03li\<Esc>"',
          \ 'call assert_equal([0, 1, 4, 0], getpos(nr2char(39) .. ''^''))',
           \ 'normal! 0', 'buffer ' .. file_a])
  elseif a:kind == 'gv'
    call extend(lines, [printf('buffer %s', file_b),
          \ 'execute "normal! 0v2l\<Esc>"', 'normal! 0',
          \ printf('buffer %s', file_a),
          \ 'execute "normal! 0v\<Esc>"', 'normal! 0'])
  elseif a:kind == 'gn'
    call extend(lines, ['let @/ = ''BBB''',
          \ 'set selection=inclusive selectmode= wrapscan'])
  elseif a:kind =~# '^at'
    call extend(lines, [printf('buffer %s', file_b),
          \ 'execute "normal! GV\<Esc>"', 'normal! gg0',
          \ printf('buffer %s', file_a)])
  elseif a:kind =~# '^rightmouse_'
    call add(lines, printf('set mouse=a ttymouse=sgr mousemodel=%s selection=inclusive selectmode= clipboard=', substitute(a:kind, '^rightmouse_', '', '')))
    if a:kind =~# '^rightmouse_popup'
      call extend(lines, ['silent! aunmenu PopUp',
            \ printf('autocmd MenuPopup * call writefile([expand(''<amatch>'')], %s)', string(menu))])
    endif
  endif
  call add(lines, 'call writefile([json_encode(ConsumerState())], ' .. string(baseline) .. ')')
  if a:kind == 'spellinit'
    call mkdir(runtime .. '/spell', 'p')
    call extend(lines, ['silent! set nospell spelllang=xq',
          \ 'set runtimepath^=' .. runtime,
          \ 'func SpellSwitch()',
          \ '  if filereadable(' .. string(log) .. ') && len(filter(readfile(' .. string(log) .. '), ''v:val ==# "EXP RESUME"'')) == 1',
          \ '    call writefile(readfile(' .. string(dict) .. ', ''b''), ' .. string(runtime .. '/spell/xq.utf-8.spl') .. ', ''b'')',
          \ '    execute "normal! \<Esc>"',
          \ '    call cursor(1, 1)',
          \ '    call writefile([''CB''], ' .. string(cb) .. ')',
          \ '  endif',
          \ 'endfunc', 'autocmd SpellFileMissing xq call SpellSwitch()'])
  endif
  call writefile(lines, script, 'D')
  let buf = RunVimInTerminal('-n ' .. file_a,
        \ #{rows: 10, env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match(selected, term_getline(buf, 1))})
  call term_sendkeys(buf, ':source ' .. script .. "\<CR>")
  call WaitForAssert({-> assert_true(filereadable(baseline))})
  if a:kind =~# '^spell'
      call assert_equal(['bad', a:kind == 'spellundo' ? '' : 'bad'],
          \ json_decode(readfile(baseline)[0]).words, readfile(baseline)[0])
  endif
  let mutation = 'bnext'
  if a:kind == 'atrepeat'
    call term_sendkeys(buf, ":echo 'PREP'\<CR>@:")
    call TermWait(buf, 200)
    call term_sendkeys(buf, printf(":call delete(%s) | call writefile(['PREP'], %s)\<CR>", string(log), string(ready)))
    call WaitForAssert({-> assert_true(filereadable(ready))})
  endif
  if a:kind == 'spellundo'
    " Entry is valid; mutate only while the handler's third-char read blocks.
    call term_sendkeys(buf, ":let g:GateR = {t -> filereadable('" .. cb
          \ .. "') ? 0 : (filereadable('" .. log .. "') && "
          \ .. "len(filter(readfile('" .. log
          \ .. "'), 'v:val ==# \"EXP RESUME\"')) == 1 "
          \ .. "? execute(\"" .. mutation .. " | call writefile(['CB'], '" .. cb
          \ .. "')\") : timer_start(100, g:GateR))}"
          \ .. " | call timer_start(100, g:GateR)\<CR>")
  elseif a:kind == 'spellinit'
    call term_sendkeys(buf, s:GateWaitKeys(log, ready, 'let g:init_ready = 1'))
  else
    call term_sendkeys(buf, s:GateWaitKeys(log, cb, mutation))
  endif
  call TermWait(buf, 200)
  if a:kind =~# '^at'
    call term_sendkeys(buf, "0V:delete _\<CR>u")
    call WaitForAssert({-> assert_match(selected, term_getline(buf, 1))})
  endif
  call term_sendkeys(buf, '0v' .. (strlen(selected) - 1) .. 'l' .. a:command)
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  if a:kind == 'spellundo'
    call assert_false(filereadable(cb))
    call term_sendkeys(buf, 'u')
    call WaitForAssert({-> assert_equal(2,
          \ len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')))})
  endif
  if a:kind == 'spellinit'
    call WaitForAssert({-> assert_true(filereadable(ready))})
    call assert_false(filereadable(cb))
  else
    call WaitForAssert({-> assert_true(filereadable(cb))})
  endif
  let choice = a:kind == 'tag' && a:suffix == ']' ? "1\<CR>" : ''
  " Choices for an erroneously entered tag menu are harmless fresh motion
  " input after correct cancellation; x/ESC distinguish normal from gR entry.
  if a:kind =~# '^rightmouse_'
    call ch_sendraw(job_getchannel(term_getjob(buf)), a:suffix .. "x\<Esc>")
  else
    call term_sendkeys(buf, a:suffix .. choice .. "x\<Esc>")
  endif
  if a:kind == 'spellinit'
    call WaitForAssert({-> assert_true(filereadable(cb))})
  endif
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON" || v:val =~# "^EXP EXEC"')) == 1)})
  let events = ['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME']
  if a:kind == 'spellundo'
    call extend(events, ['EXP WAIT deadline=1',
          \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME'])
  endif
  call add(events, 'EXP ABANDON')
  call assert_equal(events, readfile(log), 'consumer kind=' .. a:kind)
  if a:kind =~# '^rightmouse_popup'
    call assert_false(filereadable(menu))
  endif
  if WaitForAssert({-> assert_true(filereadable(before))}) == 0
    let observed = json_decode(readfile(before)[0])
    call assert_equal(a:kind == 'spellinit' ? file_a : file_b, observed.file)
    call assert_equal([selected], observed.a)
    call assert_equal(b_lines, observed.b)
    call assert_equal('n', observed.mode)
    call assert_equal([0, 1, 1, 0], observed.cursor)
    if a:kind == 'info'
      call assert_notmatch('^Col ', observed.message)
    endif
    if a:kind =~# '^spell' && a:kind != 'spellinit'
      call assert_equal(['bad', a:kind == 'spellundo' ? '' : 'bad'], observed.words)
    endif
  endif
  call term_sendkeys(buf, ':call writefile([json_encode(ConsumerState())], '
        \ .. string(after) .. ")\<CR>")
  call WaitForAssert({-> assert_true(filereadable(after))})
  let observed = json_decode(readfile(after)[0])
  call assert_equal(a:kind == 'spellinit' ? file_a : file_b, observed.file)
  call assert_equal([a:kind == 'spellinit' ? selected[1:] : selected], observed.a)
  call assert_equal([a:kind == 'spellinit' ? cursorword : cursorword[1:]] + b_lines[1:], observed.b)
  call assert_equal('n', observed.mode)
  if index(['gv', 'gn', 'select', 'info', 'atcolon', 'atrepeat'], a:kind) >= 0 || a:kind =~# '^rightmouse_'
    call assert_equal(0, observed.pending)
  endif
  call assert_equal(events, readfile(log))
  call StopVimInTerminal(buf)
  only!
  for file in [log, cb, ready, before, after, baseline, dict, menu]
    call delete(file)
  endfor
  call delete(runtime, 'rf')
endfunc

func Test_normal_yield_visual_tag_loss()
  CheckRunVimInTerminal
  call s:VisualConsumerLoss('tag', 'g', "\<C-]>")
  call s:VisualConsumerLoss('tag', 'g', ']')
endfunc

func Test_normal_yield_visual_spell_word_loss()
  CheckRunVimInTerminal
  CheckFeature spell
  call s:VisualConsumerLoss('spelladd', 'z', 'G')
  call s:VisualConsumerLoss('spellundo', 'z', 'G')
endfunc

func Test_normal_yield_visual_spell_suggest_loss()
  CheckRunVimInTerminal
  CheckFeature spell
  call s:VisualConsumerLoss('spellsuggest', '1z', '=')
endfunc

func Test_normal_yield_visual_spell_init_loss()
  CheckRunVimInTerminal
  CheckFeature spell
  call s:VisualConsumerLoss('spellinit', '1z', '=')
endfunc

func Test_normal_yield_visual_edit_branch_loss()
  CheckRunVimInTerminal
  call s:VisualConsumerLoss('gR', 'g', 'R')
  call s:VisualConsumerLoss('gi', 'g', 'i')
endfunc

func Test_normal_yield_visual_gv_loss()
  CheckRunVimInTerminal
  call s:VisualConsumerLoss('gv', 'g', 'v')
endfunc

func Test_normal_yield_visual_gn_loss()
  CheckRunVimInTerminal
  call s:VisualConsumerLoss('gn', 'g', 'n')
  call s:VisualConsumerLoss('gn', 'g', 'N')
endfunc

func Test_normal_yield_bracket_rightmouse_visual_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    for button in [2, 10]
      call s:VisualConsumerLoss('rightmouse_extend', command,
            \ printf("\<Esc>[<%d;3;1M", button))
    endfor
  endfor
endfunc

func Test_normal_yield_bracket_rightmouse_popup_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  CheckFeature menu
  for command in ['[', ']']
    for model in ['popup', 'popup_setpos']
      call s:VisualConsumerLoss(printf('rightmouse_%s', model), command,
            \ "\<Esc>[<2;3;1M")
    endfor
  endfor
endfunc

func s:BracketLeftDrag(command, kind, ...)
  let prefix = printf('Xexp_ldrag_%s_%d_%d', a:kind, char2nr(a:command), getpid())
  let log = printf('%s/%s.log', getcwd(), prefix)
  let cb = printf('%s/%s_cb.txt', getcwd(), prefix)
  let before = printf('%s_before.txt', prefix)
  let after = printf('%s_after.txt', prefix)
  let probe = printf('%s_probe.txt', prefix)
  let script = printf('%s_setup.vim', prefix)
  let file_a = printf('%s_a.txt', prefix)
  let file_b = printf('%s_b.txt', prefix)
  let mouse_key = a:0 ? a:1 : '"\<LeftDrag>"'
  let mouse_model = a:0 > 1 ? a:2 : 'extend'
  let nchar = a:0 ? -11517 : -11773
  call writefile(['AAAA'], file_a, 'D')
  call writefile(['BBBBB'], file_b, 'D')
  for file in [log, cb, before, after, probe]
    call delete(file)
  endfor
  let lines = [
        \ printf('set hidden mouse=a ttymouse=sgr mousemodel=%s selection=inclusive selectmode= clipboard=', mouse_model),
        \ printf('badd %s', file_b),
        \ printf('call bufload(bufnr(%s))', string(file_b)),
        \ 'func DragState()',
        \ printf('  return {''a'': getbufline(bufnr(%s), 1, ''$''), ''b'': getbufline(bufnr(%s), 1, ''$''), ''mode'': mode(1), ''cursor'': getpos(''.''), ''start'': getpos(''v''), ''pending'': getchar(1)}', string(file_a), string(file_b)),
        \ 'endfunc',
        \ 'func ObserveDrag(t)',
        \ printf('  if !filereadable(%s) || len(filter(readfile(%s), ''v:val =~# "^EXP ABANDON" || v:val =~# "^EXP EXEC"'')) != 1', string(log), string(log)),
        \ '    call timer_start(10, function(''ObserveDrag''))',
        \ '    return',
        \ '  endif',
        \ printf('  call writefile([json_encode(DragState())], %s)', string(before)),
        \ '  call feedkeys(''x'', ''t'')',
        \ 'endfunc',
        \ 'func ResumeDrag()',
        \ a:kind == 'valid' ? '' : '  bnext',
        \ '  call test_setmouse(1, 3)',
        \ printf('  call feedkeys(%s, ''t'')', mouse_key),
        \ '  call timer_start(10, function(''ObserveDrag''))',
        \ 'endfunc',
        \ 'func ProbeFreshDrag()',
        \ a:kind == 'replacement' ? '  call test_setmouse(1, 1)' : '',
        \ a:kind == 'replacement' ? '  execute "normal! \<LeftMouse>"' : '',
        \ '  call test_setmouse(1, 3)',
        \ '  execute "normal! \<LeftDrag>"',
        \ printf('  call writefile([json_encode(DragState())], %s)', string(probe)),
        \ 'endfunc']
  call writefile(lines, script, 'D')
  let buf = RunVimInTerminal(printf('-n %s', file_a),
        \ #{rows: 10, env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('AAAA', term_getline(buf, 1))})
  call term_sendkeys(buf, printf(":source %s\<CR>", script))
  call TermWait(buf, 100)
  if a:kind != 'orphan'
    call ch_sendraw(job_getchannel(term_getjob(buf)), "\<Esc>[<0;1;1M")
    call TermWait(buf, 100)
  endif
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'call ResumeDrag()'))
  call TermWait(buf, 100)
  call term_sendkeys(buf, printf('0v3l%s', a:command))
  call WaitForAssert({-> assert_true(filereadable(cb))})
  call WaitForAssert({-> assert_true(filereadable(before))})
  let state = json_decode(readfile(before)[0])
  call assert_equal(['AAAA'], state.a)
  call assert_equal(['BBBBB'], state.b)
  if a:kind == 'valid'
    call assert_equal('v', state.mode)
    call assert_equal([0, 1, 1, 0], state.start)
    call assert_equal([0, 1, 3, 0], state.cursor)
  else
    call assert_equal('n', state.mode, json_encode(state))
    call assert_equal([0, 1, 1, 0], state.cursor)
  endif
  let events = readfile(log)
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME'], events[:2])
  if index(['loss', 'replacement'], a:kind) >= 0
    call assert_equal(['EXP ABANDON'], events[3:])
  else
    call assert_equal([printf('EXP EXEC cmd=%d nchar=%d extra=0', char2nr(a:command), nchar)], events[3:])
  endif
  call WaitForAssert({-> assert_equal(a:kind == 'valid' ? 'A' : 'BBBB', term_getline(buf, 1))})
  call term_sendkeys(buf, printf(":call writefile([json_encode(DragState())], %s)\<CR>", string(after)))
  call WaitForAssert({-> assert_true(filereadable(after))})
  let state = json_decode(readfile(after)[0])
  call assert_equal([a:kind == 'valid' ? 'A' : 'AAAA'], state.a)
  call assert_equal([a:kind == 'valid' ? 'BBBBB' : 'BBBB'], state.b)
  call assert_equal('n', state.mode)
  call assert_equal(0, state.pending)
  if a:kind != 'valid'
    call term_sendkeys(buf, ":call ProbeFreshDrag()\<CR>")
    call WaitForAssert({-> assert_true(filereadable(probe))})
    let state = json_decode(readfile(probe)[0])
    call assert_equal(['AAAA'], state.a)
    call assert_equal(['BBBB'], state.b)
    call assert_equal(a:kind == 'replacement' ? 'v' : 'n', state.mode)
    call assert_equal(0, state.pending)
  endif
  call assert_equal(events, readfile(log))
  call StopVimInTerminal(buf)
  only!
  for file in [log, cb, before, after, probe]
    call delete(file)
  endfor
endfunc

func Test_normal_yield_bracket_leftdrag_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketLeftDrag(command, 'loss')
  endfor
endfunc

func Test_normal_yield_bracket_leftdrag_valid()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketLeftDrag(command, 'valid')
  endfor
endfunc

func Test_normal_yield_bracket_leftdrag_episodes()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketLeftDrag(command, 'orphan')
    call s:BracketLeftDrag(command, 'replacement')
  endfor
endfunc

func Test_normal_yield_mouse_callback_press()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  let prefix = printf('Xexp_callback_press_%d', getpid())
  let script = printf('%s_setup.vim', prefix)
  let cb = printf('%s_cb.txt', prefix)
  let after = printf('%s_after.txt', prefix)
  call delete(cb)
  call delete(after)
  call writefile([
        \ 'set mouse=a ttymouse=sgr mousemodel=extend selection=inclusive selectmode= clipboard=',
        \ 'call setline(1, ''AAAA'')',
        \ 'func CallbackPress()',
        \ '  if get(g:, ''pressed'', 0)',
        \ '    return',
        \ '  endif',
        \ '  let g:pressed = 1',
        \ '  call test_setmouse(1, 1)',
        \ '  execute "normal! \<LeftMouse>"',
        \ printf('  call writefile([''PRESS''], %s)', string(cb)),
        \ 'endfunc',
        \ 'autocmd ModeChanged v:n call CallbackPress()',
        \ 'func CheckDrag()',
        \ '  call test_setmouse(1, 3)',
        \ '  execute "normal! \<LeftDrag>"',
        \ printf('  call writefile([mode(1), string(getpos(''v'')), string(getpos(''.'')), string(getline(1))], %s)', string(after)),
        \ 'endfunc'], script, 'D')
  let buf = RunVimInTerminal('', #{rows: 10})
  call term_sendkeys(buf, printf(":source %s\<CR>", script))
  call WaitForAssert({-> assert_match('AAAA', term_getline(buf, 1))})
  call term_sendkeys(buf, "0v3l\<Esc>")
  call WaitForAssert({-> assert_true(filereadable(cb))})
  call term_sendkeys(buf, ":call CheckDrag()\<CR>")
  call WaitForAssert({-> assert_true(filereadable(after))})
  call assert_equal(['v', '[0, 1, 1, 0]', '[0, 1, 3, 0]', "'AAAA'"], readfile(after))
  call StopVimInTerminal(buf)
  only!
  call delete(cb)
  call delete(after)
endfunc

func Test_normal_yield_bracket_popup_left_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    for model in ['popup', 'popup_setpos']
      call s:BracketLeftDrag(command, 'loss', '"\<S-LeftMouse>"', model)
      call s:BracketLeftDrag(command, 'loss', '"\<M-LeftMouse>"', model)
    endfor
  endfor
endfunc

func Test_normal_yield_bracket_popup_left_valid()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    for model in ['popup', 'popup_setpos']
      call s:BracketLeftDrag(command, 'valid', '"\<S-LeftMouse>"', model)
    endfor
  endfor
endfunc

func s:BracketTabDrag(command, kind)
  let prefix = printf('Xexp_tabdrag_%s_%d_%d', a:kind, char2nr(a:command), getpid())
  let script = printf('%s_setup.vim', prefix)
  let log = printf('%s/%s.log', getcwd(), prefix)
  let cb = printf('%s/%s_cb.txt', getcwd(), prefix)
  let result = printf('%s_result.txt', prefix)
  let press = printf('%s_press.txt', prefix)
  for file in [log, cb, result, press]
    call delete(file)
  endfor
  call writefile([
        \ 'set hidden mouse=a ttymouse=sgr mousemodel=extend selection=inclusive selectmode= clipboard=',
        \ 'if exists(''+showtabpanel'') | set showtabpanel=0 | endif',
        \ 'let g:tabs = {}',
        \ 'file A', 'call setline(1, ''AAAA'')', 'set nomodified',
        \ 'let t:identity = ''A''', 'let g:tabs.A = bufnr()',
        \ 'tabnew', 'file B', 'call setline(1, ''BBBBB'')', 'set nomodified',
        \ 'let t:identity = ''B''', 'let g:tabs.B = bufnr()',
        \ 'tabnew', 'file C', 'call setline(1, ''CCCCC'')', 'set nomodified',
        \ 'let t:identity = ''C''', 'let g:tabs.C = bufnr()', 'tabfirst',
        \ 'set showtabline=2 tabline=',
        \ 'func TabDragState()',
        \ '  return {''order'': map(range(1, tabpagenr(''$'')), ''gettabvar(v:val, "identity")''), ''current'': t:identity, ''mode'': mode(1), ''cursor'': getpos(''.''), ''a'': getbufline(g:tabs.A, 1), ''b'': getbufline(g:tabs.B, 1), ''c'': getbufline(g:tabs.C, 1), ''pending'': getchar(1)}',
        \ 'endfunc',
        \ 'func CallbackTabPress()',
        \ '  if !get(g:, ''press_armed'', 0) || t:identity !=# ''C''',
        \ '    return', '  endif', '  let g:press_armed = 0',
        \ '  call test_setmouse(1, g:ccol)',
        \ '  execute "normal! \<LeftMouse>"',
        \ printf('  call writefile([''PRESS''], %s)', string(press)),
        \ 'endfunc', 'autocmd WinEnter * call CallbackTabPress()',
        \ 'func ObserveTabDrag(t)',
        \ printf('  if !filereadable(%s) || len(filter(readfile(%s), ''v:val =~# "^EXP EXEC" || v:val =~# "^EXP ABANDON"'')) != 1', string(log), string(log)),
        \ '    call timer_start(10, function(''ObserveTabDrag''))', '    return', '  endif',
        \ '  let states = [TabDragState()]',
        \ printf('  call test_setmouse(1, %s)', a:kind == 'loss' ? 'g:ccol' : 'g:acol'),
        \ '  execute "normal! \<LeftDrag>"',
        \ '  call add(states, TabDragState())',
        \ '  execute "normal! \<LeftRelease>"',
        \ '  call test_setmouse(1, g:ccol)',
        \ '  execute "normal! \<LeftDrag>"',
        \ '  call add(states, TabDragState())',
        \ '  normal! x',
        \ '  call test_setmouse(1, g:ccol)',
        \ '  execute "normal! \<LeftMouse>"',
        \ '  call test_setmouse(1, g:acol)',
        \ '  execute "normal! \<LeftDrag>\<LeftRelease>"',
        \ '  normal! l',
        \ '  call add(states, TabDragState())',
        \ printf('  call writefile(map(states, ''json_encode(v:val)''), %s)', string(result)),
        \ 'endfunc',
        \ 'func ResumeTabDrag()',
        \ a:kind == 'reorder' ? '  tabmove 2' : '  tabnext 2',
        \ printf('  call test_setmouse(1, %s)', a:kind == 'fresh' ? 'g:ccol' : 'g:acol'),
        \ a:kind == 'fresh' ? '  let g:press_armed = 1' : '',
        \ printf('  call feedkeys("\<%s>", ''t'')', a:kind == 'fresh' ? 'LeftMouse' : 'LeftDrag'),
        \ '  call timer_start(10, function(''ObserveTabDrag''))', 'endfunc', 'redraw!'], script, 'D')
  let buf = RunVimInTerminal('',
        \ #{rows: 10, env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call term_sendkeys(buf, printf(":source %s\<CR>", script))
  call WaitForAssert({-> assert_match('\<A\>.*\<B\>.*\<C\>', term_getline(buf, 1))})
  let tabline = term_getline(buf, 1)
  let acol = match(tabline, '\<A\>') + 1
  let bcol = match(tabline, '\<B\>') + 1
  let ccol = match(tabline, '\<C\>') + 1
  call term_sendkeys(buf, printf(":let g:acol = %d | let g:ccol = %d\<CR>", acol, ccol))
  call TermWait(buf, 100)
  call ch_sendraw(job_getchannel(term_getjob(buf)),
        \ printf("\<Esc>[<0;%d;1M", index(['valid', 'reorder'], a:kind) >= 0 ? bcol : acol))
  call TermWait(buf, 100)
  call WaitForAssert({-> assert_match(index(['valid', 'reorder'], a:kind) >= 0 ? 'BBBBB' : 'AAAA', term_getline(buf, 2))})
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'call ResumeTabDrag()'))
  call TermWait(buf, 100)
  call term_sendkeys(buf, a:command)
  call WaitForAssert({-> assert_true(filereadable(cb))})
  call WaitForAssert({-> assert_true(filereadable(result))})
  let states = map(readfile(result), 'json_decode(v:val)')
  let valid_drag = index(['valid', 'reorder'], a:kind) >= 0
  let continued_order = a:kind == 'loss' ? ['A', 'B', 'C'] : a:kind == 'fresh' ? ['C', 'A', 'B'] : ['B', 'A', 'C']
  call assert_equal(valid_drag ? ['B', 'A', 'C'] : ['A', 'B', 'C'], states[0].order)
  call assert_equal(continued_order, states[1].order)
  call assert_equal(continued_order, states[2].order)
  for state in states[:2]
    call assert_equal(a:kind == 'fresh' ? 'C' : 'B', state.current)
    call assert_equal('n', state.mode)
    call assert_equal([0, 1, 1, 0], state.cursor)
    call assert_equal(['AAAA'], state.a)
    call assert_equal(['BBBBB'], state.b)
    call assert_equal(['CCCCC'], state.c)
    call assert_equal(0, state.pending)
  endfor
  call assert_equal(a:kind == 'loss' ? ['C', 'A', 'B'] : a:kind == 'fresh' ? ['B', 'C', 'A'] : ['C', 'B', 'A'], states[3].order)
  call assert_equal(a:kind == 'fresh' ? 'B' : 'C', states[3].current)
  call assert_equal('n', states[3].mode)
  call assert_equal([0, 1, 2, 0], states[3].cursor)
  call assert_equal(['AAAA'], states[3].a)
  call assert_equal([a:kind == 'fresh' ? 'BBBBB' : 'BBBB'], states[3].b)
  call assert_equal([a:kind == 'fresh' ? 'CCCC' : 'CCCCC'], states[3].c)
  call assert_equal(0, states[3].pending)
  if a:kind == 'fresh'
    call assert_equal(['PRESS'], readfile(press))
  endif
  call assert_equal(['EXP WAIT deadline=1', 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', printf('EXP EXEC cmd=%d nchar=%d extra=0', char2nr(a:command), a:kind == 'fresh' ? -11517 : -11773)], readfile(log))
  call StopVimInTerminal(buf)
  only!
  for file in [log, cb, result, press]
    call delete(file)
  endfor
endfunc

func Test_normal_yield_bracket_tabdrag_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketTabDrag(command, 'loss')
  endfor
endfunc

func Test_normal_yield_bracket_tabdrag_valid()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketTabDrag(command, 'valid')
    call s:BracketTabDrag(command, 'reorder')
  endfor
endfunc

func Test_normal_yield_bracket_tabdrag_callback_press()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketTabDrag(command, 'fresh')
  endfor
endfunc

func s:BracketCtrlMouse(command, kind)
  let prefix = printf('Xexp_ctrlleft_%s_%d_%d', a:kind, char2nr(a:command), getpid())
  let script = printf('%s_setup.vim', prefix)
  let file_a = printf('%s_a.txt', prefix)
  let file_b = printf('%s_b.txt', prefix)
  let wanted = printf('%s_wanted.txt', prefix)
  let other = printf('%s_other.txt', prefix)
  let tags = printf('%s_tags', prefix)
  let log = printf('%s/%s.log', getcwd(), prefix)
  let cb = printf('%s/%s_cb.txt', getcwd(), prefix)
  let ready = printf('%s_ready.txt', prefix)
  let before = printf('%s_before.txt', prefix)
  let after = printf('%s_after.txt', prefix)
  let join_cb = printf('%s/%s_join_cb.txt', getcwd(), prefix)
  let probe = printf('%s_probe.txt', prefix)
  for file in [log, cb, ready, before, after, join_cb, probe]
    call delete(file)
  endfor
  call writefile(['wanted_tag'], file_a, 'D')
  call writefile(['other_tag'], file_b, 'D')
  call writefile(['WANTED_TARGET'], wanted, 'D')
  call writefile(['OTHER_TARGET'], other, 'D')
  call writefile(["!_TAG_FILE_SORTED\t0\t/unsorted/",
        \ printf("wanted_tag\t%s\t1", wanted), printf("other_tag\t%s\t1", other)], tags, 'D')
  call writefile([
        \ printf('set hidden mouse=a ttymouse=sgr mousemodel=extend selection=inclusive selectmode= clipboard= tags=%s', tags),
        \ printf('badd %s', file_b),
        \ printf('call bufload(bufnr(%s))', string(file_b)),
        \ 'func CtrlMouseState()',
        \ printf('  return {''file'': expand(''%%:t''), ''a'': getbufline(bufnr(%s), 1), ''b'': getbufline(bufnr(%s), 1), ''mode'': mode(1), ''cursor'': getpos(''.''), ''tags'': map(gettagstack().items, ''v:val.tagname''), ''pending'': getchar(1), ''counts'': [v:count, v:count1]}', string(file_a), string(file_b)),
        \ 'endfunc',
        \ 'func BeforeCtrlMouseX()',
        \ printf('  call writefile([json_encode(CtrlMouseState())], %s)', string(before)),
        \ '  return ''x''', 'endfunc',
        \ 'nnoremap <expr> x BeforeCtrlMouseX()',
        \ 'func ResumeCtrlMouse()',
        \ a:kind == 'valid' ? '' : '  bnext',
        \ '  call test_setmouse(1, 10)',
        \ printf('  call feedkeys("\<%s>lx", ''t'')', a:kind == 'ignored' ? 'C-2-LeftMouse' : 'C-LeftMouse'),
        \ 'endfunc',
        \ printf('call writefile([''READY''], %s)', string(ready))], script, 'D')
  let buf = RunVimInTerminal(printf('-n %s', file_a),
        \ #{rows: 10, env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('wanted_tag', term_getline(buf, 1))})
  call term_sendkeys(buf, printf(":source %s\<CR>", script))
  call WaitForAssert({-> assert_true(filereadable(ready))})
  if a:kind == 'ordinary'
    call term_sendkeys(buf, "0v9l\<C-]>lx")
    let events = []
  else
    call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'call ResumeCtrlMouse()'))
    call TermWait(buf, 100)
    call term_sendkeys(buf, printf('%s3%s', a:kind == 'plain' ? '' : '0v9l', a:command))
    call WaitForAssert({-> assert_true(filereadable(cb))})
    let events = ['EXP WAIT deadline=1', 'EXP COUNTERS no_mapping=0 allow_keys=0',
          \ 'EXP RESUME', a:kind == 'loss' ? 'EXP ABANDON' : printf('EXP EXEC cmd=%d nchar=-11517 extra=0', char2nr(a:command))]
  endif
  call WaitForAssert({-> assert_true(filereadable(before))})
  let state = json_decode(readfile(before)[0])
  let rejected = index(['loss', 'ignored'], a:kind) >= 0
  let target = rejected ? file_b : a:kind == 'plain' ? other : wanted
  let target_text = rejected ? 'oher_tag' : a:kind == 'plain' ? 'OHER_TARGET' : 'WNTED_TARGET'
  call assert_equal(target, state.file, json_encode(state))
  call assert_equal(['wanted_tag'], state.a)
  call assert_equal(['other_tag'], state.b)
  call assert_equal('n', state.mode)
  call assert_equal([0, 1, 2, 0], state.cursor)
  call assert_equal(rejected ? [] : [a:kind == 'plain' ? 'other_tag' : 'wanted_tag'], state.tags)
  call assert_equal(0, state.pending)
  call assert_equal([0, 1], state.counts)
  call WaitForAssert({-> assert_equal(target_text, term_getline(buf, 1))})
  call term_sendkeys(buf, printf(":call writefile([json_encode(CtrlMouseState())], %s)\<CR>", string(after)))
  call WaitForAssert({-> assert_true(filereadable(after))})
  let state = json_decode(readfile(after)[0])
  call assert_equal(target, state.file)
  call assert_equal(['wanted_tag'], state.a)
  call assert_equal([rejected ? 'oher_tag' : 'other_tag'], state.b)
  call assert_equal('n', state.mode)
  call assert_equal(0, state.pending)
  call assert_equal(events, filereadable(log) ? readfile(log) : [])
  if a:kind == 'loss'
    call term_sendkeys(buf, printf(":call test_setmouse(1, 3) | execute \"normal! \\<LeftDrag>\\<LeftRelease>\" | call writefile([json_encode(CtrlMouseState())], %s)\<CR>", string(probe)))
    call WaitForAssert({-> assert_true(filereadable(probe))})
    let state = json_decode(readfile(probe)[0])
    call assert_equal(file_b, state.file)
    call assert_equal('n', state.mode)
    call assert_equal([0, 1, 2, 0], state.cursor)
    call assert_equal([], state.tags)
    call assert_equal(0, state.pending)
  endif
  " A new real WAIT must bind to a fresh continuation after the mouse command.
  call term_sendkeys(buf, ":call setline(1, ['JOIN', 'ME']) | normal! gg0\<CR>")
  call TermWait(buf, 100)
  call term_sendkeys(buf, s:GateWaitCountKeys(log, join_cb, a:kind == 'ordinary' ? 1 : 2, "call feedkeys('J', 't')"))
  call TermWait(buf, 100)
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(join_cb))})
  call WaitForAssert({-> assert_equal('JOINME', term_getline(buf, 1))})
  call assert_equal(events + ['EXP WAIT deadline=1', 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', 'EXP EXEC cmd=103 nchar=74 extra=0'], readfile(log))
  call StopVimInTerminal(buf)
  only!
  for file in [log, cb, ready, before, after, join_cb, probe]
    call delete(file)
  endfor
endfunc

func Test_normal_yield_bracket_ctrlmouse_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketCtrlMouse(command, 'loss')
  endfor
endfunc

func Test_normal_yield_bracket_ctrlmouse_valid()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketCtrlMouse(command, 'valid')
    call s:BracketCtrlMouse(command, 'plain')
  endfor
endfunc

func Test_normal_yield_bracket_ctrlmouse_ignored()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketCtrlMouse(command, 'ignored')
  endfor
endfunc

func Test_normal_yield_ctrl_rsb_control()
  CheckRunVimInTerminal
  call s:BracketCtrlMouse('', 'ordinary')
endfunc

func s:BracketResizeDrag(command, area, kind)
  let prefix = printf('Xexp_resize_%s_%s_%d_%d', a:area, a:kind, char2nr(a:command), getpid())
  let script = printf('%s_setup.vim', prefix)
  let log = printf('%s/%s.log', getcwd(), prefix)
  let cb = printf('%s/%s_cb.txt', getcwd(), prefix)
  let ready = printf('%s_ready.txt', prefix)
  let before = printf('%s_before.txt', prefix)
  let root = printf('%s_root.txt', prefix)
  let after = printf('%s_after.txt', prefix)
  let press = printf('%s_press.txt', prefix)
  let join_cb = printf('%s/%s_join_cb.txt', getcwd(), prefix)
  for file in [log, cb, ready, before, root, after, press, join_cb]
    call delete(file)
  endfor
  let lines = [
        \ 'set hidden mouse=a ttymouse=sgr mousemodel=extend selection=inclusive selectmode= clipboard= laststatus=2 equalalways showtabline=0',
        \ 'if exists(''+showtabpanel'') | set showtabpanel=0 | endif',
        \ 'call setline(1, ''KEEP'')',
        \ a:area == 'status' ? 'aboveleft split' : 'aboveleft vsplit',
        \ 'let g:top = win_getid()',
        \ a:area == 'status' ? 'let g:row = getwininfo(g:top)[0].winrow + winheight(0) | let g:col = 4' : 'let g:row = 3 | let g:col = getwininfo(g:top)[0].wincol + winwidth(0)',
        \ a:kind == 'callback' ? 'wincmd j' : '',
        \ 'let g:pressed = win_getid()',
        \ 'func ResizeState()',
        \ '  return {''wins'': map(getwininfo(), ''[v:val.winid, v:val.height, v:val.width]''), ''current'': win_getid(), ''mode'': mode(1), ''cursor'': getpos(''.''), ''text'': getline(1, ''$''), ''pending'': getchar(1)}',
        \ 'endfunc',
        \ 'func ObserveResize(t)',
        \ printf('  if !filereadable(%s) || len(filter(readfile(%s), ''v:val =~# "^EXP EXEC"'')) != 1 || getpos(''.'')[2] != 2 || getchar(1) != 0', string(log), string(log)),
        \ '    call timer_start(10, function(''ObserveResize''))', '    return', '  endif',
        \ printf('  call writefile([json_encode(ResizeState())], %s)', string(root)),
        \ 'endfunc',
        \ 'func PressSurvivor()',
        \ '  call test_setmouse(g:row, g:col)',
        \ '  execute "normal! \<LeftMouse>"',
        \ printf('  call writefile([''PRESS''], %s)', string(press)),
        \ 'endfunc',
        \ a:kind == 'callback' ? 'execute printf(''autocmd WinClosed %d call PressSurvivor()'', g:pressed)' : '',
        \ printf('call writefile([string([%s, g:col, g:pressed])], %s)', a:kind == 'callback' ? 'getwininfo(g:pressed)[0].winrow + winheight(0)' : 'g:row', string(ready)),
        \ 'func ResumeResize()',
        \ a:kind == 'loss' ? '  close' : '',
        \ a:kind == 'loss' ? (a:area == 'status' ? '  aboveleft split' : '  aboveleft vsplit') : '',
        \ printf('  call writefile([json_encode(ResizeState())], %s)', string(before)),
        \ a:area == 'status' ? '  call test_setmouse(g:row + 1, g:col)' : '  call test_setmouse(g:row, g:col + 1)',
        \ '  call feedkeys("\<LeftDrag>l", ''t'')',
        \ '  call timer_start(10, function(''ObserveResize''))', 'endfunc',
        \ 'func CheckResizeCleanup()',
        \ a:area == 'status' ? '  call test_setmouse(g:row + 2, g:col)' : '  call test_setmouse(g:row, g:col + 2)',
        \ '  execute "normal! \<LeftDrag>"', '  let states = [ResizeState()]',
        \ '  execute "normal! \<LeftRelease>"', '  call add(states, ResizeState())',
        \ a:area == 'status' ? '  call test_setmouse(g:row + 3, g:col)' : '  call test_setmouse(g:row, g:col + 3)',
        \ '  execute "normal! \<LeftDrag>"', '  call add(states, ResizeState())',
        \ '  normal! x',
        \ a:area == 'status' ? '  let row = getwininfo(win_getid(1))[0].winrow + winheight(1) | let col = 4' : '  let row = 3 | let col = getwininfo(win_getid(1))[0].wincol + winwidth(1)',
        \ '  call test_setmouse(row, col)', '  execute "normal! \<LeftMouse>"',
        \ a:area == 'status' ? '  call test_setmouse(row + 1, col)' : '  call test_setmouse(row, col + 1)',
        \ '  execute "normal! \<LeftDrag>\<LeftRelease>"', '  call add(states, ResizeState())',
        \ printf('  call writefile(map(states, ''json_encode(v:val)''), %s)', string(after)),
        \ 'endfunc']
  call writefile(lines, script, 'D')
  let buf = RunVimInTerminal('-n',
        \ #{rows: 12, cols: 75, env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call term_sendkeys(buf, printf(":source %s\<CR>", script))
  call WaitForAssert({-> assert_true(filereadable(ready))})
  let point = eval(readfile(ready)[0])
  call ch_sendraw(job_getchannel(term_getjob(buf)), printf("\<Esc>[<0;%d;%dM", point[1], point[0]))
  call TermWait(buf, 100)
  if a:kind == 'callback'
    call term_sendkeys(buf, ":close | belowright 4split\<CR>")
    call WaitForAssert({-> assert_true(filereadable(press))})
    call assert_equal(['PRESS'], readfile(press))
  endif
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'call ResumeResize()'))
  call TermWait(buf, 100)
  call term_sendkeys(buf, printf('3%s', a:command))
  call WaitForAssert({-> assert_true(filereadable(cb))})
  call WaitForAssert({-> assert_true(filereadable(root))})
  let expected = json_decode(readfile(before)[0])
  let expected.cursor = [0, 1, 2, 0]
  let dimension = a:area == 'status' ? 1 : 2
  if a:area == 'status'
    call assert_equal([5, 4], map(copy(expected.wins), 'v:val[1]'))
  endif
  if a:kind == 'loss'
    call assert_notequal(point[2], expected.wins[0][0])
  endif
  if a:kind != 'loss'
    let expected.wins[0][dimension] += 1
    let expected.wins[1][dimension] -= 1
  endif
  call assert_equal(expected, json_decode(readfile(root)[0]), 'resumed resize')
  call term_sendkeys(buf, ":call CheckResizeCleanup()\<CR>")
  call WaitForAssert({-> assert_true(filereadable(after))})
  let states = map(readfile(after), 'json_decode(v:val)')
  let expected.cursor = [0, 1, 2, 0]
  if a:kind != 'loss'
    let expected.wins[0][dimension] += 1
    let expected.wins[1][dimension] -= 1
  endif
  for state in states[:2]
    call assert_equal(expected, state, 'deferred drag/release cleanup')
  endfor
  let expected.text = ['KEP']
  let expected.wins[0][dimension] += 1
  let expected.wins[1][dimension] -= 1
  call assert_equal(expected, states[3], 'fresh keyboard/mouse episode')
  let events = ['EXP WAIT deadline=1', 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', printf('EXP EXEC cmd=%d nchar=-11773 extra=0', char2nr(a:command))]
  call assert_equal(events, readfile(log))
  call term_sendkeys(buf, ":call setline(1, ['JOIN', 'ME']) | normal! gg0\<CR>")
  call TermWait(buf, 100)
  call term_sendkeys(buf, s:GateWaitCountKeys(log, join_cb, 2, "call feedkeys('J', 't')"))
  call TermWait(buf, 100)
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(join_cb))})
  call WaitForAssert({-> assert_match('^JOINME', term_getline(buf, 1))})
  call assert_equal(events + ['EXP WAIT deadline=1', 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', 'EXP EXEC cmd=103 nchar=74 extra=0'], readfile(log))
  call StopVimInTerminal(buf)
  only!
  for file in [log, cb, ready, before, root, after, press, join_cb]
    call delete(file)
  endfor
endfunc

func Test_normal_yield_bracket_statusdrag_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketResizeDrag(command, 'status', 'loss')
  endfor
endfunc

func Test_normal_yield_bracket_statusdrag_valid()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketResizeDrag(command, 'status', 'valid')
  endfor
endfunc

func Test_normal_yield_bracket_sepdrag_loss()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketResizeDrag(command, 'separator', 'loss')
  endfor
endfunc

func Test_normal_yield_bracket_sepdrag_valid()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketResizeDrag(command, 'separator', 'valid')
  endfor
endfunc

func Test_normal_yield_bracket_statusdrag_callback_press()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:BracketResizeDrag(command, 'status', 'callback')
  endfor
endfunc

func Test_normal_yield_visual_select_loss()
  CheckRunVimInTerminal
  call s:VisualConsumerLoss('select', 'g', 'H')
  call s:VisualConsumerLoss('select', 'g', 'h')
  call s:VisualConsumerLoss('select', 'g', "\<C-H>")
endfunc

func Test_normal_yield_visual_stats_loss()
  CheckRunVimInTerminal
  call s:VisualConsumerLoss('info', 'g', "\<C-G>")
endfunc

func Test_normal_yield_visual_at_colon_loss()
  CheckRunVimInTerminal
  call s:VisualConsumerLoss('atcolon', '@', ':')
  call s:VisualConsumerLoss('atrepeat', '@', '@')
endfunc

func Test_normal_yield_visual_sequential_add_loss()
  CheckRunVimInTerminal
  call s:VisualConsumerLoss('addsub', 'g', "\<C-A>")
  call s:VisualConsumerLoss('addsub', 'g', "\<C-X>")
endfunc

" A resumed 'g' that receives ESC must release the continuation state
" and not log EXEC.  A later fresh gJ must suspend/resume as a new
" command.  Without cleanup the stale record keeps active=TRUE, so
" the nested-suspension arm guard suppresses the later nchar WAIT and
" the fresh command produces no EXEC.  With cleanup, the fresh gJ gets
" its own WAIT/RESUME and logs EXEC exactly once.
func Test_normal_yield_g_resume_esc_cleans_up()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_gres_' .. getpid() .. '.log'
  let cb = 'Xexp_gres_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_gres_in_' .. getpid() .. '.txt')
  call delete('Xexp_gres_out_' .. getpid() .. '.txt')
  call delete('.Xexp_gres_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_gres_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " The gate queues ESC literally while WAITed.  A terminal ESC is a
  " partial-key prefix and could re-yield; queueing ESC in the target's
  " stuff buffer makes it the actual resumed NCHAR value.  A following
  " typed x wakes the outer wait and remains fresh after ESC is consumed.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb,
        \ "call feedkeys(nr2char(27), 'n')"))
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call term_sendkeys(buf, 'x')
  call TermWait(buf, 500)

  " No EXEC was logged for the aborted resumed 'g'; the slots were
  " released exactly once.
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'),
        \ 'LOG:' .. string(lines))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP WAIT"')),
        \ 'LOG:' .. string(lines))

  " The next fresh 'g' must own a new WAIT; release J to complete gJ.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)}, 15000)
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)}, 15000)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'),
        \ 'LOG:' .. string(lines))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP EXEC"')),
        \ 'LOG:' .. string(lines))
  call assert_match('^EXP EXEC cmd=103 nchar=74 extra=0$', lines[-1],
        \ 'LOG:' .. string(lines))

  call term_sendkeys(buf, ":w! Xexp_gres_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_gres_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aabbb'], readfile('Xexp_gres_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_gres_in_' .. getpid() .. '.txt')
  call delete('Xexp_gres_out_' .. getpid() .. '.txt')
  call delete('.Xexp_gres_in_' .. getpid() .. '.txt.swp')
endfunc

" Operator ownership must survive the entire logical character read, not just
" driver authorization.  A timer switches buffers only after RESUME, while
" vgetc() is blocked assembling a UTF-8 character from separately sent bytes.
func s:OperatorBufferDuringMultibyteRead(command)
  let prefix = 'Xexp_mbop_' .. a:command .. '_' .. getpid()
  let log = getcwd() .. '/' .. prefix .. '.log'
  let cb = getcwd() .. '/' .. prefix .. '_cb.txt'
  let state = prefix .. '_state.txt'
  let fresh = prefix .. '_fresh.txt'
  let file_a = prefix .. '_a.txt'
  let file_b = prefix .. '_b.txt'
  let extra = prefix .. '_extra.txt'
  let probe_extra = a:command == 'dg' && has('gui_gtk') && has('xim')
  call writefile(['aéz', 'keep A'], file_a, 'D')
  call writefile(['béz', 'keep B'], file_b, 'D')
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(fresh)
  call delete(extra)

  let buf = RunVimInTerminal('-n ' .. file_a,
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aéz', term_getline(buf, 1))})
  call term_sendkeys(buf, ':set hidden | badd ' .. file_b .. "\<CR>")
  if a:command == 'df'
    " Isolate logical-input authorization from the separate output-flush
    " boundary; a bad search must be prevented even with no showcmd flush.
    call term_sendkeys(buf, ":set noshowcmd\<CR>")
  endif
  if a:command == 'finish'
    call term_sendkeys(buf, ":call bufload(bufnr('" .. file_b .. "'))\<CR>")
  endif
  if a:command == 'dg'
    " After assembly, this NCHAR would select EXTRA.  The status callback
    " makes even entry into that invalid phase observable without new input.
    if probe_extra
      let script = prefix .. '_probe.vim'
      call writefile([
            \ 'func ExtraStatus()',
            \ '  if mode(1) =~# ''^R'' && filereadable(' .. string(log) .. ')',
            \ '    if len(filter(readfile(' .. string(log) .. '), ''v:val ==# "EXP RESUME"'')) == 1',
            \ '      call writefile([''EXTRA''], ' .. string(extra) .. ')',
            \ '    endif',
            \ '  endif',
            \ '  return 0',
            \ 'endfunc',
            \ 'set imstatusfunc=ExtraStatus',
            \ 'let &langmap = ''ér'''], script, 'D')
      call term_sendkeys(buf, ':source ' .. script .. "\<CR>")
    else
      call term_sendkeys(buf, ":let &langmap = 'é' .. nr2char(39)\<CR>")
    endif
  endif

  " The timer cannot mutate before authorization: only the outer loop writes
  " RESUME, and no timer-service point lies between it and driver validation.
  " It then fires inside the non-yielding continuation-byte read.  The marker
  " is written after bnext; until it exists no remaining UTF-8 byte is sent.
  let mutation = a:command == 'finish'
        \ ? "call feedkeys(nr2char(27), 'x')" : 'bnext'
  if probe_extra
    let mutation .= ' | setlocal iminsert=2'
  endif
  call term_sendkeys(buf, ":let g:GateR = {t -> filereadable('" .. cb
        \ .. "') ? 0 : (filereadable('" .. log .. "') && "
        \ .. "len(filter(readfile('" .. log
        \ .. "'), 'v:val =~# \"^EXP RESUME\"')) == 1 "
        \ .. "? execute(\"" .. mutation .. " | call writefile(['CB'], '" .. cb
        \ .. "')\") : timer_start(100, g:GateR))}"
        \ .. " | call timer_start(100, g:GateR)\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, a:command == 'finish' ? 'df' : a:command)
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  call assert_false(filereadable(cb))

  " term_sendkeys() encodes characters; ch_sendraw() sends exactly one byte.
  " C3 A9 is é.  Supplying only C3 makes the resumer wait inside vgetc(),
  " after its lower request has returned that first byte.
  let channel = job_getchannel(term_getjob(buf))
  call ch_sendraw(channel, "\xc3")
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME'],
        \ readfile(log))
  call ch_sendraw(channel, "\xa9")
  let completion = a:command == 'finish' ? 'EXP EXEC' : 'EXP ABANDON'
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^" .. completion')) == 1)}, 15000)
  let events = ['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME',
        \ a:command == 'finish'
        \ ? 'EXP EXEC cmd=102 nchar=233 extra=0' : 'EXP ABANDON']
  call assert_equal(events, readfile(log))
  if probe_extra
    call assert_false(filereadable(extra), 'invalid NCHAR entered EXTRA setup')
  endif
  if a:command == 'finish'
    " Before issuing an Ex command (which could cancel an operator itself),
    " a fresh motion must not complete the delete left pending by corruption.
    call term_sendkeys(buf, 'w')
  endif

  " Cancellation leaves both buffers unchanged; the finish_op case deletes
  " only the intended range.  Neither retains an operator or reinterprets the
  " already-consumed target as a fresh Normal command.
  call term_sendkeys(buf, ":call writefile([string(getbufline(bufnr('"
        \ .. file_a .. "'), 1, '$')), string(getbufline(bufnr('"
        \ .. file_b .. "'), 1, '$')), mode(1), string(getchar(1))], '"
        \ .. state .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(state))})
  call assert_equal([a:command == 'finish' ? "['z', 'keep A']"
        \ : "['aéz', 'keep A']", "['béz', 'keep B']", 'n', '0'],
        \ readfile(state))

  " A separate fresh destructive key executes once in the current buffer,
  " rather than completing a leaked operator or replacing the consumed target.
  call term_sendkeys(buf, 'x')
  call term_sendkeys(buf, ":call writefile([string(getbufline(bufnr('"
        \ .. file_a .. "'), 1, '$')), string(getbufline(bufnr('"
        \ .. file_b .. "'), 1, '$'))], '" .. fresh .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(fresh))})
  call assert_equal(a:command == 'finish'
        \ ? ["['z', 'eep A']", "['béz', 'keep B']"]
        \ : ["['aéz', 'keep A']", "['éz', 'keep B']"],
        \ readfile(fresh))
  call assert_equal(events, readfile(log))
  call StopVimInTerminal(buf)

  only!
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(fresh)
  call delete(extra)
endfunc

func Test_normal_yield_operator_buffer_during_multibyte_read()
  CheckRunVimInTerminal
  call s:OperatorBufferDuringMultibyteRead('df')
endfunc

func Test_normal_yield_operator_buffer_during_multibyte_prefix()
  CheckRunVimInTerminal
  call s:OperatorBufferDuringMultibyteRead('dg')
endfunc

func Test_normal_yield_finish_op_during_multibyte_read()
  CheckRunVimInTerminal
  call s:OperatorBufferDuringMultibyteRead('finish')
endfunc

" Literal replacement is another callback-capable read inside the resumed
" handler, after its initial Visual authorization.
func Test_normal_yield_visual_replace_literal_buffer_switch()
  CheckRunVimInTerminal

  let prefix = 'Xexp_literal_' .. getpid()
  let log = getcwd() .. '/' .. prefix .. '.log'
  let cb = getcwd() .. '/' .. prefix .. '_cb.txt'
  let state = prefix .. '_state.txt'
  let fresh = prefix .. '_fresh.txt'
  let file_a = prefix .. '_a.txt'
  let file_b = prefix .. '_b.txt'
  call writefile(['aaa'], file_a, 'D')
  call writefile(['bbb'], file_b, 'D')
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(fresh)

  let buf = RunVimInTerminal('-n ' .. file_a,
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ':set hidden | badd ' .. file_b .. "\<CR>")
  call term_sendkeys(buf, ":let g:GateR = {t -> filereadable('" .. cb
        \ .. "') ? 0 : (filereadable('" .. log .. "') && "
        \ .. "len(filter(readfile('" .. log
        \ .. "'), 'v:val =~# \"^EXP RESUME\"')) == 1 "
        \ .. "? execute(\"bnext | call writefile(['CB'], '" .. cb
        \ .. "')\") : timer_start(100, g:GateR))}"
        \ .. " | call timer_start(100, g:GateR)\<CR>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, '0vr')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  call assert_false(filereadable(cb))
  call term_sendkeys(buf, "\<C-V>")
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call assert_equal(['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME'],
        \ readfile(log))
  call term_sendkeys(buf, 'Q')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)}, 15000)
  let events = ['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
        \ 'EXP RESUME', 'EXP ABANDON']
  call assert_equal(events, readfile(log))
  call term_sendkeys(buf, ":call writefile([string(getbufline(bufnr('"
        \ .. file_a .. "'), 1, '$')), string(getbufline(bufnr('"
        \ .. file_b .. "'), 1, '$')), mode(1), string(getchar(1))], '"
        \ .. state .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(state))})
  call assert_equal(["['aaa']", "['bbb']", 'n', '0'], readfile(state))
  call term_sendkeys(buf, 'x')
  call term_sendkeys(buf, ":call writefile([string(getbufline(bufnr('"
        \ .. file_a .. "'), 1, '$')), string(getbufline(bufnr('"
        \ .. file_b .. "'), 1, '$'))], '" .. fresh .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(fresh))})
  call assert_equal(["['aaa']", "['bb']"], readfile(fresh))
  call assert_equal(events, readfile(log))
  call StopVimInTerminal(buf)
  only!
  call delete(log)
  call delete(cb)
  call delete(state)
  call delete(fresh)
endfunc

" Exercise callback mutation in NCHAR -> EXTRA setup without needing an X
" server: the existing input-method status callback runs in EXTRA setup.
" A provisional re-yield must be cancelled before another WAIT is published.
func Test_normal_yield_operator_buffer_not_recaptured()
  CheckRunVimInTerminal
  CheckFeature xim

  let prefix = 'Xexp_opref_' .. getpid()
  let log = getcwd() .. '/' .. prefix .. '.log'
  let cb = getcwd() .. '/' .. prefix .. '_cb.txt'
  let state = prefix .. '_state.txt'
  let script = prefix .. '_setup.vim'
  let file_a = prefix .. '_a.txt'
  let file_b = prefix .. '_b.txt'
  call writefile(['aaa'], file_a, 'D')
  call writefile(['bbb'], file_b, 'D')
  call delete(log)
  call delete(cb)
  call delete(state)
  let lines = [
        \ 'func StatusSwitch()',
        \ '  if !filereadable(' .. string(cb) .. ') && mode(1) =~# ''^R'' && filereadable(' .. string(log) .. ')',
        \ '    let events = readfile(' .. string(log) .. ')',
        \ '    if len(filter(events, ''v:val =~# "^EXP RESUME"'')) == 1',
        \ '        bnext',
        \ '        call writefile([''CB''], ' .. string(cb) .. ')',
        \ '    endif',
        \ '  endif',
        \ '  return 0',
        \ 'endfunc',
        \ 'set imstatusfunc=StatusSwitch']
  call writefile(lines, script, 'D')
  let buf = RunVimInTerminal('-n ' .. file_a,
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ':set hidden | badd ' .. file_b
        \ .. ' | source ' .. script .. "\<CR>")
  call term_sendkeys(buf, 'dg')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  call assert_false(filereadable(cb))
  call term_sendkeys(buf, 'r')
  call WaitForAssert({-> assert_true(filereadable(cb))})
  call WaitForAssert({-> assert_equal(1,
        \ len(filter(readfile(log), 'v:val =~# "^EXP ABANDON"')))})
  let events = ['EXP WAIT deadline=1',
        \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME',
        \ 'EXP ABANDON']
  call assert_equal(events, readfile(log))
  call term_sendkeys(buf, "\<Esc>")
  call term_sendkeys(buf, ":set imstatusfunc= | call writefile([string(getbufline(bufnr('"
        \ .. file_a .. "'), 1, '$')), string(getbufline(bufnr('"
        \ .. file_b .. "'), 1, '$')), mode(1)], '" .. state .. "')\<CR>")
  call WaitForAssert({-> assert_true(filereadable(state))})
  call assert_equal(["['aaa']", "['bbb']", 'n'], readfile(state))
  call assert_equal(events, readfile(log))
  call StopVimInTerminal(buf)
  only!
  call delete(log)
  call delete(cb)
  call delete(state)
endfunc

" The GUI write-delay path is a real callback-capable flush, after the target
" has been read.  No production test hook is needed: an existing Vim timer
" supplies input during WAIT and switches only after RESUME during that delay.
func Test_normal_yield_gui_writedelay_operator_buffer()
  CheckCanRunGui
  CheckFeature job
  CheckFeature timers

  let prefix = 'Xexp_gui_flush_' .. getpid()
  let log = getcwd() .. '/' .. prefix .. '.log'
  let before = getcwd() .. '/' .. prefix .. '_before.txt'
  let after = getcwd() .. '/' .. prefix .. '_after.txt'
  let script = prefix .. '_setup.vim'
  let file_a = prefix .. '_a.txt'
  let file_b = prefix .. '_b.txt'
  call writefile(['aéz'], file_a, 'D')
  call writefile(['béz'], file_b, 'D')
  call delete(log)
  call delete(before)
  call delete(after)
  let lines = [
        \ 'set hidden showcmd showcmdloc=last writedelay=100',
        \ 'edit ' .. file_a,
        \ 'badd ' .. file_b,
        \ 'let g:sent = 0',
        \ 'let g:switched = 0',
        \ 'let g:finished = 0',
        \ 'func SaveAndExit()',
        \ '  call writefile([string(getbufline(bufnr(' .. string(file_a) .. '), 1, ''$'')), string(getbufline(bufnr(' .. string(file_b) .. '), 1, ''$'')), mode(1)], ' .. string(after) .. ')',
        \ '  qa!',
        \ 'endfunc',
        \ 'func FlushGate(t)',
        \ '  if !filereadable(' .. string(log) .. ') || g:finished',
        \ '    return',
        \ '  endif',
        \ '  let events = readfile(' .. string(log) .. ')',
        \ '  let waits = len(filter(copy(events), ''v:val =~# "^EXP WAIT"''))',
        \ '  let resumes = len(filter(copy(events), ''v:val =~# "^EXP RESUME"''))',
        \ '  let abandons = len(filter(copy(events), ''v:val =~# "^EXP ABANDON"''))',
        \ '  if waits == 1 && resumes == 0 && !g:sent',
        \ '    let g:sent = 1',
        \ '    call feedkeys(''é'', ''nt'')',
        \ '  elseif resumes == 1 && !g:switched',
        \ '    let g:switched = 1',
        \ '    set writedelay=0',
        \ '    bnext',
        \ '  elseif abandons == 1',
        \ '    let g:finished = 1',
        \ '    call writefile([string(getbufline(bufnr(' .. string(file_a) .. '), 1, ''$'')), string(getbufline(bufnr(' .. string(file_b) .. '), 1, ''$'')), mode(1)], ' .. string(before) .. ')',
        \ '    call feedkeys("x:call SaveAndExit()\<CR>", ''nt'')',
        \ '  endif',
        \ 'endfunc',
        \ 'call timer_start(10, function(''FlushGate''), {''repeat'': -1})',
        \ 'call feedkeys(''df'', ''nt'')']
  call writefile(lines, script, 'D')
  let job = job_start(GetVimCommand() .. ' -g -f -n -S ' .. script,
        \ #{env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  try
    call assert_equal('run', job_status(job))
    if WaitForAssert({-> assert_true(filereadable(after))}, 15000) == 0
      call assert_equal(["['aéz']", "['béz']", 'n'], readfile(before))
      call assert_equal(["['aéz']", "['éz']", 'n'], readfile(after))
    endif
    call assert_true(filereadable(log))
    if filereadable(log)
      call assert_equal(['EXP WAIT deadline=1',
            \ 'EXP COUNTERS no_mapping=0 allow_keys=0',
            \ 'EXP RESUME', 'EXP ABANDON'], readfile(log))
    endif
  finally
    call job_stop(job)
    call delete(log)
    call delete(before)
    call delete(after)
  endtry
endfunc

" A resumed 'g' that reads 'r' NCHAR and then receives ESC in EXTRA
" must release the recorded EXTRA/repl/cp_extra state without logging
" EXEC.  A later fresh grx must create and resume its own NCHAR+EXTRA
" phases.  Without cleanup the stale EXTRA record blocks fresh arms;
" the fresh grx then produces no new WAIT/EXEC.  With cleanup it
" produces two fresh WAIT/RESUME pairs and executes grx exactly once.
func Test_normal_yield_r_resume_esc_extra_cleans_up()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_rres_' .. getpid() .. '.log'
  let cb = 'Xexp_rres_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_rres_in_' .. getpid() .. '.txt')
  call delete('Xexp_rres_out_' .. getpid() .. '.txt')
  call delete('.Xexp_rres_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_rres_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, s:GateWaitCountKeys(log, cb, 2,
        \ "call feedkeys(nr2char(27), 'n')"))
  call TermWait(buf, 200)
  " 'g' NCHAR suspends, then 'r' advances the resumed command to the
  " EXTRA read, which suspends.  The count-gated callback queues ESC
  " only after WAIT#2 is outstanding; terminal x wakes the outer wait
  " but remains fresh after the queued ESC is consumed.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call term_sendkeys(buf, 'r')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)
  call term_sendkeys(buf, 'x')
  call TermWait(buf, 500)

  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP EXEC"'),
        \ 'LOG:' .. string(lines))
  call assert_equal(2, len(filter(copy(lines), 'v:val =~# "^EXP WAIT"')),
        \ 'LOG:' .. string(lines))
  call assert_equal(2, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')),
        \ 'LOG:' .. string(lines))

  " A fresh grx must create its own NCHAR WAIT and EXTRA WAIT after
  " the aborted EXTRA record is cleaned up.  If the stale record
  " remains active, the nested-arm guard suppresses those WAITs and
  " the command cannot resume from the correct phase.  The wake x
  " above deleted the first 'a', so fresh grx replaces the next 'a'.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 3)}, 15000)
  call term_sendkeys(buf, 'r')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 4)}, 15000)
  call term_sendkeys(buf, 'x')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)}, 15000)
  let lines = readfile(log)
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'),
        \ 'LOG:' .. string(lines))
  call assert_equal(4, len(filter(copy(lines), 'v:val =~# "^EXP WAIT"')),
        \ 'LOG:' .. string(lines))
  call assert_equal(4, len(filter(copy(lines), 'v:val =~# "^EXP RESUME"')),
        \ 'LOG:' .. string(lines))
  call assert_equal(1, len(filter(copy(lines),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=114 extra=120$"')),
        \ 'LOG:' .. string(lines))

  call term_sendkeys(buf, ":w! Xexp_rres_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_rres_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  " The wake x left 'aa'; fresh grx replaces the first char with x.
  call assert_equal(['xa', 'bbb'], readfile('Xexp_rres_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_rres_in_' .. getpid() .. '.txt')
  call delete('Xexp_rres_out_' .. getpid() .. '.txt')
  call delete('.Xexp_rres_in_' .. getpid() .. '.txt.swp')
endfunc

" A nested normal_cmd inside the cedit cmdwin must not arm/yield a
" lower request while an outer Normal continuation owns the global
" record.  Type 'g' in the cmdwin and let it pause; if the nested
" arm+yield ever fires, the nested resume would fail foreign-oap
" validation and the cancellation could discard the live outer
" record.  With the documented nested-suspension fallback in place,
" the nested read blocks legacy, the cmdwin closes, the outer @=
" expression finishes, and EXEC is logged exactly once.
func Test_normal_yield_at_eq_cedit_forced_nested_suspension()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_neq_' .. getpid() .. '.log'
  let cb = 'Xexp_neq_cb_' .. getpid() .. '.txt'
  call delete(log)
  call delete(cb)
  call writefile(['aaa', 'bbb'], 'Xexp_neq_in_' .. getpid() .. '.txt')
  call delete('Xexp_neq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_neq_in_' .. getpid() .. '.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_neq_in_' .. getpid() .. '.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":call execute('set cedit=' .. nr2char(6))\<CR>")
  call TermWait(buf, 200)
  " The gate fires only after the outer WAIT is logged.
  call term_sendkeys(buf, s:GateWaitKeys(log, cb, ''))
  call TermWait(buf, 200)
  call term_sendkeys(buf, '@')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)}, 15000)
  call WaitForAssert({-> assert_true(filereadable(cb))}, 15000)

  " Release '=' so the expression prompt opens.  CTRL-F (cedit) opens
  " the command-line window.  Send the nested NCHAR prefix 'g' alone
  " and leave it pending: without the nested-suspension fallback it
  " would arm+yield, log WAIT#2, and its later resume would be
  " rejected as a foreign-oap continuation.  With the fallback the
  " nested read blocks legacy while we send its suffix separately.
  call term_sendkeys(buf, '=')
  call TermWait(buf, 200)
  call term_sendkeys(buf, "\<C-f>")
  call TermWait(buf, 200)
  call term_sendkeys(buf, 'g')
  call TermWait(buf, 500)
  call assert_equal(1, len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')),
        \ 'nested prefix must block, not WAIT: ' .. string(readfile(log)))
  call term_sendkeys(buf, 'j')
  call TermWait(buf, 300)
  " Build the expression text '"l"', leave insert mode, and accept
  " the cmdwin line.  It evaluates to the harmless macro "l".
  call term_sendkeys(buf, 'i"l"' . "\<Esc>\<CR>")
  call TermWait(buf, 500)

  let lines = readfile(log)
  " The outer record must NOT have been discarded: the nested driver
  " must not introduce a spurious ABANDON.  Exactly one outer WAIT
  " (the @ suspend).  No nested WAIT means the nested 'g' read
  " blocked legacy in the cmdwin and did not yield.
  call assert_equal([], filter(copy(lines), 'v:val =~# "^EXP ABANDON"'),
        \ 'LOG:' .. string(lines))
  call assert_equal(1, len(filter(copy(lines), 'v:val =~# "^EXP WAIT"')),
        \ 'LOG:' .. string(lines))
  " The outer @= expression returns and completes once; it must not
  " log ABANDON+EXEC.
  call assert_equal(1, len(filter(copy(lines),
        \ 'v:val =~# "^EXP EXEC cmd=64 nchar=61 extra=0$"')),
        \ 'LOG:' .. string(lines))

  " Later suspension must still work after the nested cmdwin
  " interaction: a fresh 'gJ' must suspend, resume, and execute.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)}, 15000)
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 2)}, 15000)
  let lines = readfile(log)
  call assert_match('^EXP EXEC cmd=103 nchar=74 extra=0$', lines[-1],
        \ 'LOG:' .. string(lines))
  call term_sendkeys(buf, ":w! Xexp_neq_out_" .. getpid() .. ".txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_neq_out_' .. getpid() .. '.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_neq_out_' .. getpid() .. '.txt'))

  only!
  call delete(log)
  call delete(cb)
  call delete('Xexp_neq_in_' .. getpid() .. '.txt')
  call delete('Xexp_neq_out_' .. getpid() .. '.txt')
  call delete('.Xexp_neq_in_' .. getpid() .. '.txt.swp')
endfunc

func s:MouseEpisodeBracket(command, old)
  let prefix = printf('Xepisode_%d_%d_%d', char2nr(a:command), a:old, getpid())
  let script = printf('%s.vim', prefix)
  let log = printf('%s/%s.log', getcwd(), prefix)
  let cb = printf('%s/%s_cb', getcwd(), prefix)
  let result = printf('%s_result', prefix)
  for file in [log, cb, result]
    call delete(file)
  endfor
  call writefile([
        \ 'set hidden mouse=a ttymouse=sgr mousemodel=extend selection=inclusive selectmode= clipboard=',
        \ 'file A', 'call setline(1, ''AAAAAA'')', 'set nomodified',
        \ 'let g:a = bufnr()', 'let g:awin = win_getid()',
        \ 'belowright new', 'file B', 'call setline(1, ''BBBBBB'')', 'set nomodified',
        \ 'let g:bwin = win_getid()', 'call win_gotoid(g:awin)',
        \ 'let g:fresh = 0 | let g:seen = 0 | let g:typed = 0',
        \ 'func FreshEpisode()',
        \ '  if v:char ==# "\<LeftDrag>" && !g:fresh',
        \ '    let g:fresh = 1',
        \ '    call test_setmouse(1, 1)',
        \ '    execute "normal! \<LeftMouse>"',
        \ '    let g:accepted = test_getvalue(''mouse_accepted_episode'')',
        \ a:old ? '' : '    call feedkeys("\<RightDrag>z", ''t'')',
        \ '    call test_setmouse(1, 5)',
        \ '  elseif v:char ==# "\<RightDrag>"',
        \ '    let g:seen += 1 | let g:typed = v:event.typed',
        \ '    let g:origin = test_getvalue(''mouse_input_episode'') | let g:state = test_getvalue(''mouse_input_episode_state'')',
        \ '  endif',
        \ 'endfunc',
        \ 'autocmd KeyInputPre * call FreshEpisode()',
        \ 'func EpisodeSnapshot()',
        \ printf('  call writefile([json_encode({''cursor'': getpos(''.''), ''mode'': mode(1), ''text'': getline(1), ''a'': bufexists(g:a), ''fresh'': g:fresh, ''seen'': g:seen, ''typed'': g:typed, ''pending'': getchar(1), ''accepted'': get(g:, ''accepted'', 0), ''origin'': get(g:, ''origin'', 0), ''state'': get(g:, ''state'', -1)})], %s)', string(result)),
        \ 'endfunc',
        \ 'noremap z <Cmd>call EpisodeSnapshot()<CR>',
        \ 'func EpisodeResume()',
        \ '  call win_execute(g:bwin, printf(''bwipeout! %d'', g:a))',
        \ '  call test_setmouse(1, 3)',
        \ printf('  call feedkeys("\<LeftDrag>%s", ''t'')', a:old ? '\<RightDrag>z' : ''),
        \ 'endfunc', 'redraw!'], script, 'D')
  let buf = RunVimInTerminal('',
        \ #{rows: 10, env: #{VIM_EXP_NORMAL_YIELD: '1', VIM_EXP_LOG: log}})
  try
    call term_sendkeys(buf, printf(":source %s\<CR>", script))
    call WaitForAssert({-> assert_match('AAAAAA', term_getline(buf, 1))})
    call ch_sendraw(job_getchannel(term_getjob(buf)), "\<Esc>[<0;1;1M")
    call TermWait(buf, 100)
    call term_sendkeys(buf, s:GateWaitKeys(log, cb, 'call EpisodeResume()'))
    call TermWait(buf, 100)
    call term_sendkeys(buf, printf('0v3l%s', a:command))
    call WaitForAssert({-> assert_true(filereadable(result))}, 15000)
    let state = json_decode(readfile(result)[0])
    let debug = string(state)
    call assert_true(state.accepted > 0, debug)
    if a:old
      call assert_true(state.origin > 0 && state.origin != state.accepted, debug)
      call assert_equal(2, state.state, debug)
    else
      call assert_equal(state.accepted, state.origin, debug)
      call assert_equal(1, state.state, debug)
    endif
    for name in ['accepted', 'origin', 'state']
      call remove(state, name)
    endfor
    call assert_equal(#{cursor: a:old ? [0, 1, 1, 0] : [0, 1, 5, 0],
          \ mode: a:old ? 'n' : 'v', text: 'BBBBBB', a: 0, fresh: 1,
          \ seen: 1, typed: v:true, pending: 0}, state,
          \ printf('%s %s episode %s', a:old ? 'old' : 'fresh', a:command, debug))
    call assert_equal(['EXP WAIT deadline=1',
          \ 'EXP COUNTERS no_mapping=0 allow_keys=0', 'EXP RESUME',
          \ 'EXP ABANDON'], readfile(log))
  finally
    call StopVimInTerminal(buf)
    only!
    for file in [log, cb, result]
      call delete(file)
    endfor
  endtry
endfunc

func Test_normal_yield_episode_old_drag()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:MouseEpisodeBracket(command, 1)
  endfor
endfunc

func Test_normal_yield_episode_fresh_drag()
  CheckRunVimInTerminal
  CheckFeature mouse_sgr
  for command in ['[', ']']
    call s:MouseEpisodeBracket(command, 0)
  endfor
endfunc

" PR09 uses the same outer-turn proof and WAIT gates as the suffix tests.
func s:CountStart(name, lines, setup, yielding = 1)
  let stem = $'Xpr09_{a:name}_{getpid()}'
  let test = #{stem: stem, log: $'{getcwd()}/{stem}.log',
        \ out: $'{stem}.out', fields: $'{stem}.fields', cb: $'{getcwd()}/{stem}.cb'}
  call writefile([], test.log)
  call writefile([], test.out)
  call writefile(a:lines, $'{stem}.txt')
  call writefile(a:setup +
        \ [$'noremap <F12> <Cmd>call writefile(map(readfile("{test.fields}"), {{_, expr -> string(eval(expr))}}), "{test.out}")<CR>'],
        \ $'{stem}.vim')
  let env = #{VIM_EXP_LOG: test.log}
  if a:yielding
    let env.VIM_EXP_NORMAL_YIELD = '1'
  endif
  let test.buf = RunVimInTerminal($'-n -S {stem}.vim {stem}.txt',
        \ #{rows: 10, env: env})
  return test
endfunc

func s:CountStop(test)
  call StopVimInTerminal(a:test.buf)
  for suffix in ['.log', '.out', '.cb', '.txt', '.vim', '.fields']
    call delete($'{a:test.stem}{suffix}')
  endfor
endfunc

func s:CountWait(test, count)
  call WaitForAssert({-> assert_equal(a:count,
        \ len(filter(readfile(a:test.log), 'v:val =~# "^EXP WAIT"')))})
  call assert_equal(a:count, len(filter(readfile(a:test.log),
        \ 'v:val ==# "EXP COUNTERS no_mapping=0 allow_keys=0"')))
endfunc

func s:CountExec(test, count)
  call WaitForAssert({-> assert_equal(a:count,
        \ len(filter(readfile(a:test.log), 'v:val =~# "^EXP EXEC"')))})
endfunc

func s:CountSnapshot(test, expressions)
  call writefile(a:expressions, a:test.fields)
  call writefile([], a:test.out)
  call term_sendkeys(a:test.buf, "\<F12>")
  call WaitForAssert({-> assert_true(!empty(readfile(a:test.out)))})
  return readfile(a:test.out)
endfunc

func Test_normal_yield_pr09_count()
  CheckRunVimInTerminal
  let test = s:CountStart('digits', repeat(['abcde'], 20), [])
  try
    call term_sendkeys(test.buf, '1')
    call s:CountWait(test, 1)
    call term_sendkeys(test.buf, '2')
    call s:CountWait(test, 2)
    call term_sendkeys(test.buf, "\<Del>")
    call s:CountWait(test, 3)
    call assert_equal([], filter(readfile(test.log), 'v:val =~# "^EXP EXEC"'))
    call term_sendkeys(test.buf, 'j')
    call s:CountExec(test, 1)
    call assert_equal(['2', '1'], s:CountSnapshot(test, ["line('.')", "col('.')"]))
    call assert_equal([], filter(readfile(test.log), 'v:val =~# "^EXP ABANDON"'))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_count_then_motion()
  CheckRunVimInTerminal
  let test = s:CountStart('motion', ['abxcxdx'], [])
  try
    call term_sendkeys(test.buf, '2')
    call s:CountWait(test, 1)
    call term_sendkeys(test.buf, 'f')
    call s:CountWait(test, 2)
    call term_sendkeys(test.buf, 'x')
    call s:CountExec(test, 1)
    call assert_equal(['1', '5'], s:CountSnapshot(test, ["line('.')", "col('.')"]))
    call assert_equal([], filter(readfile(test.log), 'v:val =~# "^EXP ABANDON"'))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_ctrl_w_counts()
  CheckRunVimInTerminal
  let test = s:CountStart('ctrlw', ['abcdef'],
        \ ['vsplit', 'let g:width = winwidth(0)', 'nnoremap 3 :let g:bad = 1<CR>'])
  try
    call term_sendkeys(test.buf, '2')
    call s:CountWait(test, 1)
    call term_sendkeys(test.buf, "\<C-W>")
    call s:CountWait(test, 2)
    call term_sendkeys(test.buf, '3')
    call s:CountWait(test, 3)
    call term_sendkeys(test.buf, '>')
    call s:CountExec(test, 1)
    call assert_equal(['6', '0'],
          \ s:CountSnapshot(test, ['winwidth(0) - g:width', "exists('g:bad')"]))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_zero_mapping_nested()
  CheckRunVimInTerminal
  CheckFeature timers
  let test = s:CountStart('zero', repeat(['abcde'], 20),
        \ ['let g:zero = 0', 'nnoremap 0 :let g:zero += 1<CR>'])
  try
    call term_sendkeys(test.buf, s:GateWaitKeys(test.log, test.cb, "execute('normal 0')"))
    call term_sendkeys(test.buf, '1')
    call s:CountWait(test, 1)
    call WaitForAssert({-> assert_true(filereadable(test.cb))})
    call term_sendkeys(test.buf, '0j')
    call s:CountExec(test, 1)
    call assert_equal(['11', '1'], s:CountSnapshot(test, ["line('.')", 'g:zero']))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_uncommitted_buffer_change()
  CheckRunVimInTerminal
  CheckFeature timers
  let test = s:CountStart('buffer', repeat(['old'], 5), [])
  try
    call term_sendkeys(test.buf, s:GateWaitKeys(test.log, test.cb,
          \ "enew | call setline(1, ['A', 'B', 'C', 'D', 'E']) | execute('normal! 2l')"))
    call term_sendkeys(test.buf, '3')
    call s:CountWait(test, 1)
    call WaitForAssert({-> assert_true(filereadable(test.cb))})
    call term_sendkeys(test.buf, 'j')
    call s:CountExec(test, 1)
    call assert_equal(['4', "'D'"], s:CountSnapshot(test, ["line('.')", "getline('.')"]))
    call assert_equal([], filter(readfile(test.log), 'v:val =~# "^EXP ABANDON"'))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_operator_register()
  CheckRunVimInTerminal
  CheckFeature timers
  let test = s:CountStart('operator', map(range(1, 10), {_, n -> string(n)}), [])
  try
    call term_sendkeys(test.buf, s:GateWaitKeys(test.log, test.cb, "execute('normal! 9l')"))
    call term_sendkeys(test.buf, '"a2')
    call s:CountWait(test, 1)
    call WaitForAssert({-> assert_true(filereadable(test.cb))})
    call term_sendkeys(test.buf, 'd2')
    call s:CountWait(test, 2)
    call term_sendkeys(test.buf, 'j')
    call s:CountExec(test, 2)
    call assert_equal(["'6'", "['1', '2', '3', '4', '5']"],
          \ s:CountSnapshot(test, ["getline(1)", "getreg('a', 1, 1)"]))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_operator_invalidation()
  CheckRunVimInTerminal
  CheckFeature timers
  let test = s:CountStart('invalid', ['old', 'old', 'old'], [])
  try
    call term_sendkeys(test.buf, s:GateWaitKeys(test.log, test.cb,
          \ "enew | call setline(1, 'ABCDE') | call feedkeys('x', 'nt')"))
    call term_sendkeys(test.buf, 'd3')
    call s:CountWait(test, 1)
    call WaitForAssert({-> assert_true(filereadable(test.cb))})
    call WaitForAssert({-> assert_equal(1,
          \ len(filter(readfile(test.log), 'v:val =~# "^EXP ABANDON"')))})
    call assert_equal(["'BCDE'"], s:CountSnapshot(test, ["getline(1)"]))
    call assert_equal([], filter(readfile(test.log), 'v:val =~# "^EXP EXEC"'))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_cancel_reuse()
  CheckRunVimInTerminal
  let test = s:CountStart('cancel', ['abxcxdx'], [])
  try
    call term_sendkeys(test.buf, '3')
    call s:CountWait(test, 1)
    " Disambiguate ESC from terminal prefixes; finite timeout work is PR10.
    call term_sendkeys(test.buf, "\<Esc>\<C-G>")
    call s:CountExec(test, 1)
    call term_sendkeys(test.buf, '2')
    call s:CountWait(test, 2)
    call term_sendkeys(test.buf, 'f')
    call s:CountWait(test, 3)
    call term_sendkeys(test.buf, 'x')
    call s:CountExec(test, 2)
    call assert_equal(['5'], s:CountSnapshot(test, ["col('.')"]))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_ordinary_count()
  CheckRunVimInTerminal
  for yielding in [0, 1]
    let test = s:CountStart($'ordinary_{yielding}', repeat(['abcde'], 5), [], yielding)
    try
      call term_sendkeys(test.buf, '3j')
      call assert_equal(['4'], s:CountSnapshot(test, ["line('.')"]))
      call assert_equal([], filter(readfile(test.log), 'v:val =~# "^EXP WAIT"'))
    finally
      call s:CountStop(test)
    endtry
  endfor
endfunc

func Test_normal_yield_pr09_mapping_context()
  CheckRunVimInTerminal
  CheckFeature timers
  let setup =<< trim END
    let g:starts = 0
    func CountPrefix()
      let g:starts += 1
      return '2'
    endfunc
    func CountMotion()
      let g:observed = [v:count, v:count1]
      return 'j'
    endfunc
    nnoremap <expr> Q CountPrefix()
    nnoremap <expr> <F2> CountMotion()
  END
  let test = s:CountStart('mapping', repeat(['abcdefghij'], 5), setup)
  try
    call term_sendkeys(test.buf, s:GateWaitKeys(test.log, test.cb, "execute('normal! 4l')"))
    call term_sendkeys(test.buf, 'Q')
    call s:CountWait(test, 1)
    call WaitForAssert({-> assert_true(filereadable(test.cb))})
    call term_sendkeys(test.buf, "\<F2>")
    call s:CountExec(test, 1)
    call assert_equal(['3', '5', '1', '[2, 2]'],
          \ s:CountSnapshot(test, ["line('.')", "col('.')", 'g:starts', 'g:observed']))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_mouse_provenance()
  CheckRunVimInTerminal
  CheckFeature timers
  let setup =<< trim END
    set mouse=a mousemodel=extend mousetime=0
    let g:press = "\<LeftMouse>"
    let g:drag = "\<LeftDrag>"
    call test_setmouse(1, 1)
    execute 'normal!' g:press
    func CountMouseReceipt()
      if v:char == g:drag
        let g:receipt = [test_getvalue('mouse_input_episode'), test_getvalue('mouse_input_episode_state')]
      endif
    endfunc
    autocmd KeyInputPre * call CountMouseReceipt()
  END
  for old in [0, 1]
    let test = s:CountStart($'mouse_{old}', ['abcdefghij'], setup)
    let mutation = old ? "call feedkeys(g:drag, 'nt') | " : ''
    let mutation .= "call test_setmouse(1, 1) | execute(printf('normal! %s', g:press))"
          \ . " | let g:fresh = test_getvalue('mouse_accepted_episode')"
          \ . " | call test_setmouse(1, 5)"
    if !old
      let mutation .= " | call feedkeys(g:drag, 'nt')"
    endif
    try
      call term_sendkeys(test.buf, s:GateWaitKeys(test.log, test.cb, mutation))
      call term_sendkeys(test.buf, '3')
      call s:CountWait(test, 1)
      call WaitForAssert({-> assert_true(filereadable(test.cb))})
      call s:CountExec(test, 1)
      call assert_equal([old ? '1' : '5', '1'], s:CountSnapshot(test,
            \ ["col('.')", "test_getvalue('mouse_accepted_episode') == g:fresh"]))
      call assert_equal(['1', '1'], s:CountSnapshot(test,
            \ [old ? 'g:receipt[0] != g:fresh' : 'g:receipt[0] == g:fresh',
            \ old ? 'index([-1, 2], g:receipt[1]) >= 0' : 'g:receipt[1] == 1']))
    finally
      call s:CountStop(test)
    endtry
  endfor
endfunc

func Test_normal_yield_pr09_count_suffix_invalidation()
  CheckRunVimInTerminal
  CheckFeature timers
  CheckFeature multi_byte
  let setup =<< trim END
    set encoding=utf-8
    let &langmap = 'éf'
    func SwitchCountSuffix(timer)
      if len(filter(readfile(g:count_log), 'v:val =~# "^EXP RESUME"')) == 1
        enew!
        call setline(1, 'ABC')
        call writefile(['CB'], g:count_cb)
      else
        call timer_start(20, function('SwitchCountSuffix'))
      endif
    endfunc
  END
  let test = s:CountStart('suffix_invalid', ['old text'], setup)
  try
    call term_sendkeys(test.buf,
          \ $":let g:count_log = '{test.log}' | let g:count_cb = '{test.cb}' | call timer_start(20, function('SwitchCountSuffix'))\<CR>")
    call term_sendkeys(test.buf, 'd2')
    call s:CountWait(test, 1)
    " Split the final command key inside the count reader's resumed vgetc.
    " The timer runs without KeyInputPre's textlock.  The dead operator must
    " be rejected before the translated f can select its suffix reader.
    let channel = job_getchannel(term_getjob(test.buf))
    call ch_sendraw(channel, "\xc3")
    call WaitForAssert({-> assert_true(filereadable(test.cb))})
    call ch_sendraw(channel, "\xa9xx")
    call WaitForAssert({-> assert_equal(1,
          \ len(filter(readfile(test.log), 'v:val =~# "^EXP ABANDON"')))})
    call assert_equal(["'C'"], s:CountSnapshot(test, ["getline(1)"]))
    call assert_equal([], filter(readfile(test.log), 'v:val =~# "^EXP EXEC"'))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_operator_count()
  CheckRunVimInTerminal
  CheckFeature timers
  let test = s:CountStart('operator_count', ['one two three four'], [])
  try
    call term_sendkeys(test.buf,
          \ s:GateWaitKeys(test.log, test.cb, 'let g:pr09_count_callback = 1'))
    call term_sendkeys(test.buf, 'd2')
    call s:CountWait(test, 1)
    call WaitForAssert({-> assert_true(filereadable(test.cb))})
    call term_sendkeys(test.buf, 'w')
    call s:CountExec(test, 1)
    call assert_equal(["'three four'", '1'], s:CountSnapshot(test,
          \ ["getline(1)", 'g:pr09_count_callback']))
    call assert_equal([], filter(readfile(test.log), 'v:val =~# "^EXP ABANDON"'))
  finally
    call s:CountStop(test)
  endtry
endfunc

func Test_normal_yield_pr09_first_read_nested()
  CheckRunVimInTerminal
  CheckFeature xim
  let setup =<< trim END
    let g:queried = 0
    func CountStatus()
      if v:count == 2 && !g:queried
        let g:queried = 1
        normal! 4l
      endif
      return 0
    endfunc
    set imstatusfunc=CountStatus
  END
  let test = s:CountStart('first_nested', repeat(['abcdefghij'], 5), setup)
  try
    call term_sendkeys(test.buf, '2')
    call s:CountWait(test, 1)
    call term_sendkeys(test.buf, 'j')
    call s:CountExec(test, 1)
    call assert_equal(['3', '5', '1'],
          \ s:CountSnapshot(test, ["line('.')", "col('.')", 'g:queried']))
  finally
    call s:CountStop(test)
  endtry
endfunc
" C4 regression: a zero mapping/keycode timeout is already-expired
" finite work, not a wait.  A mapping prefix inside the armed COUNT
" digit read with timeoutlen=0 must apply the timeout synchronously:
" the count then suspends once (INFINITE, legitimately) for the next
" digit.  Before the fix the IMMEDIATE deadline never counted as
" expired, so the prefix read suspended and re-suspended in a WAIT
" loop, and the WAIT count grows without bound.
func Test_normal_yield_zero_mapping_timeout()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ztmo.log'
  call delete(log)
  call writefile(['aaaaa', 'bbbbb', 'ccccc', 'ddddd', 'eeeee'],
        \ 'Xexp_ztmo_in.txt')
  call delete('Xexp_ztmo_pos.txt')
  call delete('.Xexp_ztmo_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ztmo_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, ":nnoremap xb j\<CR>")
  call term_sendkeys(buf, ":set timeout timeoutlen=0\<CR>")
  call term_sendkeys(buf, ":call writefile(['ready'], 'Xexp_ztmo_ready.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ztmo_ready.txt'))})
  call delete('Xexp_ztmo_ready.txt')
  call delete(log)

  " '3x' together on a fresh turn: '3' counts, then 'x' (a mapping
  " prefix with its continuation absent) times out at once, ending the
  " count; 3x deletes three characters, all synchronously, no WAIT.
  " Pre-fix the IMMEDIATE deadline never expired: the prefix read
  " suspended, and every immediate empty wakeup re-suspended it, an
  " unbounded WAIT loop that never executes.
  call term_sendkeys(buf, '3x')
  call TermWait(buf, 500)
  call WaitForAssert({-> assert_match('^aa$', term_getline(buf, 1))})
  if filereadable(log)
    call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP WAIT"'))
  endif

  call term_sendkeys(buf, ":w! Xexp_ztmo_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ztmo_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aa', 'bbbbb', 'ccccc', 'ddddd', 'eeeee'],
        \ readfile('Xexp_ztmo_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ztmo_in.txt')
  call delete('Xexp_ztmo_out.txt')
  call delete('Xexp_ztmo_ready.txt')
  call delete('.Xexp_ztmo_in.txt.swp')
endfunc

" C2 regression: handler waits must not leak no_mapping/allow_keys.
" The z-height read suspends with entry increments held; on suspension
" they are unwound (the resume re-invokes the handler from its top and
" re-applies them).  Before the fix the resume re-incremented on top
" of the held ones and released only once, leaking +1 per completion:
" a subsequent mapped key then silently fails to map.  Here F2->j must
" still move after a z-height session across WAITs (unmapped F2 would
" only beep, leaving the cursor put).
func Test_normal_yield_zcount_keeps_mapping()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_zleak.log'
  call delete(log)
  call writefile(['aaaaa', 'bbbbb', 'ccccc', 'ddddd', 'eeeee'],
        \ 'Xexp_zleak_in.txt')
  call delete('Xexp_zleak_pos.txt')
  call delete('.Xexp_zleak_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_zleak_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, ":nnoremap \<F2> j\<CR>")
  call term_sendkeys(buf, ":call writefile(['ready'], 'Xexp_zleak_ready.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_zleak_ready.txt'))})
  call delete('Xexp_zleak_ready.txt')
  call delete(log)

  " z-height session across two WAITs (NCHAR then ZCOUNT).
  call term_sendkeys(buf, 'z')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, '1')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, "\<CR>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})

  " A mapped key must still map after the session completed.
  call term_sendkeys(buf, "\<F2>")
  call TermWait(buf, 300)
  call term_sendkeys(buf, ":call writefile([string(line('.'))], 'Xexp_zleak_pos.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_zleak_pos.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['2'], readfile('Xexp_zleak_pos.txt'))

  only!
  call delete(log)
  call delete('Xexp_zleak_in.txt')
  call delete('Xexp_zleak_pos.txt')
  call delete('Xexp_zleak_ready.txt')
  call delete('.Xexp_zleak_in.txt.swp')
endfunc
