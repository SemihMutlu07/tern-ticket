--!strict
-- Window half: palette commands that open the board block. Two homes:
-- its own tab ("open", the keybinds) and a vertical split on the right of
-- the current tab ("open-right", the widget-bar Tickets button -- the
-- everyday glance-beside-work path). Both dedupe: an existing board pane
-- is focused, promoted or moved instead of piling up copies.
local function find_board_pane(cx: WindowCx): PaneInfo?
	for _, pane in cx.session:panes() do
		if pane.block == "ticket-board.board" and pane.pane ~= nil then
			if pane.exited ~= nil then
				-- A dead board pane: drop it and let the caller recreate.
				cx.layout:close(pane.pane)
			else
				return pane
			end
		end
	end
	return nil
end

local function focus_pane(cx: WindowCx, pane: PaneInfo)
	if pane.parked then
		-- Parked panes have no tab/session to switch to; unpark deals it
		-- into the current tab (ai-limits' ordering: unpark, then focus).
		cx.layout:unpark(pane.pane, { focus = true })
	else
		-- Show the owning session first (no-op when already shown): bare
		-- focus does not switch sessions, so without this the board stays
		-- hidden behind whichever session is shown.
		local tabid = pane.tab or cx.session:tab_of(pane.pane)
		for _, tab in cx.session:tabs() do
			if tab.id == tabid then
				cx.sessions:switch(tab.session)
			end
		end
	end
	cx.layout:focus(pane.pane)
end

-- A tab by id, as cx.session:tabs() lists it.
local function tab_info(cx: WindowCx, tabid: number?): TabInfo?
	if tabid == nil then
		return nil
	end
	for _, tab in cx.session:tabs() do
		if tab.id == tabid then
			return tab
		end
	end
	return nil
end

-- The own-tab path: one focused board tab, never a copy. A board sharing a
-- split is promoted to its own tab (same pane, same state, the neighbours
-- stay put); a single-board tab is just revealed. A parked board is dealt
-- back in and then promoted. A failed move leaves the board where it is.
local function open_board_tab(cx: WindowCx): boolean
	local existing = find_board_pane(cx)
	if existing ~= nil then
		local pane = existing.pane
		if existing.parked then
			local ok, err = cx.layout:unpark(pane, { focus = false })
			if not ok then
				cx:toast("error", "Ticket Board", err or "Could not unpark the board")
				return false
			end
			local tab, move_err = cx.layout:move_to_new_tab(pane, nil, { focus = true })
			if tab == nil then
				cx:toast("error", "Ticket Board", move_err or "Could not give the board its own tab")
				return false
			end
			return true
		end
		local tab = tab_info(cx, existing.tab or cx.session:tab_of(pane))
		if tab ~= nil and tab.panes > 1 then
			local moved, err = cx.layout:move_to_new_tab(pane, nil, { focus = true })
			if moved ~= nil then
				return true
			end
			cx:toast("error", "Ticket Board", err or "Could not give the board its own tab")
		end
		focus_pane(cx, existing)
		return true
	end
	if cx:new_block("ticket-board.board", nil, "tab") == nil then
		cx:toast("error", "Ticket Board", "Ticket Board is not loaded on this host")
		return false
	end
	return true
end

-- The widget-bar path: board as a vertical split on the right of the
-- CURRENT tab, beside whatever the user is working on. An existing board
-- pane is moved there (or unparked into the tab); never a duplicate.
local function open_board_right(cx: WindowCx): boolean
	local target = cx.session:focused()
	local existing = find_board_pane(cx)
	if existing ~= nil then
		if existing.parked then
			cx.layout:unpark(existing.pane, { focus = true })
			return true
		end
		if target ~= nil and target ~= existing.pane then
			if cx.layout:move(existing.pane, target, "right", { focus = true }) then
				return true
			end
		end
		cx.layout:focus(existing.pane)
		return true
	end
	if cx:new_block("ticket-board.board", nil, "beside", { target = target, dir = "right" }) == nil then
		cx:toast("error", "Ticket Board", "Ticket Board is not loaded on this host")
		return false
	end
	return true
end

tern.command({
	id = "open",
	title = "Open Ticket Board",
	icon = "list",
	run = function(cx)
		open_board_tab(cx)
	end,
})

tern.command({
	id = "open-beside",
	title = "Open Ticket Board Beside",
	icon = "list",
	run = function(cx)
		open_board_right(cx)
	end,
})

tern.command({
	id = "open-right",
	title = "Open Ticket Board Right",
	icon = "list",
	run = function(cx)
		open_board_right(cx)
	end,
})

-- Ctrl+Alt+O (open): verified free across Tern defaults (incl. editor
-- contexts), user keybinds, installed plugins, and Hyprland binds; being
-- Ctrl-bearing it also survives the XKB Alt+Shift layout chord. The
-- key_o spelling is the layout-independent physical key, so the bind
-- still fires in the tr layout where Ctrl+Alt+O types a Level3 char.
-- (Alt+Shift+T is eaten by the OS layout switch; Ctrl+Alt+B sits next to
-- the browser chords Ctrl+Shift+B / Ctrl+Alt+Shift+B.)
tern.bind("ctrl+alt+o", "plugin.ticket-board.open")
tern.bind("ctrl+alt+key_o", "plugin.ticket-board.open")

-- Dispatch bridge: the host board cannot open a tab without focus (that
-- is a window-only capability, and the `tern new tab` CLI always reveals).
-- The host writes a "dispatch-intent" to kv; this poll claims it and opens
-- the agent tab with focus=false, then writes the pane id to kv for the
-- host to pick up. With several windows open the claim flag keeps it to
-- one opener (best-effort, kv has no compare-and-swap).
local function shell_quote(s: string): string
	return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

local function launch_agent(cx: WindowCx, intent: any): number?
	local agent: string = intent.agent or "omp"
	local kind: string = intent.kind or "impl"
	local md: string = intent.md
	if kind == "impl" and agent == "omp" then
		-- Proven focus-free path: omp expands @file itself.
		return cx.layout:new_tab({
			command = "omp @" .. shell_quote(md),
			cwd = intent.cwd,
		}, { focus = false })
	end
	if kind == "impl" and agent == "opencode" then
		local prompt = "Work on the ticket in " .. md .. ". Follow its hand-back instructions."
		return cx.layout:new_tab({
			command = "opencode --prompt " .. shell_quote(prompt),
			cwd = intent.cwd,
		}, { focus = false })
	end
	-- agy (impl) and every draft/research launch: native agent block via
	-- agents:start (prompt queued until sendable), then synchronous focus
	-- restore in the same handler so shown focus never actually moves
	-- (possible one-frame tab flash; documented behavior is unverified).
	local prompt: string
	if kind == "draft" then
		prompt = "Draft ticket " .. (intent.ticket or "?") .. ": read " .. md .. " and follow its Draft section. Record the proposal with the handback draft command given there, then stop. Do not implement."
	elseif kind == "research" then
		prompt = "Research ticket " .. (intent.ticket or "?") .. ": read " .. md .. " and follow its Research section. Record findings with the handback research command, then stop."
	else
		prompt = "Work on the ticket in " .. md .. ". Follow its hand-back instructions."
	end
	local keep = cx.session:focused()
	local pane = cx.agents:start({
		prompt = prompt,
		cwd = intent.cwd,
		command = agent,
		how = "tab",
	})
	if keep ~= nil and keep ~= pane then
		cx.layout:focus(keep)
	end
	return pane
end

-- Publish live pane and agent telemetry to kv so the host-side board can
-- distinguish running/waiting agents from stale `doing` tickets and dead panes.
local last_live_sig = ""
local function publish_live_panes(cx: WindowCx)
	local snapshot: { [string]: any } = {}
	local sig_parts: { string } = {}
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_panes and type(panes) == "table" then
		for _, pane in panes do
			if type(pane) == "table" and pane.pane ~= nil then
				local k = tostring(pane.pane)
				local alive = pane.exited == nil
				snapshot[k] = {
					alive = alive,
					exited = pane.exited,
					state = if alive then "idle" else "exited",
					title = pane.title,
					cwd = pane.cwd,
					program = pane.program,
					busy = pane.busy,
				}
			end
		end
	end
	local ok_agents, agents = pcall(function()
		if cx.agents ~= nil and cx.agents.list ~= nil then
			return cx.agents:list()
		end
		return nil
	end)
	if ok_agents and type(agents) == "table" then
		for _, ag in agents do
			if type(ag) == "table" and ag.pane ~= nil then
				local k = tostring(ag.pane)
				local entry = snapshot[k] or {}
				entry.alive = ag.alive ~= false and ag.state ~= "exited"
				entry.state = ag.state or entry.state or "idle"
				entry.last_message = ag.last_message
				entry.delivery_error = ag.delivery_error
				entry.title = ag.title or entry.title
				entry.cwd = ag.cwd or entry.cwd
				snapshot[k] = entry
			end
		end
	end
	local keys: { string } = {}
	for k in snapshot do
		table.insert(keys, k)
	end
	table.sort(keys)
	for _, k in keys do
		local e = snapshot[k]
		table.insert(sig_parts, k .. ":" .. tostring(e.alive) .. ":" .. tostring(e.state) .. ":" .. tostring(e.busy) .. ":" .. tostring(e.last_message or ""))
	end
	local sig = table.concat(sig_parts, "|")
	if sig ~= last_live_sig then
		last_live_sig = sig
		tern.kv.set("live-panes", snapshot)
	end
end

-- Navigation only: no prompt, dispatch, approval or status transition.
-- Preflights the session id and pane liveness, focuses a live pane, or
-- reopens a dead pane once and reports the outcome back via kv.
local function resume_conversation(cx: WindowCx, note: any)
	local id = note.session
	local ticket_id = note.ticket
	local command
	local source = "conversation"
	if type(id) == "string" and string.match(id, "^ses_[%w_%-]+$") then
		command = "opencode --session " .. shell_quote(id)
		source = "OpenCode"
	elseif type(id) == "string" and #id == 36 and string.match(id, "^%x+%-%x+%-%x+%-%x+%-%x+$") then
		command = "omp --resume " .. shell_quote(id)
		source = "OMP"
	else
		cx:toast("error", "Ticket Board", "Invalid conversation id")
		tern.kv.set("resume-result", { ticket = ticket_id, ok = false, error = "Invalid conversation id" })
		return
	end
	local key = "resume-pane:" .. id
	local previous = tern.kv.get(key) or note.pane
	local had_dead_pane = false
	for _, pane in cx.session:panes() do
		if pane.pane == previous then
			if pane.exited == nil then
				focus_pane(cx, pane)
				tern.kv.set("resume-result", {
					ticket = ticket_id,
					ok = true,
					mode = "focused",
					pane = pane.pane,
					source = source,
				})
				return
			else
				had_dead_pane = true
			end
		end
	end
	if previous ~= nil then
		had_dead_pane = true
	end
	local opened = cx.layout:new_tab({ command = command, cwd = note.cwd }, { focus = true })
	if opened then
		tern.kv.set(key, opened)
		tern.kv.set("resume-result", {
			ticket = ticket_id,
			ok = true,
			mode = if had_dead_pane then "recreated" else "reopened",
			pane = opened,
			source = source,
		})
	else
		cx:toast("error", "Ticket Board", "Could not reopen conversation")
		tern.kv.set("resume-result", {
			ticket = ticket_id,
			ok = false,
			error = "Could not reopen " .. source .. " conversation",
		})
	end
end

local function poll_dispatch(): ()
	tern.timer(1000, function(cx)
		if cx ~= nil then
			publish_live_panes(cx)
			local note = tern.kv.get("resume-intent")
			if type(note) == "table" then
				tern.kv.set("resume-intent", nil)
				resume_conversation(cx, note)
			end
			local intent = tern.kv.get("dispatch-intent")
			if type(intent) == "table" and type(intent.md) == "string" and not intent.claimed then
				intent.claimed = true
				tern.kv.set("dispatch-intent", intent)
				local ok, pane_or_err = pcall(launch_agent, cx, intent)
				if ok and pane_or_err ~= nil then
					tern.kv.set("dispatch-result", { ticket = intent.ticket, pane = pane_or_err })
				else
					local msg = if not ok then tostring(pane_or_err) else ("Could not start " .. tostring(intent.agent or "omp") .. " tab")
					tern.kv.set("dispatch-result", { ticket = intent.ticket, error = msg })
				end
				tern.kv.set("dispatch-intent", nil)
			end
		end
		poll_dispatch()
	end)
end

poll_dispatch()

-- A widget-bar button, so reopening never depends on a key chord: placing
-- the widget is the user's choice (palette › Edit widgets…), the plugin
-- only offers it. Clicking opens the board as a vertical split on the
-- right inside the current tab (the everyday glance path); the keybinds
-- above give the board its own tab instead.
tern.chrome.widget("open", {
	name = "Ticket Board",
	description = "Open the ticket board on the right of this tab",
	icon = "list",
	styles = { "text" },
	render = function(_pane)
		return { text = "Tickets", command = "plugin.ticket-board.open-right" }
	end,
})
