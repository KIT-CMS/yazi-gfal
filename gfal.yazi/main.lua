--- @since 26.9.1
--[[
gfal.yazi — browse dCache (and any other GFAL2-reachable storage) inside Yazi.

The plugin has four roles, all in this one file:

  1. VFS service (`M:provide`)   — registered in vfs.toml with `run = "gfal"`.
     Lists directories (`gfal-ls`) and answers metadata queries (`gfal-stat`)
     for URLs such as

         dcache://cmsdcache-kit-disk.gridka.de/pnfs/gridka.de/cms/disk-only/store

     where the domain is the storage host and the path is the real /pnfs path.

  2. Fetcher + previewer (`M:fetch`, `M:peek`, `M:seek`) — guesses MIME types
     from file extensions (never opens files) and previews small text files
     with `gfal-cat`.

  3. Entry actions (`M:entry`, bound in keymap.toml as `plugin gfal -- <action>`):
       cd [target]          jump to a dCache path / gfal URL (prompts if empty)
       copy-path <format>   copy `gfal`, `pnfs` or `yazi` paths to the clipboard
       paste [--force]      copy yanked files between dCache and local disk
                            (falls back to Yazi's own paste for local files)
       refresh              forget cached listings of the current directory
       doctor               check gfal2, proxy and configuration
       proxy-refresh        re-read the proxy lifetime (used by the widget)

  4. Proxy widget (`M:setup`, called from init.lua) — shows the remaining
     X.509/VOMS proxy lifetime in the status bar.

Being gentle with dCache
------------------------
Yazi runs every VFS call in a *fresh* Lua state and calls `Revalidate` for every
visible file over and over. Without care this turns into hundreds of
`gfal-stat` requests per minute. gfal.yazi therefore keeps a small on-disk
cache (`$XDG_CACHE_HOME/gfal-yazi`) shared by all calls:

  * one `gfal-ls -l` result answers the metadata of every entry it lists;
  * results are reused for `cache_ttl` seconds (default 60);
  * concurrent identical requests wait for the first one (lock files);
  * failures are cached briefly so a forbidden directory is not hammered.

Moving, renaming and deleting are deliberately not implemented yet.
]]

local M = {}

-- ===========================================================================
-- Constants and defaults
-- ===========================================================================

--- Defaults for every per-service option in vfs.toml. Every key can be
--- overridden in a `[scheme.domain]` section.
local DEFAULTS = {
	protocol = "davs", -- protocol used to talk to the host (dcache:// services)
	port = 2880, -- port appended to the host (dcache:// services)
	timeout = 30, -- seconds; `-t` for gfal-ls / gfal-stat / gfal-cat
	copy_timeout = 0, -- seconds; `-t` for gfal-copy, 0 = unlimited
	max_preview = 1048576, -- largest file (bytes) ever downloaded for preview
	cache_ttl = 60, -- seconds a listing / stat result is trusted
	error_ttl = 15, -- seconds a failed listing / stat is remembered
}

-- First character of an `ls -l` mode string -> unix st_mode type bits.
-- (Decimal literals so the file also parses under LuaJIT for the tests.)
local TYPE_BITS = {
	["-"] = 32768, -- 0o100000 regular file
	["b"] = 24576, -- 0o060000 block device
	["c"] = 8192, -- 0o020000 char device
	["d"] = 16384, -- 0o040000 directory
	["l"] = 40960, -- 0o120000 symbolic link
	["p"] = 4096, -- 0o010000 FIFO
	["s"] = 49152, -- 0o140000 socket
}
local DIR_BITS, FILE_BITS = 16384, 32768

-- Permission bits for the 9 chars after the type char: rwxrwxrwx.
local PERM_BITS = { 256, 128, 64, 32, 16, 8, 4, 2, 1 }
local SUID, SGID, STICKY = 2048, 1024, 512
local HIDDEN_BIT = 2 -- ChaKind::HIDDEN

-- File extensions -> MIME type, used by the fetcher (no file is ever opened).
local EXT_MIME = {
	txt = "text/plain", log = "text/plain", out = "text/plain", err = "text/plain",
	md = "text/markdown", rst = "text/plain", tmp = "text/plain",
	csv = "text/csv", tsv = "text/tab-separated-values",
	json = "application/json", yaml = "text/yaml", yml = "text/yaml", toml = "text/toml",
	xml = "text/xml", html = "text/html", htm = "text/html",
	cfg = "text/plain", conf = "text/plain", ini = "text/plain", jdl = "text/plain",
	py = "text/x-python", sh = "text/x-shellscript", zsh = "text/x-shellscript",
	c = "text/x-c", h = "text/x-c", cc = "text/x-c++", cpp = "text/x-c++", cxx = "text/x-c++",
	hpp = "text/x-c++", hh = "text/x-c++", C = "text/x-c++", lua = "text/x-lua",
	php = "text/x-php", js = "text/javascript", tex = "text/x-tex", dat = "text/plain",
	root = "application/x-root", gz = "application/gzip", tgz = "application/gzip",
	bz2 = "application/x-bzip2", xz = "application/x-xz", zst = "application/zstd",
	tar = "application/x-tar", zip = "application/zip",
	png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", gif = "image/gif",
	svg = "image/svg+xml", pdf = "application/pdf", so = "application/x-sharedlib",
	o = "application/x-object", h5 = "application/x-hdf5", hdf5 = "application/x-hdf5",
	parquet = "application/x-parquet", npy = "application/x-npy", npz = "application/zip",
	pkl = "application/octet-stream", pt = "application/octet-stream",
}

-- MIME types that are never downloaded for preview (binary anyway), except
-- the text-like ones in TEXT_APPLICATION.
local NO_PREVIEW_MIME = "^application/"
local TEXT_APPLICATION = { ["application/json"] = true }

-- ===========================================================================
-- Runtime shims (globals provided by Yazi; fallbacks for the unit tests)
-- ===========================================================================

local Err = Err -- Yazi provides Err(fmt, ...); keep a fallback for tests.
if not Err then
	Err = function(fmt, ...)
		local msg = select("#", ...) > 0 and string.format(fmt, ...) or fmt
		local ok, e = pcall(function() return Error.other(msg) end)
		return ok and e or setmetatable({ message = msg }, { __tostring = function(t) return t.message end })
	end
end

--- Error (userdata or string) -> message string. Never indexes the error.
local function errmsg(err)
	return tostring(err or "unknown error")
end

--- Debug log to yazi.log (visible with YAZI_LOG=debug).
local function dbg(fmt, ...)
	if ya and ya.dbg then
		pcall(ya.dbg, string.format(fmt, ...))
	end
end

--- Current time in (fractional) seconds since the epoch.
local function now()
	if ya and ya.time then
		local ok, t = pcall(ya.time)
		if ok and t then
			return t
		end
	end
	return os.time()
end

--- Sleep for `s` seconds if the runtime allows it (it does in async contexts).
local function sleep(s)
	if ya and ya.sleep then
		pcall(ya.sleep, s)
	end
end

--- Show a notification (no-op in tests).
--- @param level "info"|"warn"|"error"
local function notify(level, content, timeout)
	if ya and ya.notify then
		ya.notify { title = "gfal", content = content, level = level, timeout = timeout or 5 }
	end
end

-- ===========================================================================
-- Small string helpers
-- ===========================================================================

--- Decode %XX escapes ("%24USER" -> "$USER").
--- @param s string
--- @return string
local function pct_decode(s)
	return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

--- Percent-encode everything except unreserved characters and "/".
--- Used for each path that is handed to gfal ("a b" -> "a%20b").
--- @param s string
--- @return string
local function pct_encode(s)
	return (s:gsub("[^%w%-%._~/]", function(c) return string.format("%%%02X", string.byte(c)) end))
end

--- Human-readable byte size: 1536 -> "1.5 KiB".
local function human_size(n)
	n = tonumber(n) or 0
	local units = { "B", "KiB", "MiB", "GiB", "TiB", "PiB" }
	local i = 1
	while n >= 1024 and i < #units do
		n, i = n / 1024, i + 1
	end
	return i == 1 and string.format("%d %s", n, units[i]) or string.format("%.1f %s", n, units[i])
end

--- Human-readable duration: 590400 -> "6d20h", 3000 -> "50m".
local function human_duration(sec)
	sec = math.floor(sec)
	if sec <= 0 then
		return "expired"
	end
	local d, h, m = math.floor(sec / 86400), math.floor(sec % 86400 / 3600), math.floor(sec % 3600 / 60)
	if d > 0 then
		return string.format("%dd%02dh", d, h)
	elseif h > 0 then
		return string.format("%dh%02dm", h, m)
	end
	return string.format("%dm", math.max(m, 1))
end

--- Merge `opts` over DEFAULTS. Accepts the old name `revalidate_ttl`.
--- @param opts table|nil
--- @return table
local function with_defaults(opts)
	local cfg = {}
	for k, v in pairs(DEFAULTS) do
		cfg[k] = v
	end
	for k, v in pairs(opts or {}) do
		cfg[k] = v
	end
	if opts and opts.cache_ttl == nil and opts.revalidate_ttl ~= nil then
		cfg.cache_ttl = opts.revalidate_ttl
	end
	for _, k in ipairs { "port", "timeout", "copy_timeout", "max_preview", "cache_ttl", "error_ttl" } do
		cfg[k] = tonumber(cfg[k]) or DEFAULTS[k]
	end
	return cfg
end

-- ===========================================================================
-- Time and mode parsing
-- ===========================================================================

--- days_from_civil (Howard Hinnant): days since 1970-01-01 for a
--- proleptic-Gregorian date. Pure arithmetic, no libc, no timezone.
local function days_from_civil(y, m, d)
	if m <= 2 then
		y = y - 1
	end
	local era = math.floor(y / 400)
	local yoe = y - era * 400
	local mp = m + (m > 2 and -3 or 9)
	local doy = math.floor((153 * mp + 2) / 5) + d - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

--- "+0100"/"-0500" -> seconds east of UTC.
local function tz_seconds(tz)
	local sign, h, m = (tz or ""):match("^([%+%-])(%d%d)(%d%d)$")
	if not sign then
		return 0
	end
	local v = h * 3600 + m * 60
	return sign == "-" and -v or v
end

--- Epoch seconds from wall-clock fields in the given UTC offset.
--- gfal prints *local* time; the runner sets TZ=UTC so all times are UTC.
--- @return integer
local function utc_epoch(y, mo, d, h, mi, s, tz)
	y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
	h, mi, s = tonumber(h), tonumber(mi), tonumber(s)
	if not (y and mo and d and h and mi and s) then
		return 0
	end
	return days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s - tz_seconds(tz)
end

--- The 9 permission characters ("rwxr-sr-t") -> numeric permission bits.
local function perm_value(perms)
	local v = 0
	for i = 1, 9 do
		local c = perms:sub(i, i)
		local bit = PERM_BITS[i]
		local special = i <= 3 and SUID or (i <= 6 and SGID or STICKY)
		if c == "r" or c == "w" or c == "x" then
			v = v + bit
		elseif c == "s" then
			v = v + bit + special
		elseif c == "S" then
			v = v + special
		elseif c == "t" then
			v = v + bit + STICKY
		elseif c == "T" then
			v = v + STICKY
		end
	end
	return v
end

--- A 10-character `ls -l` mode string ("drwxrwxrwx") -> st_mode integer.
--- @return integer|nil
local function mode_from_string(ms)
	if not ms or #ms ~= 10 or not TYPE_BITS[ms:sub(1, 1)] or ms:sub(2):find("[^rwxsStT%-]") then
		return nil
	end
	return TYPE_BITS[ms:sub(1, 1)] + perm_value(ms:sub(2))
end

-- ===========================================================================
-- gfal output parsers
-- ===========================================================================

-- drwxrwxrwx   0 0     0             0 2021-12-17 07:53:00.000000 +0000 backfill\t
local LS_RE = "^"
	.. "(%S)(%S%S%S%S%S%S%S%S%S)" -- type + 9 permission chars
	.. "%s+(%d+)" -- nlink
	.. "%s+(%S+)" -- uid
	.. "%s+(%S+)" -- gid
	.. "%s+(%d+)" -- size
	.. "%s+(%d+)%-(%d+)%-(%d+)" -- date
	.. "%s+(%d+):(%d+):(%d+)%.?%d*" -- time (+ optional fraction)
	.. "%s+([%+%-]%d%d%d%d)" -- tz offset
	.. "%s+(.+)$" -- name (+ trailing tab; link target after " -> ")

--- Parse one line of `gfal-ls -l --time-style=full-iso`.
--- Names are percent-decoded ("%24USER" -> "$USER").
--- @param line string
--- @return table|nil entry { name, link_to, mode, len, uid, gid, nlink, mtime }
local function parse_ls_line(line)
	local ty, perms, nlink, uid, gid, size, y, mo, d, h, mi, s, tz, rest = line:match(LS_RE)
	if not ty then
		return nil
	end
	rest = rest:gsub("[\t ]+$", "")
	local name, link_to = rest, nil
	local arrow = rest:find(" -> ", 1, true)
	if arrow then
		name, link_to = rest:sub(1, arrow - 1), rest:sub(arrow + 4)
	end
	name = pct_decode(name)
	return {
		name = name,
		link_to = link_to,
		mode = mode_from_string(ty .. perms),
		len = tonumber(size) or 0,
		uid = tonumber(uid) or 0,
		gid = tonumber(gid) or 0,
		nlink = tonumber(nlink) or 0,
		mtime = utc_epoch(y, mo, d, h, mi, s, tz),
	}
end

--- Parse `gfal-stat` output (run with TZ=UTC).
--- @param text string
--- @return table|nil entry { mode, len, uid, gid, mtime, atime, ctime }
--- @return any err
local function parse_stat(text)
	local mode
	local octal, ms = text:match("Access:%s*%((%d+)/([^%)]*)%)")
	if ms then
		mode = mode_from_string(ms)
	end
	if not mode and octal then
		local is_dir = text:match("Size:%s*%d+%s+directory") ~= nil
		mode = (is_dir and DIR_BITS or FILE_BITS) + (tonumber(octal, 8) or 0)
	end
	if not mode then
		return nil, Err("gfal: cannot understand gfal-stat output")
	end
	local function time_of(label)
		local y, mo, d, h, mi, s = text:match(label .. ":%s*(%d+)%-(%d+)%-(%d+)%s+(%d+):(%d+):(%d+)")
		return y and utc_epoch(y, mo, d, h, mi, s, "+0000") or 0
	end
	return {
		mode = mode,
		len = tonumber(text:match("Size:%s*(%d+)")) or 0,
		uid = tonumber(text:match("Uid:%s*(%d+)")) or 0,
		gid = tonumber(text:match("Gid:%s*(%d+)")) or 0,
		mtime = time_of("Modify"),
		atime = time_of("Access"),
		ctime = time_of("Change"),
	}
end

-- ===========================================================================
-- gfal command runner
-- ===========================================================================

--- Translate gfal's stderr into a short, actionable message.
--- @param bin string
--- @param stderr string
--- @param code any exit code
--- @return string
local function friendly_error(bin, stderr, code)
	local first = ""
	for line in (stderr or ""):gmatch("[^\r\n]+") do
		if line:find("%S") then
			first = line
			break
		end
	end
	first = first:gsub("^gfal%-%a+ error:%s*", "")
	local low = first:lower()
	local hint
	if low:find("no such file") or low:find("404") then
		hint = "not found"
	elseif low:find("file exists") or low:find("already exists") then
		hint = "destination already exists (gfal.yazi never overwrites)"
	elseif low:find("403") or low:find("permission") or low:find("not permitted") then
		hint = "permission denied"
	elseif low:find("401") or low:find("certificate") or low:find("proxy")
		or low:find("credential") or low:find("ssl") or low:find("x509") then
		hint = "authentication failed: is your proxy valid? Run `voms-proxy-init --voms cms`"
	elseif low:find("http 50%d") then
		hint = "dCache server error: the file may be damaged or on an unavailable pool; ask the site admins"
	elseif low:find("timed out") or low:find("timeout") then
		hint = "timed out, dCache may be busy; try again or raise `timeout` in vfs.toml"
	end
	if hint then
		return string.format("%s: %s (%s)", bin, hint, first)
	end
	return string.format("%s failed (exit %s): %s", bin, tostring(code or "?"), first ~= "" and first or "no output")
end

--- Run a gfal2 utility with TZ=UTC and an optional `-t` timeout.
--- @param bin string e.g. "gfal-ls"
--- @param args string[] arguments (the gfal URL last)
--- @param timeout number|nil seconds, nil/0 = none
--- @return string|nil stdout
--- @return any err
local function run(bin, args, timeout)
	local argv = {}
	if timeout and timeout > 0 then
		argv[#argv + 1] = "-t"
		argv[#argv + 1] = tostring(math.floor(timeout))
	end
	for _, a in ipairs(args) do
		argv[#argv + 1] = a
	end

	local t0 = now()
	local cmd = Command(bin):arg(argv):env("TZ", "UTC")
	if Command.PIPED then
		cmd = cmd:stdout(Command.PIPED):stderr(Command.PIPED)
	end
	local out, err = cmd:output()
	dbg("gfal: %s %s (%.2fs)", bin, table.concat(argv, " "), now() - t0)
	if not out then
		return nil, Err("gfal: cannot run %s (%s). Is gfal2-util installed and on PATH?", bin, tostring(err))
	end
	if not out.status.success then
		return nil, Err("%s", friendly_error(bin, out.stderr, out.status.code))
	end
	return out.stdout
end

-- ===========================================================================
-- Configuration (vfs.toml) — needed outside `provide`, where no opts are given
-- ===========================================================================

--- Parse the small TOML subset used by vfs.toml: `[a.b]` / `[a."*"]`
--- headers, `key = "string" | 'string' | number | true | false`, comments.
--- @param text string
--- @return table sections  sections[scheme][domain] = { key = value }
local function parse_vfs_toml(text)
	local sections, cur = {}, nil
	for raw in (text or ""):gmatch("[^\r\n]+") do
		local line = raw:gsub("^%s+", "")
		if line:sub(1, 1) == "[" then
			local head = line:match("^%[([^%]]+)%]")
			cur = nil
			if head then
				-- split on dots outside quotes
				local keys, buf, quoted = {}, "", false
				for c in head:gmatch(".") do
					if c == '"' then
						quoted = not quoted
					elseif c == "." and not quoted then
						keys[#keys + 1] = buf
						buf = ""
					else
						buf = buf .. c
					end
				end
				keys[#keys + 1] = buf
				for i, k in ipairs(keys) do
					keys[i] = k:gsub("^%s+", ""):gsub("%s+$", "")
				end
				if #keys == 2 then
					sections[keys[1]] = sections[keys[1]] or {}
					sections[keys[1]][keys[2]] = sections[keys[1]][keys[2]] or {}
					cur = sections[keys[1]][keys[2]]
				end
			end
		elseif cur and line ~= "" and line:sub(1, 1) ~= "#" then
			local key, val = line:match("^([%w_%-]+)%s*=%s*(.-)%s*$")
			if key then
				local str = val:match('^"([^"]*)"') or val:match("^'([^']*)'")
				if str then
					cur[key] = str
				else
					val = val:gsub("%s*#.*$", "")
					if val == "true" or val == "false" then
						cur[key] = val == "true"
					else
						cur[key] = tonumber(val) or val
					end
				end
			end
		end
	end
	return sections
end

--- Directory holding Yazi's configuration.
local function config_home()
	local d = os.getenv("YAZI_CONFIG_HOME")
	if d and d ~= "" then
		return d
	end
	local x = os.getenv("XDG_CONFIG_HOME")
	if x and x ~= "" then
		return x .. "/yazi"
	end
	return (os.getenv("HOME") or "") .. "/.config/yazi"
end

--- Read a whole file, or nil.
local function read_file(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local s = f:read("*a")
	f:close()
	return s
end

local vfs_sections -- parsed once per Lua state
--- All gfal services from vfs.toml (sections with `run = "gfal"`).
--- @return table sections[scheme][domain]
local function gfal_services()
	if not vfs_sections then
		local all = parse_vfs_toml(read_file(config_home() .. "/vfs.toml") or "")
		vfs_sections = {}
		for scheme, domains in pairs(all) do
			for domain, sec in pairs(domains) do
				if sec.run == "gfal" then
					vfs_sections[scheme] = vfs_sections[scheme] or {}
					vfs_sections[scheme][domain] = sec
				end
			end
		end
	end
	return vfs_sections
end

-- ===========================================================================
-- URL mapping:  Yazi URL  <->  gfal URL
-- ===========================================================================

--- Split a Yazi URL (or string) into scheme, domain and absolute path.
--- Yazi's internal `:N:M` markers after the domain are removed, repeated
--- slashes collapsed, "." and ".." resolved.
---   "dcache://kit-cms:3:1//store/user" -> "dcache", "kit-cms", "/store/user"
--- @param url any Url or string
--- @return string|nil scheme
--- @return string domain
--- @return string path  always starts with "/" ("/" for the root)
local function split_url(url)
	local s = tostring(url)
	local scheme, domain, rest = s:match("^([%w%-]+)://([^/]*)(.*)$")
	if not scheme then
		return nil, "", ""
	end
	domain = domain:gsub(":%d+:%d+$", "")
	local parts = {}
	for seg in rest:gmatch("[^/]+") do
		if seg == ".." then
			parts[#parts] = nil
		elseif seg ~= "." then
			parts[#parts + 1] = seg
		end
	end
	return scheme, domain, "/" .. table.concat(parts, "/")
end

--- The service options for a Yazi URL, or nil when it is not a gfal URL.
--- @param url any
--- @param opts table|nil the options Yazi handed to `provide`, if any
--- @return table|nil cfg
local function service_config(url, opts)
	if opts then
		return with_defaults(opts)
	end
	local scheme, domain = split_url(url)
	if not scheme then
		return nil
	end
	local by_domain = gfal_services()[scheme]
	local sec = by_domain and (by_domain[domain] or by_domain["*"])
	return sec and with_defaults(sec) or nil
end

--- Map a Yazi URL to the gfal URL it refers to.
---   * a service with `base`:  base .. path
---   * dcache:// (or `protocol` set): protocol://<domain>:<port><path>
---   * otherwise (e.g. [davs."*"]): scheme://<domain with %3A decoded><path>
--- Path segments are percent-encoded for gfal.
--- @param url any
--- @param cfg table service options (with_defaults applied)
--- @return string|nil
local function gfal_url(url, cfg)
	local scheme, domain, path = split_url(url)
	if not scheme then
		return nil
	end
	cfg = cfg or with_defaults(nil)
	local enc = pct_encode(path)

	if cfg.base and cfg.base ~= "" then
		local base = cfg.base:gsub("/+$", "")
		return path == "/" and base or base .. enc
	end

	local host = pct_decode(domain)
	local protocol = scheme
	if scheme == "dcache" or (cfg.protocol and not (scheme == "davs" or scheme == "https"
		or scheme == "root" or scheme == "srm" or scheme == "gsiftp" or scheme == "http")) then
		protocol = cfg.protocol or "davs"
		if not host:find(":") and cfg.port then
			host = host .. ":" .. tostring(math.floor(cfg.port))
		end
	end
	return protocol .. "://" .. host .. (path == "/" and "" or enc)
end

--- Storage path part of a gfal URL ("davs://h:2880/pnfs/x" -> "/pnfs/x").
local function gfal_path(gurl)
	return pct_decode(gurl:match("^%a[%w+.-]*://[^/]+(.*)$") or gurl)
end

--- Human-friendly Yazi URL without internal markers.
---   ("dcache://h:3:1//pnfs/x" -> "dcache://h/pnfs/x")
local function plain_yazi_url(url)
	local scheme, domain, path = split_url(url)
	if not scheme then
		return tostring(url)
	end
	return string.format("%s://%s%s", scheme, domain, path == "/" and "/" or path)
end

--- The URL string Yazi needs for a reliable `cd`: path components are
--- counted into the `:N:N` markers so that parent directories stay on the
--- remote side ("dcache://h/a/b" -> "dcache://h:2:2//a/b").
--- @return string
local function rooted_url_string(scheme, domain, path)
	local n = 0
	for _ in path:gmatch("[^/]+") do
		n = n + 1
	end
	if n == 0 then
		return string.format("%s://%s//", scheme, domain)
	end
	return string.format("%s://%s:%d:%d/%s", scheme, domain, n, n, path)
end

--- Turn whatever the user typed or pasted into a Yazi URL string for `cd`.
--- Accepts dcache:// URLs (single or double slash), gfal URLs such as
--- davs://host:2880/pnfs/..., and bare paths (interpreted on `cwd`'s
--- service, or the default host of the [dcache."*"] section).
--- `{user}` is replaced by your storage user name (see `storage_user`).
--- @param target string
--- @param cwd string|nil current directory URL string
--- @return string|nil yazi_url  (with markers)
--- @return string|nil err
--- Your user name on the storage, for the `{user}` placeholder: the `user`
--- key of the [dcache."*"] section in vfs.toml, else the local $USER.
--- @return string|nil
local function storage_user()
	local services = gfal_services()
	local sec = services.dcache and services.dcache["*"]
	local u = sec and sec.user
	if u and u ~= "" then
		return tostring(u)
	end
	return os.getenv("USER") or os.getenv("LOGNAME")
end

--- Replace `{user}` in a cd target by `storage_user()`, so one key binding
--- such as `g U` works for everybody.
--- @param target string
--- @return string|nil expanded
--- @return string|nil err
local function expand_placeholders(target)
	if not target:find("{user}", 1, true) then
		return target
	end
	local user = storage_user()
	if not user then
		return nil, "{user}: set `user` in the [dcache.\"*\"] section of vfs.toml"
	end
	return (target:gsub("{user}", (user:gsub("%%", "%%%%"))))
end

local function resolve_target(target, cwd)
	target = (target or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if target == "" then
		return nil, "empty target"
	end
	local err
	target, err = expand_placeholders(target)
	if not target then
		return nil, err
	end
	local services = gfal_services()

	-- 1. A URL of a configured service: just normalize it.
	local scheme, domain, path = split_url(target)
	if scheme and not domain:find(":") and services[scheme]
		and (services[scheme][domain] or services[scheme]["*"]) then
		return rooted_url_string(scheme, domain, path)
	end

	-- 2. A gfal URL (davs://host:port/path, root://..., ...): map it back.
	if scheme then
		local host = target:match("^%a[%w+.-]*://([^/:]+)") or ""
		local gpath = gfal_path(target):gsub("/+$", "")
		-- an alias whose base prefixes the URL wins only if no dcache catch-all
		if services.dcache and services.dcache["*"] then
			local _, _, p = split_url("x://h" .. gpath)
			return rooted_url_string("dcache", host, p)
		end
		for sch, domains in pairs(services) do
			for dom, sec in pairs(domains) do
				local base = sec.base and sec.base:gsub("/+$", "")
				if base and target:sub(1, #base) == base then
					local _, _, p = split_url("x://h" .. target:sub(#base + 1))
					return rooted_url_string(sch, dom, p)
				end
			end
		end
		if services[scheme] and services[scheme]["*"] then
			local hostport = target:match("^%a[%w+.-]*://([^/]+)") or host
			local _, _, p = split_url("x://h" .. gpath)
			return rooted_url_string(scheme, (hostport:gsub(":", "%%3A")), p)
		end
		return nil, "no gfal service in vfs.toml handles " .. target
	end

	-- 3. A bare path: same service as the current directory, else default host.
	if target:sub(1, 1) == "/" then
		local cs, cd = split_url(cwd or "")
		if cs and services[cs] and (services[cs][cd] or services[cs]["*"]) then
			return rooted_url_string(cs, cd, select(3, split_url("x://h" .. target)))
		end
		local def = services.dcache and services.dcache["*"] and services.dcache["*"].default_host
		if def then
			return rooted_url_string("dcache", def, select(3, split_url("x://h" .. target)))
		end
		return nil, "set `default_host` in the [dcache.\"*\"] section of vfs.toml to use bare paths"
	end
	return nil, "not a dCache path or URL: " .. target
end

-- ===========================================================================
-- On-disk cache shared by all (fresh) Lua states
-- ===========================================================================

local cache_root_override -- set by the tests

--- Cache directory, created on first use.
--- @return string
local function cache_dir()
	if cache_root_override then
		return cache_root_override
	end
	local base = os.getenv("XDG_CACHE_HOME")
	if not base or base == "" then
		base = (os.getenv("HOME") or "/tmp") .. "/.cache"
	end
	return base .. "/gfal-yazi"
end

local cache_dir_ready = false
local function ensure_cache_dir()
	if cache_dir_ready then
		return
	end
	local dir = cache_dir()
	local probe = io.open(dir .. "/.keep", "r")
	if probe then
		probe:close()
	else
		Command("mkdir"):arg({ "-p", dir }):output()
		local f = io.open(dir .. "/.keep", "w")
		if f then
			f:close()
		end
	end
	cache_dir_ready = true
end

--- Stable file name for a cache key.
local function key_hash(key)
	if ya and ya.hash then
		local ok, h = pcall(ya.hash, key)
		if ok and h then
			return h
		end
	end
	-- fallback (tests): readable but filesystem-safe
	return (key:gsub("[^%w]", function(c) return string.format("_%02x", string.byte(c)) end)):sub(1, 200)
end

--- Path of a cache file. `kind` is a short suffix: ls, st, err, lock, data.
local function cache_path(kind, key)
	return cache_dir() .. "/" .. key_hash(key) .. "." .. kind
end

--- Read a cache entry.
--- @return string|nil body
--- @return number age seconds since it was written
local function cache_read(kind, key)
	local f = io.open(cache_path(kind, key), "rb")
	if not f then
		return nil, math.huge
	end
	local head = f:read("*l") or ""
	local body = f:read("*a") or ""
	f:close()
	local stamp = tonumber(head:match("^gfal%-yazi (%S+)"))
	if not stamp then
		return nil, math.huge
	end
	return body, now() - stamp
end

--- Write a cache entry atomically (write + rename).
local function cache_write(kind, key, body)
	ensure_cache_dir()
	local path = cache_path(kind, key)
	local tmp = path .. ".tmp" .. tostring(math.random(1, 1000000000))
	local f = io.open(tmp, "wb")
	if not f then
		return
	end
	f:write(string.format("gfal-yazi %.3f\n", now()), body)
	f:close()
	if not os.rename(tmp, path) then
		os.remove(tmp)
	end
end

--- Forget a cache entry.
local function cache_drop(kind, key)
	os.remove(cache_path(kind, key))
end

--- Occasionally delete cache files older than a day.
local function cache_gc()
	if math.random(1, 200) ~= 1 then
		return
	end
	Command("find"):arg({ cache_dir(), "-type", "f", "-mmin", "+1440", "-delete" }):output()
end

--- Run `produce()` at most once at a time per key, across all Lua states.
--- While another state holds the lock, wait (up to `wait` seconds) for it
--- to publish a fresh result of kind `kind`, then return that instead.
--- @param kind string cache kind the producer writes
--- @param key string
--- @param ttl number seconds a result counts as fresh
--- @param wait number max seconds to wait for a concurrent producer
--- @param produce fun(): any, any
local function deduped(kind, key, ttl, wait, produce)
	local lock = cache_path("lock", key)
	local f = io.open(lock, "r")
	if f then
		local started = tonumber(f:read("*l") or "") or 0
		f:close()
		if now() - started < wait + 5 then
			local deadline = now() + wait
			while now() < deadline do
				sleep(0.1)
				local body, age = cache_read(kind, key)
				if body and age <= ttl and age <= now() - started + 0.5 then
					return "cached", body
				end
				local e, eage = cache_read("err", key)
				if e and eage <= now() - started + 0.5 then
					return nil, Err("%s", e)
				end
				local still = io.open(lock, "r")
				if not still then
					break
				end
				still:close()
			end
		end
	end
	ensure_cache_dir()
	local lf = io.open(lock, "w")
	if lf then
		lf:write(string.format("%.3f\n", now()))
		lf:close()
	end
	local ok, a, b = pcall(produce)
	os.remove(lock)
	if not ok then
		return nil, Err("gfal: internal error: %s", tostring(a))
	end
	return a, b
end

-- ===========================================================================
-- Records: the compact form in which entries are cached
--   name \t mode \t len \t mtime \t uid \t gid \t nlink \t atime \t ctime
-- ===========================================================================

local function record_of(e)
	return table.concat({
		e.name or "", e.mode or 0, e.len or 0, e.mtime or 0, e.uid or 0, e.gid or 0,
		e.nlink or 0, e.atime or 0, e.ctime or 0,
	}, "\t")
end

local function entry_of(rec)
	local name, mode, len, mtime, uid, gid, nlink, atime, ctime =
		rec:match("^([^\t]*)\t(%d+)\t(%d+)\t(%-?%d+)\t(%d+)\t(%d+)\t(%d+)\t(%-?%d+)\t(%-?%d+)$")
	if not name then
		return nil
	end
	return {
		name = name, mode = tonumber(mode), len = tonumber(len), mtime = tonumber(mtime),
		uid = tonumber(uid), gid = tonumber(gid), nlink = tonumber(nlink),
		atime = tonumber(atime), ctime = tonumber(ctime),
	}
end

--- Build the Cha constructor fields for an entry.
local function cha_fields(e)
	local fields = {
		mode = e.mode, len = e.len, uid = e.uid, gid = e.gid,
		mtime = e.mtime, nlink = e.nlink,
	}
	if e.atime and e.atime > 0 then
		fields.atime = e.atime
	end
	if e.ctime and e.ctime > 0 then
		fields.ctime = e.ctime
	end
	if e.name and e.name:sub(1, 1) == "." then
		fields.kind = HIDDEN_BIT
	end
	return fields
end

-- ===========================================================================
-- Listing and stat, through the cache
-- ===========================================================================

--- Records of a directory listing, fetched with `gfal-ls -l` unless a result
--- younger than `cfg.cache_ttl` is cached.
--- @param gdir string gfal URL of the directory
--- @param cfg table
--- @param force boolean|nil ignore the cache
--- @return string|nil body records, one per line
--- @return any err
local function listing(gdir, cfg, force)
	if not force then
		local body, age = cache_read("ls", gdir)
		if body and age <= cfg.cache_ttl then
			return body
		end
		local e, eage = cache_read("err", gdir)
		if e and eage <= cfg.error_ttl then
			return nil, Err("%s", e)
		end
	end

	local res, err = deduped("ls", gdir, cfg.cache_ttl, cfg.timeout, function()
		local out, rerr = run("gfal-ls", { "-l", "-a", "--color=never", "--time-style=full-iso", gdir }, cfg.timeout)
		if not out then
			return nil, rerr
		end
		local recs = {}
		for line in out:gmatch("[^\r\n]+") do
			local e = parse_ls_line(line)
			if e and e.name ~= "" and e.name ~= "." and e.name ~= ".." and not e.name:find("[\t\n]") then
				recs[#recs + 1] = record_of(e)
			end
		end
		local body = #recs > 0 and (table.concat(recs, "\n") .. "\n") or ""
		cache_write("ls", gdir, body)
		cache_drop("err", gdir)
		cache_gc()
		return body
	end)
	if res == "cached" then
		return err
	elseif res == nil then
		cache_write("err", gdir, errmsg(err))
	end
	return res, err
end

--- Find one name in a listing body.
--- @return table|nil entry
local function find_in_listing(body, name)
	local s = "\n" .. body
	local i = s:find("\n" .. name .. "\t", 1, true)
	if not i then
		return nil
	end
	local j = s:find("\n", i + 1, true) or (#s + 1)
	return entry_of(s:sub(i + 1, j - 1))
end

--- Metadata of one gfal URL as an entry table.
---   1. a fresh cached listing of the parent answers it for free;
---   2. else a fresh cached gfal-stat result;
---   3. else, if the parent was listed before, refresh that listing once
---      (one gfal-ls serves every sibling);
---   4. else `gfal-stat`.
--- @param url any Yazi URL
--- @param cfg table
--- @param force boolean|nil skip the freshness checks of steps 1–2
--- @return table|nil entry
--- @return any err
local function entry_for(url, cfg, force)
	local gu = gfal_url(url, cfg)
	if not gu then
		return nil, Err("gfal: cannot map %s to a gfal URL", tostring(url))
	end
	local _, _, path = split_url(url)
	local name = path:match("([^/]+)$")
	local gparent = name and gu:sub(1, #gu - #pct_encode(name) - 1)

	if not force then
		if gparent then
			local body, age = cache_read("ls", gparent)
			if body and age <= cfg.cache_ttl then
				local e = find_in_listing(body, name)
				if e then
					return e
				end
			end
		end
		local st, age = cache_read("st", gu)
		if st and age <= cfg.cache_ttl then
			local e = entry_of(st)
			if e then
				return e
			end
		end
		local e, eage = cache_read("err", gu)
		if e and eage <= cfg.error_ttl then
			return nil, Err("%s", e)
		end
	end

	-- Step 3: the parent was listed before -> refresh that one listing.
	if gparent and cache_read("ls", gparent) then
		local body = listing(gparent, cfg, false)
		local e = body and find_in_listing(body, name)
		if e then
			return e
		end
	end

	-- Step 4: plain gfal-stat (deduplicated per URL).
	local res, err = deduped("st", gu, cfg.cache_ttl, cfg.timeout, function()
		local out, rerr = run("gfal-stat", { gu }, cfg.timeout)
		if not out then
			return nil, rerr
		end
		local e, perr = parse_stat(out)
		if not e then
			return nil, perr
		end
		e.name = name or ""
		cache_write("st", gu, record_of(e))
		return e
	end)
	if res == "cached" then
		return entry_of(err)
	elseif not res then
		cache_write("err", gu, errmsg(err))
	end
	return res, err
end

--- Forget everything cached about a directory (listing + own stat).
local function invalidate_dir(gdir)
	for _, k in ipairs { "ls", "st", "err" } do
		cache_drop(k, gdir)
	end
end

-- ===========================================================================
-- VFS service: provide(job)
-- ===========================================================================

--- Turn a relative or marker-less URL into the form Yazi needs
--- ("dcache://h/a/b" -> "dcache://h:2:2//a/b"). Marked URLs are returned as is.
local function absolute_url(url)
	local s = tostring(url)
	if s:match("^[%w%-]+://[^/]*:%d+:%d+/") then
		return url
	end
	local scheme, domain, path = split_url(s)
	if not scheme then
		return url
	end
	return Url(rooted_url_string(scheme, domain, path))
end

--- Entry point for every VFS operation Yazi asks for.
--- @param job table { op, url | file, opts, ... }
function M:provide(job)
	local op = job.op
	local cfg = with_defaults(job.opts)

	if op == "Capabilities" then
		return { symlink = false, hard_link = false, trash = false, copy_progressive = false }

	elseif op == "Absolute" or op == "Canonicalize" then
		return absolute_url(job.url)

	elseif op == "Casefold" then
		return job.url

	elseif op == "Metadata" or op == "SymlinkMetadata" then
		local e, err = entry_for(job.url, cfg)
		if not e then
			return nil, err
		end
		return Cha(cha_fields(e))

	elseif op == "File" then
		local e, err = entry_for(job.url, cfg)
		if not e then
			return nil, err
		end
		return File { url = job.url, cha = Cha(cha_fields(e)) }

	elseif op == "Revalidate" then
		local file = job.file
		local e, err = entry_for(file.url, cfg)
		if not e then
			return nil, err
		end
		local old = file.cha
		if old and old.mtime == e.mtime and old.len == e.len and old.mode == e.mode then
			return -- unchanged: nil tells Yazi to keep its copy
		end
		return File { url = file.url, cha = Cha(cha_fields(e)) }

	elseif op == "ReadDir" then
		local gu = gfal_url(job.url, cfg)
		if not gu then
			return nil, Err("gfal: cannot map %s to a gfal URL", tostring(job.url))
		end
		local body, err = listing(gu, cfg)
		if not body then
			return nil, err
		end
		local entries = {}
		for rec in body:gmatch("[^\n]+") do
			local e = entry_of(rec)
			if e then
				local cha = Cha(cha_fields(e))
				entries[#entries + 1] = { cha = cha, file = File { url = job.url:join(e.name), cha = cha } }
			end
		end
		return entries
	end

	return false, Err("gfal.yazi is read-only (%s is not supported). Use `p` (gfal paste) to copy files.", tostring(op))
end

-- ===========================================================================
-- Fetcher: MIME types from extensions only (never downloads anything)
-- ===========================================================================

--- MIME type for a file name.
local function mime_of(name, is_dir)
	if is_dir then
		return "inode/directory"
	end
	local ext = (name or ""):match("%.([^.]+)$")
	if ext then
		return EXT_MIME[ext] or EXT_MIME[ext:lower()] or "application/octet-stream"
	end
	return "text/plain" -- extension-less files on dCache are mostly logs/notes
end

--- Fetcher protocol of Yazi 26.9: return a coroutine that yields
--- `(file, { mime })` per file; the resume value says whether to commit it.
function M:fetch(job)
	return ya.co(function()
		local updates = {}
		for _, f in ipairs(job.files) do
			local mime = mime_of(f.name or f.url.name, f.cha and f.cha.is_dir)
			if coroutine.yield(f, { mime }) then
				updates[f.url] = mime
			end
		end
		if next(updates) then
			ya.emit("update_mimes", { updates = updates })
		end
	end)
end

-- ===========================================================================
-- Previewer: small text files via gfal-cat
-- ===========================================================================

local get_hovered = ya and ya.sync and ya.sync(function()
	local h = cx.active.current.hovered
	return h and tostring(h.url) or nil
end)

--- A message box in the preview pane.
local function preview_message(job, lines)
	local ui_lines = {}
	for i, l in ipairs(lines) do
		ui_lines[i] = type(l) == "string" and ui.Line(l) or l
	end
	ya.preview_widget(job, ui.Text(ui_lines):area(job.area):wrap(ui.Wrap.YES))
end

--- Info lines shown instead of the content.
local function info_lines(job, gurl, reason)
	local cha = job.file.cha
	return {
		ui.Line { ui.Span(job.file.name or ""):bold() },
		"",
		"Size:     " .. human_size(cha.len),
		"Modified: " .. (cha.mtime and os.date("!%Y-%m-%d %H:%M UTC", math.floor(cha.mtime)) or "-"),
		"gfal URL: " .. (gurl or "-"),
		"",
		ui.Line(reason):style(ui.Style():fg("yellow")),
	}
end

function M:peek(job)
	local url = job.file.url
	local cfg = service_config(url)
	if not cfg then
		return preview_message(job, { "gfal: no service in vfs.toml for this URL" })
	end
	local gu = gfal_url(url, cfg)
	local cha = job.file.cha
	local mime = job.mime or mime_of(job.file.name)

	if cha.len > cfg.max_preview then
		return preview_message(job, info_lines(job, gu,
			string.format("Not previewed: larger than max_preview (%s). Copy it with `p` to read it.", human_size(cfg.max_preview))))
	end
	if mime:match(NO_PREVIEW_MIME) and not TEXT_APPLICATION[mime] or mime:match("^image/") then
		return preview_message(job, info_lines(job, gu, "Binary file: not downloaded for preview."))
	end

	-- Debounce: skip files the cursor just flew over.
	sleep(0.2)
	if get_hovered and get_hovered() ~= tostring(url) then
		return
	end

	local key = string.format("%s|%d|%d", gu, math.floor(cha.mtime or 0), cha.len)
	local data = cache_read("data", key)
	if not data then
		local out, err = run("gfal-cat", { gu }, cfg.timeout)
		if not out then
			return preview_message(job, info_lines(job, gu, errmsg(err)))
		end
		data = out
		cache_write("data", key, data)
	end

	if data:find("\0", 1, true) then
		return preview_message(job, info_lines(job, gu, "Binary content: not shown."))
	elseif data == "" then
		return preview_message(job, { "Empty file" })
	end

	local lines, i, limit = {}, 0, job.area.h
	for line in (data:gsub("\r", "")):gmatch("([^\n]*)\n?") do
		i = i + 1
		if i > job.skip and #lines < limit then
			lines[#lines + 1] = line:gsub("\t", "    ")
		end
	end
	if job.skip > 0 and #lines < limit and i > limit then
		ya.emit("peek", { math.max(0, i - limit), only_if = url, upper_bound = true })
	else
		ya.preview_widget(job, ui.Text(table.concat(lines, "\n")):area(job.area))
	end
end

function M:seek(job)
	local h = cx.active.current.hovered
	if h and h.url == job.file.url then
		local step = job.units
		ya.emit("peek", { math.max(0, cx.active.preview.skip + step), only_if = job.file.url })
	end
end

-- ===========================================================================
-- Entry actions
-- ===========================================================================

--- URL string of a Url or of a File (cx.yanked yields Files, selections Urls).
local function url_string(x)
	local ok, u = pcall(function() return x.url end)
	return tostring(ok and u or x)
end

--- URLs to act on: the selection, or else the hovered file.
local selected_or_hovered = ya and ya.sync and ya.sync(function()
	local urls = {}
	for _, u in pairs(cx.active.selected) do
		urls[#urls + 1] = url_string(u)
	end
	if #urls == 0 and cx.active.current.hovered then
		urls[1] = tostring(cx.active.current.hovered.url)
	end
	return urls
end)

--- Current directory and yanked files.
local paste_context = ya and ya.sync and ya.sync(function()
	local yanked = {}
	for _, u in pairs(cx.yanked) do
		yanked[#yanked + 1] = url_string(u)
	end
	return { cwd = tostring(cx.active.current.cwd), yanked = yanked, cut = cx.yanked.is_cut }
end)

local current_dir = ya and ya.sync and ya.sync(function()
	return tostring(cx.active.current.cwd)
end)

--- `copy-path <gfal|pnfs|yazi>`: put the path(s) of the selection on the clipboard.
local function action_copy_path(format)
	format = format or "gfal"
	local urls = selected_or_hovered()
	if #urls == 0 then
		return notify("warn", "Nothing selected or hovered")
	end
	local out, skipped = {}, 0
	for _, u in ipairs(urls) do
		local cfg = service_config(u)
		if cfg then
			local gu = gfal_url(u, cfg)
			if format == "pnfs" or format == "path" then
				out[#out + 1] = gfal_path(gu)
			elseif format == "yazi" then
				out[#out + 1] = plain_yazi_url(u)
			else
				out[#out + 1] = gu
			end
		else
			out[#out + 1] = u -- local file: its own path
			skipped = skipped + 1
		end
	end
	ya.clipboard(table.concat(out, "\n"))
	local what = ({ gfal = "gfal URL", pnfs = "storage path", path = "storage path", yazi = "Yazi URL" })[format] or format
	local msg = #out == 1 and string.format("Copied %s:\n%s", what, out[1])
		or string.format("Copied %d %ss", #out, what)
	if skipped > 0 then
		msg = msg .. string.format("\n(%d local file(s) copied as plain paths)", skipped)
	end
	notify("info", msg)
end

--- Is `target` meant as a *local* path? `~` and `~/...` always are; another
--- absolute path is local if it exists on this machine and is not under
--- /pnfs (dCache's namespace, which never exists locally). `exists` is
--- injectable for the tests.
--- @param target string trimmed, placeholders already expanded
--- @param exists fun(path:string):boolean|nil
--- @return string|nil local_path
local function local_target(target, exists)
	if target == "~" or target:sub(1, 2) == "~/" then
		return (os.getenv("HOME") or "") .. target:sub(2)
	end
	if target:sub(1, 1) ~= "/" or target:match("^/pnfs/") or target == "/pnfs" then
		return nil
	end
	exists = exists or function(p)
		return fs.cha(Url(p)) ~= nil
	end
	if exists(target) then
		return target
	end
	return nil
end

--- `cd [target]`: jump to a dCache path or URL, or to a local folder (so the
--- same key gets you back from dCache); asks when no target is given.
local function action_cd(target)
	if not target or target == "" then
		local value, event = ya.input {
			title = "dCache path/URL or local folder (/pnfs/..., davs://..., ~/..., {user} = you):",
			pos = { "top-center", y = 3, w = 80 },
		}
		if event ~= 1 then
			return
		end
		target = value
	end
	target = (target or ""):gsub("^%s+", ""):gsub("%s+$", "")
	local expanded = expand_placeholders(target)
	local lpath = expanded and local_target(expanded)
	if lpath then
		return ya.emit("cd", { Url(lpath) })
	end
	local yurl, err = resolve_target(target, current_dir())
	if not yurl then
		return notify("error", "cd: " .. tostring(err))
	end
	ya.emit("cd", { Url(yurl) })
end

--- `refresh`: forget cached data of the current directory and reload it.
local function action_refresh()
	local cwd = current_dir()
	local cfg = service_config(cwd)
	if not cfg then
		return ya.emit("refresh", {})
	end
	local gu = gfal_url(cwd, cfg)
	invalidate_dir(gu)
	ya.emit("refresh", {})
	notify("info", "Reloaded " .. plain_yazi_url(cwd), 2)
end

--- Is this Yazi URL string handled by gfal.yazi?
local function is_gfal(u)
	return service_config(u) ~= nil
end

--- The gfal-copy endpoint for a Yazi URL string (gfal URL or file:// URL).
local function copy_endpoint(u)
	local cfg = service_config(u)
	if cfg then
		return gfal_url(u, cfg), cfg
	end
	return "file://" .. pct_encode(u), nil
end

--- `paste [--force]`: copy yanked files to the current directory with
--- gfal-copy when dCache is involved; otherwise defer to Yazi's paste.
local function action_paste(force)
	local ctx = paste_context()
	dbg("gfal: paste cwd=%s cut=%s yanked=%s", tostring(ctx.cwd), tostring(ctx.cut), table.concat(ctx.yanked, " | "))
	local involved = is_gfal(ctx.cwd)
	for _, u in ipairs(ctx.yanked) do
		involved = involved or is_gfal(u)
	end
	if not involved then
		return ya.emit("paste", { force = force or nil })
	end
	if #ctx.yanked == 0 then
		return notify("warn", "Nothing yanked: select files and press `y` first")
	end
	if ctx.cut then
		return notify("warn", "Moving to/from dCache is not supported yet. Yank with `y` (copy) instead of `x`.")
	end
	if force then
		return notify("warn", "gfal.yazi never overwrites files on or from dCache. Delete the destination first.")
	end

	local dst_dir, dst_cfg = copy_endpoint(ctx.cwd)
	local cfg = dst_cfg or service_config(ctx.yanked[1]) or with_defaults(nil)
	notify("info", string.format("Copying %d item(s) to %s …", #ctx.yanked, plain_yazi_url(ctx.cwd)), 3)

	local ok, failed = 0, {}
	for _, u in ipairs(ctx.yanked) do
		local src = copy_endpoint(u)
		local name = select(3, split_url(u)):match("([^/]+)$") or u:match("([^/]+)/?$")
		local cha = fs.cha(Url(u))
		local args = {}
		if cha and cha.is_dir then
			args[#args + 1] = "-r"
		end
		args[#args + 1] = src
		args[#args + 1] = dst_dir:gsub("/+$", "") .. "/" .. pct_encode(name)
		local local_dst = not dst_cfg and (ctx.cwd:gsub("/+$", "") .. "/" .. name)
		local existed = local_dst and fs.cha(Url(local_dst)) ~= nil
		local _, err = run("gfal-copy", args, cfg.copy_timeout)
		if err then
			-- a failed download leaves an empty/partial file that would block a retry
			if local_dst and not existed and not (cha and cha.is_dir) then
				os.remove(local_dst)
			end
			failed[#failed + 1] = string.format("%s: %s", name, errmsg(err))
		else
			ok = ok + 1
		end
	end

	if dst_cfg then
		invalidate_dir(dst_dir)
	end
	ya.emit("refresh", {})
	if #failed == 0 then
		notify("info", string.format("Copied %d item(s)", ok))
	else
		notify("error", string.format("Copied %d of %d item(s). Failed:\n%s", ok, ok + #failed, table.concat(failed, "\n")), 15)
	end
end

-- ---------------------------------------------------------------------------
-- Proxy lifetime
-- ---------------------------------------------------------------------------

--- Expiry (epoch) of the proxy, or nil plus a reason. voms-proxy-info finds
--- the proxy itself ($X509_USER_PROXY or /tmp/x509up_u<uid>).
--- @return integer|nil expiry
--- @return string|nil reason
local function proxy_expiry()
	local out = Command("voms-proxy-info"):arg({ "--timeleft" })
		:stdout(Command.PIPED):stderr(Command.PIPED):output()
	if not out then
		return nil, "voms-proxy-info not found"
	end
	local left = out.status.success and tonumber(out.stdout:match("%d+"))
	if not left or left <= 0 then
		return nil, "no valid proxy"
	end
	return os.time() + left
end

local set_proxy_state = ya and ya.sync and ya.sync(function(state, info)
	state.proxy = state.proxy or {}
	state.proxy.expiry = info.expiry
	state.proxy.present = info.present
	state.proxy.checked = info.checked
	if ui and ui.render then
		ui.render()
	end
end)

local function action_proxy_refresh()
	local exp, reason = proxy_expiry()
	set_proxy_state { expiry = exp, present = reason ~= "voms-proxy-info not found", checked = os.time() }
end

-- ---------------------------------------------------------------------------
-- Doctor
-- ---------------------------------------------------------------------------

local function action_doctor()
	local lines, level = {}, "info"
	local function add(ok, msg)
		lines[#lines + 1] = (ok and "✔ " or "✘ ") .. msg
		if not ok then
			level = "warn"
		end
	end

	local v = Command("gfal-ls"):arg({ "--version" }):stdout(Command.PIPED):stderr(Command.PIPED):output()
	add(v ~= nil and v.status.success, v and "gfal2-util found" or "gfal-ls not found: install gfal2-util")

	local exp, reason = proxy_expiry()
	if exp then
		local left = exp - os.time()
		add(left > 3600, string.format("proxy: %s left", human_duration(left)))
	else
		add(false, string.format("proxy: %s (run `voms-proxy-init --voms cms`)", reason))
	end

	local services = gfal_services()
	local names = {}
	for scheme, domains in pairs(services) do
		for domain in pairs(domains) do
			names[#names + 1] = scheme .. "." .. domain
		end
	end
	table.sort(names)
	add(#names > 0, #names > 0 and ("vfs.toml services: " .. table.concat(names, ", "))
		or ("no `run = \"gfal\"` service in " .. config_home() .. "/vfs.toml"))

	-- comments stripped, so explanations mentioning `manager` do not count
	local keymap = (read_file(config_home() .. "/keymap.toml") or ""):gsub("#[^\n]*", "")
	if keymap:find("manager%.prepend_keymap") or keymap:find("%[manager%]") then
		add(false, "keymap.toml uses `manager`: rename it to `mgr` ([[mgr.prepend_keymap]])")
	elseif keymap:find("plugin gfal", 1, true) then
		add(true, "keymap.toml has gfal bindings")
	else
		add(false, "keymap.toml has no gfal bindings (see examples/keymap.toml)")
	end

	local yazi_toml = (read_file(config_home() .. "/yazi.toml") or ""):gsub("#[^\n]*", "")
	add(yazi_toml:find('run = "gfal"', 1, true) ~= nil,
		yazi_toml:find('run = "gfal"', 1, true) and "yazi.toml routes dcache previews to gfal"
		or "yazi.toml: add the gfal fetcher/previewer (see examples/yazi.toml)")

	add(true, "cache: " .. cache_dir())
	notify(level, table.concat(lines, "\n"), 20)
end

--- Dispatch `plugin gfal -- <action> [args]`.
function M:entry(job)
	local args = job.args or {}
	local action = args[1]
	if action == "cd" then
		action_cd(args[2])
	elseif action == "copy-path" then
		action_copy_path(args[2])
	elseif action == "paste" then
		action_paste(args.force)
	elseif action == "refresh" then
		action_refresh()
	elseif action == "doctor" then
		action_doctor()
	elseif action == "proxy-refresh" then
		action_proxy_refresh()
	else
		notify("error", string.format(
			"Unknown action %q. Use one of: cd, copy-path, paste, refresh, doctor", tostring(action)))
	end
end

-- ===========================================================================
-- setup(): proxy widget in the status bar (called from init.lua)
-- ===========================================================================

--- @param opts table|nil { proxy = { show = true, interval = 600 } }
function M:setup(opts)
	opts = opts or {}
	local popts = opts.proxy or {}
	local state = self
	state.proxy = { interval = tonumber(popts.interval) or 600, checked = 0 }
	if popts.show == false or not Status then
		return
	end

	Status:children_add(function()
		local p = state.proxy
		if not p or not p.present then
			return ""
		end
		if not p.expiry then
			return ui.Line { ui.Span(" ⏳ no proxy "):fg("red") }
		end
		local left = p.expiry - os.time()
		local color = left > 3600 and "green" or (left > 600 and "yellow" or "red")
		return ui.Line { ui.Span(" ⏳ " .. human_duration(left) .. " "):fg(color) }
	end, 500, Status.RIGHT)

	-- Re-check the proxy on directory changes once `interval` has passed.
	if ps and ps.sub then
		ps.sub("cd", function()
			local p = state.proxy
			if p and os.time() - (p.checked or 0) >= p.interval then
				p.checked = os.time()
				ya.emit("plugin", { "gfal", "proxy-refresh" })
			end
		end)
	end
	ya.emit("plugin", { "gfal", "proxy-refresh" })
end

-- ===========================================================================
-- Internals exposed for tests/ (not part of the plugin API)
-- ===========================================================================

M._test = {
	DEFAULTS = DEFAULTS,
	with_defaults = with_defaults,
	pct_decode = pct_decode,
	pct_encode = pct_encode,
	human_size = human_size,
	human_duration = human_duration,
	utc_epoch = utc_epoch,
	mode_from_string = mode_from_string,
	perm_value = perm_value,
	parse_ls_line = parse_ls_line,
	parse_stat = parse_stat,
	friendly_error = friendly_error,
	parse_vfs_toml = parse_vfs_toml,
	split_url = split_url,
	gfal_url = gfal_url,
	gfal_path = gfal_path,
	plain_yazi_url = plain_yazi_url,
	rooted_url_string = rooted_url_string,
	resolve_target = resolve_target,
	local_target = local_target,
	absolute_url = absolute_url,
	mime_of = mime_of,
	record_of = record_of,
	entry_of = entry_of,
	find_in_listing = find_in_listing,
	entry_for = entry_for,
	listing = listing,
	set_cache_dir = function(d) cache_root_override, cache_dir_ready = d, false end,
	set_services = function(s) vfs_sections = s end,
}

return M
