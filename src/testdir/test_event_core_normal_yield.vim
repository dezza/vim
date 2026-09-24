" Temporary experiment vehicle for event-core-exp-normal-continuation.
" Proves one real mid-command Normal-mode input wait yields completely out
" of vim_editor_turn() (EXP WAIT observed in the outer loop) and resumes on
" a later turn to execute exactly once (single EXP EXEC plus the real gJ
" buffer effect).

source util/term_util.vim

func Test_normal_yield_two_turn()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_yield.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_yield_in.txt')
  call delete('Xexp_yield_out.txt')
  call delete('.Xexp_yield_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_yield_in.txt',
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
  call term_sendkeys(buf, ":w! Xexp_yield_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_yield_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_yield_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_yield_in.txt')
  call delete('Xexp_yield_out.txt')
  call delete('.Xexp_yield_in.txt.swp')
endfunc

" Cancelling a suspended wait with CTRL-C must abort the command, release
" the continuation slots, and leave the editor reusable: a following gJ
" still suspends, resumes and executes exactly once.
func Test_normal_yield_cancel_reuse()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_cancel.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_cancel_in.txt')
  call delete('Xexp_cancel_out.txt')
  call delete('.Xexp_cancel_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_cancel_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT', readfile(log)[0])

  " Cancel the suspended wait instead of completing it.
  call term_sendkeys(buf, "\<C-C>")
  call TermWait(buf, 200)
  " Vim is still alive and back in Normal mode: a fresh gJ works.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(len(readfile(log)) >= 2)})
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC cmd=103 nchar=74"')) == 1)})

  call term_sendkeys(buf, ":w! Xexp_cancel_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_cancel_out.txt'))})
  call StopVimInTerminal(buf)
  " Exactly one join: the cancelled 'g' did nothing, the second gJ joined.
  call assert_equal(['aaabbb'], readfile('Xexp_cancel_out.txt'))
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
  call delete('Xexp_cancel_in.txt')
  call delete('Xexp_cancel_out.txt')
  call delete('.Xexp_cancel_in.txt.swp')
endfunc

func Test_normal_yield_disabled_legacy()
  CheckRunVimInTerminal

  " Without the experiment environment the same keys behave exactly as
  " legacy blocking input: no markers, command still executes.
  call writefile(['aaa', 'bbb'], 'Xexp_legacy_in.txt')
  call delete('Xexp_legacy_out.txt')
  call delete('.Xexp_legacy_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_legacy_in.txt', #{rows: 10})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, 'gJ')
  call WaitForAssert({-> assert_match('aaabbb', term_getline(buf, 1))})
  call term_sendkeys(buf, ":w! Xexp_legacy_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_legacy_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_legacy_out.txt'))

  only!
  call delete('Xexp_legacy_in.txt')
  call delete('Xexp_legacy_out.txt')
  call delete('.Xexp_legacy_in.txt.swp')
endfunc

" A1 regression: a continuation-resume turn must dispatch before
" fresh-turn policy.  Legacy never fires SafeState mid-command (no main
" loop iteration runs between the keys); the resume turn must not fire
" it either.  Before the fix the resume turn ran fresh policy first and
" SafeState fired between WAIT and EXEC.
func Test_normal_yield_no_safestate_on_resume()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_safestate.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_safestate_in.txt')
  call delete('Xexp_safestate_out.txt')
  call delete('.Xexp_safestate_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_safestate_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " SafeState logging via autocmd (fires only through fresh-turn policy).
  call term_sendkeys(buf, ":autocmd SafeState * call writefile(['SAFE'], '"
        \ .. getcwd() .. "/Xexp_safestate.log', 'a')\<CR>")
  call TermWait(buf, 300)

  " Suspend mid-command, then complete: no SAFE may appear between the
  " WAIT and its matching EXEC.
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP EXEC"')) == 1)})
  let lines = readfile(log)
  let wait_idx = index(map(copy(lines), 'v:val =~# "^EXP WAIT"'), 1)
  let exec_idx = index(map(copy(lines), 'v:val =~# "^EXP EXEC"'), 1)
  call assert_true(wait_idx >= 0 && exec_idx > wait_idx)
  call assert_equal([], filter(lines[wait_idx + 1 : exec_idx - 1],
        \ 'v:val ==# "SAFE"'))

  call term_sendkeys(buf, ":w! Xexp_safestate_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_safestate_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_safestate_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_safestate_in.txt')
  call delete('Xexp_safestate_out.txt')
  call delete('.Xexp_safestate_in.txt.swp')
endfunc

" C6 regression: bind the yield permission to the intended read.  The
" nchar read arms; K_PS arrives synchronously with the pasted text, so
" the nested legacy-only paste must complete synchronously (blocking
" for its marker like legacy) rather than suspending ownerless.  The
" paste supplies 'J': exactly one WAIT (the nchar read) then one EXEC.
func Test_normal_yield_nested_paste_no_arm_leak()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_pastearm.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_pastearm_in.txt')
  call delete('Xexp_pastearm_out.txt')
  call delete('.Xexp_pastearm_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_pastearm_in.txt',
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

  call term_sendkeys(buf, ":w! Xexp_pastearm_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_pastearm_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_pastearm_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_pastearm_in.txt')
  call delete('Xexp_pastearm_out.txt')
  call delete('.Xexp_pastearm_in.txt.swp')
endfunc

" A callback during WAIT that durably switches buffer invalidates the
" suspended Normal session: the 'g' prefix must not resume in the new
" buffer.  A shell job exits 2s after the suspend; its exit callback
" runs ':bnext' synchronously during the outer wait.  The test then
" sends 'J' (wall-clock ordered after the exit).  Fixed behavior
" abandons (EXP ABANDON, no RESUME) and the fresh 'J' joins with a
" space; pre-repair the stale 'g' resumes as 'gJ' without one.
" NOTE: every first log touch guards filereadable (else readfile throws
" E484 instead of retrying).
func Test_normal_yield_stale_buffer_abandon()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_stalebuf.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_stalebuf_in.txt')
  call writefile(['qqq', 'www'], 'Xexp_stalebuf_2.txt')
  call delete('Xexp_stalebuf_out.txt')
  call delete('.Xexp_stalebuf_in.txt.swp')
  call delete('.Xexp_stalebuf_2.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_stalebuf_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " Setup is synchronous: open the second file (alternate becomes
  " in.txt), jump back with CTRL-^, arm the exiting job.
  call term_sendkeys(buf, ":edit Xexp_stalebuf_2.txt\<CR>")
  call WaitForAssert({-> assert_match('qqq', term_getline(buf, 1))})
  call term_sendkeys(buf, "\<C-^>")
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":call job_start(['sh', '-c', 'sleep 2'],"
        \ .. " {'exit_cb': {j, s -> execute('bnext')}})\<CR>")

  " Suspend a 'g' prefix wait in buffer 1 (WAIT#1).
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})

  " The job exits during the outer wait and its callback switches
  " buffer (screen shows in2); the later 'J' releases the wait.  The
  " validator rejects the switched session: abandon, then the fresh
  " 'J' joins with a space in buffer 2.
  call TermWait(buf, 4000)
  call WaitForAssert({-> assert_match('qqq', term_getline(buf, 1))})
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP ABANDON"')) == 1)})
  call term_sendkeys(buf, ":w! Xexp_stalebuf_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_stalebuf_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['qqq www'], readfile('Xexp_stalebuf_out.txt'))
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP RESUME"'))

  only!
  call delete(log)
  call delete('Xexp_stalebuf_in.txt')
  call delete('Xexp_stalebuf_2.txt')
  call delete('Xexp_stalebuf_out.txt')
  call delete('.Xexp_stalebuf_in.txt.swp')
  call delete('.Xexp_stalebuf_2.txt.swp')
endfunc

" Same shape for Visual state left active by a callback: the suspended
" 'g' must not resume into the visual session.  The job exit callback
" selects two lines; fixed behavior abandons and the fresh visual 'J'
" joins with a space, while a stale 'gJ' would join without one.
func Test_normal_yield_callback_transient_valid()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_cbvalid.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_cbvalid_in.txt')
  call delete('Xexp_cbvalid_out.txt')
  call delete('Xexp_cbvalid_cb.txt')
  call delete('.Xexp_cbvalid_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_cbvalid_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, ":call job_start(['sh', '-c', 'sleep 2'],"
        \ .. " {'exit_cb': {j, s -> writefile(['cb'],"
        \ .. " 'Xexp_cbvalid_cb.txt')}})\<CR>")

  " Suspend a 'g' prefix wait (WAIT#1).
  call term_sendkeys(buf, 'g')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')) == 1)})

  " The job exits during the outer wait and the callback runs (file
  " appears) without invalidating; the later 'J' releases the wait and
  " the valid session resumes as 'gJ'.
  call TermWait(buf, 4000)
  call WaitForAssert({-> assert_true(filereadable('Xexp_cbvalid_cb.txt'))})
  call term_sendkeys(buf, 'J')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP RESUME"')) == 1)})
  call term_sendkeys(buf, ":w! Xexp_cbvalid_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_cbvalid_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaabbb'], readfile('Xexp_cbvalid_out.txt'))
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP ABANDON"'))

  only!
  call delete(log)
  call delete('Xexp_cbvalid_in.txt')
  call delete('Xexp_cbvalid_out.txt')
  call delete('Xexp_cbvalid_cb.txt')
  call delete('.Xexp_cbvalid_in.txt.swp')
endfunc
