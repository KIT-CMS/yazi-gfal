# gfal.yazi

Browse, preview, and copy files on **dCache** — or any other grid storage
reachable by [GFAL2](https://dmc-docs.web.cern.ch/dmc-docs/gfal2.html) — directly
inside [Yazi](https://yazi-rs.github.io). No FUSE mount, no xrootd module, no
shells: gfal.yazi is a Yazi [virtual filesystem service](https://yazi-rs.github.io/docs/configuration/vfs)
that drives the gfal2 command-line utilities (`gfal-ls`, `gfal-stat`, `gfal-cat`,
`gfal-copy`) and reuses your existing X.509 / VOMS proxy transparently.

```text
~ » cd dcache://kit-cms//store/user
dcache://kit-cms//store/user
├── abal
├── jet_discrimination
└── ...
```

## Features

- **Browse** dCache namespaces as native Yazi tabs: `dcache://<name>/...`
- **Preview** small files natively (default cap: 1 MiB — bigger files are never
  downloaded)
- **Copy** to and from dCache with `gfal-copy`, cancellable from the task list
- **Proxy widget** showing the remaining VOMS proxy lifetime in the status bar
- Ad-hoc access to any `davs://` host via a catch-all rule

## Requirements

- Yazi **26.9.1** or later (the release that shipped Lua VFS services)
- [gfal2-utils](https://dmc-docs.web.cern.ch/dmc-docs/gfal2-utils.html) on your
  `PATH` (`gfal-ls`, `gfal-stat`, `gfal-cat`, `gfal-copy`)
- A valid X.509/VOMS proxy (e.g. from `voms-proxy-init`) for anything beyond
  anonymous-access endpoints

## Installation

```sh
ya pkg add <you>/gfal-yazi:gfal
```

Then create the two configuration files below (or copy them from
`examples/` in this repository):

- `~/.config/yazi/vfs.toml`
- `~/.config/yazi/keymap.toml` (optional keymap suggestions)

## Configuration

### `vfs.toml` — services

```toml
# Named entry: short URLs whose paths are relative to `base`.
[dcache.kit-cms]
kind           = "mount"
run            = "gfal"
base           = "davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/cms/disk-only"
timeout        = 30          # gfal -t for ls/stat/cat
copy_timeout   = 0           # gfal-copy timeout; 0 = unlimited (cancel in task list)
max_preview    = 1048576     # largest size (bytes) ever fetched for preview
revalidate_ttl = 60          # seconds a gfal-stat result stays trusted

# Catch-all: makes ad-hoc `davs://` URLs work (see the URL trick below).
[davs."*"]
kind           = "mount"
run            = "gfal"
timeout        = 30
copy_timeout   = 0
max_preview    = 1048576
revalidate_ttl = 60
```

All knobs are per-service; add more `[dcache.<name>]` entries for other
endpoints or other protocols later (`xroot://`, `srm://`, ... — anything GFAL2
speaks) by changing `base`, no plugin code involved.

### `keymap.toml` — suggested shortcuts

```toml
[[manager.prepend_keymap]]
on   = [ "g", "d" ]
run  = "cd dcache://kit-cms//"
desc = "cd to dCache (KIT CMS disk-only store)"

[[manager.prepend_keymap]]
on   = [ "g", "u" ]
run  = "cd dcache://kit-cms//store/user"
desc = "cd to dCache user area"
```

### `init.lua` — proxy widget

```lua
require("gfal"):setup { proxy = { show = true, interval = 3600 } }
```

The widget sits on the right side of the status bar and shows the remaining
proxy lifetime as `⏳ 6d20h`, green when more than an hour remains, yellow
below one hour, red below ten minutes or when expired. It is hidden entirely
when no proxy file exists.

## Usage

### Entering dCache

Add a named entry to `vfs.toml`, then:

```sh
yazi 'dcache://kit-cms//'             # the `base` directory itself
yazi 'dcache://kit-cms//store/user'   # any subpath of `base`
```

> **Why the double slash?** Yazi's `cd` requires an *absolute* target, and for
> mount URLs absoluteness comes from the path, not the authority:
> `dcache://kit-cms/store` has the relative path `store` and is rejected with
> *"Target URL must be absolute"*. A second slash (`//store`) marks the path
> as rooted. The same rule applies to ad-hoc davs URLs below; a single slash
> works while navigating inside Yazi, but for `cd` targets use two.

### The `%3A` URL trick (ad-hoc davs URLs)

To enter an arbitrary davs endpoint without configuring it, type:

```text
cd davs://cmsdcache-kit-disk.gridka.de%3A2880//pnfs/gridka.de/...
```

**Why the `%3A`?** Yazi's URL parser consumes an unescaped `:port` after the
host as an internal marker and rewrites the URL when you navigate, so a raw
`davs://host:2880/pnfs/...` does not survive. Percent-encoding the colon as
`%3A` round-trips correctly. The double slash after the port is the same
rooted-path rule as for `dcache://` URLs above.

### Copying

Copy as usual with `y` / `p`; transfers to or from dCache run as `gfal-copy`
jobs with indeterminate progress. **gfal.yazi never overwrites**: if the
destination exists, the job fails with an error telling you to delete the
existing file first. (Passing gfal's `-f/--force` is deliberately not
supported.)

### Previews

Files up to `max_preview` bytes (default 1 MiB) are fetched with `gfal-cat` and
previewed with Yazi's native previewers. Larger files are never previewed —
hovering them costs a cheap `gfal-stat`, nothing more.

> **Tip:** for network files, the [`mime-ext` plugin](https://github.com/yazi-rs/plugins/tree/main/mime-ext.yazi)
> decides MIME types from file extensions instead of downloading content —
> recommended alongside gfal.yazi.

Symlinks are listed as symlinks and are not followed; dotfiles are always
included in listings.

## Proxy troubleshooting

- **Widget missing**: no proxy file found. gfal.yazi checks `$X509_USER_PROXY`
  first, then `/tmp/x509up_u<uid>`. Create one with `voms-proxy-init`.
- **`expired` in red**: the proxy is expired — re-run `voms-proxy-init`. The
  widget re-reads the proxy at startup, before dcache/davs operations when the
  last check is older than `interval`, and immediately after gfal
  authentication failures.
- **Lifetime looks stale** right after re-initializing the proxy: it refreshes
  with the next operation-triggered check (at most `interval` seconds later).
- Check the raw value yourself: `voms-proxy-info --timeleft`, or
  `openssl x509 -noout -enddate -in "$X509_USER_PROXY"`.

## Scope

v1: browse, preview, copy, proxy widget.
v2 (planned): mutations (mkdir, rename, rm, chmod) and editor write-back.

## License

[GPL-3.0-or-later](./LICENSE). Copyright (c) 2026 Christian Winter.
