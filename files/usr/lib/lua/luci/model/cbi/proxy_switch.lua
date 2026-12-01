local m, s, o
local sys  = require "luci.sys"
local util = require "luci.util"

m = Map("proxy_switch", translate("Proxy Switch"),
	translate("Select exactly one active proxy. Switching stops both, " ..
		"restarts dnsmasq and firewall, and enables or disables the " ..
		"flow-offload fastpath to match. The heavy part runs in the " ..
		"background; the live state and the last switch log are shown below."))

m:section(SimpleSection).template = "proxy_switch/status"

s = m:section(NamedSection, "main", "proxy_switch", translate("Active proxy"))
s.addremove = false

o = s:option(ListValue, "mode", translate("Mode"))
o:value("off", translate("Off (direct internet)"))
o:value("openclash", translate("OpenClash (mihomo)"))
o:value("xray", translate("Xray (ssr-plus)"))
o.rmempty = false

btn = s:option(Button, "_rerun", translate("Re-run switch"))
btn.inputtitle = translate("Run")
btn.inputstyle = "apply"
btn.write = function(self, section)
	local mode = self.map.uci:get("proxy_switch", "main", "mode") or "off"
	if mode ~= "off" and mode ~= "openclash" and mode ~= "xray" then
		mode = "off"
	end

	-- Re-apply the current mode even if it is already active. Detached, so the
	-- HTTP request is not blocked by the proxy restart.
	sys.call(string.format(
		"(/usr/bin/proxy-switch %s force </dev/null >>/tmp/proxy-switch.log 2>&1) &",
		util.shellquote(mode)))

	self.map.message = translatef("Re-running the switch for mode %s in the background.", mode)
end

-- Commit and apply inside the Save & Apply POST. This is the important part:
-- in luci-compat's CBI engine the default flow (apply_on_parse == nil) only
-- stages the change, runs on_after_commit BEFORE the commit, and leaves the
-- real ubus commit/apply to the JS layer. Both behaviours break this page:
--  - slow work inside the POST exceeds uhttpd's 60 s script_timeout, the CGI is
--    killed, the browser gets 502 / a truncated page, the JS `changes.apply()`
--    never runs and the rpcd session delta survives -> the "Unsaved Changes"
--    indicator the user has to clear by saving again elsewhere;
--  - any child writing to the inherited CGI stdout corrupts the response
--    headers, which is exactly what the OpenClash/ssr-plus init scripts do.
-- With apply_on_parse = false the two tiny uci configs are committed and
-- applied synchronously (milliseconds), the delta is purged and the slow work
-- is moved to on_after_apply, which then forks it detached.
m.apply_on_parse = false

function m.on_after_apply(self)
	local mode = self.uci:get("proxy_switch", "main", "mode") or "off"
	if mode ~= "off" and mode ~= "openclash" and mode ~= "xray" then
		mode = "off"
	end

	-- `( ... & )` forks the worker out of the CGI process group and
	-- `</dev/null >>/tmp/proxy-switch.log 2>&1` detaches all stdio, so the
	-- response can be sent immediately and the worker keeps running under
	-- procd/PID 1 after uhttpd returns.
	sys.call(string.format(
		"(/usr/bin/proxy-switch %s </dev/null >>/tmp/proxy-switch.log 2>&1) &",
		util.shellquote(mode)))

	self.message = translatef("Proxy switch to %s started in the background. " ..
		"This page shows the live state; a switch can take up to a minute.", mode)
end

return m
