-- ~/.config/yazi/init.lua — gfal.yazi proxy widget
--
-- Shows the remaining VOMS proxy lifetime on the right of the status bar:
-- "⏳ 6d20h" (green > 1 h, yellow > 10 min, red below / expired).
-- Read with `voms-proxy-info --timeleft`; red "⏳ no proxy" when there is none.
-- The proxy is re-read at startup and on `cd` once `interval` seconds passed.

require("gfal"):setup {
	proxy = { show = true, interval = 600 },
}
