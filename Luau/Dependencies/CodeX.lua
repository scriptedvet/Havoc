--[[--------------------------------------------------------------------

  llex.lua
  Lua lexical analyzer in Lua
  This file is part of Yueliang.

  Copyright (c) 2005-2006 Kein-Hong Man <khman@users.sf.net>
  The COPYRIGHT file describes the conditions
  under which this software may be distributed.

  See the ChangeLog for more information.

----------------------------------------------------------------------]]

--[[--------------------------------------------------------------------
-- Notes:
-- * REWRITTEN for speed: position based scanner (string.find / string.byte on the whole
--   source) instead of one-character-at-a-time with string concatenation.
--   ls.current / luaX:nextc / luaX:save are gone; the parser never used them.
-- * tokens are strings; code structure largely retained
-- * deleted stuff (compared to llex.c) are noted, comments retained
-- * nextc() returns the currently read character to simplify coding
--   here; next() in llex.c does not return anything
-- * compatibility code is marked with "--#" comments
--
-- Added:
-- * luaX:chunkid (function luaO_chunkid from lobject.c)
-- * luaX:str2d (function luaO_str2d from lobject.c)
-- * luaX.LUA_QS used in luaX:lexerror (from luaconf.h)
-- * luaX.LUA_COMPAT_LSTR in luaX:read_long_string (from luaconf.h)
-- * luaX.MAX_INT used in luaX:inclinenumber (from llimits.h)
--
-- To use the lexer:
-- (1) luaX:init() to initialize the lexer
-- (2) luaX:setinput() to set the input stream to lex
-- (3) call luaX:next() or luaX:luaX:lookahead() to get tokens,
--     until "TK_EOS": luaX:next()
-- * since EOZ is returned as a string, be careful when regexp testing
--
-- Not implemented:
-- * luaX_newstring: not required by this Lua implementation
-- * buffer MAX_SIZET size limit (from llimits.h) test not implemented
--   in the interest of performance
-- * locale-aware number handling is largely redundant as Lua's
--   tonumber() function is already capable of this
--
-- Changed in 5.1.x:
-- * TK_NAME token order moved down
-- * string representation for TK_NAME, TK_NUMBER, TK_STRING changed
-- * token struct renamed to lower case (LS -> ls)
-- * LexState struct: removed nestlevel, added decpoint
-- * error message functions have been greatly simplified
-- * token2string renamed to luaX_tokens, exposed in llex.h
-- * lexer now handles all kinds of newlines, including CRLF
-- * shbang first line handling removed from luaX:setinput;
--   it is now done in lauxlib.c (luaL_loadfile)
-- * next(ls) macro renamed to nextc(ls) due to new luaX_next function
-- * EXTRABUFF and MAXNOCHECK removed due to lexer changes
-- * checkbuffer(ls, len) macro deleted
-- * luaX:read_numeral now has 3 support functions: luaX:trydecpoint,
--   luaX:buffreplace and (luaO_str2d from lobject.c) luaX:str2d
-- * luaX:read_numeral is now more promiscuous in slurping characters;
--   hexadecimal numbers was added, locale-aware decimal points too
-- * luaX:skip_sep is new; used by luaX:read_long_string
-- * luaX:read_long_string handles new-style long blocks, with some
--   optional compatibility code
-- * luaX:llex: parts changed to support new-style long blocks
-- * luaX:llex: readname functionality has been folded in
-- * luaX:llex: removed test for control characters
--
--------------------------------------------------------------------]]

local luaX = {}

local find, sub, byte, gsub, rep, concat =
	string.find, string.sub, string.byte, string.gsub, string.rep, table.concat

-- time slicing hook (set by LBI.lua); no-op when absent
local slice = (getgenv and getgenv().LBI_SLICE) or function() end

-- terminal symbols denoted by reserved words: TK_AND to TK_WHILE
-- other terminal symbols: TK_NAME to TK_EOS
luaX.RESERVED = [[
TK_AND and
TK_BREAK break
TK_DO do
TK_ELSE else
TK_ELSEIF elseif
TK_END end
TK_FALSE false
TK_FOR for
TK_FUNCTION function
TK_IF if
TK_IN in
TK_LOCAL local
TK_NIL nil
TK_NOT not
TK_OR or
TK_REPEAT repeat
TK_RETURN return
TK_THEN then
TK_TRUE true
TK_UNTIL until
TK_WHILE while
TK_CONCAT ..
TK_DOTS ...
TK_EQ ==
TK_GE >=
TK_LE <=
TK_NE ~=
TK_ADDEQ +=
TK_SUBEQ -=
TK_MULEQ *=
TK_DIVEQ /=
TK_MODEQ %=
TK_POWEQ ^=
TK_CONCATEQ ..=
TK_NAME <name>
TK_NUMBER <number>
TK_STRING <string>
TK_EOS <eof>]]

luaX.MAXSRC = 80
luaX.MAX_INT = 2147483645
luaX.LUA_QS = "'%s'"
luaX.LUA_COMPAT_LSTR = 1

------------------------------------------------------------------------
-- initialize lexer
------------------------------------------------------------------------
local ENUMS = {}

function luaX:init()
  local tokens, enums = {}, {}
  for v in string.gmatch(self.RESERVED, "[^\n]+") do
    local _, _, tok, str = string.find(v, "(%S+)%s+(%S+)")
    tokens[tok] = str
    enums[str] = tok
  end
  self.tokens = tokens
  self.enums = enums
  ENUMS = enums
end

------------------------------------------------------------------------
-- returns a suitably-formatted chunk name or id (unchanged)
------------------------------------------------------------------------
function luaX:chunkid(source, bufflen)
  local out
  local first = string.sub(source, 1, 1)
  if first == "=" then
    out = string.sub(source, 2, bufflen)  -- remove first char
  else  -- out = "source", or "...source"
    if first == "@" then
      source = string.sub(source, 2)  -- skip the '@'
      bufflen = bufflen - #" '...' "
      local l = #source
      out = ""
      if l > bufflen then
        source = string.sub(source, 1 + l - bufflen)  -- get last part of file name
        out = out.."..."
      end
      out = out..source
    else  -- out = [string "string"]
      local len = string.find(source, "[\n\r]")  -- stop at first newline
      len = len and (len - 1) or #source
      bufflen = bufflen - #(" [string \"...\"] ")
      if len > bufflen then len = bufflen end
      out = "[string \""
      if len < #source then  -- must truncate?
        out = out..string.sub(source, 1, len).."..."
      else
        out = out..source
      end
      out = out.."\"]"
    end
  end
  return out
end

------------------------------------------------------------------------
-- look up token and return keyword if found (also called by parser)
------------------------------------------------------------------------
function luaX:token2str(ls, token)
  if string.sub(token, 1, 3) ~= "TK_" then
    if string.find(token, "%c") then
      return string.format("char(%d)", string.byte(token))
    end
    return token
  else
  end
    return self.tokens[token]
end

------------------------------------------------------------------------
-- throws a lexer error
-- * the text of the offending lexeme is sliced lazily out of the source
--   (ls.bufs .. ls.bufe), so big strings never get copied just in case
------------------------------------------------------------------------
function luaX:lexerror(ls, msg, token)
  local function txtToken(ls, token)
    if token == "TK_NAME" or
       token == "TK_STRING" or
       token == "TK_NUMBER" then
      if ls.bufs then
        local e = ls.bufe
        if e - ls.bufs > 80 then e = ls.bufs + 80 end
        return sub(ls.src, ls.bufs, e)
      end
      return ls.buff or ""
    else
      return self:token2str(ls, token)
    end
  end
  local buff = self:chunkid(ls.source, self.MAXSRC)
  local msg = string.format("%s:%d: %s", buff, ls.linenumber, msg)
  if token then
    msg = string.format("%s near "..self.LUA_QS, msg, txtToken(ls, token))
  end
  error(msg)
end

function luaX:syntaxerror(ls, msg)
  self:lexerror(ls, msg, ls.t.token)
end

------------------------------------------------------------------------
-- initializes an input stream for lexing
-- * drains the reader of the ZIO stream into a single string
------------------------------------------------------------------------
function luaX:setinput(L, ls, z, source)
  if not ls then ls = {} end  -- create struct
  if not ls.lookahead then ls.lookahead = {} end
  if not ls.t then ls.t = {} end
  ls.decpoint = "."
  ls.L = L
  ls.lookahead.token = "TK_EOS"  -- no look-ahead token
  ls.z = z
  ls.fs = nil
  ls.linenumber = 1
  ls.lastline = 1
  ls.source = source

  local src
  local first = z.reader()
  if first == nil then
    src = ""
  else
    local second = z.reader()
    if second == nil then
      src = first
    else
      local parts, n = {first, second}, 2
      while true do
        local s = z.reader()
        if s == nil then break end
        n = n + 1
        parts[n] = s
      end
      src = concat(parts)
    end
  end
  ls.src = src
  ls.pos = 1
  ls.ntok = 0
  ls.bufs, ls.bufe = nil, nil
end

------------------------------------------------------------------------
-- retrieve next token, checking the lookahead buffer if necessary
------------------------------------------------------------------------
function luaX:next(ls)
  ls.lastline = ls.linenumber
  local nt = ls.ntok + 1
  ls.ntok = nt
  if nt % 2048 == 0 then slice() end
  if ls.lookahead.token ~= "TK_EOS" then  -- is there a look-ahead token?
    ls.t.seminfo = ls.lookahead.seminfo  -- use this one
    ls.t.token = ls.lookahead.token
    ls.lookahead.token = "TK_EOS"  -- and discharge it
  else
    ls.t.token = self:llex(ls, ls.t)  -- read next token
  end
end

function luaX:lookahead(ls)
  ls.lookahead.token = self:llex(ls, ls.lookahead)
end

------------------------------------------------------------------------
-- string to number converter
------------------------------------------------------------------------
function luaX:str2d(s)
  local result = tonumber(s)
  if result then return result end
  if string.lower(string.sub(s, 1, 2)) == "0x" then
    result = tonumber(s, 16)
    if result then return result end
  end
  return nil
end

--[[--------------------------------------------------------------------
-- LEXICAL ANALYZER
----------------------------------------------------------------------]]

-- byte classes: 1 = blank, 2 = newline, 3 = name start, 4 = digit
local CLS = {}
for i = 0, 255 do CLS[i] = 0 end
for _, b in ipairs({32, 9, 11, 12}) do CLS[b] = 1 end
CLS[10] = 2; CLS[13] = 2
for i = 65, 90 do CLS[i] = 3 end
for i = 97, 122 do CLS[i] = 3 end
CLS[95] = 3
for i = 48, 57 do CLS[i] = 4 end

local CHAR = {}
for i = 0, 255 do CHAR[i] = string.char(i) end

-- bytes that need more than "return the character itself"
local SPECIAL = {}
for _, ch in ipairs({'-', '+', '*', '/', '%', '^', '[', '=', '<', '>', '~', '"', "'", '.'}) do
  SPECIAL[byte(ch)] = true
end

local COMPOUND = {[43] = "TK_ADDEQ", [42] = "TK_MULEQ", [47] = "TK_DIVEQ", [37] = "TK_MODEQ", [94] = "TK_POWEQ"}
local ESCAPES = {[97] = "\a", [98] = "\b", [102] = "\f", [110] = "\n", [114] = "\r", [116] = "\t", [118] = "\v"}

------------------------------------------------------------------------
-- numbers: [0-9.]+ then optional [Ee][+-]? then [%w_]*  (same lexeme as llex.c)
------------------------------------------------------------------------
local function read_numeral(ls, Token, s)
  local src = ls.src
  local _, e = find(src, "^[%d%.]+", s)
  local nxt = e + 1
  local c = byte(src, nxt)
  if c == 69 or c == 101 then  -- 'E' or 'e'
    nxt = nxt + 1
    c = byte(src, nxt)
    if c == 43 or c == 45 then nxt = nxt + 1 end
  end
  local _, e2 = find(src, "^[%w_]*", nxt)
  ls.bufs, ls.bufe = s, e2
  ls.pos = e2 + 1
  local seminfo = luaX:str2d(sub(src, s, e2))
  if not seminfo then
    luaX:lexerror(ls, "malformed number", "TK_NUMBER")
  end
  Token.seminfo = seminfo
end

------------------------------------------------------------------------
-- quoted strings
------------------------------------------------------------------------
local function read_string(ls, Token, s, del)
  local src = ls.src
  local pat = (del == 34) and '[\\\n\r"]' or "[\\\n\r']"
  local pos = s + 1
  local start = pos
  local parts, np
  while true do
    local i = find(src, pat, pos)
    if not i then
      ls.bufs, ls.bufe = s, #src
      ls.pos = #src + 1
      luaX:lexerror(ls, "unfinished string", "TK_EOS")
    end
    local ch = byte(src, i)
    if ch == del then
      local str
      if parts then
        np = np + 1
        parts[np] = sub(src, start, i - 1)
        str = concat(parts)
      else
        str = sub(src, start, i - 1)
      end
      ls.bufs, ls.bufe = s, i
      ls.pos = i + 1
      Token.seminfo = str
      return
    elseif ch == 92 then  -- backslash
      if not parts then parts, np = {}, 0 end
      np = np + 1
      parts[np] = sub(src, start, i - 1)
      local e = byte(src, i + 1)
      if e == nil then
        ls.bufs, ls.bufe = s, #src
        ls.pos = #src + 1
        luaX:lexerror(ls, "unfinished string", "TK_EOS")
      elseif e == 10 or e == 13 then  -- escaped newline
        np = np + 1
        parts[np] = "\n"
        local e2 = byte(src, i + 2)
        if (e2 == 10 or e2 == 13) and e2 ~= e then pos = i + 3 else pos = i + 2 end
        ls.linenumber = ls.linenumber + 1
      else
        local m = ESCAPES[e]
        if m then
          np = np + 1
          parts[np] = m
          pos = i + 2
        elseif CLS[e] ~= 4 then  -- handles \\, \", \', and \?
          np = np + 1
          parts[np] = CHAR[e]
          pos = i + 2
        else  -- \ddd
          local _, de = find(src, "^%d%d?%d?", i + 1)
          local v = tonumber(sub(src, i + 1, de))
          if v > 255 then
            ls.bufs, ls.bufe = s, de
            ls.pos = de + 1
            luaX:lexerror(ls, "escape sequence too large", "TK_STRING")
          end
          np = np + 1
          parts[np] = CHAR[v]
          pos = de + 1
        end
      end
      start = pos
    else  -- raw newline inside a quoted string
      ls.bufs, ls.bufe = s, i
      ls.pos = i
      luaX:lexerror(ls, "unfinished string", "TK_STRING")
    end
  end
end

------------------------------------------------------------------------
-- long strings / long comments; returns the position after the closer
-- * Token == nil means "comment"
------------------------------------------------------------------------
local function read_long(ls, Token, startpos, b, sep)
  local src = ls.src
  local c1 = byte(src, b)
  if c1 == 10 or c1 == 13 then  -- string starts with a newline: skip it
    local c2 = byte(src, b + 1)
    if (c2 == 10 or c2 == 13) and c2 ~= c1 then b = b + 2 else b = b + 1 end
    ls.linenumber = ls.linenumber + 1
  end
  local cs, ce = find(src, "]" .. rep("=", sep) .. "]", b, true)
  if not cs then
    local _, nl = gsub(sub(src, b), "[\r\n]+", "")
    ls.linenumber = ls.linenumber + nl
    ls.bufs, ls.bufe = startpos, startpos
    ls.pos = #src + 1
    luaX:lexerror(ls, Token and "unfinished long string" or "unfinished long comment", "TK_EOS")
  end
  local body = sub(src, b, cs - 1)
  --# compatibility code: nested [[ ]] is an error in Lua 5.1
  if sep == 0 and luaX.LUA_COMPAT_LSTR == 1 and find(body, "[[", 1, true) then
    ls.pos = cs
    luaX:lexerror(ls, "nesting of [[...]] is deprecated", "[")
  end
  if find(body, "[\r\n]") then
    if find(body, "\r", 1, true) then
      body = gsub(body, "\r\n", "\n")
      body = gsub(body, "\n\r", "\n")
      body = gsub(body, "\r", "\n")
    end
    local _, nl = gsub(body, "\n", "")
    ls.linenumber = ls.linenumber + nl
  end
  if Token then
    Token.seminfo = body
    ls.bufs, ls.bufe = startpos, ce
  end
  return ce + 1
end

------------------------------------------------------------------------
-- main lexer function
------------------------------------------------------------------------
function luaX:llex(ls, Token)
  local src, pos = ls.src, ls.pos
  while true do
    local c = byte(src, pos)
    if c == nil then
      ls.pos = pos
      return "TK_EOS"
    end
    local cls = CLS[c]
    if cls == 3 then  -- identifier or reserved word
      local _, e = find(src, "^[_%w]*", pos + 1)
      local ts = sub(src, pos, e)
      ls.bufs, ls.bufe = pos, e
      ls.pos = e + 1
      local tok = ENUMS[ts]
      if tok then return tok end  -- reserved word?
      Token.seminfo = ts
      return "TK_NAME"
    elseif cls == 1 then  -- blanks
      local _, e = find(src, "^[ \t\v\f]+", pos)
      pos = e + 1
    elseif cls == 2 then  -- newline: \n, \r, \r\n or \n\r
      local c2 = byte(src, pos + 1)
      if (c2 == 10 or c2 == 13) and c2 ~= c then pos = pos + 2 else pos = pos + 1 end
      ls.linenumber = ls.linenumber + 1
    elseif cls == 4 then
      read_numeral(ls, Token, pos)
      return "TK_NUMBER"
    elseif not SPECIAL[c] then
      ls.pos = pos + 1
      return CHAR[c]
    ----------------------------------------------------------------
    elseif c == 45 then  -- '-'
      local c2 = byte(src, pos + 1)
      if c2 == 61 then
        ls.pos = pos + 2
        return "TK_SUBEQ"
      elseif c2 ~= 45 then
        ls.pos = pos + 1
        return "-"
      end
      -- comment
      local s1, e1, eqs = find(src, "^%[(=*)%[", pos + 2)
      if s1 then  -- long comment
        pos = read_long(ls, nil, pos, e1 + 1, #eqs)
      else  -- short comment
        local nl = find(src, "[\r\n]", pos + 2)
        pos = nl or (#src + 1)
      end
    ----------------------------------------------------------------
    elseif COMPOUND[c] then  -- + * / % ^
      if byte(src, pos + 1) == 61 then
        ls.pos = pos + 2
        return COMPOUND[c]
      end
      ls.pos = pos + 1
      return CHAR[c]
    ----------------------------------------------------------------
    elseif c == 91 then  -- '['
      local s1, e1, eqs = find(src, "^%[(=*)%[", pos)
      if s1 then
        ls.pos = read_long(ls, Token, pos, e1 + 1, #eqs)
        return "TK_STRING"
      elseif byte(src, pos + 1) == 61 then
        ls.bufs, ls.bufe = pos, pos + 1
        ls.pos = pos + 1
        luaX:lexerror(ls, "invalid long string delimiter", "TK_STRING")
      end
      ls.pos = pos + 1
      return "["
    ----------------------------------------------------------------
    elseif c == 61 then  -- '='
      if byte(src, pos + 1) == 61 then ls.pos = pos + 2 return "TK_EQ" end
      ls.pos = pos + 1
      return "="
    elseif c == 60 then  -- '<'
      if byte(src, pos + 1) == 61 then ls.pos = pos + 2 return "TK_LE" end
      ls.pos = pos + 1
      return "<"
    elseif c == 62 then  -- '>'
      if byte(src, pos + 1) == 61 then ls.pos = pos + 2 return "TK_GE" end
      ls.pos = pos + 1
      return ">"
    elseif c == 126 then  -- '~'
      if byte(src, pos + 1) == 61 then ls.pos = pos + 2 return "TK_NE" end
      ls.pos = pos + 1
      return "~"
    ----------------------------------------------------------------
    elseif c == 34 or c == 39 then  -- quotes
      read_string(ls, Token, pos, c)
      return "TK_STRING"
    ----------------------------------------------------------------
    else  -- '.'
      local c2 = byte(src, pos + 1)
      if c2 == 46 then
        local c3 = byte(src, pos + 2)
        if c3 == 46 then
          ls.pos = pos + 3
          return "TK_DOTS"  -- ...
        elseif c3 == 61 then
          ls.pos = pos + 3
          return "TK_CONCATEQ"  -- ..=
        end
        ls.pos = pos + 2
        return "TK_CONCAT"  -- ..
      elseif c2 and CLS[c2] == 4 then
        read_numeral(ls, Token, pos)
        return "TK_NUMBER"
      end
      ls.pos = pos + 1
      return "."
    end
  end
end

return luaX
