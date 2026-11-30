module("luci.controller.proxy_switch", package.seeall)

function index()
	local fs = require "nixio.fs"
	if not fs.access("/etc/config/proxy_switch") then
		return
	end

	local page = entry({"admin", "services", "proxy_switch"},
		cbi("proxy_switch"), _("Proxy Switch"), 60)
	page.dependent = true

	entry({"admin", "services", "proxy_switch", "status"},
		call("action_status")).leaf = true
end

-- Live state for the status panel: which proxy is really running, whether a
-- switch is still in progress, the last switch result and the last log lines.
function action_status()
	local sys  = require "luci.sys"
	local uci  = require "luci.model.uci".cursor()
	local http = require "luci.http"

	local function comm_running(name)
		return sys.call(string.format(
			"pgrep -x %s >/dev/null 2>&1", name)) == 0
	end

	-- OpenClash runs the mihomo core through the /etc/openclash/clash symlink,
	-- so its comm is "clash"; ssr-plus starts Xray through ln_start_bin as
	-- /var/etc/ssrplus/bin/v2ray, so its comm is "v2ray".
	local clash = comm_running("clash") or comm_running("clash_meta")
		or comm_running("mihomo")
	local xray  = comm_running("xray") or comm_running("v2ray")
		or comm_running("ssr-retcp")

	local busy = false
	local lf = io.open("/var/lock/proxy-switch.lock/pid", "r")
	if lf then
		local pid = lf:read("*l")
		lf:close()
		if pid and tonumber(pid) then
			busy = sys.call(string.format(
				"kill -0 %d >/dev/null 2>&1", tonumber(pid))) == 0
		end
	end

	local mode = uci:get("proxy_switch", "main", "mode") or "off"
	local running = false
	if mode == "openclash" then running = clash
	elseif mode == "xray" then running = xray end

	local state = { mode = mode, running = running, busy = busy,
		clash = clash, xray = xray }

	local sf = io.open("/tmp/proxy-switch.state", "r")
	if sf then
		local line = sf:read("*l") or ""
		sf:close()
		for k, v in line:gmatch("(%w+)=(%S+)") do
			state[k] = v
		end
	end

	state.log = sys.exec("tail -n 30 /tmp/proxy-switch.log 2>/dev/null") or ""

	http.prepare_content("application/json")
	http.write_json(state)
end
