" Vim syntax file
" Language:     SUSE package changes
" Maintainer:   Christoffer Aasted <dezzadk@gmail.com>
" Last Change:  2026 Nov 23

if exists("b:current_syntax")
  finish
endif

let s:cpo_save = &cpo
set cpo&vim

syn match susechangesSeparator /^-\{67}$/
let s:date = '^\a\{3} \a\{3} [ 0-9]\d \d\d:\d\d:\d\d \a\+\%( \a\+\)\= \d\{4} - .*$'
if get(g:, 'susechanges_style_warnings', 1)
  syn match susechangesMissingBlank /^.*\S.*$/ contained
  syn sync minlines=2
  let s:nextgroup = ' nextgroup=susechangesMissingBlank skipnl'
else
  let s:nextgroup = ''
endif
execute printf('syn match susechangesDate /%s/ contains=susechangesEmail%s',
      \ escape(s:date, '/'), s:nextgroup)
unlet s:date s:nextgroup
syn match susechangesEmail
      \ /[[:alnum:]._%+-]\+@[[:alnum:].-]\+\.[[:alpha:]]\{2,}/
syn match susechangesBullet    /^- /
syn match susechangesSubBullet /^  \* /
syn match susechangesBugReference /\<\(boo\|bnc\|bsc\|fate\)#\d\+\>/
syn match susechangesReference /\<jsc#[[:alpha:]][[:alnum:]_]*-\d\+\>/
syn match susechangesReference /\<CVE-\d\{4}-\d\+\>/

if get(g:, 'susechanges_style_warnings', 1)
  syn match susechangesBadBullet /^\%(-\{40,}$\)\@!\%(- \|  \* \|    [+*] \)\@![ \t]*[-+*]/
  syn match susechangesLongLine /\%>67v.*$/ contains=susechangesEmail,susechangesBugReference,susechangesReference
  syn match susechangesBadSeparator /^\%(-\{67}$\)\@!-\{40,}$/
endif

hi def link susechangesSeparator Comment
hi def link susechangesDate     Identifier
hi def link susechangesBugReference Underlined
hi def link susechangesEmail    Underlined
hi def link susechangesBullet   Special
hi def link susechangesSubBullet Special
hi def link susechangesReference Underlined
if get(g:, 'susechanges_style_warnings', 1)
  hi def link susechangesMissingBlank Error
  hi def link susechangesBadBullet Error
  hi def link susechangesLongLine WarningMsg
  hi def link susechangesBadSeparator Error
endif

let b:current_syntax = "susechanges"

let &cpo = s:cpo_save
unlet s:cpo_save
