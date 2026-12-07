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

func Test_osc52_visual_put_read_disabled()
  let save_cpm = &clipmethod
  let save_read = &osc52read
  try
    set clipmethod=osc52 noosc52read
    new
    call setline(1, 'original text')
    call assert_fails('normal! 0v$"+p',
          \ 'E1590: OSC 52 clipboard reading is disabled by ''osc52read'' option')
    call assert_equal(['original text'], getline(1, '$'))
  finally
    bwipe!
    let &clipmethod = save_cpm
    let &osc52read = save_read
  endtry
endfunc

func Test_osc52_normal_put_read_disabled()
  let save_cpm = &clipmethod
  let save_read = &osc52read
  try
    set clipmethod=osc52 noosc52read
    new
    call setline(1, 'original text')
    call assert_fails('normal! "+p',
          \ 'E1590: OSC 52 clipboard reading is disabled by ''osc52read'' option')
    call assert_equal(['original text'], getline(1, '$'))
  finally
    bwipe!
    let &clipmethod = save_cpm
    let &osc52read = save_read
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

    call system(GetVimCommand() .. ' --cmd "set clipmethod=osc52" -es -S '
          \ .. script_file)
    call assert_equal(['1'], readfile(result_file))

    call system(GetVimCommand() .. ' --cmd "set noosc52read" -es -S '
          \ .. script_file)
    call assert_equal(['0'], readfile(result_file))

    call system(GetVimCommand() .. ' --cmd "set osc52read" -es -S '
          \ .. script_file)
    call assert_equal(['1'], readfile(result_file))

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

" Unsolicited replies must not change the last-yanked clipboard register.
" Read it through the unnamed register to avoid issuing an OSC 52 query.
func Test_osc52_plus_bel()
  let save_cpm = &clipmethod
  try
    set clipmethod=osc52 osc52read
    new
    call setline(1, 'old')
    normal! 0"+y$
    call assert_equal('old', getreg('"'))
    call feedkeys("\<Esc>]52;c;aGVsbG8=\x07", 'Lx!')
    call assert_equal('old', getreg('"'))
  finally
    bwipe!
    let &clipmethod = save_cpm
  endtry
endfunc

func Test_osc52_star_bel()
  let save_cpm = &clipmethod
  try
    set clipmethod=osc52 osc52read
    new
    call setline(1, 'old')
    normal! 0"*y$
    call feedkeys("\<Esc>]52;p;d29ybGQ=\x07", 'Lx!')
    call assert_equal('old', getreg('"'))
  finally
    bwipe!
    let &clipmethod = save_cpm
  endtry
endfunc

func Test_osc52_st_terminator()
  let save_cpm = &clipmethod
  try
    set clipmethod=osc52 osc52read
    new
    call setline(1, 'old')
    normal! 0"+y$
    call feedkeys("\<Esc>]52;c;aGk=\<Esc>\\", 'Lx!')
    call assert_equal('old', getreg('"'))
  finally
    bwipe!
    let &clipmethod = save_cpm
  endtry
endfunc

func Test_osc52_empty_clears()
  let save_cpm = &clipmethod
  try
    set clipmethod=osc52 osc52read
    new
    call setline(1, 'old')
    normal! 0"+y$
    call feedkeys("\<Esc>]52;c;\x07", 'Lx!')
    call assert_equal('old', getreg('"'))
  finally
    bwipe!
    let &clipmethod = save_cpm
  endtry
endfunc

func Test_osc52_invalid_preserves()
  let save_cpm = &clipmethod
  try
    set clipmethod=osc52 osc52read
    new
    call setline(1, 'keep')
    normal! 0"+y$
    call feedkeys("\<Esc>]52;c;!!!\x07", 'Lx!')
    call assert_equal('keep', getreg('"'))
  finally
    bwipe!
    let &clipmethod = save_cpm
  endtry
endfunc

func Test_osc52_multiline()
  let save_cpm = &clipmethod
  try
    set clipmethod=osc52 osc52read
    new
    call setline(1, 'keep')
    normal! 0"+y$
    call feedkeys("\<Esc>]52;c;bGluZTEKbGluZTIK\x07", 'Lx!')
    call assert_equal('keep', getreg('"'))
  finally
    bwipe!
    let &clipmethod = save_cpm
  endtry
endfunc

func Test_osc52_fragmented_response()
  let save_cpm = &clipmethod
  try
    set clipmethod=osc52 osc52read
    new
    call setline(1, 'old')
    normal! 0"+y$
    call feedkeys("\<Esc>]52;c;aGVs", 'Lx!')
    " No terminator yet: nothing may be imported.
    call assert_equal('old', getreg('"'))
    call feedkeys("bG8=\x07", 'Lx!')
    call assert_equal('old', getreg('"'))
  finally
    bwipe!
    let &clipmethod = save_cpm
  endtry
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

func Osc52WriteOutput(state, channel, msg)
  let a:state.output ..= a:msg
endfunc

func Test_osc52_explicit_method_enables_write()
  CheckUnix
  CheckFeature job
  if !exists('&clipmethod')
    throw 'Skipped: clipmethod option not supported'
  endif

  let cmd = substitute(GetVimCommand(), '--not-a-term', '', '')
        \ .. ' --cmd "set clipmethod=osc52"'
        \ .. ' -c "call setreg(''+'', ''explicit'')" -c qall!'
  let state = #{output: ''}
  let job = job_start(cmd, #{pty: 1, out_mode: 'raw',
        \ env: #{TERM: 'xterm', VIMOSC52: ''},
        \ out_cb: function('Osc52WriteOutput', [state])})
  try
    call WaitForAssert({-> assert_equal('dead', job_status(job))})
    call assert_equal(0, job_info(job).exitval)
    call assert_match("\e]52;c;ZXhwbGljaXQ=\x07", state.output)
  finally
    call job_stop(job, 'kill')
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
        \ ":set clipmethod=\<CR>:let $VIMOSC52 = ''\<CR>:call writefile([getreg('+')], 'Xosc52reply')\<CR>:qall!\<CR>")})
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
        \ env: #{TERM: 'xterm', COLORFGBG: '', VIMOSC52: ''},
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

func Osc52SwitchOutput(state, channel, msg)
  let a:state.output ..= a:msg
  if !a:state.queried && stridx(a:state.output, "\e]52;c;?\x07") >= 0
    let a:state.queried = 1
    let a:state.timer = timer_start(50,
          \ {-> ch_sendraw(a:channel, "\<Esc>]52;c;cmVwbHk=\x07")})
  endif
endfunc

func Osc52OtherResponseOutput(state, channel, msg)
  let a:state.output ..= a:msg
  if !a:state.queried && stridx(a:state.output, "\e]52;c;?\x07") >= 0
    let a:state.queried = 1
    call ch_sendraw(a:channel, "\e]999;notification\x07")
    let a:state.timer = timer_start(30,
          \ {-> ch_sendraw(a:channel, "\e]52;c;cmVwbHk=\x07")})
  endif
endfunc

" An unrelated OSC notification must not abort an outstanding read.
func Test_osc52_other_response_during_read()
  CheckUnix
  CheckFeature job
  CheckFeature timers
  CheckFeature termresponse
  call writefile(['set nocompatible clipmethod=osc52 osc52read',
        \ 'set t_RV= t_RF= t_u7='], 'Xosc52othervimrc', 'D')
  defer delete('Xosc52otherresult')
  call delete('Xosc52otherresult')
  let cmd = substitute(GetVimCommand('Xosc52othervimrc'), '--not-a-term', '', '')
        \ .. ' -c "call writefile([getreg(''+'')], ''Xosc52otherresult'')"'
        \ .. ' -c "qall!"'
  let state = #{output: '', queried: 0, timer: -1}
  let job = job_start(cmd, #{pty: 1, out_mode: 'raw',
        \ env: #{TERM: 'xterm', COLORFGBG: '', VIMOSC52: '1'},
        \ out_cb: function('Osc52OtherResponseOutput', [state])})
  try
    call WaitForAssert({-> assert_equal('dead', job_status(job))})
    call assert_equal(0, job_info(job).exitval)
    call assert_true(state.queried)
    call assert_true(filereadable('Xosc52otherresult'))
    if filereadable('Xosc52otherresult')
      call assert_equal(['reply'], readfile('Xosc52otherresult'))
    endif
  finally
    if state.timer > 0
      call timer_stop(state.timer)
    endif
    call job_stop(job, 'kill')
  endtry
endfunc

" A backend change during a request must not redirect its reply to register 0.
func Test_osc52_pending_backend_switch()
  CheckUnix
  CheckFeature job
  CheckFeature timers
  CheckFeature termresponse

  let lines =<< trim END
    set nocompatible clipmethod=osc52 osc52read
    set osctimeoutlen=1000 t_RV= t_RF= t_u7=
    func SwitchBackend(timer)
      set clipmethod=
      call setreg('0', 'sentinel')
      call writefile([v:clipmethod], 'Xosc52switched')
    endfunc
  END
  call writefile(lines, 'Xosc52switchvimrc', 'D')
  defer delete('Xosc52switched')
  defer delete('Xosc52switchresult')
  call delete('Xosc52switched')
  call delete('Xosc52switchresult')
  let cmd = substitute(GetVimCommand('Xosc52switchvimrc'),
        \ '--not-a-term', '', '')
        \ .. ' -c "call timer_start(10, function(''SwitchBackend''))"'
        \ .. ' -c "let g:result = getreg(''+'')"'
        \ .. ' -c "call writefile([getreg(''0''), g:result], ''Xosc52switchresult'')"'
        \ .. ' -c "qall!"'
  let state = #{output: '', queried: 0, timer: -1}
  let job = job_start(cmd, #{pty: 1, out_mode: 'raw',
        \ env: #{TERM: 'xterm', COLORFGBG: '', VIMOSC52: '1'},
        \ out_cb: function('Osc52SwitchOutput', [state])})
  try
    call WaitForAssert({-> assert_equal('dead', job_status(job))})
    call assert_equal(0, job_info(job).exitval)
    call assert_true(state.queried)
    call assert_true(filereadable('Xosc52switched'))
    if filereadable('Xosc52switched')
      call assert_equal(['none'], readfile('Xosc52switched'))
    endif
    call assert_true(filereadable('Xosc52switchresult'))
    if filereadable('Xosc52switchresult')
      let result = readfile('Xosc52switchresult')
      call assert_equal('sentinel', result[0])
      " With OSC52-only, VIMOSC52=1 still permits the in-flight response;
      " other builds may fall back to the local register after the switch.
      call assert_true(index(['sentinel', 'reply'], result[1]) >= 0)
    endif
  finally
    if state.timer > 0
      call timer_stop(state.timer)
    endif
    call job_stop(job, 'kill')
  endtry
endfunc

func Osc52ReginfoOutput(state, channel, msg)
  let a:state.output ..= a:msg
  let query_count = len(split(a:state.output, "\e]52;c;?\x07", 1)) - 1
  while a:state.queries < query_count
    let a:state.queries += 1
    let reply = a:state.queries == 1 ? 'Zmlyc3QK' : 'c2Vjb25k'
    call ch_sendraw(a:channel, "\<Esc>]52;c;" .. reply .. "\x07")
  endwhile
endfunc

" getreginfo() must use one clipboard response for contents and type.
func Test_osc52_getreginfo_snapshot()
  CheckUnix
  CheckFeature job
  CheckFeature termresponse

  call writefile(['set nocompatible clipmethod=osc52 osc52read',
        \ 'set t_RV= t_RF= t_u7='], 'Xosc52infovimrc', 'D')
  defer delete('Xosc52info')
  call delete('Xosc52info')
  let cmd = substitute(GetVimCommand('Xosc52infovimrc'),
        \ '--not-a-term', '', '')
        \ .. ' -c "let g:info = getreginfo(''+'')"'
        \ .. ' -c "call writefile([json_encode(g:info)], ''Xosc52info'')"'
        \ .. ' -c "qall!"'
  let state = #{output: '', queries: 0}
  let job = job_start(cmd, #{pty: 1, out_mode: 'raw',
        \ env: #{TERM: 'xterm', COLORFGBG: '', VIMOSC52: '1'},
        \ out_cb: function('Osc52ReginfoOutput', [state])})
  try
    call WaitForAssert({-> assert_equal('dead', job_status(job))})
    call assert_equal(0, job_info(job).exitval)
    call assert_equal(1, state.queries, 'one OSC 52 request')
    call assert_true(filereadable('Xosc52info'))
    if filereadable('Xosc52info')
      let info = json_decode(readfile('Xosc52info')[0])
      call assert_equal(['first'], info.regcontents)
      call assert_equal('V', info.regtype)
    endif
  finally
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
        \ 'set osctimeoutlen=1000 t_RV= t_RF= t_u7=',
        \ 'func ObserveOsc52Cached(timer)',
        \ '  call writefile([getreg(''+'')], ''Xosc52noreplycached'')',
        \ 'endfunc'],
        \ 'Xosc52noreplyvimrc', 'D')
  defer delete('Xosc52noreplyvimrc')
  defer delete('Xosc52noreplycached')
  let cmd = substitute(GetVimCommand('Xosc52noreplyvimrc'),
        \ '--not-a-term', '', '')
        \ .. ' -c "call setreg(''+'', ''cached'')"'
        \ .. ' -c "call timer_start(10, function(''ObserveOsc52Cached''))"'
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
    " setreg() stores and writes the value before getreg() asks for a read.
    call assert_match("\e]52;c;Y2FjaGVk\x07", state.output,
          \ 'setreg() wrote the cached value')
    call assert_true(state.queried, 'OSC 52 query was emitted')
    call assert_true(filereadable('Xosc52noreplycached'))
    if filereadable('Xosc52noreplycached')
      call assert_equal(['cached'], readfile('Xosc52noreplycached'),
            \ 'the cached + register was readable while its query was pending')
    endif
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
