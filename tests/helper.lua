-- tests/helper.lua — minimal stand-ins for the Yazi runtime, so main.lua can
-- be loaded and exercised with plain `luajit` (or `lua`) from the repo root.
--
-- Provides:
--   H.check(name, cond, extra)  assertion counter
--   H.load()                    load gfal.yazi/main.lua with stubbed globals
--   H.fake_url(s)               Url-like object (tostring, name, join)
--   H.commands                  every Command that was run: { bin, args }
--   H.responses[bin]            function(args) -> stdout, ok, stderr
--   H.done()                    print summary, exit non-zero on failure

local H = { passed = 0, failed = 0, commands = {}, responses = {} }

function H.check(name, cond, extra)
	if cond then
		H.passed = H.passed + 1
	else
		H.failed = H.failed + 1
		print(string.format("FAIL: %s%s", name, extra ~= nil and (" — " .. tostring(extra)) or ""))
	end
end

--- A Url-like object.
function H.fake_url(s)
	local u = { name = s:match("([^/]+)/?$") }
	return setmetatable(u, {
		__tostring = function() return s end,
		__index = {
			join = function(_, name) return H.fake_url(s:gsub("/+$", "") .. "/" .. name) end,
		},
	})
end

--- Count recorded commands by binary name.
function H.count(bin)
	local n = 0
	for _, c in ipairs(H.commands) do
		if c.bin == bin then
			n = n + 1
		end
	end
	return n
end

function H.reset_commands()
	H.commands = {}
end

local function stub_globals()
	local clock = 1800000000
	ya = {
		dbg = function() end,
		time = function() return clock end,
		sleep = function(s) clock = clock + s end,
		hash = nil, -- use the readable fallback
		sync = nil, -- no UI state in tests
	}
	H.advance = function(s) clock = clock + s end
	Err = nil
	Error = { other = function(msg) return setmetatable({ message = msg }, { __tostring = function(t) return t.message end }) end }
	Cha = function(t) return t end
	File = function(t) return t end
	Url = function(s) return H.fake_url(tostring(s)) end

	-- Command builder recording every invocation
	Command = setmetatable({ PIPED = "piped" }, {
		__call = function(_, bin)
			local c = { bin = bin, args = {}, envs = {} }
			function c:arg(a)
				if type(a) == "table" then
					for _, v in ipairs(a) do self.args[#self.args + 1] = v end
				else
					self.args[#self.args + 1] = a
				end
				return self
			end
			function c:env(k, v) self.envs[k] = v return self end
			function c:stdout() return self end
			function c:stderr() return self end
			function c:output()
				H.commands[#H.commands + 1] = { bin = self.bin, args = self.args, envs = self.envs }
				local resp = H.responses[self.bin]
				if not resp then
					return { status = { success = true, code = 0 }, stdout = "", stderr = "" }
				end
				local out, ok, err = resp(self.args)
				return { status = { success = ok ~= false, code = ok == false and 2 or 0 }, stdout = out or "", stderr = err or "" }
			end
			return c
		end,
	})
end

--- Load main.lua with stubbed globals and a fresh cache directory.
function H.load()
	stub_globals()
	local M = dofile("gfal.yazi/main.lua")
	local dir = os.tmpname()
	os.remove(dir)
	os.execute("mkdir -p '" .. dir .. "'")
	H.cache_dir = dir
	M._test.set_cache_dir(dir)
	return M
end

function H.done(label)
	if H.cache_dir then
		os.execute("rm -rf '" .. H.cache_dir .. "'")
	end
	print(string.format("%s: %d passed, %d failed", label, H.passed, H.failed))
	if H.failed > 0 then
		os.exit(1)
	end
end

return H
