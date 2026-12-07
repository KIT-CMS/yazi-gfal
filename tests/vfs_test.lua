-- tests/vfs_test.lua — the VFS service against a fake gfal: checks that the
-- on-disk cache keeps the number of gfal calls (= load on dCache) minimal.
-- Run from the repository root:  luajit tests/vfs_test.lua

package.path = "./tests/?.lua;" .. package.path
local H = require("helper")
local check = H.check
local M = H.load()

local LISTING = table.concat({
	"drwxrwxrwx   0 0     0             0 2026-10-30 14:37:26.000000 +0000 CROWN\t",
	"-rwxrwxrwx   0 0     0            85 2026-03-03 13:09:33.000000 +0000 check.tmp\t",
	"drwxrwxrwx   0 0     0             0 2026-01-28 11:37:30.000000 +0000 %24USER\t",
	"-rwxrwxrwx   0 0     0            12 2026-01-28 11:37:30.000000 +0000 .hidden\t",
}, "\n") .. "\n"

local STAT = table.concat({
	"  File: 'x'",
	"  Size: 0\tdirectory",
	"Access: (0777/drwxrwxrwx)\tUid: 0\tGid: 0\t",
	"Access: 1970-01-01 00:00:00.000000",
	"Modify: 2026-11-11 10:42:55.000000",
	"Change: 2009-09-21 09:46:36.000000",
}, "\n")

H.responses["gfal-ls"] = function() return LISTING end
H.responses["gfal-stat"] = function() return STAT end

local opts = {} -- [dcache."*"] with defaults
local dir = H.fake_url("dcache://h.de:3:3//pnfs/a/cwinter")

local function provide(op, fields)
	local job = { op = op, opts = opts }
	for k, v in pairs(fields or {}) do
		job[k] = v
	end
	return M:provide(job)
end

-- ReadDir --------------------------------------------------------------------
local entries = provide("ReadDir", { url = dir })
check("readdir entries", type(entries) == "table" and #entries == 4, entries and #entries)
check("readdir one gfal-ls", H.count("gfal-ls") == 1, H.count("gfal-ls"))
local ls_cmd
for _, c in ipairs(H.commands) do
	if c.bin == "gfal-ls" then
		ls_cmd = c
	end
end
check("gfal runs with TZ=UTC", ls_cmd and ls_cmd.envs.TZ == "UTC")
check("gfal-ls url", ls_cmd and ls_cmd.args[#ls_cmd.args] == "davs://h.de:2880/pnfs/a/cwinter", ls_cmd and ls_cmd.args[#ls_cmd.args])
check("timeout before url", ls_cmd and ls_cmd.args[1] == "-t" and ls_cmd.args[2] == "30")

local names = {}
for _, e in ipairs(entries) do
	names[tostring(e.file.url):match("[^/]+$")] = e
end
check("decoded child name", names["$USER"] ~= nil)
check("hidden flag", names[".hidden"] and names[".hidden"].cha.kind == 2)

-- Second ReadDir within the TTL is served from the cache
H.reset_commands()
provide("ReadDir", { url = dir })
check("readdir cached", #H.commands == 0, #H.commands)

-- Metadata / Revalidate of listed children: no gfal at all ------------------
H.reset_commands()
local cha = provide("Metadata", { url = H.fake_url("dcache://h.de:4:1//pnfs/a/cwinter/check.tmp") })
check("metadata from listing", cha and cha.len == 85, cha and cha.len)
local kept = provide("Revalidate", { file = { url = H.fake_url("dcache://h.de:4:1//pnfs/a/cwinter/CROWN"), cha = names.CROWN.cha } })
check("revalidate unchanged -> nil", kept == nil)
local enc = provide("File", { url = H.fake_url("dcache://h.de:4:1//pnfs/a/cwinter/$USER") })
check("file for decoded name", enc and enc.cha and enc.cha.mode == 16895)
check("no gfal calls for listed children", #H.commands == 0, #H.commands)

-- After the TTL, revalidating many children costs ONE gfal-ls, not N stats --
H.advance(61)
H.reset_commands()
for _ = 1, 10 do
	for _, n in ipairs { "CROWN", "check.tmp", "$USER", ".hidden" } do
		provide("Revalidate", { file = { url = H.fake_url("dcache://h.de:4:1//pnfs/a/cwinter/" .. n), cha = names[n].cha } })
	end
end
check("stale revalidate: one gfal-ls", H.count("gfal-ls") == 1, H.count("gfal-ls"))
check("stale revalidate: no gfal-stat", H.count("gfal-stat") == 0, H.count("gfal-stat"))

-- A URL whose parent was never listed falls back to gfal-stat (once) --------
H.reset_commands()
local c1 = provide("Metadata", { url = H.fake_url("dcache://h.de:2:2//pnfs/b") })
local c2 = provide("Metadata", { url = H.fake_url("dcache://h.de:2:2//pnfs/b") })
check("stat fallback", c1 and c1.mode == 16895 and c2 and c2.mode == 16895)
check("stat cached", H.count("gfal-stat") == 1, H.count("gfal-stat"))

-- Errors are remembered briefly (forbidden parents are not hammered) --------
H.responses["gfal-ls"] = function() return "", false, "gfal-ls error: 1 (Operation not permitted) - HTTP 403 : Permission refused" end
H.reset_commands()
local r1, e1 = provide("ReadDir", { url = H.fake_url("dcache://h.de:1:1//pnfs") })
local r2, e2 = provide("ReadDir", { url = H.fake_url("dcache://h.de:1:1//pnfs") })
check("readdir error", r1 == nil and tostring(e1):find("permission denied", 1, true) ~= nil, tostring(e1))
check("error cached", r2 == nil and e2 ~= nil and H.count("gfal-ls") == 1, H.count("gfal-ls"))
H.advance(16)
provide("ReadDir", { url = H.fake_url("dcache://h.de:1:1//pnfs") })
check("error expires", H.count("gfal-ls") == 2, H.count("gfal-ls"))

-- A concurrent request waits for the running one (lock file) ---------------
H.responses["gfal-ls"] = function() return LISTING end
H.advance(120)
H.reset_commands()
local T = M._test
local key = "davs://h.de:2880/pnfs/a/cwinter"
-- simulate another Lua state that holds the lock and publishes a result
local lockf = io.open(H.cache_dir .. "/" .. (key:gsub("[^%w]", function(c) return string.format("_%02x", string.byte(c)) end)):sub(1, 200) .. ".lock", "w")
lockf:write(string.format("%.3f\n", ya.time()))
lockf:close()
local orig_sleep = ya.sleep
local published = false
ya.sleep = function(s)
	orig_sleep(s)
	if not published then
		published = true
		-- the "other state" finishes: writes the listing (no gfal call here)
		local cfg = T.with_defaults({})
		local body = T.record_of(T.parse_ls_line(LISTING:match("[^\n]+"))) .. "\n"
		local path = H.cache_dir .. "/" .. (key:gsub("[^%w]", function(c) return string.format("_%02x", string.byte(c)) end)):sub(1, 200)
		local f = io.open(path .. ".ls", "w")
		f:write(string.format("gfal-yazi %.3f\n", ya.time()), body)
		f:close()
		os.remove(path .. ".lock")
	end
end
local waited = provide("ReadDir", { url = dir })
ya.sleep = orig_sleep
check("waited for concurrent listing", waited and #waited == 1 and H.count("gfal-ls") == 0, H.count("gfal-ls"))

-- Read-only: other operations are refused clearly ---------------------------
local ok, err = provide("RemoveFile", { url = dir })
check("mutations refused", ok == false and tostring(err):find("read%-only") ~= nil, tostring(err))
local caps = provide("Capabilities")
check("capabilities", caps and caps.trash == false)

H.done("gfal.yazi vfs tests")
