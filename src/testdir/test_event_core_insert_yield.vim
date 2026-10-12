" Temporary experiment vehicle for event-core-pr13-insert-main.
" Proves the ordinary edit() next-key wait yields completely out of
" vim_editor_turn() (EXP WAIT observed in the outer loop) and resumes on
" a later turn to insert exactly once (single EXP INSERT EXEC plus the
" real buffer effect).  Replace shares the same wait; cancel/reuse
" proves slot release.

source util/term_util.vim

func Test_insert_yield_two_turn()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_in.txt')
  call delete('Xexp_ins_out.txt')
  call delete('.Xexp_ins_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " Turn 1: 'i' enters Insert; the main next-key wait must suspend out
  " to the outer loop instead of blocking inside the editor turn.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT deadline=1$', readfile(log)[0])
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP INSERT EXEC"'))

  " Turn 2: supply 'x'; it must insert once, then suspend again waiting
  " for the next key (still in Insert, no completion yet).
  call term_sendkeys(buf, 'x')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP INSERT EXEC"'))
  call WaitForAssert({-> assert_match('xaaa', term_getline(buf, 1))})

  " Turn 3: ESC leaves Insert synchronously; exactly one completion.
  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})
  call assert_equal(['EXP INSERT EXEC cmd=105 c=27'],
        \ filter(readfile(log), 'v:val =~# "^EXP INSERT EXEC"'))

  call term_sendkeys(buf, ":w! Xexp_ins_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['xaaa'], readfile('Xexp_ins_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_in.txt')
  call delete('Xexp_ins_out.txt')
  call delete('.Xexp_ins_in.txt.swp')
endfunc

func Test_insert_yield_replace()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_rep.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_rep_in.txt')
  call delete('Xexp_ins_rep_out.txt')
  call delete('.Xexp_ins_rep_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_rep_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " 'R' enters Replace via the same main wait (INFINITE deadline).
  call term_sendkeys(buf, 'R')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT deadline=1$', readfile(log)[0])

  " 'y' replaces the character under the cursor exactly once.
  call term_sendkeys(buf, 'y')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call WaitForAssert({-> assert_match('yaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})
  call assert_equal(['EXP INSERT EXEC cmd=82 c=27'],
        \ filter(readfile(log), 'v:val =~# "^EXP INSERT EXEC"'))

  call term_sendkeys(buf, ":w! Xexp_ins_rep_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_rep_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['yaa'], readfile('Xexp_ins_rep_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_rep_in.txt')
  call delete('Xexp_ins_rep_out.txt')
  call delete('.Xexp_ins_rep_in.txt.swp')
endfunc

func Test_insert_yield_cancel_reuse()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_cancel.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_cancel_in.txt')
  call delete('Xexp_ins_cancel_out.txt')
  call delete('.Xexp_ins_cancel_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_cancel_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " Suspend in Insert, then abort with CTRL-C: the slot must release
  " and leave the editor reusable.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT', readfile(log)[0])

  call term_sendkeys(buf, "\<C-C>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  " A fresh Insert still suspends, resumes and inserts exactly once.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, 'z')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 3)})
  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 2)})

  call term_sendkeys(buf, ":w! Xexp_ins_cancel_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_cancel_out.txt'))})
  call StopVimInTerminal(buf)
  " The cancelled 'i' inserted nothing; the second session added one 'z'.
  call assert_equal(['zaaa'], readfile('Xexp_ins_cancel_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_cancel_in.txt')
  call delete('Xexp_ins_cancel_out.txt')
  call delete('.Xexp_ins_cancel_in.txt.swp')
endfunc

" C7: Visual-block Insert stays legacy-synchronous (its replication
" frame has no continuation).  The whole operator completes in one
" turn with no WAIT, and the block is replicated exactly.
func Test_insert_yield_block_insert_stays_sync()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_blk.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_blk_in.txt')
  call delete('Xexp_blk_out.txt')
  call delete('.Xexp_blk_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_blk_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<C-V>jIx\<Esc>")
  call TermWait(buf, 800)
  call WaitForAssert({-> assert_match('xaaa', term_getline(buf, 1))})
  call WaitForAssert({-> assert_match('xbbb', term_getline(buf, 2))})
  if filereadable(log)
    call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP WAIT"'))
  endif

  call term_sendkeys(buf, ":w! Xexp_blk_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_blk_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['xaaa', 'xbbb'], readfile('Xexp_blk_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_blk_in.txt')
  call delete('Xexp_blk_out.txt')
  call delete('.Xexp_blk_in.txt.swp')
endfunc

" C7: Visual-block change stays legacy-synchronous for the same reason.
func Test_insert_yield_block_change_stays_sync()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_blk_c.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_blk_c_in.txt')
  call delete('Xexp_blk_c_out.txt')
  call delete('.Xexp_blk_c_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_blk_c_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<C-V>jcy\<Esc>")
  call TermWait(buf, 800)
  call WaitForAssert({-> assert_match('yaa', term_getline(buf, 1))})
  call WaitForAssert({-> assert_match('ybb', term_getline(buf, 2))})
  if filereadable(log)
    call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP WAIT"'))
  endif

  call term_sendkeys(buf, ":w! Xexp_blk_c_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_blk_c_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['yaa', 'ybb'], readfile('Xexp_blk_c_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_blk_c_in.txt')
  call delete('Xexp_blk_c_out.txt')
  call delete('.Xexp_blk_c_in.txt.swp')
endfunc

" C7: a count before Insert must not leak into a later operator via a
" skipped opcount save.  3ix then dw deletes exactly one word.
func Test_insert_yield_count_does_not_leak()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_cnt.log'
  call delete(log)
  call writefile(['one two three'], 'Xexp_cnt_in.txt')
  call delete('Xexp_cnt_out.txt')
  call delete('.Xexp_cnt_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_cnt_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('one', term_getline(buf, 1))})

  call term_sendkeys(buf, '3ix')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, "\<Esc>0dw")
  call TermWait(buf, 500)
  call term_sendkeys(buf, ":w! Xexp_cnt_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_cnt_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['two three'], readfile('Xexp_cnt_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_cnt_in.txt')
  call delete('Xexp_cnt_out.txt')
  call delete('.Xexp_cnt_in.txt.swp')
endfunc

" C7: register state stays exact across a suspended Insert session: a
" yank to a, an Insert, a delete, then an explicit put from a.
func Test_insert_yield_register_exactness()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_reg.log'
  call delete(log)
  call writefile(['aaa', 'bbb'], 'Xexp_reg_in.txt')
  call delete('Xexp_reg_out.txt')
  call delete('.Xexp_reg_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_reg_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, '"ayy')
  call TermWait(buf, 300)
  call term_sendkeys(buf, 'Ix')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, "\<Esc>dd")
  call TermWait(buf, 500)
  call term_sendkeys(buf, '"ap:w! Xexp_reg_out.txt')
  call term_sendkeys(buf, "\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_reg_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['bbb', 'aaa'], readfile('Xexp_reg_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_reg_in.txt')
  call delete('Xexp_reg_out.txt')
  call delete('.Xexp_reg_in.txt.swp')
endfunc

" C7: CTRL-O across WAITs runs the command once, then re-enters Insert
" through the transferred epilogue (not the abandoned frame).
func Test_insert_yield_ctrl_o_reenter()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ctrlo.log'
  call delete(log)
  call writefile(['aaaaa', 'bbbbb', 'ccccc', 'ddddd', 'eeeee'],
        \ 'Xexp_ctrlo_in.txt')
  call delete('Xexp_ctrlo_out.txt')
  call delete('.Xexp_ctrlo_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ctrlo_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaaaa', term_getline(buf, 1))})

  " 'a' suspends (WAIT#1); CTRL-O exits to Normal synchronously
  " (EXEC#1); '3j' runs once and the transferred epilogue re-enters
  " Insert, which suspends again (WAIT#2); 'X' inserts once; ESC
  " completes (EXEC#2).
  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, "\<C-O>3jX")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 2)})
  call term_sendkeys(buf, ":w! Xexp_ctrlo_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ctrlo_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaaaa', 'bbbbb', 'ccccc', 'dXdddd', 'eeeee'],
        \ readfile('Xexp_ctrlo_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ctrlo_in.txt')
  call delete('Xexp_ctrlo_out.txt')
  call delete('.Xexp_ctrlo_in.txt.swp')
endfunc

" K_IGNORE across WAIT: a key mapped to <Nop> inside suspended Insert
" input is skipped by the main loop without disturbing the session.
" The following real key inserts exactly once.
func Test_insert_yield_ignore_across_wait()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ign.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ign_in.txt')
  call delete('Xexp_ign_out.txt')
  call delete('.Xexp_ign_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ign_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, ":inoremap Q \<Nop>\<CR>")
  call term_sendkeys(buf, ":call writefile(['ready'], 'Xexp_ign_ready.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ign_ready.txt'))})
  call delete('Xexp_ign_ready.txt')
  call delete(log)

  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  " Q maps to <Nop> (skipped in-loop), x inserts, then the main wait.
  call term_sendkeys(buf, 'Qx')
  call WaitForAssert({-> assert_match('xaaa', term_getline(buf, 1))})
  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  call term_sendkeys(buf, ":w! Xexp_ign_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ign_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['xaaa'], readfile('Xexp_ign_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ign_in.txt')
  call delete('Xexp_ign_out.txt')
  call delete('Xexp_ign_ready.txt')
  call delete('.Xexp_ign_in.txt.swp')
endfunc

func Test_insert_yield_ctrl_bsl()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_bsl.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_bsl_in.txt')
  call delete('Xexp_ins_bsl_out.txt')
  call delete('.Xexp_ins_bsl_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_bsl_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " 'i' suspends at the main wait; CTRL-\ alone suspends again inside
  " the suffix helper with its owned no_mapping/allow_keys unwound.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call assert_match('^EXP WAIT deadline=1$', readfile(log)[0])
  call term_sendkeys(buf, nr2char(28))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})

  " CTRL-N completes the suffix once and leaves to Normal mode.
  call term_sendkeys(buf, nr2char(14))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})
  call assert_equal(['EXP INSERT EXEC cmd=105 c=14'],
        \ filter(readfile(log), 'v:val =~# "^EXP INSERT EXEC"'))
  call assert_equal(2, len(filter(readfile(log), 'v:val =~# "^EXP WAIT"')))

  call term_sendkeys(buf, ":w! Xexp_ins_bsl_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_bsl_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaa'], readfile('Xexp_ins_bsl_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_bsl_in.txt')
  call delete('Xexp_ins_bsl_out.txt')
  call delete('.Xexp_ins_bsl_in.txt.swp')
endfunc

func Test_insert_yield_ctrl_g()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_cg.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_cg_in.txt')
  call delete('Xexp_ins_cg_out.txt')
  call delete('.Xexp_ins_cg_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_cg_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " 'i' and the first 'a' each reach the main wait.  CTRL-G then
  " suspends inside its helper with the main frame held underneath.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, nr2char(7))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 3)})

  " CTRL-G u starts a new undo block and stays in Insert; then 'x' inserts.
  call term_sendkeys(buf, 'u')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 4)})
  call term_sendkeys(buf, 'x')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 5)})
  call WaitForAssert({-> assert_match('axaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  " The undo boundary leaves the first inserted 'a' intact.
  call term_sendkeys(buf, 'u')
  call WaitForAssert({-> assert_match('aaaa', term_getline(buf, 1))})
  call term_sendkeys(buf, ":w! Xexp_ins_cg_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_cg_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaaa'], readfile('Xexp_ins_cg_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_cg_in.txt')
  call delete('Xexp_ins_cg_out.txt')
  call delete('.Xexp_ins_cg_in.txt.swp')
endfunc

" A non-N/G/O key after CTRL-\ is pushed back and reread after the helper
" suspends.  It must be handled exactly once.
func Test_insert_yield_ctrl_bsl_fallback()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_bslf.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_bslf_in.txt')
  call delete('Xexp_ins_bslf_out.txt')
  call delete('.Xexp_ins_bslf_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_bslf_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, nr2char(28))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, 'xy')
  call WaitForAssert({-> assert_match('xyaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  call term_sendkeys(buf, ":w! Xexp_ins_bslf_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_bslf_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(["\<C-Bslash>xyaaa"], readfile('Xexp_ins_bslf_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_bslf_in.txt')
  call delete('Xexp_ins_bslf_out.txt')
  call delete('.Xexp_ins_bslf_in.txt.swp')
endfunc

func Test_insert_yield_ctrl_r()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_cr.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_cr_in.txt')
  call delete('Xexp_ins_cr_out.txt')
  call delete('.Xexp_ins_cr_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_cr_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " Yank 'a' so register 0 has content, cursor back to column 1.
  call term_sendkeys(buf, '"0yl')
  call TermWait(buf, 200)

  " 'i' suspends at the main wait; CTRL-R alone suspends inside ins_reg.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, nr2char(18))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})

  " '0' inserts the register once, then the main wait suspends.
  call term_sendkeys(buf, '0')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 3)})
  call assert_equal(repeat(['EXP COUNTERS no_mapping=0 allow_keys=0'], 3),
        \ filter(readfile(log), 'v:val =~# "^EXP COUNTERS"'))
  call WaitForAssert({-> assert_match('aaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  call term_sendkeys(buf, ":w! Xexp_ins_cr_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_cr_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaaa'], readfile('Xexp_ins_cr_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_cr_in.txt')
  call delete('Xexp_ins_cr_out.txt')
  call delete('.Xexp_ins_cr_in.txt.swp')
endfunc

func Test_insert_yield_ctrl_r_literal()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_crl.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_crl_in.txt')
  call delete('Xexp_ins_crl_out.txt')
  call delete('.Xexp_ins_crl_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_crl_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, '"ayl')
  call TermWait(buf, 200)

  " CTRL-R CTRL-R takes the literal third-key path, suspending at both
  " helper reads while carrying the first key across the second WAIT.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, nr2char(18))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, nr2char(18))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 3)})

  " 'a' inserts register a once, then the main wait suspends.
  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 4)})
  call assert_equal(repeat(['EXP COUNTERS no_mapping=0 allow_keys=0'], 4),
        \ filter(readfile(log), 'v:val =~# "^EXP COUNTERS"'))
  call WaitForAssert({-> assert_match('aaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  call term_sendkeys(buf, ":w! Xexp_ins_crl_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_crl_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['aaaa'], readfile('Xexp_ins_crl_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_crl_in.txt')
  call delete('Xexp_ins_crl_out.txt')
  call delete('.Xexp_ins_crl_in.txt.swp')
endfunc

func Test_insert_yield_ctrl_v_digits()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_cv.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_cv_in.txt')
  call delete('Xexp_ins_cv_out.txt')
  call delete('.Xexp_ins_cv_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_cv_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " CTRL-V alone suspends inside the literal parser with an empty accumulator.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, nr2char(22))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})

  " '1' resumes with a partial number (i=1, cc=1), then suspends again.
  call term_sendkeys(buf, '1')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 3)})

  " '00' completes 100 = 'd', inserts once, and reaches the main wait.
  call term_sendkeys(buf, '00')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 4)})
  call WaitForAssert({-> assert_match('daaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  call term_sendkeys(buf, ":w! Xexp_ins_cv_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_cv_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['daaa'], readfile('Xexp_ins_cv_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_cv_in.txt')
  call delete('Xexp_ins_cv_out.txt')
  call delete('.Xexp_ins_cv_in.txt.swp')
endfunc

func Test_insert_yield_digraph()
  CheckFeature digraphs
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_dg.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_dg_in.txt')
  call delete('Xexp_ins_dg_out.txt')
  call delete('.Xexp_ins_dg_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_dg_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  " CTRL-K alone suspends at the first digraph read.
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, nr2char(11))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})

  " 'a' is carried across the second suspend; 'e' completes ae -> æ.
  call term_sendkeys(buf, 'a')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 3)})
  call term_sendkeys(buf, 'e')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 4)})
  call WaitForAssert({-> assert_match('æaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  call term_sendkeys(buf, ":w! Xexp_ins_dg_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_dg_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['æaaa'], readfile('Xexp_ins_dg_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_dg_in.txt')
  call delete('Xexp_ins_dg_out.txt')
  call delete('.Xexp_ins_dg_in.txt.swp')
endfunc

" A second CTRL-V parser starts from zero even when typed ahead after the
" first parser finishes in a resumed turn.
func Test_insert_yield_ctrl_v_twice()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_cv2.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_cv2_in.txt')
  call delete('Xexp_ins_cv2_out.txt')
  call delete('.Xexp_ins_cv2_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_cv2_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, nr2char(22))
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 2)})
  call term_sendkeys(buf, '1')
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) == 3)})

  " Finish 100 ('d'), then start a fresh parser for 065 ('A').
  call term_sendkeys(buf, '00' .. nr2char(22) .. '065')
  call WaitForAssert({-> assert_match('dAaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})

  call term_sendkeys(buf, ":w! Xexp_ins_cv2_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_cv2_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['dAaaa'], readfile('Xexp_ins_cv2_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_cv2_in.txt')
  call delete('Xexp_ins_cv2_out.txt')
  call delete('.Xexp_ins_cv2_in.txt.swp')
endfunc

func Test_insert_yield_bracketed_paste()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_bp.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_bp_in.txt')
  call delete('Xexp_ins_bp_out.txt')
  call delete('.Xexp_ins_bp_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_bp_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})

  " Split the paste at the ESC prefix of the end marker.
  call term_sendkeys(buf, "\<Esc>[200~hel\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) >= 2)})
  call WaitForAssert({-> assert_match('helaaa', term_getline(buf, 1))})

  " Resume from the saved marker prefix.  The end marker stays silent.
  call term_sendkeys(buf, '[201~')
  call WaitForAssert({-> assert_match('helaaa', term_getline(buf, 1))})
  call WaitForAssert({-> assert_true(
        \ stridx(term_getline(buf, 1), '[201~') == -1)})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})
  call term_sendkeys(buf, ":w! Xexp_ins_bp_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_bp_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['helaaa'], readfile('Xexp_ins_bp_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_bp_in.txt')
  call delete('Xexp_ins_bp_out.txt')
  call delete('.Xexp_ins_bp_in.txt.swp')
endfunc

func Test_insert_yield_paste_keeps_semantics()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_ps.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_ps_in.txt')
  call delete('Xexp_ins_ps_out.txt')
  call delete('.Xexp_ins_ps_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_ps_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, ":set smartindent\<CR>")
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})

  " Suspend with '{' inserted and the pasted newline still pending.
  call term_sendkeys(buf, "\<Esc>[200~{")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) >= 2)})

  " The resumed newline remains raw under the temporary 'paste' option.
  call term_sendkeys(buf, "\<CR>foo\<Esc>[201~")
  call WaitForAssert({-> assert_match('fooaaa', term_getline(buf, 2))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})
  call term_sendkeys(buf, ":w! Xexp_ins_ps_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_ps_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['{', 'fooaaa'], readfile('Xexp_ins_ps_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_ps_in.txt')
  call delete('Xexp_ins_ps_out.txt')
  call delete('.Xexp_ins_ps_in.txt.swp')
endfunc

func Test_insert_yield_paste_keeps_user_paste()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_pu.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_pu_in.txt')
  call delete('Xexp_ins_pu_out.txt')
  call delete('Xexp_ins_pu_flag.txt')
  call delete('.Xexp_ins_pu_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_pu_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, ":set paste\<CR>")
  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})

  call term_sendkeys(buf, "\<Esc>[200~xy")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) >= 2)})
  call term_sendkeys(buf, "z\<Esc>[201~")
  call WaitForAssert({-> assert_match('xyzaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})
  call term_sendkeys(buf, ":call writefile([string(&paste)], 'Xexp_ins_pu_flag.txt')\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_pu_flag.txt'))})
  call term_sendkeys(buf, ":w! Xexp_ins_pu_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_pu_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['1'], readfile('Xexp_ins_pu_flag.txt'))
  call assert_equal(['xyzaaa'], readfile('Xexp_ins_pu_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_pu_in.txt')
  call delete('Xexp_ins_pu_out.txt')
  call delete('Xexp_ins_pu_flag.txt')
  call delete('.Xexp_ins_pu_in.txt.swp')
endfunc

func Test_insert_yield_block_paste_stays_sync()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_blk_paste.log'
  call delete(log)
  call writefile(['aaa', 'bbb', 'ccc'], 'Xexp_blk_paste_in.txt')
  call delete('Xexp_blk_paste_out.txt')
  call delete('.Xexp_blk_paste_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_blk_paste_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<C-V>jjI")
  call TermWait(buf, 500)
  call term_sendkeys(buf, "\<Esc>[200~hel\<Esc>")
  call TermWait(buf, 800)
  if filereadable(log)
    call assert_equal([], filter(readfile(log), 'v:val =~# "^EXP WAIT"'))
  endif

  call term_sendkeys(buf, '[201~')
  call TermWait(buf, 500)
  call term_sendkeys(buf, "\<Esc>")
  call TermWait(buf, 500)
  call term_sendkeys(buf, ":w! Xexp_blk_paste_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_blk_paste_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['helaaa', 'helbbb', 'helccc'],
        \ readfile('Xexp_blk_paste_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_blk_paste_in.txt')
  call delete('Xexp_blk_paste_out.txt')
  call delete('.Xexp_blk_paste_in.txt.swp')
endfunc

func Test_insert_yield_second_paste_starts_fresh()
  CheckRunVimInTerminal

  let log = getcwd() .. '/Xexp_ins_bp2.log'
  call delete(log)
  call writefile(['aaa'], 'Xexp_ins_bp2_in.txt')
  call delete('Xexp_ins_bp2_out.txt')
  call delete('.Xexp_ins_bp2_in.txt.swp')

  let buf = RunVimInTerminal('-n Xexp_ins_bp2_in.txt',
        \ #{rows: 10,
        \   env: #{VIM_EXP_NORMAL_YIELD: '1',
        \          VIM_EXP_LOG: log}})
  call WaitForAssert({-> assert_match('aaa', term_getline(buf, 1))})

  call term_sendkeys(buf, 'i')
  call WaitForAssert({-> assert_true(filereadable(log)
        \ && len(readfile(log)) > 0)})
  call term_sendkeys(buf, "\<Esc>[200~AB\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP WAIT"')) >= 2)})
  call term_sendkeys(buf, "[201~\<Esc>[200~CD\<Esc>[201~")
  call WaitForAssert({-> assert_match('ABCDaaa', term_getline(buf, 1))})

  call term_sendkeys(buf, "\<Esc>")
  call WaitForAssert({-> assert_true(len(filter(readfile(log),
        \ 'v:val =~# "^EXP INSERT EXEC"')) == 1)})
  call term_sendkeys(buf, ":w! Xexp_ins_bp2_out.txt\<CR>")
  call WaitForAssert({-> assert_true(filereadable('Xexp_ins_bp2_out.txt'))})
  call StopVimInTerminal(buf)
  call assert_equal(['ABCDaaa'], readfile('Xexp_ins_bp2_out.txt'))

  only!
  call delete(log)
  call delete('Xexp_ins_bp2_in.txt')
  call delete('Xexp_ins_bp2_out.txt')
  call delete('.Xexp_ins_bp2_in.txt.swp')
endfunc
