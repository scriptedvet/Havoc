--[[
	FI.lua - Lua 5.1 bytecode VM written in Luau (FiOne derivative), performance rework.

	What changed vs. the original:
	  * No pcall per emulated call (the old one hit Luau's ~200 nested C-call limit, so
	    recursion in emulated code died early). Errors now propagate natively.
	    Set getgenv().LBI_CONFIG.TraceErrors = true to get the old "script:line:" errors back
	    (that uses a second, pc-tracking copy of the loop + pcall per call).
	  * Constants live behind the stack's __index, so RK operands need no branching.
	  * Compare/test ops are fused with their following JMP; jump targets are precomputed.
	  * CALL / RETURN / TFORLOOP are specialised and do not allocate tables in the common cases.
	  * No per-call state table, no per-call varargs table for non-vararg functions.
	  * Deserialiser reads bytes directly (no float pow per byte), skips debug info unless tracing,
	  * and yields to the scheduler (time-sliced) while loading big chunks.
	  * Bug fixes: SETLIST with C == 0, VARARG with B ~= 0, FORLOOP with step == 0,
	  * CONCAT is now right associative, non-string errors are no longer stringified.
]]

local bit = bit32
local band, rshift = bit.band, bit.rshift
local unpack = table.unpack or unpack
local pack = table.pack
local select, type, next, tonumber, error = select, type, next, tonumber, error
local setmetatable, getmetatable, rawget = setmetatable, getmetatable, rawget
local sbyte, ssub, sformat, smatch = string.byte, string.sub, string.format, string.match
local sunpack = string.unpack

local CONFIG = (getgenv and getgenv().LBI_CONFIG) or {}
local TRACE = CONFIG.TraceErrors == true
local slice = (getgenv and getgenv().LBI_SLICE) or function() end

local stm_lua_bytecode
local wrap_lua_func

-- remap for better lookup (original opcode -> dispatch id)
local OPCODE_RM = {
	[22] = 18, [31] = 8, [33] = 28,
	[0] = 3, [1] = 13, [2] = 23, [26] = 33,
	[12] = 1, [13] = 6, [14] = 10, [15] = 16, [16] = 20, [17] = 26, [18] = 30, [19] = 36,
	[3] = 0, [4] = 2, [5] = 4, [6] = 7, [7] = 9, [8] = 12, [9] = 14, [10] = 17, [20] = 19,
	[21] = 22, [23] = 24, [24] = 27, [25] = 29, [27] = 32, [32] = 34, [34] = 37,
	[11] = 5, [28] = 11, [29] = 15, [30] = 21, [35] = 25, [36] = 31, [37] = 35,
}

-- instruction formats by original opcode: 1 = ABC, 2 = ABx, 3 = AsBx
local OPCODE_F = {
	[0] = 1, 2, 1, 1, 1, 2, 1, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 3, 1, 1, 1, 1, 1, 1, 1, 1, 3, 3, 1, 1, 1, 2, 1,
}

local M_MOVE = OPCODE_RM[0]
local D_EQ, D_LT, D_LE, D_TEST, D_TESTSET, D_TFORLOOP = 24, 27, 29, 33, 32, 28
local D_JMP, D_FORLOOP, D_FORPREP, D_SETLIST, D_CLOSURE = 18, 8, 34, 37, 31
local D_LOADK, D_GETGLOBAL, D_SETGLOBAL = 13, 4, 9

------------------------------------------------------------------------
-- number readers (slow fallbacks for unusual bytecode headers)
------------------------------------------------------------------------
local function rd_flt_basic(f1, f2, f3, f4)
	local sign = (-1) ^ rshift(f4, 7)
	local exp = rshift(f3, 7) + bit.lshift(band(f4, 0x7F), 1)
	local frac = f1 + bit.lshift(f2, 8) + bit.lshift(band(f3, 0x7F), 16)
	local normal = 1
	if exp == 0 then
		if frac == 0 then return sign * 0 else normal = 0 exp = 1 end
	elseif exp == 0xFF then
		if frac == 0 then return sign * (1 / 0) else return sign * (0 / 0) end
	end
	return sign * 2 ^ (exp - 127) * (normal + frac / 2 ^ 23)
end

local function rd_dbl_basic(f1, f2, f3, f4, f5, f6, f7, f8)
	local sign = (-1) ^ rshift(f8, 7)
	local exp = bit.lshift(band(f8, 0x7F), 4) + rshift(f7, 4)
	local frac = band(f7, 0x0F) * 2 ^ 48
	local normal = 1
	frac = frac + (f6 * 2 ^ 40) + (f5 * 2 ^ 32) + (f4 * 2 ^ 24) + (f3 * 2 ^ 16) + (f2 * 2 ^ 8) + f1
	if exp == 0 then
		if frac == 0 then return sign * 0 else normal = 0 exp = 1 end
	elseif exp == 0x7FF then
		if frac == 0 then return sign * (1 / 0) else return sign * (0 / 0) end
	end
	return sign * 2 ^ (exp - 1023) * (normal + frac / 2 ^ 52)
end

------------------------------------------------------------------------
-- upvalues
------------------------------------------------------------------------
local function close_lua_upvalues(list, index)
	for i, uv in next, list do
		if uv.index >= index then
			uv.value = uv.store[uv.index]
			uv.store = uv
			uv.index = 'value'
			list[i] = nil
		end
	end
end

------------------------------------------------------------------------
-- deserialiser
------------------------------------------------------------------------
function stm_lua_bytecode(src)
	local idx = 1

	local function rd_byte()
		local b = sbyte(src, idx)
		idx = idx + 1
		return b
	end

	assert(ssub(src, 1, 4) == '\27Lua', 'invalid Lua signature')
	assert(sbyte(src, 5) == 0x51, 'invalid Lua version')
	assert(sbyte(src, 6) == 0, 'invalid Lua format')
	local little = sbyte(src, 7) ~= 0
	local size_int = sbyte(src, 8)
	local size_szt = sbyte(src, 9)
	local size_ins = sbyte(src, 10)
	local size_num = sbyte(src, 11)
	local flag_int = sbyte(src, 12) ~= 0
	idx = 13

	assert(size_ins == 4, 'unsupported instruction size')

	-- generic unsigned reader of n bytes
	local function rd_uint(n)
		local num = 0
		if little then
			local mul = 1
			for i = idx, idx + n - 1 do
				num = num + sbyte(src, i) * mul
				mul = mul * 256
			end
		else
			for i = idx, idx + n - 1 do num = num * 256 + sbyte(src, i) end
		end
		idx = idx + n
		return num
	end

	local rd_int, rd_szt, rd_num

	if little and size_int == 4 then
		rd_int = function()
			local a, b, c, d = sbyte(src, idx, idx + 3)
			idx = idx + 4
			return a + b * 256 + c * 65536 + d * 16777216
		end
	else
		rd_int = function() return rd_uint(size_int) end
	end

	if little and size_szt == 4 then rd_szt = rd_int else rd_szt = function() return rd_uint(size_szt) end end

	if flag_int then
		rd_num = function() return rd_uint(size_num) end
	elseif size_num == 8 then
		if sunpack then
			local fmt = little and "<d" or ">d"
			rd_num = function()
				local v = sunpack(fmt, src, idx)
				idx = idx + 8
				return v
			end
		else
			rd_num = function()
				local f1, f2, f3, f4, f5, f6, f7, f8 = sbyte(src, idx, idx + 7)
				idx = idx + 8
				if little then return rd_dbl_basic(f1, f2, f3, f4, f5, f6, f7, f8) end
				return rd_dbl_basic(f8, f7, f6, f5, f4, f3, f2, f1)
			end
		end
	elseif size_num == 4 then
		rd_num = function()
			local f1, f2, f3, f4 = sbyte(src, idx, idx + 3)
			idx = idx + 4
			if little then return rd_flt_basic(f1, f2, f3, f4) end
			return rd_flt_basic(f4, f3, f2, f1)
		end
	else
		error('unsupported float size')
	end

	local function rd_lstring()
		local len = rd_szt()
		if len == 0 then return nil end
		local s = ssub(src, idx, idx + len - 2)
		idx = idx + len
		return s
	end

	local function rd_proto(psrc)
		local proto = {}
		local source = rd_lstring() or psrc
		proto.source = source

		rd_int() -- line defined
		rd_int() -- last line defined

		proto.numupvals = rd_byte()
		proto.numparams = rd_byte()
		proto.isvararg = rd_byte() ~= 0
		rd_byte() -- max stack size

		---------------- code ----------------
		local size = rd_int()
		local code = table.create and table.create(size) or {}
		local ndx = idx
		local pend -- SETLIST with C == 0 waiting for its raw "C" word
		for i = 1, size do
			local b1, b2, b3, b4 = sbyte(src, ndx, ndx + 3)
			ndx = ndx + 4
			local ins = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
			if pend then
				-- the word after SETLIST(C=0) is the real C value, not an instruction
				pend.C = ins
				pend.skip = true
				code[i] = {op = M_MOVE, A = 0, B = 0}
				pend = nil
			else
				local op = b1 % 64
				local fmt = OPCODE_F[op]
				local A = band(rshift(ins, 6), 0xFF)
				local dop = OPCODE_RM[op]
				if fmt == 1 then
					local C = band(rshift(ins, 14), 0x1FF)
					local v = {op = dop, A = A, B = band(rshift(ins, 23), 0x1FF), C = C}
					code[i] = v
					if dop == D_SETLIST and C == 0 then pend = v end
				elseif fmt == 2 then
					code[i] = {op = dop, A = A, Bx = band(rshift(ins, 14), 0x3FFFF)}
				else
					code[i] = {op = dop, A = A, sBx = band(rshift(ins, 14), 0x3FFFF) - 131071}
				end
			end
			if i % 4096 == 0 then slice() end
		end
		idx = ndx
		proto.code = code

		---------------- constants ----------------
		local nk = rd_int()
		local consts = {}
		for i = 1, nk do
			local tt = rd_byte()
			local k
			if tt == 1 then
				k = rd_byte() ~= 0
			elseif tt == 3 then
				k = rd_num()
			elseif tt == 4 then
				k = rd_lstring()
			end
			consts[i] = k
			if i % 4096 == 0 then slice() end
		end
		proto.const = consts

		---------------- sub functions ----------------
		local np = rd_int()
		local subs = {}
		for i = 1, np do subs[i] = rd_proto(source) end
		proto.subs = subs

		---------------- debug info ----------------
		local nl = rd_int()
		if TRACE then
			local lines = {}
			for i = 1, nl do lines[i] = rd_int() end
			proto.lines = lines
		else
			idx = idx + nl * size_int
		end
		local nv = rd_int()
		for i = 1, nv do
			local len = rd_szt()
			idx = idx + len + size_int * 2
		end
		local nu = rd_int()
		for i = 1, nu do
			local len = rd_szt()
			idx = idx + len
		end

		---------------- post process ----------------
		-- constant lookup table, reachable through the stack's __index (RK operands)
		local kidx = {}
		for i = 1, nk < 256 and nk or 256 do kidx[255 + i] = consts[i] end
		proto.kmt = {__index = kidx}

		for i = 1, size do
			local v = code[i]
			local op = v.op
			if op == D_LOADK then
				v.k = consts[v.Bx + 1]
			elseif op == D_GETGLOBAL or op == D_SETGLOBAL then
				v.k = consts[v.Bx + 1]
			elseif op == D_JMP or op == D_FORLOOP or op == D_FORPREP then
				v.tgt = i + 1 + v.sBx
			elseif op == D_EQ or op == D_LT or op == D_LE then
				v.cond = v.A ~= 0
				v.tgt = i + 2 + code[i + 1].sBx
			elseif op == D_TEST or op == D_TESTSET then
				v.cond = v.C ~= 0
				v.tgt = i + 2 + code[i + 1].sBx
			elseif op == D_TFORLOOP then
				v.tgt = i + 2 + code[i + 1].sBx
			elseif op == D_CLOSURE then
				local sub = subs[v.Bx + 1]
				local nups = sub.numupvals
				v.sub = sub
				v.nups = nups
				if nups ~= 0 then
					local mv, ub = {}, {}
					for j = 1, nups do
						local ps = code[i + j]
						mv[j] = ps.op == M_MOVE
						ub[j] = ps.B
					end
					v.mv, v.ub = mv, ub
				end
			end
			if i % 8192 == 0 then slice() end
		end

		return proto
	end

	return rd_proto('@virtual')
end

------------------------------------------------------------------------
-- error rewriting (only used when TraceErrors is on)
------------------------------------------------------------------------
local lastAnnotated

local function on_lua_error(proto, pc, err)
	if type(err) ~= "string" or err == lastAnnotated then error(err, 0) end
	local line = proto.lines and proto.lines[pc] or 0
	local psrc, pline, pmsg = smatch(err, '^(.-):(%d+):%s+(.+)')
	local msg = sformat('%s:%i: [%s:%i] %s', proto.source or '?', line, psrc or '?', pline or 0, pmsg or err)
	lastAnnotated = msg
	error(msg, 0)
end

local function finish(proto, stack, ok, ...)
	if ok then return ... end
	return on_lua_error(proto, stack.pc or 1, (...))
end

------------------------------------------------------------------------
-- interpreter loop (generated: fast copy and pc-tracking copy)
------------------------------------------------------------------------
local function run_fast(code, subs, env, upvs, stack, vargs, vo, vn)
	local stktop = -1
	local openupvs
	local pc = 1

	while true do
		local inst = code[pc]
		pc = pc + 1
		local op = inst.op

		if op < 12 then
			if op < 5 then
				if op < 3 then
					if op < 2 then
						if op < 1 then
							for i = inst.A, inst.B do stack[i] = nil end
						else
							stack[inst.A] = stack[inst.B] + stack[inst.C]
						end
					else
						local uv = upvs[inst.B]
						stack[inst.A] = uv.store[uv.index]
					end
				else
					if op < 4 then
						stack[inst.A] = stack[inst.B]
					else
						stack[inst.A] = env[inst.k]
					end
				end
			else
				if op < 8 then
					if op < 7 then
						if op < 6 then
							local A = inst.A
							local obj = stack[inst.B]
							stack[A + 1] = obj
							stack[A] = obj[stack[inst.C]]
						else
							stack[inst.A] = stack[inst.B] - stack[inst.C]
						end
					else
						stack[inst.A] = stack[inst.B][stack[inst.C]]
					end
				else
					if op < 11 then
						if op < 9 then
							local A = inst.A
							local step = stack[A + 2]
							local index = stack[A] + step
							local limit = stack[A + 1]
							if step > 0 then
								if index <= limit then
									stack[A] = index
									stack[A + 3] = index
									pc = inst.tgt
								end
							elseif limit <= index then
								stack[A] = index
								stack[A + 3] = index
								pc = inst.tgt
							end
						else
							if op < 10 then
								env[inst.k] = stack[inst.A]
							else
								stack[inst.A] = stack[inst.B] * stack[inst.C]
							end
						end
					else
						local A, B, C = inst.A, inst.B, inst.C
						local f = stack[A]
						if C == 2 then
							if B == 2 then
								stack[A] = f(stack[A + 1])
							elseif B == 3 then
								stack[A] = f(stack[A + 1], stack[A + 2])
							elseif B == 1 then
								stack[A] = f()
							elseif B == 4 then
								stack[A] = f(stack[A + 1], stack[A + 2], stack[A + 3])
							elseif B == 0 then
								stack[A] = f(unpack(stack, A + 1, stktop))
							else
								stack[A] = f(unpack(stack, A + 1, A + B - 1))
							end
						elseif C == 1 then
							if B == 2 then
								f(stack[A + 1])
							elseif B == 3 then
								f(stack[A + 1], stack[A + 2])
							elseif B == 1 then
								f()
							elseif B == 4 then
								f(stack[A + 1], stack[A + 2], stack[A + 3])
							elseif B == 0 then
								f(unpack(stack, A + 1, stktop))
							else
								f(unpack(stack, A + 1, A + B - 1))
							end
						else
							local r
							if B == 2 then
								r = pack(f(stack[A + 1]))
							elseif B == 3 then
								r = pack(f(stack[A + 1], stack[A + 2]))
							elseif B == 1 then
								r = pack(f())
							elseif B == 0 then
								r = pack(f(unpack(stack, A + 1, stktop)))
							else
								r = pack(f(unpack(stack, A + 1, A + B - 1)))
							end
							local n = r.n
							if C == 0 then
								stktop = A + n - 1
							else
								n = C - 1
							end
							for i = 1, n do stack[A + i - 1] = r[i] end
						end
					end
				end
			end
		else
			if op < 23 then
				if op < 18 then
					if op < 14 then
						if op < 13 then
							local uv = upvs[inst.B]
							uv.store[uv.index] = stack[inst.A]
						else
							stack[inst.A] = inst.k
						end
					else
						if op < 15 then
							stack[inst.A][stack[inst.B]] = stack[inst.C]
						else
							if op < 17 then
								if op < 16 then
									local A, B = inst.A, inst.B
									local f = stack[A]
									if openupvs then close_lua_upvalues(openupvs, 0) end
									if B == 0 then
										return f(unpack(stack, A + 1, stktop))
									end
									return f(unpack(stack, A + 1, A + B - 1))
								else
									stack[inst.A] = stack[inst.B] / stack[inst.C]
								end
							else
								stack[inst.A] = {}
							end
						end
					end
				else
					if op < 20 then
						if op < 19 then
							pc = inst.tgt
						else
							stack[inst.A] = #stack[inst.B]
						end
					else
						if op < 22 then
							if op < 21 then
								stack[inst.A] = stack[inst.B] % stack[inst.C]
							else
								local A, B = inst.A, inst.B
								if openupvs then close_lua_upvalues(openupvs, 0) end
								if B == 2 then
									return stack[A]
								elseif B == 1 then
									return
								elseif B == 3 then
									return stack[A], stack[A + 1]
								elseif B == 0 then
									return unpack(stack, A, stktop)
								end
								return unpack(stack, A, A + B - 2)
							end
						else
							local B, C = inst.B, inst.C
							local str = stack[C]
							for i = C - 1, B, -1 do str = stack[i] .. str end
							stack[inst.A] = str
						end
					end
				end
			else
				if op < 30 then
					if op < 27 then
						if op < 25 then
							if op < 24 then
								stack[inst.A] = inst.B ~= 0
								if inst.C ~= 0 then pc = pc + 1 end
							else
								if (stack[inst.B] == stack[inst.C]) == inst.cond then pc = inst.tgt else pc = pc + 1 end
							end
						else
							if op < 26 then
								if openupvs then close_lua_upvalues(openupvs, inst.A) end
							else
								stack[inst.A] = stack[inst.B] ^ stack[inst.C]
							end
						end
					else
						if op < 28 then
							if (stack[inst.B] < stack[inst.C]) == inst.cond then pc = inst.tgt else pc = pc + 1 end
						else
							if op < 29 then
								local A = inst.A
								local f = stack[A]
								if type(f) == "table" then
									local mt = getmetatable(f)
									local iter = type(mt) == "table" and rawget(mt, "__iter")
									if iter then
										stack[A], stack[A + 1], stack[A + 2] = iter(f)
										f = stack[A]
									elseif not (type(mt) == "table" and rawget(mt, "__call")) then
										stack[A + 1] = f
										stack[A] = next
										f = next
									end
								end
								local C = inst.C
								if C == 2 then
									local k, v = f(stack[A + 1], stack[A + 2])
									stack[A + 3] = k
									stack[A + 4] = v
									if k ~= nil then
										stack[A + 2] = k
										pc = inst.tgt
									else
										pc = pc + 1
									end
								elseif C == 1 then
									local k = f(stack[A + 1], stack[A + 2])
									stack[A + 3] = k
									if k ~= nil then
										stack[A + 2] = k
										pc = inst.tgt
									else
										pc = pc + 1
									end
								else
									local r = pack(f(stack[A + 1], stack[A + 2]))
									for i = 1, C do stack[A + 2 + i] = r[i] end
									local k = r[1]
									if k ~= nil then
										stack[A + 2] = k
										pc = inst.tgt
									else
										pc = pc + 1
									end
								end
							else
								if (stack[inst.B] <= stack[inst.C]) == inst.cond then pc = inst.tgt else pc = pc + 1 end
							end
						end
					end
				else
					if op < 34 then
						if op < 33 then
							if op < 32 then
								if op < 31 then
									stack[inst.A] = -stack[inst.B]
								else
									local sub = inst.sub
									local nups = inst.nups
									local uvlist
									if nups ~= 0 then
										uvlist = {}
										local mv, ub = inst.mv, inst.ub
										for j = 1, nups do
											local B = ub[j]
											if mv[j] then
												if not openupvs then openupvs = {} end
												local uv = openupvs[B]
												if not uv then
													uv = {index = B, store = stack}
													openupvs[B] = uv
												end
												uvlist[j - 1] = uv
											else
												uvlist[j - 1] = upvs[B]
											end
										end
										pc = pc + nups
									end
									stack[inst.A] = wrap_lua_func(sub, env, uvlist)
								end
							else
								local B = inst.B
								local v = stack[B]
								if (not v) == inst.cond then
									pc = pc + 1
								else
									stack[inst.A] = v
									pc = inst.tgt
								end
							end
						else
							if (not stack[inst.A]) == inst.cond then pc = pc + 1 else pc = inst.tgt end
						end
					else
						if op < 36 then
							if op < 35 then
								local A = inst.A
								local init = tonumber(stack[A])
								local limit = tonumber(stack[A + 1])
								local step = tonumber(stack[A + 2])
								if not init then error("'for' initial value must be a number", 0) end
								if not limit then error("'for' limit must be a number", 0) end
								if not step then error("'for' step must be a number", 0) end
								stack[A] = init - step
								stack[A + 1] = limit
								stack[A + 2] = step
								pc = inst.tgt
							else
								local A = inst.A
								local size = inst.B
								if size == 0 then
									size = vn
									stktop = A + size - 1
								else
									size = size - 1
								end
								for i = 1, size do stack[A + i - 1] = vargs[vo + i] end
							end
						else
							if op < 37 then
								stack[inst.A] = not stack[inst.B]
							else
								local A = inst.A
								local size = inst.B
								local tab = stack[A]
								if size == 0 then size = stktop - A end
								if inst.skip then pc = pc + 1 end
								local offset = (inst.C - 1) * 50
								for i = 1, size do tab[i + offset] = stack[A + i] end
							end
						end
					end
				end
			end
		end
	end
end

local function run_trace(code, subs, env, upvs, stack, vargs, vo, vn)
	local stktop = -1
	local openupvs
	local pc = 1

	while true do
		local inst = code[pc]
		stack.pc = pc
		pc = pc + 1
		local op = inst.op

		if op < 12 then
			if op < 5 then
				if op < 3 then
					if op < 2 then
						if op < 1 then
							for i = inst.A, inst.B do stack[i] = nil end
						else
							stack[inst.A] = stack[inst.B] + stack[inst.C]
						end
					else
						local uv = upvs[inst.B]
						stack[inst.A] = uv.store[uv.index]
					end
				else
					if op < 4 then
						stack[inst.A] = stack[inst.B]
					else
						stack[inst.A] = env[inst.k]
					end
				end
			else
				if op < 8 then
					if op < 7 then
						if op < 6 then
							local A = inst.A
							local obj = stack[inst.B]
							stack[A + 1] = obj
							stack[A] = obj[stack[inst.C]]
						else
							stack[inst.A] = stack[inst.B] - stack[inst.C]
						end
					else
						stack[inst.A] = stack[inst.B][stack[inst.C]]
					end
				else
					if op < 11 then
						if op < 9 then
							local A = inst.A
							local step = stack[A + 2]
							local index = stack[A] + step
							local limit = stack[A + 1]
							if step > 0 then
								if index <= limit then
									stack[A] = index
									stack[A + 3] = index
									pc = inst.tgt
								end
							elseif limit <= index then
								stack[A] = index
								stack[A + 3] = index
								pc = inst.tgt
							end
						else
							if op < 10 then
								env[inst.k] = stack[inst.A]
							else
								stack[inst.A] = stack[inst.B] * stack[inst.C]
							end
						end
					else
						local A, B, C = inst.A, inst.B, inst.C
						local f = stack[A]
						if C == 2 then
							if B == 2 then
								stack[A] = f(stack[A + 1])
							elseif B == 3 then
								stack[A] = f(stack[A + 1], stack[A + 2])
							elseif B == 1 then
								stack[A] = f()
							elseif B == 4 then
								stack[A] = f(stack[A + 1], stack[A + 2], stack[A + 3])
							elseif B == 0 then
								stack[A] = f(unpack(stack, A + 1, stktop))
							else
								stack[A] = f(unpack(stack, A + 1, A + B - 1))
							end
						elseif C == 1 then
							if B == 2 then
								f(stack[A + 1])
							elseif B == 3 then
								f(stack[A + 1], stack[A + 2])
							elseif B == 1 then
								f()
							elseif B == 4 then
								f(stack[A + 1], stack[A + 2], stack[A + 3])
							elseif B == 0 then
								f(unpack(stack, A + 1, stktop))
							else
								f(unpack(stack, A + 1, A + B - 1))
							end
						else
							local r
							if B == 2 then
								r = pack(f(stack[A + 1]))
							elseif B == 3 then
								r = pack(f(stack[A + 1], stack[A + 2]))
							elseif B == 1 then
								r = pack(f())
							elseif B == 0 then
								r = pack(f(unpack(stack, A + 1, stktop)))
							else
								r = pack(f(unpack(stack, A + 1, A + B - 1)))
							end
							local n = r.n
							if C == 0 then
								stktop = A + n - 1
							else
								n = C - 1
							end
							for i = 1, n do stack[A + i - 1] = r[i] end
						end
					end
				end
			end
		else
			if op < 23 then
				if op < 18 then
					if op < 14 then
						if op < 13 then
							local uv = upvs[inst.B]
							uv.store[uv.index] = stack[inst.A]
						else
							stack[inst.A] = inst.k
						end
					else
						if op < 15 then
							stack[inst.A][stack[inst.B]] = stack[inst.C]
						else
							if op < 17 then
								if op < 16 then
									local A, B = inst.A, inst.B
									local f = stack[A]
									if openupvs then close_lua_upvalues(openupvs, 0) end
									if B == 0 then
										return f(unpack(stack, A + 1, stktop))
									end
									return f(unpack(stack, A + 1, A + B - 1))
								else
									stack[inst.A] = stack[inst.B] / stack[inst.C]
								end
							else
								stack[inst.A] = {}
							end
						end
					end
				else
					if op < 20 then
						if op < 19 then
							pc = inst.tgt
						else
							stack[inst.A] = #stack[inst.B]
						end
					else
						if op < 22 then
							if op < 21 then
								stack[inst.A] = stack[inst.B] % stack[inst.C]
							else
								local A, B = inst.A, inst.B
								if openupvs then close_lua_upvalues(openupvs, 0) end
								if B == 2 then
									return stack[A]
								elseif B == 1 then
									return
								elseif B == 3 then
									return stack[A], stack[A + 1]
								elseif B == 0 then
									return unpack(stack, A, stktop)
								end
								return unpack(stack, A, A + B - 2)
							end
						else
							local B, C = inst.B, inst.C
							local str = stack[C]
							for i = C - 1, B, -1 do str = stack[i] .. str end
							stack[inst.A] = str
						end
					end
				end
			else
				if op < 30 then
					if op < 27 then
						if op < 25 then
							if op < 24 then
								stack[inst.A] = inst.B ~= 0
								if inst.C ~= 0 then pc = pc + 1 end
							else
								if (stack[inst.B] == stack[inst.C]) == inst.cond then pc = inst.tgt else pc = pc + 1 end
							end
						else
							if op < 26 then
								if openupvs then close_lua_upvalues(openupvs, inst.A) end
							else
								stack[inst.A] = stack[inst.B] ^ stack[inst.C]
							end
						end
					else
						if op < 28 then
							if (stack[inst.B] < stack[inst.C]) == inst.cond then pc = inst.tgt else pc = pc + 1 end
						else
							if op < 29 then
								local A = inst.A
								local f = stack[A]
								if type(f) == "table" then
									local mt = getmetatable(f)
									local iter = type(mt) == "table" and rawget(mt, "__iter")
									if iter then
										stack[A], stack[A + 1], stack[A + 2] = iter(f)
										f = stack[A]
									elseif not (type(mt) == "table" and rawget(mt, "__call")) then
										stack[A + 1] = f
										stack[A] = next
										f = next
									end
								end
								local C = inst.C
								if C == 2 then
									local k, v = f(stack[A + 1], stack[A + 2])
									stack[A + 3] = k
									stack[A + 4] = v
									if k ~= nil then
										stack[A + 2] = k
										pc = inst.tgt
									else
										pc = pc + 1
									end
								elseif C == 1 then
									local k = f(stack[A + 1], stack[A + 2])
									stack[A + 3] = k
									if k ~= nil then
										stack[A + 2] = k
										pc = inst.tgt
									else
										pc = pc + 1
									end
								else
									local r = pack(f(stack[A + 1], stack[A + 2]))
									for i = 1, C do stack[A + 2 + i] = r[i] end
									local k = r[1]
									if k ~= nil then
										stack[A + 2] = k
										pc = inst.tgt
									else
										pc = pc + 1
									end
								end
							else
								if (stack[inst.B] <= stack[inst.C]) == inst.cond then pc = inst.tgt else pc = pc + 1 end
							end
						end
					end
				else
					if op < 34 then
						if op < 33 then
							if op < 32 then
								if op < 31 then
									stack[inst.A] = -stack[inst.B]
								else
									local sub = inst.sub
									local nups = inst.nups
									local uvlist
									if nups ~= 0 then
										uvlist = {}
										local mv, ub = inst.mv, inst.ub
										for j = 1, nups do
											local B = ub[j]
											if mv[j] then
												if not openupvs then openupvs = {} end
												local uv = openupvs[B]
												if not uv then
													uv = {index = B, store = stack}
													openupvs[B] = uv
												end
												uvlist[j - 1] = uv
											else
												uvlist[j - 1] = upvs[B]
											end
										end
										pc = pc + nups
									end
									stack[inst.A] = wrap_lua_func(sub, env, uvlist)
								end
							else
								local B = inst.B
								local v = stack[B]
								if (not v) == inst.cond then
									pc = pc + 1
								else
									stack[inst.A] = v
									pc = inst.tgt
								end
							end
						else
							if (not stack[inst.A]) == inst.cond then pc = pc + 1 else pc = inst.tgt end
						end
					else
						if op < 36 then
							if op < 35 then
								local A = inst.A
								local init = tonumber(stack[A])
								local limit = tonumber(stack[A + 1])
								local step = tonumber(stack[A + 2])
								if not init then error("'for' initial value must be a number", 0) end
								if not limit then error("'for' limit must be a number", 0) end
								if not step then error("'for' step must be a number", 0) end
								stack[A] = init - step
								stack[A + 1] = limit
								stack[A + 2] = step
								pc = inst.tgt
							else
								local A = inst.A
								local size = inst.B
								if size == 0 then
									size = vn
									stktop = A + size - 1
								else
									size = size - 1
								end
								for i = 1, size do stack[A + i - 1] = vargs[vo + i] end
							end
						else
							if op < 37 then
								stack[inst.A] = not stack[inst.B]
							else
								local A = inst.A
								local size = inst.B
								local tab = stack[A]
								if size == 0 then size = stktop - A end
								if inst.skip then pc = pc + 1 end
								local offset = (inst.C - 1) * 50
								for i = 1, size do tab[i + offset] = stack[A + i] end
							end
						end
					end
				end
			end
		end
	end
end



------------------------------------------------------------------------
-- closure factory
------------------------------------------------------------------------
function wrap_lua_func(proto, env, upvals)
	local code, subs = proto.code, proto.subs
	local np = proto.numparams
	local kmt = proto.kmt

	if TRACE then
		local run = run_trace
		return function(...)
			local stack = setmetatable({}, kmt)
			local n = select('#', ...)
			local args = {...}
			for i = 1, np do stack[i - 1] = args[i] end
			local vn = n > np and n - np or 0
			return finish(proto, stack, pcall(run, code, subs, env, upvals, stack, args, np, vn))
		end
	end

	local run = run_fast

	if proto.isvararg then
		return function(...)
			local stack = setmetatable({}, kmt)
			local args = {...}
			for i = 1, np do stack[i - 1] = args[i] end
			local n = select('#', ...)
			return run(code, subs, env, upvals, stack, args, np, n > np and n - np or 0)
		end
	end

	if np == 0 then
		return function()
			return run(code, subs, env, upvals, setmetatable({}, kmt), nil, 0, 0)
		end
	elseif np == 1 then
		return function(a)
			return run(code, subs, env, upvals, setmetatable({[0] = a}, kmt), nil, 0, 0)
		end
	elseif np == 2 then
		return function(a, b)
			return run(code, subs, env, upvals, setmetatable({[0] = a, b}, kmt), nil, 0, 0)
		end
	elseif np == 3 then
		return function(a, b, c)
			return run(code, subs, env, upvals, setmetatable({[0] = a, b, c}, kmt), nil, 0, 0)
		end
	end

	return function(...)
		local stack = setmetatable({}, kmt)
		local args = {...}
		for i = 1, np do stack[i - 1] = args[i] end
		return run(code, subs, env, upvals, stack, nil, 0, 0)
	end
end

return function(BCode, Env)
	return wrap_lua_func(stm_lua_bytecode(BCode), Env or {})
end
