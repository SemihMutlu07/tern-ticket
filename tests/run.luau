--!strict
-- Plain-`luau` tests with a stubbed `tern`: `luau tests/run.luau` from the
-- repo root. The stub keeps files in a table and applies single-row saves. The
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
local function absent(text: string, needle: string, label: string)
	checks += 1
	if string.find(text, needle, 1, true) then
		error(string.format("FAIL %s: %q unexpectedly in %q", label, needle, text), 2)
	end
end
local function count(text: string, needle: string): number
	local n = 0
	local pos = 1
	while true do
		local first, last = string.find(text, needle, pos, true)
		if first == nil then
			return n
		end
		n += 1
		pos = last + 1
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

-- dispatch markdown: one managed body, only the active kind's instructions,
-- and human text outside the markers survives every re-dispatch.
local dispatch_opts = { helper = "/plugin/handback.py", store = "/data/tickets.jsonl", projects = { "tern-ticket" } }
local flow: model.Ticket = {
	id = "T-040",
	title = "Approved title",
	status = "open",
	raw = "raw ask",
	description = "why this exists",
	scope = "Approved scope",
	acceptance = { "it works" },
	labels = { "kind:bug" },
}
local draft_md = model.dispatch_markdown(nil, flow, dispatch_opts, "draft")
has(draft_md, "# T-040: Approved title", "fresh draft has the current title")
has(draft_md, "Do NOT implement", "fresh draft carries the draft contract")
has(draft_md, "draft T-040", "fresh draft names the draft command")
local noted_draft = draft_md .. "\nHuman note: keep me\n"
local research_md = model.dispatch_markdown(noted_draft, flow, dispatch_opts, "research")
has(research_md, "Research — ground", "research replaces the draft instructions")
absent(research_md, "Do NOT implement", "research removes the draft contract")
absent(research_md, "draft T-040", "research removes the draft command")
has(research_md, "Human note: keep me", "research keeps human notes")
local impl_md = model.dispatch_markdown(research_md, flow, dispatch_opts, "impl")
absent(impl_md, "Research — ground", "impl removes stale research instructions")
absent(impl_md, "Do NOT implement", "impl removes stale draft instructions")
absent(impl_md, "draft T-040", "impl removes the obsolete draft command")
has(impl_md, "Hand-back — run this", "impl writes the hand-back contract")
has(impl_md, "- Status: open", "impl regenerates the status")
has(impl_md, "Approved scope", "impl regenerates the approved scope")
has(impl_md, "Human note: keep me", "impl keeps human notes")
flow.scope = "New scope after review"
local rescoped = model.dispatch_markdown(impl_md, flow, dispatch_opts, "impl")
has(rescoped, "New scope after review", "re-dispatch picks up the updated scope")
absent(rescoped, "Approved scope", "re-dispatch replaces the old scope")
local redraft = model.dispatch_markdown(rescoped, flow, dispatch_opts, "draft")
has(redraft, "Do NOT implement", "redraft restores the draft contract")
absent(redraft, "Hand-back — run this", "redraft removes the impl hand-back")
absent(redraft, "Research — ground", "redraft removes stale research")
has(redraft, "New scope after review", "redraft keeps the current scope")
has(redraft, "Human note: keep me", "redraft keeps human notes")
local repeated = model.dispatch_markdown(redraft, flow, dispatch_opts, "draft")
eq(count(repeated, model.DRAFT_START), 1, "repeated draft has one managed draft section")
eq(count(repeated, model.DRAFT_END), 1, "repeated draft closes it once")
has(repeated, "Human note: keep me", "repeated draft keeps human notes")
-- a pre-managed (legacy) file is migrated: current fields win, notes stay
local legacy = "# T-040: Old title\n\n- Status: inbox\n- Priority: P2\n\n## Scope\n\n\n## Notes\n\nkeep this note\n"
local migrated = model.dispatch_markdown(legacy, flow, dispatch_opts, "impl")
has(migrated, "# T-040: Approved title", "legacy migration writes the current title")
has(migrated, "- Status: open", "legacy migration writes the current status")
absent(migrated, "- Status: inbox", "legacy migration drops the old status")
absent(migrated, "# T-040: Old title", "legacy migration drops the old title")
has(migrated, "New scope after review", "legacy migration writes the current scope")
has(migrated, "keep this note", "legacy migration keeps user notes")
local grouped = model.grouped({
	{ id = "T-001", status = "doing", priority = "P1" },
	{ id = "T-002", status = "open", priority = "P2" },
	{ id = "T-003", status = "blocked" },
	{ id = "T-004", status = "weird", priority = "P0" },
	{ id = "T-005", status = "doing", priority = "P0" },
})
eq(grouped[1].id, "T-003", "grouped: blocked before doing")
eq(grouped[2].id, "T-005", "grouped: doing P0 sorted first")
eq(grouped[3].id, "T-001", "grouped: doing P1 second")
eq(grouped[4].id, "T-004", "grouped: unknown sits with open (P0 first)")
eq(grouped[5].id, "T-002", "grouped: open P2 after P0")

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
	local keys = { "id", "title", "status", "priority", "project", "milestone", "issue", "tab", "pane", "prev_status", "agent", "cwd", "raw", "labels", "after", "description", "scope", "acceptance", "steps", "approved_at", "created_at", "draft_title", "draft_scope", "draft_acceptance", "draft_project", "draft_priority", "draft_milestone", "draft_type", "draft_labels", "draft_questions", "draft_confirmed", "draft_at", "draft_base", "research", "sources", "researched_at", "hb_done", "hb_checks", "hb_why", "hb_at", "visual", "before_png", "proposal_png", "after_png", "preserve", "revision_note" }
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
			elseif type(v) == "boolean" then
				table.insert(parts, string.format("%q:%s", k, if v then "true" else "false"))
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
			elseif v == "true" then
				out[k] = true
			elseif v == "false" then
				out[k] = false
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

local read_paths: { string } = {}
local read_limits: { number? } = {}

-- luau-lsp is fine with the real types; the stub only needs the shape.
local tern_stub: any = {
	plugin = { data = "/data", dir = "/plugin" },
	json = { encode = encode, decode = decode },
	fs = {
		read = function(path: string, max_bytes: number?): string
			table.insert(read_paths, path)
			table.insert(read_limits, max_bytes)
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
			if argv[5] == "board-save" then
				local line = _opts.stdin
				local id = decode(line).id
				local rows = {}
				local found = false
				for row in string.gmatch(files[argv[4]], "[^\n]+") do
					if decode(row).id == id then
						row = line
						found = true
					end
					table.insert(rows, row)
				end
				if not found then
					table.insert(rows, line)
				end
				files[argv[4]] = table.concat(rows, "\n") .. "\n"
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
local blob_calls: { { bytes: string, mime: string } } = {}
function cx:blob(bytes: string, mime: string): string
	table.insert(blob_calls, { bytes = bytes, mime = mime })
	return "blob-" .. tostring(#blob_calls)
end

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

-- Display order is attention-first: T-010 review, T-001 doing, T-002 open.
local function by_id(st: any, id: string): any
	for _, t in st.tickets do
		if t.id == id then
			return t
		end
	end
	error("no ticket " .. id)
end
local function visible_list(st: any): { any }
	local out = {}
	for _, t in st.tickets do
		local s = model.GROUPS[model.status_rank(t.status)]
		local ok = true
		if st.status_filter ~= nil then
			ok = s == st.status_filter
		elseif st.view == "my" then
			ok = s == "review" or s == "blocked" or s == "doing" or s == "open"
		elseif st.view == "inbox" then
			ok = s == "inbox" or s == "draft"
		elseif st.view == "project" then
			ok = t.project ~= nil and t.project ~= "" and (st.project_filter == nil or t.project == st.project_filter)
		end
		if ok then
			table.insert(out, t)
		end
	end
	return model.grouped(out)
end
local function goto_id(st: any, id: string)
	for i, t in visible_list(st) do
		if t.id == id then
			st.selected = i
			return
		end
	end
	error("no display row " .. id)
end
local function ticket_at_selection(st: any): any
	return visible_list(st)[st.selected]
end

-- navigation clamps at both ends of the grouped list
eq(ticket_at_selection(state).id, "T-010", "first row is the review ticket")
key(state, "down")
eq(ticket_at_selection(state).id, "T-001", "down moves in display order")
key(state, "j")
eq(ticket_at_selection(state).id, "T-002", "j moves")
key(state, "j")
eq(ticket_at_selection(state).id, "T-002", "j clamps at bottom")
key(state, "k")
eq(ticket_at_selection(state).id, "T-001", "k moves")
key(state, "up")
eq(ticket_at_selection(state).id, "T-010", "up moves")
key(state, "up")
eq(ticket_at_selection(state).id, "T-010", "up clamps at top")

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
state.view = "all" -- a draft is hidden from My issues; the gate test needs it selected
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
state.view = "my"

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

-- a hand-back that clears the last pending revision note also clears the
-- gate message that said approval waits for a fresh proposal.
state.message = "revision pending — press d to redraft; approval is blocked until the fresh proposal lands"
local external_note = string.gsub(external, '"hb_done":"agent claims done"', '"hb_done":"agent claims done","revision_note":"Make it blue"')
files["/data/tickets.jsonl"] = external_note
flush_timers()
eq(state.message ~= nil, true, "pending revision keeps the gate message")
files["/data/tickets.jsonl"] = external
flush_timers()
eq(state.message, nil, "fresh hand-back clears the stale revision message")
state.message = nil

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
	if type(n.p) == "table" and type(n.p.text) == "string" then
		table.insert(out, n.p.text)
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
eq(has_kind(captured.view(state, cx).main, "stats"), false, "wide view replaced wrapped stats tiles with compact filter strip")
local narrow_main = captured.view(state, { cols = 40 }).main
eq(has_kind(narrow_main, "stats"), false, "narrow view has no stats tiles")
texts = {}
flatten(narrow_main, texts)
has(table.concat(texts, " "), "Draft", "narrow stats line still names every group")
has(table.concat(texts, " "), "T-012", "narrow view still lists tickets")

-- views are filters over the same store; the old table stays as All issues
eq(state.view, "my", "starts on My issues")
texts = {}
flatten(captured.view(state, cx).main, texts)
local my_text = table.concat(texts, " ")
eq(string.find(my_text, "T-002", 1, true) ~= nil, true, "review ticket is in My issues")
eq(string.find(my_text, "T-001", 1, true), nil, "done ticket is hidden from My issues")
key(state, "v")
eq(state.view, "inbox", "v cycles to Inbox")
key(state, "v")
eq(state.view, "project", "v cycles to Projects")
by_id(state, "T-011").project = "other"
key(state, "p")
eq(state.project_filter, "other", "p picks the first project")
texts = {}
flatten(captured.view(state, cx).main, texts)
local project_text = table.concat(texts, " ")
eq(string.find(project_text, "T-011", 1, true) ~= nil, true, "project view shows its ticket")
eq(string.find(project_text, "T-012", 1, true), nil, "project view hides another project's ticket")
key(state, "p")
eq(state.project_filter, "tern-ticket", "p advances the project filter")
key(state, "p")
eq(state.project_filter, nil, "p wraps back to every project")
captured.event(state, { ev = "action", act = "view-inbox" }, cx)
eq(state.view, "inbox", "nav button switches view")
key(state, "v")
key(state, "v")
eq(state.view, "all", "views cycle on to All issues")
key(state, "v")
eq(state.view, "my", "views cycle back to My issues")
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
local expected_line = "Review 1 · Blocked 1 · Doing 1 · Open 1 · Draft 0 · Inbox 0 · Done 1"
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

local current = ticket_at_selection(state)
local prior = current.status
current.resume = { last = "Read the evidence", next = "Choose a layout", session = "ses_abc" }
texts = {}
flatten(captured.view(state, { cols = 40 }).main, texts)
has(table.concat(texts, " "), "Choose a layout", "next action visible in a narrow split")
texts = {}
flatten(captured.view(state, { cols = 60 }).dock, texts)
has(table.concat(texts, " "), "Choose a layout", "next action stays visible below a long list")
key(state, "g")
eq(kv_store["resume-intent"].session, "ses_abc", "resume navigates to the linked conversation")
eq(current.status, prior, "resume does not approve or dispatch")
key(state, "o")
eq(current.agent, "opencode", "switch dispatch runner")
key(state, "o")
eq(current.agent, "omp", "switch back to omp")

-- visual workflow: opt-in draft, cached selected images, revision gate,
-- approval retaining visual metadata, and before/after on review.
local visual: any = { id = "T-030", title = "Visual ask", status = "inbox", raw = "Visual ask" }
table.insert(state.tickets, visual)
state.view = "all"
state.project_filter = nil
goto_id(state, "T-030")

local orig_draft_section = model.draft_section
local seen_draft: any = nil
local seen_visual_flag: any = "unset"
model.draft_section = function(t: any, helper: any, store: any, projects: any, visual_flag: any)
	seen_draft = t
	seen_visual_flag = visual_flag
	return orig_draft_section(t, helper, store, projects)
end
captured.event(state, { ev = "action", act = "visual-draft" }, cx)
model.draft_section = orig_draft_section
eq(seen_draft.id, "T-030", "visual draft hands the ticket to model.draft_section")
eq(seen_draft.visual, true, "agent prompt sees visual=true before launch")
eq(seen_visual_flag, nil, "model.draft_section signature is unchanged")
local vintent = kv_store["dispatch-intent"]
eq(type(vintent), "table", "visual draft leaves a dispatch intent")
eq(vintent.kind, "draft", "visual draft uses the normal draft kind")
eq(vintent.ticket, "T-030", "visual draft intent names the ticket")
eq(by_id(state, "T-030").status, "inbox", "visual draft does not change status")
eq(type(files["/data/T-030.md"]), "string", "visual draft wrote the prompt file")
has(files["/data/T-030.md"], "Draft — visual proposal first", "prompt carries the visual draft contract")
has(files["/data/T-030.md"], "--proposal", "prompt asks for a proposal screenshot")
kv_store["dispatch-intent"] = nil
kv_store["dispatch-result"] = { ticket = "T-030", pane = 777 }
flush_timers()
visual = by_id(state, "T-030")
eq(visual.pane, 777, "visual draft pane recorded")
eq(visual.visual, true, "visual flag persists after the tab opens")
has(saved_json(), '"visual":true', "visual flag saved in the row")

local before_d = string.rep("a", 64)
local proposal_d = string.rep("b", 64)
local after_d = string.rep("c", 64)
files["/data/visuals/" .. before_d .. ".png"] = "BEFORE"
files["/data/visuals/" .. proposal_d .. ".png"] = "PROPOSAL"
files["/data/visuals/" .. after_d .. ".png"] = "AFTER"
visual.status = "draft"
visual.draft_title = "Visual ask accepted"
visual.draft_scope = "Ask: Visual ask"
visual.draft_acceptance = { "the proposal matches the before shot" }
visual.draft_base = tern_stub.sha256("Visual ask")
visual.before_png = before_d
visual.proposal_png = proposal_d
visual.preserve = "Keep the nav"
visual.revision_note = nil

local function collect_images(n: any, out: { any })
	if type(n) ~= "table" then
		return
	end
	if n.k == "image" then
		table.insert(out, n)
	end
	for k, v in n do
		if k ~= "p" then
			collect_images(v, out)
		end
	end
end

table.clear(blob_calls)
table.clear(read_paths)
table.clear(read_limits)
texts = {}
local visual_main = captured.view(state, cx).main
flatten(visual_main, texts)
local visual_text = table.concat(texts, " ")
has(visual_text, "Visual · proposal not applied", "draft card marks the proposal unapplied")
has(visual_text, "Preserve", "preserve text is labelled")
has(visual_text, "Keep the nav", "preserve text is shown")
local imgs: { any } = {}
collect_images(visual_main, imgs)
eq(#imgs, 2, "draft shows before and proposal images")
eq(imgs[1].p.alt, "Before — T-030", "before image has an accessible name")
eq(imgs[2].p.alt, "Proposal — T-030", "proposal image has an accessible name")
eq(imgs[1].p.max.h, "10lines", "images are height bounded")
eq(#blob_calls, 2, "both selected images were sent as blobs")
eq(blob_calls[1].mime, "image/png", "images are sent as PNG")
eq(blob_calls[1].bytes, "BEFORE", "before bytes come from the digest file")
eq(read_limits[1], 8 * 1024 * 1024, "image reads are bounded")
captured.view(state, cx)
eq(#blob_calls, 2, "image blobs are cached by digest, not re-read per render")

visual.revision_note = "Make header sticky"
texts = {}
flatten(captured.view(state, cx).main, texts)
local revise_text = table.concat(texts, " ")
has(revise_text, "Revision requested", "pending revision is visible")
has(revise_text, "Make header sticky", "pending revision note is visible")

-- only the selected ticket's pictures load
local other_d = string.rep("f", 64)
files["/data/visuals/" .. other_d .. ".png"] = "OTHER"
local other: any = {
	id = "T-031",
	title = "Other visual",
	status = "draft",
	raw = "Other visual",
	visual = true,
	draft_title = "Other visual",
	draft_base = tern_stub.sha256("Other visual"),
	before_png = other_d,
	proposal_png = proposal_d,
	preserve = "Other stays",
}
table.insert(state.tickets, other)
goto_id(state, "T-030")
table.clear(blob_calls)
captured.view(state, cx)
eq(state.image_blobs[other_d], nil, "unselected visual image is not loaded")
local saw_other = false
for _, call in blob_calls do
	if call.bytes == "OTHER" then
		saw_other = true
	end
end
eq(saw_other, false, "unselected image bytes never reach the pane")
goto_id(state, "T-031")
captured.view(state, cx)
eq(state.image_blobs[other_d] ~= nil, true, "selecting another ticket loads its image")

-- visual inbox/draft cannot enter implementation with s, b or Ctrl+D:
-- only approval (a) applies the proposal, and it needs the whole contract.
goto_id(state, "T-031")
key(state, "s")
eq(by_id(state, "T-031").status, "draft", "s cannot leave a visual draft")
has(state.message or "", "cannot bypass", "s names the visual approval gate")
key(state, "b")
eq(by_id(state, "T-031").status, "draft", "b cannot block a visual draft into open later")
has(state.message or "", "cannot bypass", "b names the visual approval gate")
key(state, "d", nil, true)
eq(by_id(state, "T-031").status, "draft", "Ctrl+D cannot close a visual draft without approval")
has(state.message or "", "cannot bypass", "done names the visual approval gate")
by_id(state, "T-031").status = "inbox"
key(state, "s")
eq(by_id(state, "T-031").status, "inbox", "s cannot open a visual inbox ticket")
key(state, "b")
eq(by_id(state, "T-031").status, "inbox", "b cannot block a visual inbox ticket")
key(state, "d", nil, true)
eq(by_id(state, "T-031").status, "inbox", "Ctrl+D cannot bypass a visual inbox ticket")
by_id(state, "T-031").status = "draft"

-- graceful missing files and invalid references (never a path)
goto_id(state, "T-030")
visual = by_id(state, "T-030")
local missing_d = string.rep("d", 64)
visual.proposal_png = missing_d
table.clear(blob_calls)
table.clear(read_paths)
texts = {}
flatten(captured.view(state, cx).main, texts)
has(table.concat(texts, " "), "Proposal image missing", "missing proposal stays graceful")
local tried_missing = false
for _, path in read_paths do
	if string.find(path, missing_d, 1, true) then
		tried_missing = true
	end
end
eq(tried_missing, true, "missing digest was read once from the visuals folder")
table.clear(read_paths)
visual.before_png = "../../etc/passwd"
visual.proposal_png = proposal_d
texts = {}
flatten(captured.view(state, cx).main, texts)
has(table.concat(texts, " "), "invalid reference", "a non-digest reference is refused")
for _, path in read_paths do
	eq(string.find(path, "passwd", 1, true), nil, "an invalid reference never reaches the filesystem")
end
visual.before_png = before_d

-- revise inline persists the note, keeps the draft and prior images
	captured.event(state, { ev = "action", act = "revise" }, cx)
	eq(state.mode, "revise", "Revise uses the inline edit mode")
	eq(state.draft, "Make header sticky", "Revise pre-fills the pending note")
	key(state, "enter")
visual = by_id(state, "T-030")
eq(visual.revision_note, "Make header sticky", "revision note persisted")
eq(visual.status, "draft", "revision keeps the draft")
eq(visual.before_png, before_d, "revision keeps the prior before image")
eq(visual.proposal_png, proposal_d, "revision keeps the prior proposal")
key(state, "a")
has(state.message or "", "revision pending", "approval refuses a pending revision")
eq(by_id(state, "T-030").status, "draft", "refused approval leaves the draft")

-- no visual approval without a proposal image
visual = by_id(state, "T-030")
visual.revision_note = nil
local saved_proposal = visual.proposal_png
visual.proposal_png = nil
key(state, "a")
has(state.message or "", "no proposal image", "approval refuses a visual draft without a proposal")
eq(by_id(state, "T-030").status, "draft", "missing proposal leaves the draft")
visual.proposal_png = saved_proposal
local saved_before = visual.before_png
visual.before_png = nil
key(state, "a")
has(state.message or "", "no before image", "approval refuses a visual draft without a before")
eq(by_id(state, "T-030").status, "draft", "missing before leaves the draft")
visual.before_png = saved_before
local saved_preserve = visual.preserve
visual.preserve = "   "
key(state, "a")
has(state.message or "", "no preserve", "approval refuses a visual draft without preserve text")
eq(by_id(state, "T-030").status, "draft", "missing preserve leaves the draft")
visual.preserve = saved_preserve

-- d redrafts with the revision note and the visual contract still on
visual.revision_note = "Make header sticky"
local seen_redraft: any = nil
local orig_redraft_section = model.draft_section
model.draft_section = function(t: any, helper: any, store: any, projects: any)
	seen_redraft = t
	return orig_redraft_section(t, helper, store, projects)
end
key(state, "d")
model.draft_section = orig_redraft_section
eq(seen_redraft.id, "T-030", "d redrafts the visual ticket")
eq(seen_redraft.visual, true, "d keeps the visual contract")
eq(seen_redraft.revision_note, "Make header sticky", "d carries the revision note")
eq(kv_store["dispatch-intent"].kind, "draft", "d redrafts as a draft")
has(files["/data/T-030.md"], "Human revision note", "redraft prompt carries the revision note")
has(files["/data/T-030.md"], "Make header sticky", "redraft prompt quotes the note")
eq(by_id(state, "T-030").status, "draft", "redraft dispatch leaves status alone")
kv_store["dispatch-intent"] = nil
kv_store["dispatch-result"] = { ticket = "T-030", pane = 778 }
flush_timers()
visual = by_id(state, "T-030")
eq(visual.revision_note, "Make header sticky", "note survives until a fresh hand-back")
eq(visual.before_png, before_d, "redraft keeps prior images")

-- a fresh hand-back clears the note; approval retains visual metadata
local fresh_d = string.rep("e", 64)
files["/data/visuals/" .. fresh_d .. ".png"] = "FRESH"
visual = by_id(state, "T-030")
visual.revision_note = nil
visual.proposal_png = fresh_d
visual.draft_base = tern_stub.sha256("Visual ask")
key(state, "a")
visual = by_id(state, "T-030")
eq(visual.status, "open", "fresh visual draft approves to open")
eq(visual.visual, true, "approval retains visual")
eq(visual.before_png, before_d, "approval retains the before image")
eq(visual.proposal_png, fresh_d, "approval retains the proposal image")
eq(visual.preserve, "Keep the nav", "approval retains preserve text")
eq(visual.revision_note, nil, "approval does not invent a revision note")

-- review shows before / proposal / after
visual.status = "review"
visual.after_png = after_d
goto_id(state, "T-030")
table.clear(blob_calls)
texts = {}
flatten(captured.view(state, cx).main, texts)
local review_text = table.concat(texts, " ")
has(review_text, "Before", "review names the before image")
has(review_text, "Proposal", "review names the proposal image")
has(review_text, "After", "review names the after image")
imgs = {}
collect_images(captured.view(state, cx).main, imgs)
eq(#imgs, 3, "review shows before, proposal and after")

-- visual draft is refused outside inbox/draft
visual.status = "open"
captured.event(state, { ev = "action", act = "visual-draft" }, cx)
has(state.message or "", "visual draft only from inbox", "visual draft refuses approved tickets")

-- end-to-end cross-kind re-dispatch through the real board stub:
-- draft -> approve -> research -> impl must leave one current body, only the
-- active instructions, and the human note appended outside the managed block.
local cross_id = "T-040"
local cross_path = "/data/" .. cross_id .. ".md"
local cross = {
	id = cross_id,
	title = "Cross kind flow",
	status = "inbox",
	raw = "Cross kind flow",
}
table.insert(state.tickets, cross)
state.view = "all"
goto_id(state, cross_id)
key(state, "d")
local cross_draft_md = files[cross_path]
has(cross_draft_md, "Do NOT implement", "draft dispatch writes the draft contract")
has(cross_draft_md, "draft " .. cross_id, "draft dispatch names the draft command")
files[cross_path] = cross_draft_md .. "\nMy human note\n"
kv_store["dispatch-result"] = { ticket = cross_id, pane = 900 }
flush_timers()
cross = by_id(state, cross_id)
cross.status = "draft"
cross.draft_title = "Cross kind approved"
cross.draft_scope = "Ask: Cross kind flow then implemented scope"
cross.draft_acceptance = { "the flow works" }
cross.draft_base = tern_stub.sha256(cross.raw or cross.title or "")
key(state, "a")
eq(by_id(state, cross_id).status, "open", "cross-kind draft approves to open")
kv_store["dispatch-intent"] = nil
captured.key(state, { name = "r", shift = true, ctrl = false, alt = false, meta = false }, cx)
local cross_research_md = files[cross_path]
has(cross_research_md, "Research — ground", "research dispatch writes research instructions")
absent(cross_research_md, "Do NOT implement", "research removes the draft contract")
absent(cross_research_md, "Hand-back — run this", "research removes the impl hand-back")
has(cross_research_md, "My human note", "research keeps the human note")
kv_store["dispatch-result"] = { ticket = cross_id, pane = 901 }
flush_timers()
eq(by_id(state, cross_id).status, "open", "research leaves the approved status alone")
kv_store["dispatch-intent"] = nil
key(state, "enter")
local cross_impl_md = files[cross_path]
has(cross_impl_md, "# " .. cross_id .. ": Cross kind approved", "impl regenerates the approved title")
has(cross_impl_md, "implemented scope", "impl regenerates the approved scope")
has(cross_impl_md, "- Status: open", "impl regenerates the current status")
has(cross_impl_md, "Hand-back — run this", "impl restores the hand-back contract")
absent(cross_impl_md, "Research — ground", "impl removes stale research instructions")
absent(cross_impl_md, "Do NOT implement", "impl removes the stale draft contract")
absent(cross_impl_md, "draft " .. cross_id, "impl removes the obsolete draft command")
has(cross_impl_md, "My human note", "impl keeps the human note")

-- New Linear workspace + trust/reliability features:
-- 1. Priority cycling (Shift+P) and project cycling
state.view = "all"
goto_id(state, "T-040")
local t40 = by_id(state, "T-040")
eq(t40.priority, nil, "new ticket starts without priority")
captured.key(state, { name = "p", shift = true, ctrl = false, alt = false, meta = false }, cx)
eq(t40.priority, "P0", "Shift+P cycles nil -> P0")
captured.key(state, { name = "p", shift = true, ctrl = false, alt = false, meta = false }, cx)
eq(t40.priority, "P1", "Shift+P cycles P0 -> P1")
captured.key(state, { name = "p", shift = true, ctrl = false, alt = false, meta = false }, cx)
eq(t40.priority, "P2", "Shift+P cycles P1 -> P2")
captured.key(state, { name = "p", shift = true, ctrl = false, alt = false, meta = false }, cx)
eq(t40.priority, nil, "Shift+P cycles P2 -> nil")

-- 2. Status filter pills toggle and clear on Esc
captured.event(state, { ev = "action", act = "filter:doing" }, cx)
eq(state.status_filter, "doing", "filter pill sets status_filter")
key(state, "escape")
eq(state.status_filter, nil, "Esc clears active status_filter")

-- 3. Live agent telemetry renders Working / Needs you / No live pane
t40.status = "doing"
t40.pane = 901
kv_store["live-panes"] = {
	["901"] = { alive = true, state = "waiting_input", last_message = "Approve migration?" },
}
flush_timers()
texts = {}
flatten(captured.view(state, cx).main, texts)
local live_text = table.concat(texts, " ")
has(live_text, "Needs you", "waiting agent shows Needs you badge")
has(live_text, "Approve migration?", "waiting agent shows live message")

-- 4. Immediate dispatch error does not flip ticket status
local err_ticket = { id = "T-041", title = "Fail dispatch", status = "open" }
table.insert(state.tickets, err_ticket)
goto_id(state, "T-041")
kv_store["dispatch-intent"] = nil
key(state, "enter")
kv_store["dispatch-result"] = { ticket = "T-041", error = "cwd does not exist" }
flush_timers()
eq(by_id(state, "T-041").status, "open", "failed dispatch leaves ticket in open")
has(state.message or "", "cwd does not exist", "failed dispatch surfaces error immediately")

-- 5. Resume result feedback from window.luau
err_ticket.resume = { last = "Checked", next = "Continue", session = "ses_test123", cwd = "/tmp" }
key(state, "g")
kv_store["resume-result"] = { ticket = "T-041", ok = true, mode = "recreated", pane = 444, source = "OpenCode" }
flush_timers()
has(state.message or "", "reopened OpenCode", "resume result reports recreated pane")

-- 6. Integrity doctor (model.diagnose + overlay)
local clean_diags = model.diagnose({
	{ id = "T-100", title = "Clean", status = "open", scope = "Do X", acceptance = { "Passes" }, created_at = "2026-12-12T00:00:00Z" },
}, {}, {})
eq(#clean_diags, 0, "valid store produces zero diagnostics")

local broken_diags = model.diagnose({
	{
		id = "T-200",
		title = "Stale doing",
		status = "doing",
		pane = 999,
		project = "ghost",
		checkpoints = {
			{ seq = 1, kind = "completed", by = "you", at = "2026-12-12T00:00:00Z" },
			{ seq = 2, kind = "completed", by = "you", at = "2026-12-12T00:00:01Z" },
		},
	},
	{ id = "T-201", title = "Invalid inbox", status = "inbox", draft_confirmed = { "project" }, checkpoints = { { seq = 1, kind = "completed", by = "you", at = "2026-12-12T00:00:00Z" } } },
}, { ["tern-ticket"] = { slug = "tern-ticket", cwd = "/tmp" } }, { ["100"] = { alive = true, state = "idle" } })
local diag_codes: { [string]: boolean } = {}
for _, d in broken_diags do
	diag_codes[d.code] = true
end
eq(diag_codes["stale-doing"], true, "diagnose catches stale doing")
eq(diag_codes["dead-pane"], true, "diagnose catches dead pane")
eq(diag_codes["unknown-project"], true, "diagnose catches unknown project")
eq(diag_codes["duplicate-checkpoints"], true, "diagnose catches duplicate checkpoints")
eq(diag_codes["invalid-transition"], true, "diagnose catches completed checkpoint on inbox")
eq(diag_codes["orphan-draft-confirmed"], true, "diagnose catches orphan draft_confirmed")
eq(diag_codes["missing-created-at"], true, "diagnose catches missing created_at")

-- Doctor overlay opens with ! and jumps to ticket
key(state, "1", "!")
eq(state.doctor_open, true, "! opens doctor overlay")
eq(has_kind(captured.view(state, cx).layer, "overlay"), true, "doctor overlay renders")
captured.event(state, { ev = "action", act = "jump:T-041" }, cx)
eq(state.doctor_open, false, "jumping from doctor closes overlay")
eq(ticket_at_selection(state).id, "T-041", "jump selects the target ticket")

print(string.format("PASS %d checks", checks))

