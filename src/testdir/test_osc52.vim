" Tests for core OSC52 clipboard read responses ("+" and "*" registers).

CheckFeature osc52

let s:osc52read_default = &osc52read
let $VIMOSC52 = '1'
set osc52read

func Test_osc52_00_read_option_default()
  call assert_false(s:osc52read_default)
  call assert_fails('sandbox set noosc52read', 'E48:')
endfunc

func Test_osc52_01_read_disabled()
  let save_cpm = &clipmethod
  let save_osc52read = &osc52read
  try
    set clipmethod=osc52 noosc52read
    call assert_fails('echo getreg("+")',
          \ 'E1590: OSC 52 clipboard reading is disabled by ''osc52read'' option')
  finally
    let &clipmethod = save_cpm
    let &osc52read = save_osc52read
  endtry
endfunc

func Test_osc52_environment_read_default()
  let save_env = $VIMOSC52
  let result_file = 'Xosc52env'
  let script_file = 'Xosc52env.vim'
  try
    call writefile(['call writefile([string(&osc52read)], "' .. result_file .. '")',
          \ 'qa!'], script_file)
    let $VIMOSC52 = '1'
    call system(GetVimCommand() .. ' -es -S ' .. script_file)
    call assert_equal(['0'], readfile(result_file))

    let $VIMOSC52 = '2'
    call system(GetVimCommand() .. ' -es -S ' .. script_file)
    call assert_equal(['1'], readfile(result_file))

    call system(GetVimCommand() .. ' --cmd "set noosc52read" -es -S '
          \ .. script_file)
    call assert_equal(['0'], readfile(result_file))

    call writefile(['set noosc52read',
          \ 'call writefile([string(&osc52read)], "' .. result_file .. '")',
          \ 'qa!'], script_file)
    call system(GetVimCommand() .. ' -es -S ' .. script_file)
    call assert_equal(['0'], readfile(result_file))

    let $VIMOSC52 = 'invalid'
    call writefile(['call writefile([string(&osc52read)], "' .. result_file .. '")',
          \ 'qa!'], script_file)
    call system(GetVimCommand() .. ' -es -S ' .. script_file)
    call assert_equal(['0'], readfile(result_file))
  finally
    let $VIMOSC52 = save_env
    call delete(result_file)
    call delete(script_file)
  endtry
endfunc

func Test_osc52_plus_bel()
  set osc52read
  call setreg('+', 'old')
  call feedkeys("\<Esc>]52;c;aGVsbG8=\x07", 'Lx!')
  call assert_equal('old', getreg('+'))
endfunc

func Test_osc52_star_bel()
  set osc52read
  call setreg('*', 'old')
  call feedkeys("\<Esc>]52;p;d29ybGQ=\x07", 'Lx!')
  call assert_equal('old', getreg('*'))
endfunc

func Test_osc52_st_terminator()
  set osc52read
  call setreg('+', 'old')
  call feedkeys("\<Esc>]52;c;aGk=\<Esc>\\", 'Lx!')
  call assert_equal('old', getreg('+'))
endfunc

func Test_osc52_empty_clears()
  set osc52read
  call setreg('+', 'old')
  call feedkeys("\<Esc>]52;c;\x07", 'Lx!')
  call assert_equal('old', getreg('+'))
endfunc

func Test_osc52_invalid_preserves()
  set osc52read
  call setreg('+', 'keep')
  call feedkeys("\<Esc>]52;c;!!!\x07", 'Lx!')
  call assert_equal('keep', getreg('+'))
endfunc

func Test_osc52_multiline()
  set osc52read
  call setreg('+', 'keep')
  call feedkeys("\<Esc>]52;c;bGluZTEKbGluZTIK\x07", 'Lx!')
  call assert_equal('keep', getreg('+'))
endfunc

func Test_osc52_fragmented_response()
  set osc52read
  call setreg('+', 'old')
  call feedkeys("\<Esc>]52;c;aGVs", 'Lx!')
  " No terminator yet: nothing may be imported.
  call assert_equal('old', getreg('+'))
  call feedkeys("bG8=\x07", 'Lx!')
  call assert_equal('old', getreg('+'))
endfunc

func Test_osc52_preserves_current_register()
  if !exists('+clipmethod')
    throw 'Skipped: clipmethod option not supported'
  endif
  let save_clipmethod = &clipmethod
  let save_clipboard = ''
  if exists('+clipboard')
    let save_clipboard = &clipboard
  endif
  try
    set osc52read
    set clipmethod=osc52
    if v:clipmethod !=# 'osc52'
      throw 'Skipped: OSC 52 clipboard backend unavailable'
    endif
    if exists('+clipboard')
      set clipboard=
    endif
    call setline(1, 'keepme')
    normal! yy
    call assert_equal("keepme\n", @")
    call setreg('+', 'old')
    call feedkeys("\<Esc>]52;c;aGVsbG8=\x07", 'Lx!')
    call assert_equal("keepme\n", @")
    call assert_equal('', getreg('+'))
  finally
    if exists('+clipboard')
      let &clipboard = save_clipboard
    endif
    let &clipmethod = save_clipmethod
  endtry
endfunc

func Test_osc52_clipmethod_selected()
  if !exists('&clipmethod')
    throw 'Skipped: clipmethod option not supported'
  endif
  let save_cpm = &clipmethod
  try
    silent! set clipmethod=osc52
    if v:clipmethod == 'osc52'
      call assert_equal(1, has('clipboard_working'))
    else
      " Build without the normal clipboard machinery: cleanly unavailable.
      call assert_equal('none', v:clipmethod)
    endif
  finally
    let &clipmethod = save_cpm
  endtry
endfunc

func Osc52HandoffOutput(state, channel, msg)
  let a:state.output ..= a:msg
  if !a:state.queried && stridx(a:state.output, "\e]52;c;?\x07") >= 0
    let a:state.queried = 1
    " Arrive after the OSC52 read timeout, during Vim's exit cleanup.
    let a:state.timer = timer_start(120,
          \ {-> ch_sendraw(a:channel, "\<Esc>]52;c;bGVhay1tZQ==\x07")})
  endif
endfunc

func Test_osc52_late_reply_before_shell_handoff()
  CheckUnix
  CheckFeature job
  CheckFeature timers
  CheckFeature termresponse
  CheckExecutable stty
  CheckExecutable dd

  let reader =<< trim END
    #!/bin/sh
    old=$(stty -g) || exit 1
    trap 'status=$?; trap - 0; stty "$old"; exit "$status"' 0
    stty raw -echo min 0 time 3 || exit 1
    dd bs=1 count=1024 > Xosc52handoffinput
  END
  call writefile(reader, 'Xosc52handoff.sh', 'D')
  call writefile(['set nocompatible clipmethod=osc52 osc52read t_RV= t_RF= t_u7=',
        \ 'set lines=2 termbackgroundwait=0',
        \ 'set t_ti=START-TERMCAP t_te=STOP-TERMCAP'],
        \ 'Xosc52handoffvimrc', 'D')
  defer delete('Xosc52handoffinput')
  call delete('Xosc52handoffinput')

  let cmd = substitute(GetVimCommand('Xosc52handoffvimrc'),
        \ '--not-a-term', '', '')
        \ .. ' -c "let g:osc52_test = getreg(''+'')"'
        \ .. ' -c "qall!" && sh Xosc52handoff.sh'
  let state = #{output: '', queried: 0, timer: -1}
  let job = job_start([&shell, &shellcmdflag, cmd], #{pty: 1, out_mode: 'raw',
        \ env: #{TERM: 'xterm', COLORFGBG: '', VIMOSC52: '1'},
        \ out_cb: function('Osc52HandoffOutput', [state])})
  try
    call WaitForAssert({-> assert_equal('dead', job_status(job))})
    call assert_equal(0, job_info(job).exitval)
    call assert_true(state.queried)
    call assert_true(state.timer > 0)
    call assert_equal([], timer_info(state.timer))
    call assert_true(filereadable('Xosc52handoffinput'), state.output)
    if filereadable('Xosc52handoffinput')
      call assert_equal(0, getfsize('Xosc52handoffinput'))
    endif
  finally
    if state.timer > 0
      call timer_stop(state.timer)
    endif
    call job_stop(job, 'kill')
  endtry
endfunc

func Osc52LatencyOutput(state, channel, msg)
  let a:state.output ..= a:msg
  let a:state.query_count = len(split(a:state.output, "\e]52;c;?\x07", 1)) - 1
  if !a:state.queried && stridx(a:state.output, "\e]52;c;?\x07") >= 0
    let a:state.queried = 1
    let a:state.query_time = reltime()
    let keys = "iresponsive\<Esc>"
          \ .. ":call writefile(getline(1, '$'), 'Xosc52latency')\<CR>"
    let a:state.input_timer = timer_start(10,
          \ {-> ch_sendraw(a:channel, keys)})
    let a:state.input_poll_timer = timer_start(5,
          \ {-> Osc52LatencyPollInput(a:state)})
    " OSC 52 reads are capped at 100 ms; reply near that deadline.
    let a:state.reply_timer = timer_start(80,
          \ {-> Osc52LatencyReply(a:state, a:channel)})
  endif
endfunc

func Osc52LatencyPollInput(state)
  if filereadable('Xosc52latency')
        \ && readfile('Xosc52latency') ==# ['responsive']
    let a:state.input_before_reply = 1
    let a:state.input_elapsed_ms = reltimefloat(reltime(a:state.query_time)) * 1000
  elseif reltimefloat(reltime(a:state.query_time)) * 1000 < 100
    let a:state.input_poll_timer = timer_start(5,
          \ {-> Osc52LatencyPollInput(a:state)})
  endif
endfunc

func Osc52LatencyReply(state, channel)
  let a:state.input_before_reply = filereadable('Xosc52latency')
        \ && readfile('Xosc52latency') ==# ['responsive']
  let a:state.reply_elapsed_ms = reltimefloat(reltime(a:state.query_time)) * 1000
  let a:state.query_count_before_reply = a:state.query_count
  call ch_sendraw(a:channel, "\<Esc>]52;c;bGF0ZS1yZXBseQ==\x07")
  let a:state.quit_timer = timer_start(100,
        \ {-> ch_sendraw(a:channel,
        \ ":let $VIMOSC52 = ''\<CR>:call writefile([getreg('+')], 'Xosc52reply')\<CR>:qall!\<CR>")})
endfunc

func Test_osc52_delayed_reply_keeps_editor_input()
  CheckUnix
  CheckFeature job
  CheckFeature timers
  CheckFeature termresponse
  CheckFeature reltime

  call delete('Xosc52latency')
  defer delete('Xosc52latency')
  call delete('Xosc52reply')
  defer delete('Xosc52reply')
  let vimrc = ['set nocompatible clipmethod=osc52 osc52read',
        \ 'set osctimeoutlen=1000 t_RV= t_RF= t_u7=']
  call writefile(vimrc, 'Xosc52latencyvimrc', 'D')
  defer delete('Xosc52latencyvimrc')

  let cmd = substitute(GetVimCommand('Xosc52latencyvimrc'),
        \ '--not-a-term', '', '')
        \ .. ' -c "let g:osc52_test = getreg(''+'')"'
  let state = #{output: '', queried: 0, query_count: 0,
        \ query_count_before_reply: 0,
        \ input_before_reply: 0, reply_elapsed_ms: -1,
        \ input_elapsed_ms: -1, query_time: [],
        \ input_timer: -1, input_poll_timer: -1,
        \ reply_timer: -1, quit_timer: -1}
  let job = job_start(cmd, #{pty: 1, out_mode: 'raw',
        \ env: #{TERM: 'xterm', COLORFGBG: '', VIMOSC52: '1'},
        \ out_cb: function('Osc52LatencyOutput', [state])})
  try
    call WaitForAssert({-> assert_equal('dead', job_status(job))})
    call assert_equal(0, job_info(job).exitval)
    call assert_true(state.queried, 'OSC 52 query was emitted: ' .. string(state.output))
    call assert_equal(1, state.query_count_before_reply,
          \ 'only the initial query was emitted before the delayed reply')
    call assert_equal(1, state.query_count, 'register readback sends no second query')
    call assert_true(state.input_before_reply,
          \ 'editor processed input before the near-timeout reply')
    call assert_true(state.reply_elapsed_ms < 100,
          \ 'near-timeout reply arrived before the 100 ms read timeout')
    call assert_true(state.input_elapsed_ms >= 0,
          \ 'editor input processing was observed by the bounded poll')
    call assert_true(state.input_elapsed_ms < 100,
          \ 'editor input was processed before the 100 ms read timeout')
    call assert_true(state.input_elapsed_ms < state.reply_elapsed_ms,
          \ 'editor input was processed before the reply')
    call assert_true(state.input_timer > 0, 'input was scheduled')
    call assert_true(state.reply_timer > 0, 'delayed reply was scheduled')
    call assert_equal([], timer_info(state.input_timer), 'input timer fired')
    call assert_equal([], timer_info(state.reply_timer), 'reply timer fired')
    call assert_equal([], timer_info(state.quit_timer), 'quit timer fired')
    call assert_true(filereadable('Xosc52latency'))
    if filereadable('Xosc52latency')
      call assert_equal(['responsive'], readfile('Xosc52latency'))
    endif
    call assert_true(filereadable('Xosc52reply'))
    if filereadable('Xosc52reply')
      call assert_equal([''], readfile('Xosc52reply'))
    endif
  finally
    if state.input_timer > 0
      call timer_stop(state.input_timer)
    endif
    if state.input_poll_timer > 0
      call timer_stop(state.input_poll_timer)
    endif
    if state.reply_timer > 0
      call timer_stop(state.reply_timer)
    endif
    if state.quit_timer > 0
      call timer_stop(state.quit_timer)
    endif
    call job_stop(job, 'kill')
  endtry
endfunc

func Osc52NoReplyOutput(state, channel, msg)
  let a:state.output ..= a:msg
  if !a:state.queried && stridx(a:state.output, "\e]52;c;?\x07") >= 0
    let a:state.queried = 1
    let a:state.query_time = reltime()
  endif
endfunc

func Test_osc52_no_reply_times_out()
  CheckUnix
  CheckFeature job
  CheckFeature termresponse
  CheckFeature reltime

  call delete('Xosc52noreply')
  defer delete('Xosc52noreply')
  call writefile(['set nocompatible clipmethod=osc52 osc52read',
        \ 'set osctimeoutlen=1000 t_RV= t_RF= t_u7='],
        \ 'Xosc52noreplyvimrc', 'D')
  defer delete('Xosc52noreplyvimrc')
  let cmd = substitute(GetVimCommand('Xosc52noreplyvimrc'),
        \ '--not-a-term', '', '')
        \ .. ' -c "call setreg(''+'', ''cached'')"'
        \ .. ' -c "let g:osc52_test = getreg(''+'')"'
        \ .. ' -c "let $VIMOSC52 = ''''"'
        \ .. ' -c "call writefile([g:osc52_test], ''Xosc52noreply'')"'
        \ .. ' -c "qall!"'
  let state = #{output: '', queried: 0, query_time: []}
  let job = job_start(cmd, #{pty: 1, out_mode: 'raw',
        \ env: #{TERM: 'xterm', COLORFGBG: '', VIMOSC52: '1'},
        \ out_cb: function('Osc52NoReplyOutput', [state])})
  try
    call WaitForAssert({-> assert_equal('dead', job_status(job))})
    call assert_equal(0, job_info(job).exitval)
    call assert_true(state.queried, 'OSC 52 query was emitted')
    call assert_equal(1,
          \ len(split(state.output, "\e]52;c;?\x07", 1)) - 1,
          \ 'no reply caused a repeated query')
    call assert_true(filereadable('Xosc52noreply'))
    if filereadable('Xosc52noreply')
      call assert_equal([''], readfile('Xosc52noreply'))
    endif
    call assert_inrange(80, 500,
          \ reltimefloat(reltime(state.query_time)) * 1000,
          \ 'no-reply query completed near its bounded 100 ms timeout')
  finally
    call job_stop(job, 'kill')
  endtry
endfunc
