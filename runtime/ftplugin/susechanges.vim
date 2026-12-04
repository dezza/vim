" Vim filetype plugin file
" Language:     SUSE package changes
" Maintainer:   Christoffer Aasted <dezzadk@gmail.com>
" Last Change:  2026 Dec 04

if exists("b:did_ftplugin")
  finish
endif
let b:did_ftplugin = 1

let s:cpo_save = &cpo
set cpo&vim

" Bullet markers
setlocal comments=b:-,b:*

let b:undo_ftplugin = "setlocal comments<"
if get(g:, 'susechanges_recommended_style',
      \ get(g:, 'filetype_recommended_style', 1))
  setlocal expandtab
  setlocal textwidth=67
  " Preserve formatting
  setlocal formatoptions-=a
  " Continue bullet markers on <Enter> in Insert mode.
  setlocal formatoptions+=r
  let b:undo_ftplugin .= " | setlocal expandtab< textwidth< formatoptions<"
endif

let &cpo = s:cpo_save
unlet s:cpo_save
