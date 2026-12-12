--!strict
-- Window half: palette commands that open the board block. Two homes:
-- its own tab ("open", the keybinds) and a vertical split on the right of
-- the current tab ("open-right", the widget-bar Tickets button -- the
-- everyday glance-beside-work path). Both dedupe: an existing board pane
-- is focused/moved instead of piling up copies.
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

local function focus_existing_board(cx: WindowCx): boolean
	local pane = find_board_pane(cx)
	if pane == nil then
		return false
	end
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
		if not focus_existing_board(cx) then
			-- new_block returns nil (no toast of its own) when no Ready
			-- plugin on this host defines the kind; say so instead of
			-- looking like the command did nothing.
			if cx:new_block("ticket-board.board", nil, "tab") == nil then
				cx:toast("error", "Ticket Board", "Ticket Board is not loaded on this host")
			end
		end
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
tern.bind("ctrl+alt+o", "plugin.ticket-board.open-right")
tern.bind("ctrl+alt+key_o", "plugin.ticket-board.open-right")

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

local function poll_dispatch(): ()
	tern.timer(1000, function(cx)
		if cx ~= nil then
			local intent = tern.kv.get("dispatch-intent")
			if type(intent) == "table" and type(intent.md) == "string" and not intent.claimed then
				intent.claimed = true
				tern.kv.set("dispatch-intent", intent)
				local pane = launch_agent(cx, intent)
				if pane ~= nil then
					tern.kv.set("dispatch-result", { ticket = intent.ticket, pane = pane })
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
-- above keep the own-tab/focus behaviour.
tern.chrome.widget("open", {
	name = "Ticket Board",
	description = "Open the ticket board on the right of this tab",
	icon = "list",
	styles = { "text" },
	render = function(_pane)
		return { text = "Tickets", command = "plugin.ticket-board.open-right" }
	end,
})
