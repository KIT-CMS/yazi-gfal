-- tests/parse_test.lua — unit tests for the gfal.yazi parsers.
-- Run from the repository root:  luajit tests/parse_test.lua
--
-- All input lines are captured verbatim from a real KIT dCache davs endpoint
-- (gfal-ls -l -a --color=never --time-style=full-iso and gfal-stat).

local passed, failed = 0, 0

local function check(name, cond, extra)
	if cond then
		passed = passed + 1
	else
		failed = failed + 1
		print(string.format("FAIL: %s%s", name, extra and (" — " .. tostring(extra)) or ""))
	end
end

-- ---------------------------------------------------------------------------
-- Stub the Yazi globals that main.lua expects at load time
-- ---------------------------------------------------------------------------

ya = nil
Err = nil
Error = { other = function(msg) return { kind = "Other", message = msg } end }
Cha = function(t) return setmetatable(t, {}) end
File = function(t) return setmetatable(t, {}) end

local M = dofile("gfal.yazi/main.lua")
local T = M._test

local function fake_url(s)
	return setmetatable({ name = s:match("[^/]+$") }, { __tostring = function() return s end })
end

-- ---------------------------------------------------------------------------
-- gfal-ls line parsing
-- ---------------------------------------------------------------------------

local dir_line = "drwxrwxrwx   0 0     0             0 2021-12-17 07:53:00.000000 +0000 backfill\t"
local e = T.parse_ls_line(dir_line)
check("ls dir parsed", e ~= nil)
check("ls dir name", e and e.name == "backfill", e and e.name)
check("ls dir mode", e and e.mode == 16895, e and e.mode) -- 0o40777
check("ls dir size", e and e.size == 0)
check("ls dir uid/gid", e and e.uid == 0 and e.gid == 0)
check("ls dir nlink", e and e.nlink == 0)
check("ls dir mtime", e and e.mtime == 1639727580, e and e.mtime) -- 2021-12-17 07:53:00 UTC
check("ls dir not hidden", e and not e.hidden)
check("ls dir no link_to", e and e.link_to == nil)

local file_line = "-rwxrwxrwx   0 0     0         37800 2023-02-08 15:16:13.000000 +0000 index.php\t"
local f = T.parse_ls_line(file_line)
check("ls file parsed", f ~= nil)
check("ls file name", f and f.name == "index.php", f and f.name)
check("ls file mode", f and f.mode == 33279, f and f.mode) -- 0o100777
check("ls file size", f and f.size == 37800)
check("ls file mtime", f and f.mtime == 1675869373, f and f.mtime) -- 2023-02-08 15:16:13 UTC

-- percent-encoded names must pass through untouched
local enc = T.parse_ls_line("drwxrwxrwx   0 0     0             0 2024-03-20 16:35:26.000000 +0000 %24USER\t")
check("ls encoded name", enc and enc.name == "%24USER", enc and enc.name)
local spc = T.parse_ls_line("-rwxrwxrwx   0 0     0             7 2024-03-20 16:35:26.000000 +0000 a%20b.txt\t")
check("ls name with encoded space", spc and spc.name == "a%20b.txt", spc and spc.name)

-- hidden dotfile
local dot = T.parse_ls_line("-rwxrwxrwx   0 0     0            12 2024-03-20 16:35:26.000000 +0000 .hidden\t")
check("ls dotfile hidden flag", dot and dot.hidden == true)

-- symlink line (GNU-style " -> " target; synthetic, dCache dirs rarely have links)
local link = T.parse_ls_line("lrwxrwxrwx   1 0     0            13 2024-03-20 16:35:26.000000 +0000 lnk -> /pnfs/target\t")
check("ls link parsed", link ~= nil)
check("ls link name", link and link.name == "lnk", link and link.name)
check("ls link target", link and link.link_to == "/pnfs/target", link and link.link_to)
check("ls link mode", link and link.mode == 41471, link and link.mode) -- 0o120777

-- garbage / unrelated lines are ignored
check("ls garbage ignored", T.parse_ls_line("total 0") == nil)
check("ls empty ignored", T.parse_ls_line("") == nil)

-- special permission chars: -rwsr-xr-t -> 0o5755
check("perm suid+sticky", T.mode_from_string("-rwsr-xr-t") == 32768 + 3053, T.mode_from_string("-rwsr-xr-t"))
check("perm sgid only", T.mode_from_string("-rwxr-Sr-x") == 34277, T.mode_from_string("-rwxr-Sr-x")) -- regular + 0o2745
check("perm rwx------", T.mode_from_string("drwx------") == 16832)

-- ---------------------------------------------------------------------------
-- gfal-stat output parsing
-- ---------------------------------------------------------------------------

local stat_dir = table.concat({
	"  File: 'davs://host:2880/pnfs/x/store/user/'",
	"  Size: 0\tdirectory",
	"Access: (0777/drwxrwxrwx)\tUid: 0\tGid: 0\t",
	"Access: 1970-01-01 01:00:00.000000",
	"Modify: 2026-10-15 15:16:17.000000",
	"Change: 2009-09-21 11:46:36.000000",
}, "\n")

local d = T.parse_stat(stat_dir, fake_url("dcache://kit-cms/store/user"))
check("stat dir parsed", d ~= nil)
check("stat dir mode", d and d.mode == 16895, d and d.mode) -- 0o40777
check("stat dir len", d and d.len == 0)
check("stat dir mtime", d and d.mtime == 1792077377, d and d.mtime) -- 2026-10-15 15:16:17 UTC
check("stat dir atime = dCache 3600 sentinel", d and d.atime == 3600, d and d.atime)
check("stat dir ctime", d and d.ctime == 1253533596, d and d.ctime) -- 2009-09-21 11:46:36 UTC
check("stat dir uid/gid", d and d.uid == 0 and d.gid == 0)

local stat_file = table.concat({
	"  File: 'davs://host:2880/pnfs/x/store/user/abal/index.php'",
	"  Size: 37800\tregular file",
	"Access: (0777/-rwxrwxrwx)\tUid: 0\tGid: 0\t",
	"Access: 1970-01-01 01:00:00.000000",
	"Modify: 2023-02-08 15:16:13.000000",
	"Change: 2023-02-08 15:16:13.000000",
}, "\n")

local fl = T.parse_stat(stat_file, fake_url("dcache://kit-cms/store/user/abal/index.php"))
check("stat file parsed", fl ~= nil)
check("stat file mode", fl and fl.mode == 33279, fl and fl.mode) -- 0o100777
check("stat file len", fl and fl.len == 37800)
check("stat file mtime", fl and fl.mtime == 1675869373, fl and fl.mtime)

-- hidden flag for dotfile URLs
local dh = T.parse_stat(stat_dir, fake_url("dcache://kit-cms/store/user/.trash"))
check("stat dotfile kind bit", dh and dh.kind == 2, dh and dh.kind)

-- unparsable text errors out
local bad, berr = T.parse_stat("nothing here", fake_url("dcache://kit-cms/x"))
check("stat garbage rejected", bad == nil and berr ~= nil)

-- ---------------------------------------------------------------------------
-- Yazi URL -> gfal URL mapping
-- ---------------------------------------------------------------------------

local base = "davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/cms/disk-only"

check("url named subpath",
	T.gfal_url(fake_url("dcache://kit-cms/store/user"), { base = base })
		== base .. "/store/user")

check("url named root",
	T.gfal_url(fake_url("dcache://kit-cms"), { base = base }) == base)

check("url named trailing slash",
	T.gfal_url(fake_url("dcache://kit-cms/store/user/"), { base = base })
		== base .. "/store/user/")

check("url base trailing slash tolerated",
	T.gfal_url(fake_url("dcache://kit-cms/store"), { base = base .. "/" })
		== base .. "/store")

check("url catchall decodes %3A",
	T.gfal_url(fake_url("davs://host%3A2880//pnfs/x"), {})
		== "davs://host:2880/pnfs/x")

check("url catchall root",
	T.gfal_url(fake_url("davs://host%3A2880"), {}) == "davs://host:2880")

check("url catchall already-decoded domain",
	T.gfal_url(fake_url("davs://host:2880/pnfs/x"), {}) == "davs://host:2880/pnfs/x")

check("url non-url string rejected", T.gfal_url(fake_url("not a url"), {}) == nil)

-- ---------------------------------------------------------------------------
-- Summary
-- ---------------------------------------------------------------------------

print(string.format("gfal.yazi parse tests: %d passed, %d failed", passed, failed))
if failed > 0 then
	os.exit(1)
end
