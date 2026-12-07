# gfal.yazi

Browse **dCache**, or any other grid storage that
[GFAL2](https://dmc-docs.web.cern.ch/dmc-docs/gfal2.html) can reach, directly
in [Yazi](https://yazi-rs.github.io). It needs no FUSE mount: gfal.yazi is a Yazi
virtual-filesystem service that drives the gfal2 command-line tools with your
existing X.509/VOMS proxy.

```text
yazi dcache://cmsdcache-kit-disk.gridka.de/pnfs/gridka.de/cms/disk-only/store/user
```

URLs follow the gfal command line: the dCache **host** comes first, then the
real **storage path**.

```text
gfal-ls davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/cms/disk-only/store
yazi    dcache://cmsdcache-kit-disk.gridka.de/pnfs/gridka.de/cms/disk-only/store
```

## Features

| What | How |
| --- | --- |
| Browse dCache like a local directory | `yazi dcache://<host>/<path>`, `g D`, `g U` |
| Jump to any path or pasted URL | `g G`: accepts `/pnfs/...`, `davs://host:2880/...`, `dcache://...`, and local folders |
| Copy paths to the clipboard | `c g` gfal URL · `c p` `/pnfs` path · `c y` Yazi URL |
| Copy files dCache ⇄ local | `y` to yank, then `p` to paste (uses `gfal-copy` and never overwrites) |
| Preview small text files | automatic, for files up to 1 MiB (`gfal-cat`) |
| Proxy lifetime in the status bar | `⏳ 4d22h`: green, then yellow, then red |
| Reload a directory now | `g r` |
| Check the setup | `g ?` (`plugin gfal -- doctor`) |

Deleting, moving and renaming on dCache are deliberately **not** supported yet.

## Requirements

- Yazi **26.9.1** or newer
- `gfal2-util` on your `PATH`: `gfal-ls`, `gfal-stat`, `gfal-cat`, `gfal-copy`
- `voms-proxy-info`, for the proxy widget
- a valid proxy, e.g. from `voms-proxy-init --voms cms`

## Installation

```sh
# from a checkout of this repository
ln -s "$PWD/gfal.yazi" ~/.config/yazi/plugins/gfal.yazi
```

Copy the four example files into `~/.config/yazi/`. If you already have some of
them, merge in the parts shown in the comments.

| File | Purpose |
| --- | --- |
| [`examples/vfs.toml`](examples/vfs.toml) | registers `dcache://` (**required**) |
| [`examples/keymap.toml`](examples/keymap.toml) | key bindings: navigation, copy path, paste |
| [`examples/yazi.toml`](examples/yazi.toml) | MIME detection and previews for dCache files |
| [`examples/init.lua`](examples/init.lua) | proxy widget in the status bar |

Then start Yazi and press `g ?` (bound to `plugin gfal -- doctor`). It checks
gfal2, the proxy and the configuration files, and tells you exactly what is
missing.

## Configuration (`vfs.toml`)

```toml
[dcache."*"]          # any host:  dcache://<host>/<path>
kind = "mount"
run  = "gfal"
protocol = "davs"     # talks to  davs://<host>:2880/<path>
port     = 2880
default_host = "cmsdcache-kit-disk.gridka.de"   # for bare /pnfs/... paths in `g G`
user         = "cwinter"  # optional: replaces {user} in cd targets; default $USER
timeout      = 30       # seconds per gfal-ls / gfal-stat / gfal-cat
copy_timeout = 0        # seconds per gfal-copy, 0 = unlimited
max_preview  = 1048576  # bytes; larger files are never downloaded for preview
cache_ttl    = 60       # seconds a listing is reused (see "Load on dCache")
```

Two optional extras are described in `examples/vfs.toml`:

- a **short alias** with a `base`, e.g. `dcache://kit-cms/store/user`
- raw **`davs://` URLs**: `[davs."*"]`

## Usage

### Getting around

- `yazi dcache://<host>/<path>` on the command line. A single slash after the
  host is fine.
- `g G` asks for a target. Type or paste a `/pnfs/...` path, a gfal URL
  (`davs://host:2880/...`, `root://...`), a `dcache://` URL, or a local folder
  (see below).
- Inside Yazi, prefer `g G` (`plugin gfal -- cd ...`) over the built-in `cd` for
  dCache URLs. Yazi resolves single-slash URLs relative to the current
  directory, and it loses track of the parent directories for typed `//` URLs.
  The plugin command avoids both problems.
- `g U` goes to `.../store/user/{user}`. `{user}` is the `user` setting in
  `vfs.toml`, or your local login name (`$USER`) if you don't set it. Set
  `user` if your grid user name differs from your login.
- Add your own bookmarks like the `g D` / `g U` examples in `keymap.toml`.
  `{user}` works in all of them, and in the `g G` prompt.
- Shell shortcut:
  `ydc() { yazi "dcache://cmsdcache-kit-disk.gridka.de/${1#/}"; }`, then
  `ydc /pnfs/gridka.de/cms/disk-only/store/user/$USER`.

### Switching between dCache and local folders

To copy files you need to get from dCache to a local folder and back.

| Key | Goes to |
| --- | --- |
| `g G` | **anywhere**: type a local folder (`~/plots`, `/ceph/me`) or a dCache path (`/pnfs/...`, `davs://...`) |
| `g h` / `g d` | your home directory / `~/Downloads` (built into Yazi) |
| `H` / `L` | back / forward in the directory history, e.g. back to dCache (built into Yazi) |
| `g U` / `g D` | your dCache user area / KIT CMS disk-only |

How `g G` decides: `~` and `~/...` are always local. A path under `/pnfs` is
always dCache. Any other absolute path is local if it exists on this machine,
and is taken as a dCache path otherwise.

> Yazi's own `g <Space>` (interactive cd) is awkward while you are on dCache:
> it pre-fills the prompt with the dCache URL, so use `g G` there.

**Tabs** are the most convenient way to work: keep dCache in one tab and the
local folder in another, and switch between them with `1` / `2` (or `[` /
`]`). `t t` opens a new tab in the current directory, and `Ctrl-c` closes it.
What you yank stays yanked when you switch tabs.

**Example: download a file**

```text
g U            go to your dCache user area, move to the file
               (Space selects several files)
y              yank
g d            go to ~/Downloads   (or g G, then type any local folder)
p              copy here with gfal-copy
H              back to dCache
```

**Example: upload a folder, using two tabs**

```text
g U            tab 1: your dCache user area; move into the target folder
t t            open tab 2 (it starts in the same folder)
g G            in tab 2, type the local folder, e.g. ~/analysis
y              yank the folder (or files) to upload
1              switch to tab 1, the dCache folder
p              copy there with gfal-copy (folders are copied recursively)
```

The notification after `p` tells you how many items were copied. A file that
already exists at the destination is never overwritten; you get an error for
it instead.

### Copying paths

`c g`, `c p` and `c y` copy the path of the selected files, or of the hovered
file when nothing is selected. Several paths are copied one per line.

| Key | Example |
| --- | --- |
| `c g` | `davs://cmsdcache-kit-disk.gridka.de:2880/pnfs/gridka.de/cms/disk-only/store/user/me/f.root` |
| `c p` | `/pnfs/gridka.de/cms/disk-only/store/user/me/f.root` |
| `c y` | `dcache://cmsdcache-kit-disk.gridka.de/pnfs/gridka.de/cms/disk-only/store/user/me/f.root` |

### Copying files

1. Yank files with `y`, from dCache or from local disk.
2. Go to the destination: a local directory or a dCache directory.
3. Press `p`.

Copies are done with `gfal-copy`, recursively for directories. A notification
reports the result. An existing destination is never overwritten: the copy of
that item fails with a clear message instead. When no dCache path is involved,
`p` and `P` behave exactly like Yazi's own paste. Cutting with `x` (moving)
is refused for dCache.

### Previews

MIME types are guessed **from the file extension only**, so dCache never sees
a request just because a file appeared in a listing. When you hover a file for
a moment:

- **text files up to `max_preview`** are fetched once with `gfal-cat`, cached,
  and shown
- **larger or binary files** (`.root`, archives, images, ...) show an info card
  with size, date and gfal URL; nothing is downloaded

## Load on dCache

Yazi asks a VFS service for metadata very often: every visible file is
"revalidated" repeatedly, and each request runs in a fresh Lua state. The first
version answered each request with its own `gfal-stat`, which meant hundreds of
requests per minute. gfal.yazi now keeps a small cache on disk in
`~/.cache/gfal-yazi`:

- One `gfal-ls -l` answers the metadata of **every** entry in a directory.
- Results are reused for `cache_ttl` seconds. After that, the whole directory
  is refreshed with **one** `gfal-ls`, not one `gfal-stat` per file.
- Identical requests that run at the same time wait for each other.
- Errors such as `403` on parent directories are remembered for 15 s, so they
  are not retried constantly.
- Previews are downloaded at most once per file version, and only after the
  cursor has rested on the file for 0.2 s.

Measured while browsing `store/user/<me>` for 1½ minutes, including one cache
expiry: 12 `gfal-ls`, 3 `gfal-stat` and 1 `gfal-cat`. The first version made
about 100 `gfal-stat` calls in the same time.

Run Yazi with `YAZI_LOG=debug` to see every gfal call, with its duration, in
`~/.local/state/yazi/yazi.log`.

## Proxy widget

`init.lua`:

```lua
require("gfal"):setup { proxy = { show = true, interval = 600 } }
```

The widget shows the remaining proxy lifetime from `voms-proxy-info --timeleft`,
or a red `⏳ no proxy` when there is none. The proxy is
read at start-up, and again on a directory change once `interval` seconds have
passed.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| "authentication failed: is your proxy valid?" | Run `voms-proxy-init --voms cms` |
| "permission denied" on `/pnfs` or `/pnfs/<site>` | Normal: dCache does not allow listing the upper levels |
| A new file doesn't show up | Press `g r`, or wait `cache_ttl` seconds |
| "Target URL must be absolute" | Use `g G`, or put the path after the host (`dcache://host/pnfs/...`) |
| Native `p` on dCache hangs at 0% | Bind `p` to `plugin gfal -- paste` (see `keymap.toml`); Yazi 26.9's built-in copy does not work with Lua VFS services |

## Development

```sh
tests/run.sh     # parser, URL mapping and cache/call-count tests (luajit or lua)
```

`tests/helper.lua` stubs the Yazi runtime. `tests/vfs_test.lua` counts the gfal
calls the plugin makes, so changes that increase the load on dCache make the
tests fail.

## License

[GPL-3.0-or-later](./LICENSE). Copyright (c) 2026 Christian Winter.
