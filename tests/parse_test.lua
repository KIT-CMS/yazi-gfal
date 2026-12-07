-- tests/parse_test.lua — parsers and URL mapping (pure functions).
-- Run from the repository root:  luajit tests/parse_test.lua
--
-- The gfal-ls / gfal-stat samples are captured from the KIT dCache davs
-- endpoint with TZ=UTC (the plugin always runs gfal with TZ=UTC, because
-- gfal prints *local* time even where it claims "+0000").

package.path = "./tests/?.lua;" .. package.path
local H = require("helper")
local check = H.check
local M = H.load()
local T = M._test

-- ---------------------------------------------------------------------------
-- gfal-ls lines
-- ---------------------------------------------------------------------------

local e = T.parse_ls_line("drwxrwxrwx   0 0     0             0 2021-12-17 07:53:00.000000 +0000 backfill\t")
check("ls dir parsed", e ~= nil)
check("ls dir name", e and e.name == "backfill", e and e.name)
check("ls dir mode", e and e.mode == 16895, e and e.mode) -- 0o40777
check("ls dir len", e and e.len == 0)
check("ls dir mtime", e and e.mtime == 1639727580, e and e.mtime) -- 2021-12-17 07:53:00 UTC

local f = T.parse_ls_line("-rwxrwxrwx   0 0     0         37800 2023-02-08 15:16:13.000000 +0000 index.php\t")
check("ls file mode", f and f.mode == 33279, f and f.mode) -- 0o100777
check("ls file len", f and f.len == 37800)
check("ls file mtime", f and f.mtime == 1675869373, f and f.mtime)

-- percent-encoded names are decoded for display
local enc = T.parse_ls_line("drwxrwxrwx   0 0     0             0 2024-03-20 16:35:26.000000 +0000 %24USER\t")
check("ls %24 decoded", enc and enc.name == "$USER", enc and enc.name)
local spc = T.parse_ls_line("-rwxrwxrwx   0 0     0             7 2024-03-20 16:35:26.000000 +0000 a%20b.txt\t")
check("ls %20 decoded", spc and spc.name == "a b.txt", spc and spc.name)

local link = T.parse_ls_line("lrwxrwxrwx   1 0     0            13 2024-03-20 16:35:26.000000 +0000 lnk -> /pnfs/target\t")
check("ls link name", link and link.name == "lnk", link and link.name)
check("ls link target", link and link.link_to == "/pnfs/target")
check("ls link mode", link and link.mode == 41471, link and link.mode)

check("ls garbage ignored", T.parse_ls_line("total 0") == nil)
check("ls empty ignored", T.parse_ls_line("") == nil)

check("perm suid+sticky", T.mode_from_string("-rwsr-xr-t") == 32768 + 3053)
check("perm sgid only", T.mode_from_string("-rwxr-Sr-x") == 34277)
check("perm rwx------", T.mode_from_string("drwx------") == 16832)

-- ---------------------------------------------------------------------------
-- gfal-stat (TZ=UTC)
-- ---------------------------------------------------------------------------

local stat_dir = table.concat({
	"  File: 'davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/cms/disk-only/store/user'",
	"  Size: 0\tdirectory",
	"Access: (0777/drwxrwxrwx)\tUid: 0\tGid: 0\t",
	"Access: 1970-01-01 00:00:00.000000",
	"Modify: 2026-11-11 10:42:55.000000",
	"Change: 2009-09-21 09:46:36.000000",
}, "\n")
local d = T.parse_stat(stat_dir)
check("stat dir mode", d and d.mode == 16895, d and d.mode)
check("stat dir mtime", d and d.mtime == T.utc_epoch(2026, 11, 11, 10, 42, 55, "+0000"), d and d.mtime)
check("stat dir atime sentinel is epoch 0 in UTC", d and d.atime == 0, d and d.atime)
check("stat dir ctime", d and d.ctime == 1253526396, d and d.ctime)

local d2 = T.parse_stat("  Size: 0\tdirectory\nAccess: (0755/??????????)\n")
check("stat octal fallback knows directories", d2 and d2.mode == 16384 + 493, d2 and d2.mode)

local bad, berr = T.parse_stat("nothing here")
check("stat garbage rejected", bad == nil and berr ~= nil)

-- ---------------------------------------------------------------------------
-- misc helpers
-- ---------------------------------------------------------------------------

check("duration days", T.human_duration(6 * 86400 + 20 * 3600) == "6d20h", T.human_duration(6 * 86400 + 20 * 3600))
check("duration minutes", T.human_duration(3000) == "50m")
check("duration expired", T.human_duration(-5) == "expired")
check("size", T.human_size(1536) == "1.5 KiB", T.human_size(1536))
check("pct roundtrip", T.pct_decode(T.pct_encode("$USER a#b%c")) == "$USER a#b%c")
check("pct encode keeps slashes", T.pct_encode("/pnfs/x y") == "/pnfs/x%20y")

check("err not found", T.friendly_error("gfal-stat",
	"gfal-stat error: 2 (No such file or directory) - Result HTTP 404 : File not found  after 1 attempts", 2)
	:find("not found", 1, true) ~= nil)
check("err permission", T.friendly_error("gfal-ls",
	"gfal-ls error: 1 (Operation not permitted) - HTTP 403 : Permission refused ", 1)
	:find("permission denied", 1, true) ~= nil)
check("err exists", T.friendly_error("gfal-copy", "gfal-copy error: 17 (File exists) - ...", 1)
	:find("never overwrites", 1, true) ~= nil)
check("err proxy", T.friendly_error("gfal-ls", "gfal-ls error: 70 (SSL handshake failed)", 1)
	:find("voms-proxy-init", 1, true) ~= nil)

check("mime by extension", T.mime_of("a.root") == "application/x-root")
check("mime text", T.mime_of("job.log") == "text/plain")
check("mime unknown", T.mime_of("x.weird") == "application/octet-stream")
check("mime directory", T.mime_of("x", true) == "inode/directory")

-- ---------------------------------------------------------------------------
-- vfs.toml mini-parser
-- ---------------------------------------------------------------------------

local toml = T.parse_vfs_toml([[
# comment
[dcache."*"]
kind      = "mount"
run       = "gfal"   # trailing comment
port      = 2880
default_host = "cmsdcache-kit-disk.gridka.de"

[dcache.kit-cms]
run  = 'gfal'
base = "davs://h:2880/pnfs/x"
flag = true

[sftp.box]
host = "example.org"
]])
check("toml catch-all", toml.dcache and toml.dcache["*"] and toml.dcache["*"].run == "gfal")
check("toml number", toml.dcache["*"].port == 2880)
check("toml default_host", toml.dcache["*"].default_host == "cmsdcache-kit-disk.gridka.de")
check("toml single quotes", toml.dcache["kit-cms"].run == "gfal")
check("toml bool", toml.dcache["kit-cms"].flag == true)
check("toml other sections", toml.sftp.box.host == "example.org")

-- ---------------------------------------------------------------------------
-- URL mapping
-- ---------------------------------------------------------------------------

local u = H.fake_url

local a, b, c = T.split_url("dcache://kit-cms:3:1//store/user/x")
check("split markers removed", a == "dcache" and b == "kit-cms" and c == "/store/user/x", b .. " " .. c)
a, b, c = T.split_url("dcache://h.example.de/pnfs/./a/../b/")
check("split normalizes", b == "h.example.de" and c == "/pnfs/b", c)
a, b, c = T.split_url("dcache://h//")
check("split root", c == "/", c)
check("split local path", T.split_url("/home/x") == nil)

local base = "davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/cms/disk-only"
local host_cfg = T.with_defaults({})
local alias_cfg = T.with_defaults({ base = base })

check("host form", T.gfal_url(u("dcache://cmsdcache-kit-disk.gridka.de:6:1//pnfs/gridka.de/cms/disk-only/store/user"), host_cfg)
	== "davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/cms/disk-only/store/user")
check("host form single slash", T.gfal_url(u("dcache://h.de/pnfs/x"), host_cfg) == "davs://h.de:2880/pnfs/x")
check("host form custom port/protocol", T.gfal_url(u("dcache://h.de/x"), T.with_defaults({ protocol = "root", port = 1094 }))
	== "root://h.de:1094/x")
check("host form encodes", T.gfal_url(u("dcache://h.de/pnfs/$USER/a b"), host_cfg) == "davs://h.de:2880/pnfs/%24USER/a%20b")
check("alias subpath", T.gfal_url(u("dcache://kit-cms:2:1//store/user"), alias_cfg) == base .. "/store/user")
check("alias root", T.gfal_url(u("dcache://kit-cms//"), alias_cfg) == base)
check("alias base trailing slash", T.gfal_url(u("dcache://kit-cms//store"), T.with_defaults({ base = base .. "/" })) == base .. "/store")
check("davs catch-all decodes %3A", T.gfal_url(u("davs://host%3A2880//pnfs/x"), host_cfg) == "davs://host:2880/pnfs/x")
check("not a url", T.gfal_url(u("not a url"), host_cfg) == nil)

check("gfal_path", T.gfal_path("davs://h:2880/pnfs/a%24b") == "/pnfs/a$b")
check("plain yazi url", T.plain_yazi_url("dcache://h.de:3:1//pnfs/a/b") == "dcache://h.de/pnfs/a/b")
check("rooted url", T.rooted_url_string("dcache", "h.de", "/pnfs/a/b") == "dcache://h.de:3:3//pnfs/a/b")
check("rooted root", T.rooted_url_string("dcache", "h.de", "/") == "dcache://h.de//")

check("absolute adds markers", tostring(T.absolute_url(u("dcache://kit-cms/store/user/x"))) == "dcache://kit-cms:3:3//store/user/x")
check("absolute keeps marked", tostring(T.absolute_url(u("dcache://kit-cms:2:1//store/user"))) == "dcache://kit-cms:2:1//store/user")
check("absolute dotted host", tostring(T.absolute_url(u("dcache://h.example.de//pnfs/a"))) == "dcache://h.example.de:2:2//pnfs/a")

-- resolve_target with a configured catch-all + alias
T.set_services({
	dcache = {
		["*"] = { run = "gfal", default_host = "cmsdcache-kit-disk.gridka.de" },
		["kit-cms"] = { run = "gfal", base = base },
	},
})
local function rt(t, cwd) return (T.resolve_target(t, cwd)) end
check("cd dcache single slash", rt("dcache://h.de/pnfs/a/b") == "dcache://h.de:3:3//pnfs/a/b", rt("dcache://h.de/pnfs/a/b"))
check("cd alias", rt("dcache://kit-cms/store/user") == "dcache://kit-cms:2:2//store/user")
check("cd davs url -> host form", rt("davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/x/") ==
	"dcache://cmsdcache-kit-disk.gridka.de:3:3//pnfs/gridka.de/x", rt("davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/x/"))
check("cd bare path uses cwd service", rt("/store/x", "dcache://kit-cms:2:1//store/user") == "dcache://kit-cms:2:2//store/x")
check("cd bare path uses default host", rt("/pnfs/a", "/home/me") == "dcache://cmsdcache-kit-disk.gridka.de:2:2//pnfs/a")
check("cd garbage", rt("hello") == nil)
check("cd {user} falls back to $USER", rt("/pnfs/u/{user}") ==
	"dcache://cmsdcache-kit-disk.gridka.de:3:3//pnfs/u/" .. os.getenv("USER"), rt("/pnfs/u/{user}"))
T.set_services({ dcache = { ["*"] = { run = "gfal", default_host = "h.de", user = "gridme" } } })
check("cd {user} from vfs.toml", rt("dcache://h.de/store/user/{user}/x") == "dcache://h.de:4:4//store/user/gridme/x",
	rt("dcache://h.de/store/user/{user}/x"))

local yes = function() return true end
local no = function() return false end
check("local ~", T.local_target("~", no) == os.getenv("HOME"))
check("local ~/x", T.local_target("~/Downloads", no) == os.getenv("HOME") .. "/Downloads")
check("local existing dir", T.local_target("/ceph/me", yes) == "/ceph/me")
check("missing local path -> dCache", T.local_target("/store/x", no) == nil)
check("/pnfs never local", T.local_target("/pnfs/gridka.de", yes) == nil)
check("URL never local", T.local_target("dcache://h/x", yes) == nil)

check("http 500 hint", T.friendly_error("gfal-copy",
	"gfal-copy error: 5 (Input/output error) - Result HTTP 500 : Unexpected server error: 500", 5):find("damaged") ~= nil)

H.done("gfal.yazi parse tests")
