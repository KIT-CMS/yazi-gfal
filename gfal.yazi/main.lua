--- @since 26.9.1
-- gfal.yazi — dCache / grid-storage VFS service for Yazi, backed by gfal2-utils.
--
-- This file implements a Yazi VFS service (`kind = "mount"`) that shells out to
-- the gfal2 command-line utilities (`gfal-ls`, `gfal-stat`). It speaks both
--
--   * named entries    `dcache://<name>/...`  -- gfal URL = `opts.base` + path
--   * raw scheme URLs  `davs://host%3A2880/...` (catch-all, no `opts.base`)
--
-- Milestone 1 (read-only browsing):
--   Capabilities, Absolute, Canonicalize, Casefold, Metadata, SymlinkMetadata,
--   File, Revalidate, ReadDir.
-- Milestone 2 adds Open/Read (preview) and Copy; mutations are v2.

local M = {}

-- ---------------------------------------------------------------------------
-- Constants
-- ---------------------------------------------------------------------------

-- First character of an `ls -l` mode string -> unix st_mode type bits.
-- (Decimal literals so the file also parses under LuaJIT.)
local TYPE_BITS = {
	["-"] = 32768, -- 0o100000 regular file
	["b"] = 24576, -- 0o060000 block device
	["c"] = 8192,  -- 0o020000 char device
	["d"] = 16384, -- 0o040000 directory
	["l"] = 40960, -- 0o120000 symbolic link
	["p"] = 4096,  -- 0o010000 FIFO
	["s"] = 49152, -- 0o140000 socket
}

-- Permission bits for the 9 chars after the type char: rwxrwxrwx.
local PERM_BITS = { 256, 128, 64, 32, 16, 8, 4, 2, 1 }

local SUID, SGID, STICKY = 2048, 1024, 512
local HIDDEN_BIT = 2 -- ChaKind::HIDDEN

-- ---------------------------------------------------------------------------
-- Runtime shims (globals provided by Yazi; fallbacks for unit testing)
-- ---------------------------------------------------------------------------

local Err = Err -- Yazi plugin runtime provides Err(fmt, ...); keep a fallback:
if not Err then
	Err = function(fmt, ...)
		local msg = select("#", ...) > 0 and string.format(fmt, ...) or fmt
		local ok, e = pcall(function() return Error.other(msg) end)
		return ok and e or { kind = "Other", message = msg }
	end
end

local dbg = function() end
if ya and ya.dbg then
	dbg = function(fmt, ...) pcall(ya.dbg, string.format(fmt, ...)) end
end

-- ---------------------------------------------------------------------------
-- gfal2 command runner
-- ---------------------------------------------------------------------------

--- Run a gfal2 utility, mapping failures to fs errors.
--- @param bin string
--- @param args table list of argument strings (the gfal URL included)
--- @param timeout number|nil gfal operation timeout in seconds (nil/0 = none)
--- @return string|nil stdout
--- @return any err
local function run(bin, args, timeout)
	local cmd = Command(bin):arg(args)
	if timeout and timeout > 0 then
		cmd = cmd:arg("-t"):arg(tostring(math.floor(timeout)))
	end

	local out, err = cmd:output()
	if not out then
		return nil, err
	end

	if not out.status.success then
		local msg = tostring(out.stderr or "")
		local first = ""
		for line in msg:gmatch("[^\r\n]+") do
			first = line
			break
		end
		return nil, Err(
			"gfal: %s failed (exit %s)%s",
			bin,
			tostring(out.status.code or "?"),
			first ~= "" and (": " .. first) or ""
		)
	end

	return out.stdout
end

-- ---------------------------------------------------------------------------
-- URL mapping: dcache://<name>/path <-> gfal URL
-- ---------------------------------------------------------------------------

--- Split a Yazi URL string into scheme/domain/loc (loc has no leading slash).
local function url_parts(s)
	return s:match("^([%w%-]+)://([^/]*)/?(.*)$")
end

--- Map a Yazi URL to the gfal URL it refers to.
--- Named services carry `opts.base`; the gfal URL is base + path.
--- Without `opts.base` (catch-all services like `[davs."*"]`) the URL's own
--- scheme and domain are reused; `%3A` encodings in the domain are decoded
--- back to `:` so gfal receives a valid `host:port`.
--- @return string|nil gfal_url
local function gfal_url(url, opts)
	local s = tostring(url)
	local scheme, domain, loc = url_parts(s)
	if not scheme then
		return nil
	end
	loc = loc:gsub("^/+", "")

	local base = opts and opts.base
	if base and base ~= "" then
		base = base:gsub("/+$", "")
		if loc == "" then
			return base
		end
		return base .. "/" .. loc
	end

	domain = domain:gsub("%%3A", ":")
	if loc == "" then
		return scheme .. "://" .. domain
	end
	return scheme .. "://" .. domain .. "/" .. loc
end

-- ---------------------------------------------------------------------------
-- Time helpers
-- ---------------------------------------------------------------------------

--- "+0100"/"-0500" -> seconds east of UTC.
local function tz_seconds(tz)
	local sign, h, m = tz:match("^([%+%-])(%d%d)(%d%d)$")
	if not sign then
		return 0
	end
	local v = h * 3600 + m * 60
	return sign == "-" and -v or v
end

--- days_from_civil (Howard Hinnant's algorithm): days since 1970-01-01 from a
--- proleptic-Gregorian date. Pure arithmetic — no libc, no DST, no timezone,
--- so UTC wall-clock fields convert to an epoch deterministically on any
--- machine. (The obvious `os.time` + `os.date("!*t")` offset trick is wrong
--- around DST transitions.)
local function days_from_civil(y, m, d)
	if m <= 2 then
		y = y - 1
	end
	local era = math.floor(y / 400)
	local yoe = y - era * 400 -- [0, 399]
	local mp = m + (m > 2 and -3 or 9)
	local doy = math.floor((153 * mp + 2) / 5) + d - 1 -- [0, 365]
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

--- Epoch (seconds since 1970-01-01T00:00:00Z) from UTC wall-clock fields.
--- gfal2 always renders timestamps in UTC: `gfal-ls --time-style=full-iso`
--- carries an explicit offset like "+0000", `gfal-stat` prints bare UTC.
--- @return integer
local function utc_epoch(y, mo, d, h, mi, s, tz)
	y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
	h, mi, s = tonumber(h), tonumber(mi), tonumber(s)
	if not (y and mo and d and h and mi and s) then
		return 0
	end
	return days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + s - tz_seconds(tz)
end

-- ---------------------------------------------------------------------------
-- Mode parsing
-- ---------------------------------------------------------------------------

--- The 9 permission characters -> numeric permission bits.
local function perm_value(perms)
	local v = 0
	for i = 1, 9 do
		local c = perms:sub(i, i)
		local bit = PERM_BITS[i]
		if c == "r" or c == "w" or c == "x" then
			v = v + bit
		elseif c == "s" then -- suid (user) / sgid (group) / sticky (other) + x
			v = v + bit + (i <= 3 and SUID or (i <= 6 and SGID or STICKY))
		elseif c == "S" then
			v = v + (i <= 3 and SUID or (i <= 6 and SGID or STICKY))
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
	if not ms or #ms ~= 10 then
		return nil
	end
	return (TYPE_BITS[ms:sub(1, 1)] or 32768) + perm_value(ms:sub(2))
end

-- ---------------------------------------------------------------------------
-- gfal-ls output parsing (one line per entry)
-- ---------------------------------------------------------------------------

-- drwxrwxrwx   0 0     0             0 2021-12-17 07:53:00.000000 +0000 backfill\t
local LS_RE = "^"
	.. "(%S)(%S%S%S%S%S%S%S%S%S)" -- type + 9 permission chars
	.. "%s+(%d+)" -- nlink
	.. "%s+(%S+)" -- uid
	.. "%s+(%S+)" -- gid
	.. "%s+(%d+)" -- size
	.. "%s+(%d+)%-(%d+)%-(%d+)" -- date
	.. "%s+(%d+):(%d+):(%d+)%.%d+" -- time + fractional part
	.. "%s+([%+%-]%d%d%d%d)" -- tz offset
	.. "%s+(.+)$" -- name (+ trailing tab; link targets after " -> ")

--- @return table|nil { name, link_to, mode, size, uid, gid, nlink, mtime, hidden }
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

	return {
		name = name,
		link_to = link_to,
		mode = mode_from_string(ty .. perms),
		size = tonumber(size) or 0,
		uid = tonumber(uid) or 0,
		gid = tonumber(gid) or 0,
		nlink = tonumber(nlink) or 0,
		mtime = utc_epoch(y, mo, d, h, mi, s, tz),
		hidden = name:sub(1, 1) == ".",
	}
end

-- ---------------------------------------------------------------------------
-- gfal-stat output parsing
-- ---------------------------------------------------------------------------

--- @return table|nil Cha constructor fields
local function parse_stat(text, url)
	local mode = nil
	local octal, ms = text:match("Access:%s*%((%d+)/([%a%-]+)%)")
	if ms then
		mode = mode_from_string(ms)
	end
	if not mode and octal then
		mode = 32768 + (tonumber(octal, 8) or 0) -- best effort: assume regular file
	end
	if not mode then
		return nil, Err("gfal: cannot parse gfal-stat output for %s", tostring(url))
	end

	local ay, amo, ad, ah, ami, as = text:match("Access:%s*(%d+)%-(%d+)%-(%d+)%s+(%d+):(%d+):(%d+)")
	local my, mmo, md, mh, mmi, ms2 = text:match("Modify:%s*(%d+)%-(%d+)%-(%d+)%s+(%d+):(%d+):(%d+)")
	local cy, cmo, cd, ch, cmi, cs = text:match("Change:%s*(%d+)%-(%d+)%-(%d+)%s+(%d+):(%d+):(%d+)")

	local fields = {
		mode = mode,
		len = tonumber(text:match("Size:%s*(%d+)")) or 0,
		uid = tonumber(text:match("Uid:%s*(%d+)")) or 0,
		gid = tonumber(text:match("Gid:%s*(%d+)")) or 0,
		mtime = my and utc_epoch(my, mmo, md, mh, mmi, ms2, "+0000") or 0,
		atime = ay and utc_epoch(ay, amo, ad, ah, ami, as, "+0000") or 0,
		ctime = cy and utc_epoch(cy, cmo, cd, ch, cmi, cs, "+0000") or 0,
	}

	local name = url.name
	if name and name:sub(1, 1) == "." then
		fields.kind = HIDDEN_BIT
	end
	return fields
end

-- ---------------------------------------------------------------------------
-- Stat cache (revalidate_ttl)
-- ---------------------------------------------------------------------------

local stat_cache = {}
local stat_cache_count = 0

local function cache_get(key, ttl)
	local e = stat_cache[key]
	if e and os.time() - e.t <= ttl then
		return e.cha
	end
end

local function cache_put(key, cha)
	if stat_cache_count >= 512 then
		stat_cache = {}
		stat_cache_count = 0
	end
	if not stat_cache[key] then
		stat_cache_count = stat_cache_count + 1
	end
	stat_cache[key] = { cha = cha, t = os.time() }
end

-- ---------------------------------------------------------------------------
-- Operations
-- ---------------------------------------------------------------------------

local function opts_timeout(opts)
	return tonumber(opts and opts.timeout) or 30
end

local function opts_ttl(opts)
	return tonumber(opts and opts.revalidate_ttl) or 60
end

--- gfal-stat a URL into a `Cha`. Uses the stat cache unless `fresh`.
--- @return table|nil Cha
--- @return any err
local function stat_of(url, opts, fresh)
	local gu = gfal_url(url, opts)
	if not gu then
		return nil, Err("gfal: cannot map URL %s to a gfal URL", tostring(url))
	end

	local ttl = opts_ttl(opts)
	if not fresh then
		local cached = cache_get(gu, ttl)
		if cached then
			return cached
		end
	end

	local out, err = run("gfal-stat", { gu }, opts_timeout(opts))
	if not out then
		return nil, err
	end

	local fields, perr = parse_stat(out, url)
	if not fields then
		return nil, perr
	end

	local cha = Cha(fields)
	cache_put(gu, cha)
	return cha
end

--- `gfal-ls -l` a directory into the entry array the Lua VFS engine expects:
--- a plain array of `{ cha = Cha, file = File }`.
--- @return table|nil entries
--- @return any err
local function read_dir_of(url, opts)
	local gu = gfal_url(url, opts)
	if not gu then
		return nil, Err("gfal: cannot map URL %s to a gfal URL", tostring(url))
	end

	local out, err = run("gfal-ls", {
		"-l", "-a", "--color=never", "--time-style=full-iso", gu,
	}, opts_timeout(opts))
	if not out then
		return nil, err
	end

	local entries = {}
	for line in out:gmatch("[^\r\n]+") do
		local e = parse_ls_line(line)
		-- gfal-ls -a does not emit "." / "..", but skip them defensively.
		if e and e.name ~= "" and e.name ~= "." and e.name ~= ".." then
			local fields = {
				mode = e.mode,
				len = e.size,
				uid = e.uid,
				gid = e.gid,
				nlink = e.nlink,
				mtime = e.mtime,
			}
			if e.hidden then
				fields.kind = HIDDEN_BIT
			end

			local cha = Cha(fields)
			local child = url:join(e.name)
			entries[#entries + 1] = { cha = cha, file = File { url = child, cha = cha } }
		end
	end

	dbg("gfal: read_dir %s -> %d entries", gu, #entries)
	return entries
end

-- ---------------------------------------------------------------------------
-- provide(job) — the VFS service entry point
-- ---------------------------------------------------------------------------

--- @param job table { op, url|file, args, opts }
function M:provide(job)
	local opts = job.opts or {}
	local op = job.op

	if op == "Capabilities" then
		return { symlink = false, hard_link = false, trash = false, copy_progressive = false }

	elseif op == "Absolute" or op == "Canonicalize" or op == "Casefold" then
		-- dCache paths are always absolute within the mount and case-sensitive;
		-- the URL is already canonical.
		return job.url

	elseif op == "Metadata" or op == "SymlinkMetadata" then
		local cha, err = stat_of(job.url, opts)
		if not cha then
			return nil, err
		end
		return cha

	elseif op == "File" then
		local cha, err = stat_of(job.url, opts)
		if not cha then
			return nil, err
		end
		return File { url = job.url, cha = cha }

	elseif op == "Revalidate" then
		local file = job.file
		local cha, err = stat_of(file.url, opts, true)
		if not cha then
			return nil, err
		end
		local old = file.cha
		if old
			and old.mtime == cha.mtime
			and old.len == cha.len
			and old.mode == cha.mode
		then
			return -- unchanged: nil tells Yazi to keep the cached file
		end
		return File { url = file.url, cha = cha }

	elseif op == "ReadDir" then
		return read_dir_of(job.url, opts)
	end

	return false, Err("gfal: unsupported operation: %s", tostring(op))
end

-- Internal functions exposed for the unit tests in tests/ (not plugin API).
M._test = {
	gfal_url = gfal_url,
	parse_ls_line = parse_ls_line,
	parse_stat = parse_stat,
	utc_epoch = utc_epoch,
	mode_from_string = mode_from_string,
	perm_value = perm_value,
}

return M
