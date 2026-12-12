--!strict
-- Window-half behavior tests: the "open" chord/palette path opens one board
-- tab (promoting a split or a parked board, never copying), and the widget's
-- "open-right" keeps the right split beside current work.
--
-- Plain `luau` gives a required module its own globals, so the real
-- window.luau source is spliced in at the marker (no loader, no copied
-- source):
--   awk 'index($0, "-- @@WINDOW@@")==1 { system("cat window.luau"); next } { print }' \
--     tests/window_test.luau > /tmp/tern-window-test.luau
--   luau /tmp/tern-window-test.luau
-- Run from the repo root.

local checks = 0
local function eq(actual: any, expected: any, label: string)
	checks += 1
	if actual ~= expected then
		error(string.format("FAIL %s: expected %s, got %s", label, tostring(expected), tostring(actual)), 2)
	end
end

-- The window half registers into these; timers are ignored (the dispatch
-- poll is not part of this contract).
local commands: { [string]: any } = {}
local binds: { [string]: string } = {}
local widgets: { [string]: any } = {}
local kv: { [string]: any } = {}
tern = {
	command = function(spec: any)
		commands[spec.id] = spec
	end,
	bind = function(chord: string, action: string)
		binds[chord] = action
	end,
	chrome = {
		widget = function(id: string, spec: any)
			widgets[id] = spec
		end,
	},
	kv = {
		get = function(k: string): any
			return kv[k]
		end,
		set = function(k: string, v: any)
			kv[k] = v
		end,
	},
	timer = function(_ms: number, _fn: any) end,
} :: any

local board_kind = "ticket-board.board"
local next_pane = 100
local next_tab = 10

local function find_pane(w: any, id: number): any
	for _, p in w.panes do
		if p.pane == id then
			return p
		end
	end
	return nil
end

local function pane_count(w: any, tabid: number): number
	local n = 0
	for _, p in w.panes do
		if p.tab == tabid then
			n += 1
		end
	end
	return n
end

local function drop_tab_if_empty(w: any, tabid: number?)
	if tabid == nil then
		return
	end
	for _, t in w.tabs do
		if t.id == tabid then
			if pane_count(w, tabid) == 0 then
				for i, x in w.tabs do
					if x.id == tabid then
						table.remove(w.tabs, i)
						break
					end
				end
			end
			return
		end
	end
end

local function add_tab(w: any, session: number?): any
	next_tab += 1
	local t = { id = next_tab, session = session or 1 }
	table.insert(w.tabs, t)
	return t
end

local function add_pane(w: any, block: string?, tabid: number?): any
	next_pane += 1
	local p = { pane = next_pane, block = block, tab = tabid, title = "", cwd = "", program = "" }
	table.insert(w.panes, p)
	return p
end

-- A small window model: just enough arrangement for the open paths.
local function new_window(): any
	local w: any = { panes = {}, tabs = {}, focused = nil, toasts = {}, new_blocks = {}, switches = {} }
	local cx: any = { cols = 120, rows = 24 }
	cx.session = {}
	cx.sessions = {}
	cx.layout = {}

	function cx:toast(level: string, text: string, sub: string?)
		table.insert(w.toasts, { level = level, text = text, sub = sub })
	end
	function cx:render() end
	function cx:new_block(kind: string, _args: any, how: string?, opts: any): number?
		table.insert(w.new_blocks, { kind = kind, how = how, opts = opts })
		local tabid: number
		if how == "tab" then
			tabid = add_tab(w, 1).id
		else
			local targetid = opts and opts.target or w.focused
			local target = find_pane(w, targetid)
			if target == nil or target.tab == nil then
				return nil
			end
			tabid = target.tab
		end
		local pane = add_pane(w, kind, tabid)
		w.focused = pane.pane
		return pane.pane
	end

	function cx.session:panes(): any
		return w.panes
	end
	function cx.session:focused(): number?
		return w.focused
	end
	function cx.session:tab_of(pane: number): number?
		local p = find_pane(w, pane)
		return p and p.tab
	end
	function cx.session:tabs(): any
		local list = {}
		for _, t in w.tabs do
			table.insert(list, {
				id = t.id,
				session = t.session,
				position = 0,
				pane = w.focused,
				panes = pane_count(w, t.id),
			})
		end
		return list
	end
	function cx.sessions:switch(session: number)
		table.insert(w.switches, session)
	end
	function cx.layout:focus(pane: number)
		w.focused = pane
	end
	function cx.layout:close(pane: number)
		for i, p in w.panes do
			if p.pane == pane then
				table.remove(w.panes, i)
				drop_tab_if_empty(w, p.tab)
				return
			end
		end
	end
	function cx.layout:new_tab(_launch: any, reveal: any): number?
		local t = add_tab(w, 1)
		local p = add_pane(w, nil, t.id)
		if reveal == nil or reveal.focus ~= false then
			w.focused = p.pane
		end
		return p.pane
	end
	function cx.layout:move(pane: number, target: number, _dir: string, reveal: any): boolean
		local p = find_pane(w, pane)
		local tp = find_pane(w, target)
		if p == nil or tp == nil or tp.tab == nil then
			return false
		end
		local older = p.tab
		p.tab = tp.tab
		if reveal == nil or reveal.focus ~= false then
			w.focused = pane
		end
		drop_tab_if_empty(w, older)
		return true
	end
	function cx.layout:unpark(pane: number, reveal: any): (boolean, string?)
		local p = find_pane(w, pane)
		if p == nil then
			return false, "unknown pane"
		end
		local base = find_pane(w, w.focused)
		local tabid
		if base ~= nil and base.tab ~= nil then
			tabid = base.tab
		else
			tabid = add_tab(w, 1).id
		end
		p.parked = nil
		p.tab = tabid
		if reveal ~= nil and reveal.focus ~= false then
			w.focused = pane
		end
		return true
	end
	function cx.layout:move_to_new_tab(pane: number, session: number?, reveal: any): (number?, string?)
		local p = find_pane(w, pane)
		if p == nil then
			return nil, "unknown pane"
		end
		local older = p.tab
		local t = add_tab(w, session or 1)
		p.parked = nil
		p.tab = t.id
		if reveal == nil or reveal.focus ~= false then
			w.focused = pane
		end
		drop_tab_if_empty(w, older)
		return t.id, nil
	end

	w.cx = cx
	return w
end

local function run(id: string, cx: any)
	local command = commands[id]
	if command == nil then
		error("command not registered: " .. id, 2)
	end
	command.run(cx)
end

-- Dispatch the way Tern does: a bound action name or a widget's command.
local function run_action(name: string, cx: any)
	local id = string.match(name, "^plugin%.ticket%-board%.(.+)$")
	if id == nil then
		error("unexpected action: " .. name, 2)
	end
	run(id, cx)
end

-- @@WINDOW@@

-- Bindings: both chord spellings reach the own-tab path.
eq(binds["ctrl+alt+o"], "plugin.ticket-board.open", "ctrl+alt+o opens the board tab")
eq(binds["ctrl+alt+key_o"], "plugin.ticket-board.open", "physical key_o opens the board tab")
eq(type(commands["open"]), "table", "open command registered")
eq(type(commands["open-right"]), "table", "open-right command registered")

-- First open creates one focused board tab; pressing again reuses it.
local w1 = new_window()
run_action(binds["ctrl+alt+o"], w1.cx)
eq(#w1.panes, 1, "open creates one pane")
local board1 = w1.panes[1]
eq(board1.block, board_kind, "open creates a board pane")
eq(#w1.tabs, 1, "open creates one tab")
eq(w1.focused, board1.pane, "open focuses the board")
local pane1, tab1 = board1.pane, board1.tab
run_action(binds["ctrl+alt+o"], w1.cx)
eq(#w1.panes, 1, "second open does not duplicate the pane")
eq(#w1.tabs, 1, "second open does not duplicate the tab")
eq(w1.panes[1].pane, pane1, "repeat press keeps the same board pane")
eq(w1.panes[1].block, board_kind, "repeat press keeps the board kind")
eq(w1.panes[1].tab, tab1, "repeat press keeps the same tab")
eq(w1.focused, pane1, "repeat press reveals the board")
eq(#w1.new_blocks, 1, "repeat press does not open another block")
eq(#w1.toasts, 0, "repeat press is quiet")

-- A board sharing a split is promoted to its own tab; the neighbour stays.
local w2 = new_window()
local work_tab = add_tab(w2, 1)
local work2 = add_pane(w2, nil, work_tab.id)
local board2 = add_pane(w2, board_kind, work_tab.id)
local pane2 = board2.pane
w2.focused = work2.pane
run_action(binds["ctrl+alt+key_o"], w2.cx)
eq(board2.block, board_kind, "promoted pane is still the board")
eq(board2.pane, pane2, "promoted pane keeps its id")
eq(#w2.panes, 2, "promotion moves the pane instead of re-creating it")
eq(board2.tab ~= work_tab.id, true, "split board moves out of the work tab")
eq(#w2.tabs, 2, "split promotion leaves one board tab")
eq(pane_count(w2, board2.tab), 1, "board tab holds only the board")
eq(work2.tab, work_tab.id, "neighbour stays in the work tab")
eq(pane_count(w2, work_tab.id), 1, "work tab is not left with a hole")
eq(w2.focused, board2.pane, "promoted board takes focus")
local promoted_tab = board2.tab
run("open", w2.cx)
eq(#w2.tabs, 2, "repeat open on a promoted board adds no tab")
eq(board2.tab, promoted_tab, "repeat press keeps the promoted tab")
eq(w2.focused, board2.pane, "repeat press re-focuses the promoted board")
eq(pane_count(w2, work_tab.id), 1, "repeat press does not disturb the neighbour")

-- A parked board is unparked into its own focused tab.
local w3 = new_window()
local work_tab3 = add_tab(w3, 1)
local work3 = add_pane(w3, nil, work_tab3.id)
local board3 = add_pane(w3, board_kind, nil)
board3.parked = true
w3.focused = work3.pane
run("open", w3.cx)
eq(board3.parked, nil, "parked board is unparked")
eq(board3.block, board_kind, "unparked pane is still the board")
eq(board3.tab ~= nil, true, "unparked board has a tab")
eq(board3.tab ~= work_tab3.id, true, "unparked board gets its own tab")
eq(pane_count(w3, board3.tab), 1, "unparked board tab holds only the board")
eq(w3.focused, board3.pane, "unparked board takes focus")
eq(work3.tab, work_tab3.id, "work pane survives the unpark")
run("open", w3.cx)
eq(#w3.tabs, 2, "repeat open after unpark adds no tab")
eq(w3.focused, board3.pane, "repeat open re-focuses the unparked board")

-- The widget's Tickets button keeps the right-split path.
eq(type(widgets["open"]), "table", "widget registered")
eq(widgets["open"].name, "Ticket Board", "widget is named")
local rendered = widgets["open"].render(1)
eq(rendered.text, "Tickets", "widget shows Tickets")
eq(rendered.command, "plugin.ticket-board.open-right", "widget clicks the split path")

local w4 = new_window()
local work_tab4 = add_tab(w4, 1)
local work4 = add_pane(w4, nil, work_tab4.id)
w4.focused = work4.pane
run_action(rendered.command, w4.cx)
eq(#w4.panes, 2, "open-right creates the board beside work")
local board4 = w4.panes[2]
eq(board4.block, board_kind, "open-right creates a board pane")
eq(board4.tab, work_tab4.id, "open-right splits inside the work tab")
eq(#w4.tabs, 1, "open-right adds no tab")
eq(pane_count(w4, work_tab4.id), 2, "open-right leaves the board beside work")
eq(w4.focused, board4.pane, "open-right focuses the board")

-- Open-right pulls an existing board back beside the current work pane.
local w5 = new_window()
local work_tab5 = add_tab(w5, 1)
local work5 = add_pane(w5, nil, work_tab5.id)
local board_tab5 = add_tab(w5, 1)
local board5 = add_pane(w5, board_kind, board_tab5.id)
w5.focused = work5.pane
run("open-right", w5.cx)
eq(#w5.panes, 2, "open-right does not duplicate the board")
eq(board5.tab, work_tab5.id, "open-right brings the board beside current work")
eq(pane_count(w5, work_tab5.id), 2, "current tab holds both panes")
eq(#w5.tabs, 1, "the emptied board tab is gone")
eq(w5.focused, board5.pane, "open-right focuses the board")

print(string.format("PASS %d checks", checks))
