--!strict
-- Plain-`luau` tests with a stubbed `tern`: `luau tests/run.luau` from the
-- repo root. The stub keeps files in a table, `mv` really renames in it,
-- and `tern new tab` answers the JSON the dispatch parser expects. The
-- JSON stub only handles flat ticket objects without commas/quotes in
-- values, which is all these tests put in a title.

local model = require("../model")

local checks = 0
local function eq(actual: any, expected: any, label: string)
	checks += 1
	if actual ~= expected then
		error(string.format("FAIL %s: expected %s, got %s", label, tostring(expected), tostring(actual)), 2)
	end
end
local function has(text: string, needle: string, label: string)
	checks += 1
	if not string.find(text, needle, 1, true) then
		error(string.format("FAIL %s: %q not in %q", label, needle, text), 2)
	end
end

-- model, pure
eq(model.next_status("doing"), "review", "cycle doing->review")
eq(model.next_status("done"), "inbox", "cycle wraps done->inbox")
eq(model.next_status("blocked"), "open", "cycle from blocked is open")
eq(model.next_status(nil), "open", "cycle from unknown is open")
eq(model.next_status("draft"), "draft", "cycle cannot leave draft (a approves)")
eq(model.next_id({ { id = "T-001" }, { id = "T-010" }, { id = "junk" } }), "T-011", "next_id past max")
eq(model.next_id({}), "T-001", "next_id on empty")
local blocked: model.Ticket = { status = "review" }
model.toggle_blocked(blocked)
eq(blocked.status, "blocked", "blocked toggles on")
eq(blocked.prev_status, "review", "blocked remembers")
model.toggle_blocked(blocked)
eq(blocked.status, "review", "blocked toggles off to prev")
eq(blocked.prev_status, nil, "prev cleared")
eq(model.clamp_selected(9, 3), 3, "clamp high")
eq(model.clamp_selected(0, 3), 1, "clamp low")
eq(model.clamp_selected(2, 0), 1, "clamp empty")
eq(model.trim("  hi\t "), "hi", "trim")
has(
	model.ticket_markdown({ id = "T-001", title = "X", status = "open", issue = 42 }),
	"GitHub: #42",
	"markdown issue"
)
local grouped = model.grouped({
	{ id = "T-001", status = "doing" },
	{ id = "T-002", status = "open" },
	{ id = "T-003", status = "blocked" },
	{ id = "T-004", status = "weird" },
	{ id = "T-005", status = "doing" },
})
eq(grouped[1].id, "T-002", "grouped: open first")
eq(grouped[2].id, "T-004", "grouped: unknown sits with open")
eq(grouped[3].id, "T-001", "grouped: doing keeps file order")
eq(grouped[4].id, "T-005", "grouped: doing second")
eq(grouped[5].id, "T-003", "grouped: blocked after doing")

-- hand-back section, splice, clearing
local hb_section = model.handback_section({ id = "T-001" }, "/x/handback.py", "/data/tickets.jsonl")
has(hb_section, "tern-ticket-handback:start", "handback markers present")
has(hb_section, "status T-001 review", "handback review command")
has(hb_section, "status T-001 blocked", "handback blocked command")
has(hb_section, "/x/handback.py", "handback helper path")
local spliced = model.splice_handback("# Title\n\nagent notes\n" .. hb_section, model.handback_section({ id = "T-001" }, "/y/handback.py", "/data/tickets.jsonl"))
has(spliced, "agent notes", "splice preserves agent edits")
has(spliced, "/y/handback.py", "splice regenerates section")
eq(string.find(spliced, "/x/handback.py", 1, true), nil, "splice drops stale section")
local hb_ticket: model.Ticket = { status = "review", hb_done = "d", hb_checks = { "c" }, hb_why = "w" }
model.clear_handback(hb_ticket, true)
eq(hb_ticket.hb_done, "d", "clear keeps done when keep_done")
eq(hb_ticket.hb_why, nil, "clear always drops why")
model.clear_handback(hb_ticket, false)
eq(hb_ticket.hb_done, nil, "clear drops done")
eq(hb_ticket.hb_checks, nil, "clear drops checks")

-- stubbed tern
local files: { [string]: string } = {
	["/data/tickets.jsonl"] = table.concat({
		'{"id":"T-001","title":"First","status":"doing","priority":"P0"}',
		'{"id":"T-002","title":"Second","status":"open","priority":"P1"}',
		'{"id":"T-010","title":"Tenth","status":"review","priority":"P2","issue":42}',
	}, "\n") .. "\n",
}
local runs: { { string } } = {}

local function encode(value: any): string
	local keys = { "id", "title", "status", "priority", "project", "milestone", "issue", "tab", "pane", "prev_status", "agent", "cwd", "raw", "labels", "after", "description", "scope", "acceptance", "steps", "approved_at", "created_at", "draft_title", "draft_scope", "draft_acceptance", "draft_project", "draft_priority", "draft_milestone", "draft_type", "draft_labels", "draft_questions", "draft_confirmed", "draft_at", "draft_base", "research", "sources", "researched_at", "hb_done", "hb_checks", "hb_why", "hb_at" }
	local array_keys: { [string]: boolean } = {
		hb_checks = true, draft_acceptance = true, draft_labels = true,
		draft_questions = true, draft_confirmed = true, labels = true,
		after = true, acceptance = true, steps = true, sources = true,
	}
	local parts: { string } = {}
	for _, k in keys do
		local v = value[k]
		if v ~= nil then
			if array_keys[k] then
				local items: { string } = {}
				for _, c in v do
					table.insert(items, string.format("%q", c))
				end
				table.insert(parts, string.format("%q:[%s]", k, table.concat(items, ",")))
			elseif type(v) == "number" then
				table.insert(parts, string.format("%q:%d", k, v))
			else
				table.insert(parts, string.format("%q:%q", k, tostring(v)))
			end
		end
	end
	return "{" .. table.concat(parts, ",") .. "}"
end

local function decode(text: string): { [string]: any }
	local out: { [string]: any } = {}
	for _, array_key in { "hb_checks", "draft_acceptance", "draft_labels", "draft_questions", "draft_confirmed", "labels", "after", "acceptance", "steps", "sources" } do
		local arr = string.match(text, '"' .. array_key .. '"%s*:%s*%[(.-)%]')
		if arr ~= nil then
			local items: { string } = {}
			for s in string.gmatch(arr, '"(.-)"') do
				table.insert(items, s)
			end
			out[array_key] = items
		end
	end
	for k, raw in string.gmatch(text, '"(.-)"%s*:%s*([^,}]+)') do
		if out[k] == nil then
			local v = model.trim(raw)
			if string.sub(v, 1, 1) == '"' then
				out[k] = string.match(v, '^"(.*)"$')
			else
				out[k] = tonumber(v)
			end
		end
	end
	return out
end

local function node(k: string, props: any, children: any): any
	return { k = k, p = props or {}, c = children or {} }
end

-- kv + timer stubs: dispatch polls kv for the window half's result.
local kv_store: { [string]: any } = {}
local timers: { (any) -> () } = {}
local fake_now = 0
local function flush_timers()
	local guard = 0
	while #timers > 0 and guard < 200 do
		guard += 1
		fake_now += 600
		local fn = table.remove(timers, 1) :: (any) -> ()
		fn(nil)
	end
end

-- luau-lsp is fine with the real types; the stub only needs the shape.
local tern_stub: any = {
	plugin = { data = "/data", dir = "/plugin" },
	json = { encode = encode, decode = decode },
	fs = {
		read = function(path: string): string
			local content = files[path]
			if content == nil then
				error("no such file: " .. path)
			end
			return content
		end,
		write = function(path: string, text: string)
			files[path] = text
		end,
		exists = function(path: string): boolean
			return files[path] ~= nil
		end,
	},
	process = {
		run = function(argv: { string }, _opts: any, cb: (any, any) -> ())
			table.insert(runs, argv)
			if argv[1] == "mv" then
				files[argv[4]] = files[argv[3]]
				files[argv[3]] = nil
				cb({ status = 0, stdout = "", stderr = "" }, nil)
			elseif argv[1] == "tern" then
				cb({ status = 0, stdout = '{"tab":4242,"pane":99}', stderr = "" }, nil)
			else
				cb({ status = 1, stdout = "", stderr = "unexpected argv" }, nil)
			end
		end,
	},
	ui = {
		text = function(spans: any): any
			return node("text", { spans = spans })
		end,
		row = function(children: any, props: any): any
			return node("row", props, children)
		end,
		col = function(children: any, props: any): any
			return node("col", props, children)
		end,
		badge = function(t: string, tone: string): any
			return node("badge", { t = t, tone = tone })
		end,
		button = function(text: string?, props: any): any
			return node("button", { text = text, props = props })
		end,
		span = function(t: string, s: string?): any
			return { t = t, s = s }
		end,
		stats = function(items: any): any
			return node("stats", { items = items })
		end,
		section = function(head: any, children: any): any
			return node("section", { head = head }, children)
		end,
		card = function(head: any, children: any, props: any): any
			local p: any = props or {}
			p.head = head
			return node("card", p, children)
		end,
		table = function(cols: any, rows: any, opts: any): any
			return node("table", { cols = cols, opts = opts }, rows)
		end,
		kv = function(items: any): any
			return node("kv", { items = items })
		end,
		rule = function(label: any): any
			return node("rule", { label = label })
		end,
		el = function(tag: string, props: any, children: any): any
			return node(tag, props, children)
		end,
		node = function(kind: string, props: any, children: any): any
			return node(kind, props, children)
		end,
	},
	block = {},
	kv = {
		get = function(k: string): any
			return kv_store[k]
		end,
		set = function(k: string, v: any)
			kv_store[k] = v
		end,
	},
	timer = function(_ms: number, fn: (any) -> ()): any
		table.insert(timers, fn)
		return {}
	end,
	now = function(): number
		return fake_now
	end,
	pane = {
		list = function(): any
			return { { pane = 1 } }
		end,
	},
	sha256 = function(s: string): string
		local sum = 0
		for i = 1, #s do
			sum = (sum + string.byte(s, i) * i) % 1000000007
		end
		return tostring(sum)
	end,
} :: any

local captured: any = nil
tern_stub.block.define = function(_id: string, def: any)
	captured = def
end

require("../board").define(tern_stub)

local cx: any = {
	pane = 1,
	cols = 120,
	rows = 24,
	toasts = {},
}
function cx:toast(level: string, text: string, sub: string?)
	table.insert(self.toasts, level .. ":" .. text .. ":" .. (sub or ""))
end
function cx:render() end

local function key(state: any, name: string, text: string?, ctrl: boolean?)
	return captured.key(state, { name = name, text = text, ctrl = ctrl or false, alt = false, shift = false, meta = false }, cx)
end

local function type_text(state: any, s: string)
	for i = 1, #s do
		local ch = string.sub(s, i, i)
		key(state, string.lower(ch), ch)
	end
end

local function saved_json(): string
	return files["/data/tickets.jsonl"]
end

local state = captured.init(cx, {}, nil)
eq(#state.tickets, 3, "loaded 3 tickets")

-- Display order is grouped by status: T-002 open, T-001 doing, T-010 review.
local function by_id(st: any, id: string): any
	for _, t in st.tickets do
		if t.id == id then
			return t
		end
	end
	error("no ticket " .. id)
end
local function goto_id(st: any, id: string)
	for i, t in model.grouped(st.tickets) do
		if t.id == id then
			st.selected = i
			return
		end
	end
	error("no display row " .. id)
end
local function ticket_at_selection(st: any): any
	return model.grouped(st.tickets)[st.selected]
end

-- navigation clamps at both ends of the grouped list
eq(ticket_at_selection(state).id, "T-002", "first row is the open ticket")
key(state, "down")
eq(ticket_at_selection(state).id, "T-001", "down moves in display order")
key(state, "j")
eq(ticket_at_selection(state).id, "T-010", "j moves")
key(state, "j")
eq(ticket_at_selection(state).id, "T-010", "j clamps at bottom")
key(state, "k")
eq(ticket_at_selection(state).id, "T-001", "k moves")
key(state, "up")
eq(ticket_at_selection(state).id, "T-002", "up moves")
key(state, "up")
eq(ticket_at_selection(state).id, "T-002", "up clamps at top")

-- status cycle and blocked toggle persist, selection stays on the ticket
goto_id(state, "T-001")
key(state, "s")
eq(by_id(state, "T-001").status, "review", "s cycles doing->review")
eq(ticket_at_selection(state).id, "T-001", "selection follows the ticket")
has(saved_json(), '"status":"review"', "cycle persisted")
key(state, "b")
eq(by_id(state, "T-001").status, "blocked", "b blocks")
has(saved_json(), '"prev_status":"review"', "prev persisted")
key(state, "b")
eq(by_id(state, "T-001").status, "review", "b unblocks to prev")
key(state, "d", nil, true)
eq(by_id(state, "T-001").status, "done", "ctrl+d done")

-- new ticket by typing
key(state, "n")
eq(state.mode, "new", "n enters new mode")
type_text(state, "New idea")
key(state, "backspace")
key(state, "a", "a")
key(state, "enter")
eq(state.mode, nil, "enter commits")
eq(#state.tickets, 4, "ticket appended")
eq(by_id(state, "T-011").status, "inbox", "new starts in inbox")
eq(ticket_at_selection(state).id, "T-011", "selection follows new ticket into inbox group")

-- edit, and esc cancels
key(state, "e")
eq(state.draft, "New idea", "e drafts current title")
key(state, "escape")
eq(state.mode, nil, "esc cancels edit")
eq(by_id(state, "T-011").title, "New idea", "cancel keeps title")
key(state, "e")
for _ = 1, 20 do
	key(state, "backspace")
end
type_text(state, "Renamed")
key(state, "tab", nil)
key(state, "enter")
eq(by_id(state, "T-011").title, "Renamed", "edit persisted in state")
has(saved_json(), '"title":"Renamed"', "edit persisted to file")

-- dispatch: writes the md once, asks the window half (kv intent) to open
-- the agent tab without focus, remembers the pane id + doing.
-- (inbox is gated: manual s -> open first, no draft involved)
goto_id(state, "T-011")
key(state, "enter")
has(state.message or "", "not approved", "inbox dispatch is gated")
key(state, "s")
key(state, "enter")
local md = files["/data/T-011.md"]
eq(type(md), "string", "dispatch wrote markdown")
has(md :: string, "# T-011: Renamed", "markdown headed by ticket")
has(md :: string, "tern-ticket-handback:start", "dispatch md carries hand-back section")
local intent = kv_store["dispatch-intent"]
eq(type(intent), "table", "dispatch left a kv intent for the window half")
eq(intent.ticket, "T-011", "intent names the ticket")
eq(intent.md, "/data/T-011.md", "intent names the md file")
eq(intent.kind, "impl", "intent kind is impl")
eq(intent.agent, "omp", "intent agent defaults to omp")
-- simulate the window half opening the tab focus-free and answering
kv_store["dispatch-intent"] = nil
kv_store["dispatch-result"] = { ticket = "T-011", pane = 4242 }
flush_timers()
eq(by_id(state, "T-011").status, "doing", "dispatch starts work")
eq(by_id(state, "T-011").pane, 4242, "pane id remembered")
has(saved_json(), '"pane":4242', "pane id persisted")
files["/data/T-011.md"] = "agent edits"
goto_id(state, "T-011")
key(state, "enter")
has(files["/data/T-011.md"], "agent edits", "re-dispatch keeps agent edits")
has(files["/data/T-011.md"], "tern-ticket-handback:start", "re-dispatch regenerates hand-back section")
kv_store["dispatch-result"] = { ticket = "T-011", pane = 4242 }
flush_timers()
-- dispatch that never answers times out and says so (status not persisted)
goto_id(state, "T-002")
key(state, "enter")
flush_timers()
has(state.message or "", "did not open", "silent window half times out loudly")

-- table row select (and activate would dispatch, covered by Enter above)
captured.event(state, { ev = "select", item = "T-002" }, cx)
eq(ticket_at_selection(state).id, "T-002", "table select moves selection")

-- clicking the detail-card buttons does what the keys do
captured.event(state, { ev = "action", act = "cycle" }, cx)
eq(by_id(state, "T-002").status, "doing", "Status button cycles selected")
captured.event(state, { ev = "action", act = "block", item = "T-010" }, cx)
eq(by_id(state, "T-010").status, "blocked", "row menu blocks its row")
eq(ticket_at_selection(state).id, "T-010", "row menu selects its row")
captured.event(state, { ev = "action", act = "new" }, cx)
eq(state.mode, "new", "New button enters new mode")
key(state, "escape")

-- draft pipeline: capture -> d (draft agent) -> agent writes draft -> c+a approve
key(state, "n")
type_text(state, "Draft me")
key(state, "enter")
eq(ticket_at_selection(state).id, "T-012", "capture lands selected in inbox")
eq(by_id(state, "T-012").raw, "Draft me", "raw thought preserved verbatim")
key(state, "d")
local draft_intent = kv_store["dispatch-intent"]
eq(type(draft_intent), "table", "draft dispatch leaves intent")
eq(draft_intent.kind, "draft", "draft intent kind")
eq(by_id(state, "T-012").status, "inbox", "draft dispatch does not change status")
has(files["/data/T-012.md"], "draft T-012", "draft md names the draft command")
has(files["/data/T-012.md"], "/plugin/handback.py", "draft md names the helper")
kv_store["dispatch-intent"] = nil
kv_store["dispatch-result"] = { ticket = "T-012", pane = 555 }
flush_timers()
eq(by_id(state, "T-012").pane, 555, "draft pane recorded")
-- agent writes its proposal via handback draft (simulated store write)
local draft_base = tern_stub.sha256("Draft me")
local draft_line = '{"id":"T-012","title":"Draft me","status":"draft","raw":"Draft me",'
	.. '"draft_title":"Draft me properly","draft_scope":"Ask: Draft me","draft_acceptance":["it works"],'
	.. '"draft_project":"tern-ticket","draft_base":"' .. draft_base .. '"}'
local swapped = false
files["/data/tickets.jsonl"] = string.gsub(saved_json(), '"id":"T%-012"[^\n]*', function(_m)
	swapped = true
	return draft_line
end)
eq(swapped, true, "fixture swapped the T-012 line")
flush_timers()
eq(by_id(state, "T-012").status, "draft", "auto-reload lands the draft")
goto_id(state, "T-012")
key(state, "c")
eq(by_id(state, "T-012").draft_confirmed[1], "project", "c confirms the project guess")
key(state, "a")
local approved = by_id(state, "T-012")
eq(approved.status, "open", "approve moves draft -> open")
eq(approved.title, "Draft me properly", "approve applies draft title")
eq(approved.project, "tern-ticket", "approve applies confirmed project")
eq(approved.draft_title, nil, "approve clears draft fields")
eq(approved.approved_at ~= nil, true, "approve stamps approved_at")
eq(approved.checkpoints[#approved.checkpoints].kind, "approved", "approve writes checkpoint")
-- stale draft refuses approval
local t002 = by_id(state, "T-002")
t002.status = "draft"
t002.draft_title = "Stale"
t002.draft_base = "bogus"
goto_id(state, "T-002")
key(state, "a")
has(state.message or "", "stale or unbased", "stale draft refuses approval")
eq(by_id(state, "T-002").status, "draft", "refused approval leaves status")
-- guards: b and double-click cannot bypass the approval gate
key(state, "b")
eq(by_id(state, "T-002").status, "draft", "block cannot bypass draft")
kv_store["dispatch-intent"] = nil
captured.event(state, { ev = "activate", item = "T-002" }, cx)
eq(kv_store["dispatch-intent"], nil, "double-click cannot dispatch a draft")
-- e edits the proposal, not the canonical title
key(state, "e")
eq(state.mode, "draft-title", "e edits the draft title")
type_text(state, "X")
key(state, "enter")
eq(by_id(state, "T-002").draft_title, "StaleX", "draft title edit persists")
eq(by_id(state, "T-002").title, "Second", "canonical title untouched")
-- an unbased draft (no draft_base at all) also refuses
by_id(state, "T-002").draft_base = nil
goto_id(state, "T-002")
key(state, "a")
has(state.message or "", "stale or unbased", "missing base refuses approval")
-- restore T-002 for the auto-reload fixture below
local t002r = by_id(state, "T-002")
t002r.status = "doing"
t002r.draft_title = nil
t002r.draft_base = nil
t002.status = "doing"
t002.draft_title = nil
t002.draft_base = nil

-- auto-reload: an external write (agent hand-back) lands without pressing r
goto_id(state, "T-010")
local external = string.gsub(saved_json(), '"id":"T%-002"[^\n]*', function(_m)
	return '"id":"T-002","title":"Second","status":"review","priority":"P1","hb_done":"agent claims done"'
end)
eq(external ~= saved_json(), true, "external fixture changed the T-002 line")
files["/data/tickets.jsonl"] = external
flush_timers()
eq(by_id(state, "T-002").status, "review", "auto-reload picks up hand-back")
eq(by_id(state, "T-002").hb_done, "agent claims done", "auto-reload carries hb fields")
eq(ticket_at_selection(state).id, "T-010", "auto-reload preserves selection by id")

-- reload picks up the file as saved
key(state, "r")
eq(#state.tickets, 5, "reload keeps 5")

-- view renders and shows the draft in the dock while typing
local function flatten(n: any, out: { string })
	if type(n) ~= "table" then
		return
	end
	if type(n.t) == "string" and type(n.s) == "string" then
		table.insert(out, n.t)
	end
	if type(n.badge) == "table" and type(n.badge.text) == "string" then
		table.insert(out, n.badge.text)
	end
	for k, v in n do
		if k ~= "t" and k ~= "badge" then
			flatten(v, out)
		end
	end
end
local texts: { string } = {}
local main_view = captured.view(state, cx).main
flatten(main_view, texts)
local main_text = table.concat(texts, " ")
has(main_text, "T-011", "view lists tickets in tables")
has(main_text, "Renamed", "detail card shows selected title")
has(main_text, "Doing", "stats row labels present")
has(main_text, "Open", "group sections present")
key(state, "n")
type_text(state, "Drafty")
texts = {}
flatten(captured.view(state, cx).dock, texts)
has(table.concat(texts, " "), "Drafty", "dock shows draft")
key(state, "escape")

-- responsive: narrow panes (right split) stack instead of squeezing
local function has_kind(n: any, kind: string): boolean
	if type(n) ~= "table" then
		return false
	end
	if n.k == kind then
		return true
	end
	for _, v in n do
		if has_kind(v, kind) then
			return true
		end
	end
	return false
end
eq(has_kind(captured.view(state, cx).main, "stats"), true, "wide view uses stats tiles")
local narrow_main = captured.view(state, { cols = 40 }).main
eq(has_kind(narrow_main, "stats"), false, "narrow view drops stats tiles")
texts = {}
flatten(narrow_main, texts)
has(table.concat(texts, " "), "Draft", "narrow stats line still names every group")
has(table.concat(texts, " "), "T-012", "narrow view still lists tickets")
-- edge widths: 84 wide, 83 narrow; exact one-line stats; tiny dock hint
eq(has_kind(captured.view(state, { cols = 84 }).main, "stats"), false, "cols=84 splits but stats stay one line")
eq(has_kind(captured.view(state, { cols = 100 }).main, "stats"), false, "cols=100 uses the stats line (tiles would wrap)")
eq(has_kind(captured.view(state, { cols = 100 }).main, "kv"), true, "cols=100 uses kv-inline stats")
eq(has_kind(captured.view(state, { cols = 83 }).main, "stats"), false, "cols=83 is narrow")
local function text_nodes(n: any, out: { string })
	if type(n) ~= "table" then
		return
	end
	if n.k == "text" and type(n.p) == "table" and type(n.p.spans) == "table" then
		local parts: { string } = {}
		for _, span in n.p.spans do
			if type(span) == "table" and span.t ~= nil then
				table.insert(parts, span.t)
			end
		end
		table.insert(out, table.concat(parts))
	end
	for _, v in n do
		text_nodes(v, out)
	end
end
local all_texts: { string } = {}
text_nodes(narrow_main, all_texts)
local expected_line = "Inbox 0 · Draft 0 · Open 1 · Doing 1 · Blocked 1 · Review 1 · Done 1"
local found_line = false
for _, t in all_texts do
	if t == expected_line then
		found_line = true
	end
end
eq(found_line, true, "narrow stats line is exact")
texts = {}
flatten(captured.view(state, { cols = 40 }).dock, texts)
local tiny_dock = table.concat(texts, " ")
has(tiny_dock, "n new", "tiny dock keeps essentials")
eq(string.find(tiny_dock, "reload", 1, true), nil, "tiny dock drops the long hint")
-- Space toggles the full-width detail overlay; Esc closes it
eq(captured.view(state, cx).layer, nil, "overlay closed by default")
key(state, "space")
eq(state.detail_open, true, "space opens detail overlay")
eq(has_kind(captured.view(state, cx).layer, "overlay"), true, "overlay layer renders")
key(state, "escape")
eq(state.detail_open, false, "esc closes detail overlay")
eq(captured.view(state, cx).layer, nil, "overlay gone after esc")

print(string.format("PASS %d checks", checks))
