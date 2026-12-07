--[[
	Credit to einsteinK.
	Credit to Stravant for LBI.

	Credit to the creators of all the other modules used in this.

	Sceleratis was here and decided modify some things.

	einsteinK was here again to fix a bug in LBI for if-statements

	Vet was here to convert Lua 5.0 -> Lua 5.1 | Executor Env

	Performance rework:
	  * compile / deserialise work is time-sliced (yields to the scheduler) so big chunks don't freeze the client
	  * modules are cached in getgenv() between executions (no re-download on every run)
	  * every call gets its own LuaState, so two compiles can interleave safely
	  * debug info is stripped from the intermediate bytecode unless TraceErrors is on

	Optional settings (set BEFORE running this file; read at load time):
		getgenv().LBI_CONFIG = {
			Yield       = true,   -- time-slice compile/load (only if the calling thread can yield)
			Budget      = 0.006,  -- seconds of work per slice
			TraceErrors = false,  -- true = old "source:line:" error rewriting (slower, needs pcall per call)
			StripDebug  = nil,    -- nil = strip unless TraceErrors
			CacheModules = true,
		}
--]]

local genv = getgenv()

local CONFIG = genv.LBI_CONFIG
if type(CONFIG) ~= "table" then
	CONFIG = {}
	genv.LBI_CONFIG = CONFIG
end
if CONFIG.Yield == nil then CONFIG.Yield = true end
if CONFIG.Budget == nil then CONFIG.Budget = 0.006 end
if CONFIG.CacheModules == nil then CONFIG.CacheModules = true end

local url = "https://raw.githubusercontent.com/scriptedvet/Havoc/refs/heads/main/Luau"

------------------------------------------------------------------------
-- time slicing: modules call getgenv().LBI_SLICE() inside their long loops
------------------------------------------------------------------------
local clock = os.clock
local sliceState = genv.LBI_STATE
if type(sliceState) ~= "table" then
	sliceState = {last = clock()}
	genv.LBI_STATE = sliceState
end

if type(genv.LBI_SLICE) ~= "function" then
	genv.LBI_SLICE = function()
		if not CONFIG.Yield then return end
		local now = clock()
		if now - sliceState.last >= CONFIG.Budget then
			if coroutine.isyieldable() then
				task.wait()
			end
			sliceState.last = clock()
		end
	end
end

------------------------------------------------------------------------
-- module loader (cached across executions)
------------------------------------------------------------------------
local cacheTag = CONFIG.TraceErrors and "trace:" or "fast:"
local persistent = genv.LBI_MODULES
if type(persistent) ~= "table" then
	persistent = {}
	genv.LBI_MODULES = persistent
end

local importCache = {}

local function import(file)
	local cached = importCache[file]
	if cached ~= nil then
		return cached
	end

	local key = cacheTag .. file
	if CONFIG.CacheModules and persistent[key] ~= nil then
		importCache[file] = persistent[key]
		return persistent[key]
	end

	local ok, result = pcall(function()
		local source = game:HttpGet(url .. file)
		local chunk, compileErr = loadstring(source)

		if not chunk then
			error(("compile error in %s: %s"):format(file, tostring(compileErr)))
		end

		return chunk()
	end)

	if not ok then
		warn(("[IMPORT FAILED] %s: %s"):format(file, tostring(result)))
		return nil
	end

	importCache[file] = result
	if CONFIG.CacheModules then
		persistent[key] = result
	end
	return result
end

genv.import = import

local luaX = assert(import('/Dependencies/CodeX.lua'), "CodeX failed")
local luaY = assert(import('/Dependencies/CodeY.lua'), "CodeY failed")
local luaZ = assert(import('/Dependencies/CodeZ.lua'), "CodeZ failed")
local luaU = assert(import('/Dependencies/CodeU.lua'), "CodeU failed")
local fiOne = assert(import('/Core/FI.lua'), "FI failed")

local vEnv
do
	local vEnvFactory = import('/Core/VIR.lua')
	vEnv = vEnvFactory and vEnvFactory()
end

luaX:init()

local strip = CONFIG.StripDebug
if strip == nil then
	strip = not CONFIG.TraceErrors
end

return function(str, env, chunkname)
	if type(str) ~= "string" then
		return nil, "LBI: source must be a string, got " .. type(str)
	end

	local f, data
	local name = chunkname or "?"
	env = if env ~= nil then env elseif vEnv ~= nil then vEnv else {}

	sliceState.last = clock()

	local ran, err = pcall(function()
		local L = {} -- fresh LuaState per call (parser keeps its nesting counter in it)
		local zio = luaZ:init(luaZ:make_getS(str), nil)
		local func = luaY:parser(L, zio, nil, name)
		local writer, buff = luaU:make_setS()
		luaU:dump(L, func, writer, buff, strip)
		data = buff.data
		f = fiOne(data, env)
	end)

	if ran then
		return f, data
	else
		return nil, err
	end
end
