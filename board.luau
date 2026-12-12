--!strict
-- Ticket Board block logic. `define(tern)` registers the block against the
-- host runtime handed in, so tests/run.luau can drive the real block under
-- plain `luau` with a stubbed `tern`; host.luau just calls `define(tern)`.
--
-- The board sits over one local tickets.jsonl (one JSON object per line),
-- grouped by status with a detail card for the selected ticket. Read by
-- default; writes go to `<path>.tmp` then `mv -f`, never in place. Keys:
-- ↑↓/jk move, s cycle status, b block/unblock, n new, e edit title,
-- Enter (or double-click) dispatch to a new agent tab, Ctrl+D done,
-- r reload. While typing a title (`n`/`e`), Enter commits and Esc cancels.

local model = require("./model")

local board = {}

type State = {
	path: string,
	tickets: { model.Ticket },
	error: string?,
	selected: number, -- index into display order (grouped, see model.grouped)
	mode: string?, -- "new" | "edit" while a title is being typed
	draft: string,
	message: string?,
	message_error: boolean,
	saving: boolean,
	dirty: boolean,
	sig: string, -- signature of the file bytes `tickets` came from (auto-reload poll)
	bad_sig: string?, -- signature that failed to decode; retried only on a new one
	projects: { [string]: any }, -- slug -> projects.jsonl row (cwd/aliases/milestones)
	detail_open: boolean, -- Space toggles the full-width detail overlay (layer)
}

function board.define(tern: any)
	local ui = tern.ui
	local DEFAULT_PATH = tern.plugin.data .. "/tickets.jsonl"

	local MAX_STORE_BYTES = 4 * 1024 * 1024

	-- No stat/mtime in tern.fs: the auto-reload signature is length+hash of
	-- the full bytes (native calls, exempt from the host Lua budget).
	local function sig_of(raw: string): string
		return #raw .. ":" .. tern.sha256(raw)
	end

	local function read_raw(path: string): (string?, string?)
		local ok, raw_or_err = pcall(tern.fs.read, path, MAX_STORE_BYTES)
		if not ok then
			return nil, tostring(raw_or_err)
		end
		return raw_or_err, nil
	end

	local function parse_tickets(raw: string): { model.Ticket }
		local tickets: { model.Ticket } = {}
		for line in string.gmatch(raw, "[^\r\n]+") do
			local text = model.trim(line)
			if text ~= "" then
				local good, decoded = pcall(tern.json.decode, text)
				if good and type(decoded) == "table" then
					table.insert(tickets, decoded)
				end
			end
		end
		return tickets
	end

	local function read_tickets(path: string): ({ model.Ticket }, string?)
		local raw, err = read_raw(path)
		if raw == nil then
			return {}, err
		end
		return parse_tickets(raw), nil
	end

	local function now_iso(): string
		if os ~= nil and os.date ~= nil then
			local ok, text = pcall(os.date, "!%Y-%m-%dT%H:%M:%SZ")
			if ok and type(text) == "string" then
				return text
			end
		end
		return tostring(tern.now())
	end

	-- projects.jsonl beside tickets.jsonl: slug -> {name, cwd, aliases, milestones}.
	-- Missing file is fine (cwd falls back to the data dir).
	local function projects_path(tickets_path: string): string
		local dir = string.match(tickets_path, "^(.*)/[^/]*$") or "."
		return dir .. "/projects.jsonl"
	end

	local function load_projects(path: string): { [string]: any }
		local map: { [string]: any } = {}
		local raw = read_raw(path)
		if raw == nil then
			return map
		end
		for _, row_any in parse_tickets(raw :: string) do
			local row: any = row_any
			local slug = row.slug or row.project or row.name
			if type(slug) == "string" then
				map[slug] = row
			end
		end
		return map
	end

	local function known_project_slugs(state: State): { string }
		local seen: { [string]: boolean } = {}
		local out: { string } = {}
		local function add(slug: any)
			if type(slug) == "string" and slug ~= "" and not seen[slug] then
				seen[slug] = true
				table.insert(out, slug)
			end
		end
		for slug in pairs(state.projects) do
			add(slug)
		end
		table.sort(out)
		for _, t in state.tickets do
			add(t.project)
			add(t.draft_project)
		end
		return out
	end

	local function serialize(state: State): string
		local lines: { string } = {}
		for _, ticket in state.tickets do
			table.insert(lines, tern.json.encode(ticket))
		end
		if #lines == 0 then
			return ""
		end
		return table.concat(lines, "\n") .. "\n"
	end

	local function fail(state: State, cx: any, what: string)
		state.message = what
		state.message_error = true
		cx:toast("error", "Ticket Board", what)
		cx:render()
	end

	-- Atomic-enough save: write the tmp file, then rename over the real one.
	-- One save at a time; changes made while saving mark `dirty` and are
	-- saved again from the callback with the latest state.
	local function persist(state: State, cx: any)
		if state.saving then
			state.dirty = true
			return
		end
		state.saving = true
		local tmp = state.path .. ".tmp"
		local text = serialize(state)
		local pending_sig = sig_of(text)
		local ok, err = pcall(tern.fs.write, tmp, text)
		if not ok then
			state.saving = false
			fail(state, cx, "save failed: " .. tostring(err))
			return
		end
		local ran, run_err = pcall(tern.process.run, { "mv", "-f", tmp, state.path }, { timeout_ms = 5000 }, function(res: any)
			state.saving = false
			if res.status ~= 0 then
				fail(state, cx, "save failed (mv " .. res.status .. "): " .. model.trim(res.stderr))
			else
				-- Our own write: record its signature so the auto-reload
				-- poll does not "rediscover" it as an external change.
				state.sig = pending_sig
				local again = state.dirty
				state.dirty = false
				if again then
					persist(state, cx)
				end
			end
			cx:render()
		end)
		if not ran then
			state.saving = false
			fail(state, cx, "save failed: " .. tostring(run_err))
		end
	end

	-- Display order is grouped by status (see model.grouped); `selected` is
	-- an index into it, and stays anchored to its ticket across status moves.
	local function display_tickets(state: State): { model.Ticket }
		return model.grouped(state.tickets)
	end

	local function row_id(ticket: model.Ticket, display_index: number): string
		if ticket.id ~= nil and ticket.id ~= "" then
			return ticket.id
		end
		return "row" .. display_index
	end

	local function index_of_ticket(state: State, ticket: model.Ticket): number?
		for i, t in display_tickets(state) do
			if rawequal(t, ticket) then
				return i
			end
		end
		return nil
	end

	local function index_of_row(state: State, id: string?): number?
		if id == nil then
			return nil
		end
		for i, t in display_tickets(state) do
			if row_id(t, i) == id then
				return i
			end
		end
		return nil
	end

	local function selected_ticket(state: State): model.Ticket?
		local display = display_tickets(state)
		return display[model.clamp_selected(state.selected, #display)]
	end

	-- Enter: write `<data>/<id>.md` (regenerating only the marked hand-back
	-- section, so an agent's scope edits survive a re-dispatch), then ask
	-- the WINDOW half (via kv) to open `omp @<file>` in a new tab WITHOUT
	-- focus (`layout:new_tab(..., {focus=false})` -- the host-side
	-- `tern new tab` CLI always reveals, i.e. steals focus). The window
	-- half writes the pane id back to kv; we poll for it here. Dispatching
	-- starts (or resumes) work: any non-doing status becomes `doing` with
	-- stale hand-back claims cleared (reverted on failure).
	-- kind: "impl" (do the work, flips to doing) | "draft" (agent proposes
	-- draft_* fields, status untouched) | "research" (approved tickets only,
	-- records findings, status untouched).
	local function dispatch(state: State, cx: any, ticket: model.Ticket, kind: string?)
		kind = kind or "impl"
		local dir = string.match(state.path, "^(.*)/[^/]*$") or "."
		local md = dir .. "/" .. (ticket.id or "ticket") .. ".md"
		local helper = (tern.plugin.dir or "") .. "/handback.py"
		local write_ok, write_err = pcall(function()
			if tern.fs.exists(md) then
				local existing = tern.fs.read(md)
				-- Kind-only sections save ~400 tokens per draft/research
				-- dispatch: handback belongs to impl, draft/research carry
				-- their own commands. Remove a stale handback block too.
				local spliced = existing
				if kind == "impl" then
					spliced = model.splice_handback(existing, model.handback_section(ticket, helper, state.path))
				else
					spliced = model.splice_section(spliced, "", model.HANDBACK_START, model.HANDBACK_END)
				end
				if kind == "draft" then
					spliced = model.splice_section(spliced, model.draft_section(ticket, helper, state.path, known_project_slugs(state)), model.DRAFT_START, model.DRAFT_END)
				elseif kind == "research" then
					spliced = model.splice_section(spliced, model.research_section(ticket, helper, state.path), model.RESEARCH_START, model.RESEARCH_END)
				end
				if spliced ~= existing then
					tern.fs.write(md, spliced)
				end
			else
				local generated = model.ticket_markdown(ticket, if kind == "impl" then { helper = helper, store = state.path } else nil)
				if kind == "draft" then
					generated = generated .. "\n" .. model.draft_section(ticket, helper, state.path, known_project_slugs(state))
				elseif kind == "research" then
					generated = generated .. "\n" .. model.research_section(ticket, helper, state.path)
				end
				tern.fs.write(md, generated)
			end
		end)
		if not write_ok then
			fail(state, cx, "dispatch failed, cannot write " .. md .. ": " .. tostring(write_err))
			return
		end
		local prev_status = ticket.status
		if kind == "impl" and ticket.status ~= "doing" then
			ticket.status = "doing"
			model.clear_handback(ticket, false)
			state.selected = index_of_ticket(state, ticket) or state.selected
		end
		local agent = ticket.agent or "omp"
		local project_row = state.projects[ticket.project or ticket.draft_project or ""]
		local cwd = ticket.cwd or (project_row ~= nil and project_row.cwd) or dir
		state.message = "opening " .. agent .. " tab for " .. (ticket.id or "?") .. " (" .. kind .. ")…"
		state.message_error = false
		cx:render()
		tern.kv.set("dispatch-result", nil)
		tern.kv.set("dispatch-intent", { ticket = ticket.id, md = md, cwd = cwd, kind = kind, agent = agent })
		local deadline = tern.now() + 10000
		local function poll()
			-- Retained cx does not keep the block alive; stop if it ended.
			local alive = false
			for _, p in ipairs(tern.pane.list()) do
				if p.pane == cx.pane then
					alive = true
				end
			end
			if not alive then
				return
			end
			local res = tern.kv.get("dispatch-result")
			if type(res) == "table" and res.ticket == ticket.id and type(res.pane) == "number" then
				ticket.pane = res.pane
				if kind == "impl" then
					model.add_checkpoint(ticket, "dispatched", "you", now_iso(), { pane = res.pane, agent = agent })
				end
				state.message = "dispatched " .. (ticket.id or "?") .. " (" .. kind .. ") → agent pane " .. tostring(res.pane) .. " (tab opened without stealing focus)"
				state.message_error = false
				persist(state, cx)
				cx:render()
				return
			end
			if tern.now() > deadline then
				if kind == "impl" then
					ticket.status = prev_status
					state.selected = index_of_ticket(state, ticket) or state.selected
				end
				fail(state, cx, "dispatch failed: agent tab did not open within 10s")
				return
			end
			tern.timer(500, poll)
		end
		tern.timer(500, poll)
	end

	local function commit_draft(state: State, cx: any)
		local title = model.trim(state.draft)
		local mode = state.mode
		state.mode = nil
		state.draft = ""
		if title == "" then
			return
		end
		if mode == "new" then
			local ticket = model.new_ticket(model.next_id(state.tickets), title)
			ticket.raw = title -- verbatim, preserved through drafting
			ticket.created_at = now_iso()
			model.add_checkpoint(ticket, "created", "you", ticket.created_at)
			table.insert(state.tickets, ticket)
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx)
		elseif mode == "edit" then
			local ticket = selected_ticket(state)
			if ticket ~= nil then
				ticket.title = title
				persist(state, cx)
			end
		elseif mode == "draft-title" then
			local ticket = selected_ticket(state)
			if ticket ~= nil then
				ticket.draft_title = title
				persist(state, cx)
			end
		end
	end

	local function status_tone(status: string?): string
		if status == "done" then
			return "success"
		elseif status == "blocked" then
			return "error"
		elseif status == "review" then
			return "info"
		elseif status == "doing" then
			return "accent"
		elseif status == "inbox" then
			return "muted"
		elseif status == "draft" then
			return "pending"
		end
		return "warning"
	end

	local function group_of(ticket: model.Ticket): string
		return model.GROUPS[model.status_rank(ticket.status)]
	end

	local function capitalize(s: string): string
		return string.upper(string.sub(s, 1, 1)) .. string.sub(s, 2)
	end

	-- Columns for the optional fields appear only when some ticket uses
	-- them, so a board without projects does not spend width on blanks.
	type ColFlags = { project: boolean, milestone: boolean, notes: boolean }

	-- No status column: the section heading already encodes it, and at
	-- narrow widths the badge only evicts Pri/Project (column-budget audit).
	local function table_row(ticket: model.Ticket, display_index: number, flags: ColFlags): any
		local cells: { any } = {
			{ { t = ticket.id or "?", s = "muted" } },
			{ { t = ticket.title or "(untitled)", s = "" } },
			{ { t = ticket.priority or "", s = "mono muted" } },
		}
		if flags.project then
			table.insert(cells, { { t = ticket.project or "", s = "muted" } })
		end
		if flags.milestone then
			table.insert(cells, { { t = ticket.milestone or "", s = "mono muted" } })
		end
		if flags.notes then
			local notes: { string } = {}
			if ticket.issue ~= nil then
				table.insert(notes, "#" .. tostring(ticket.issue))
			end
			if ticket.tab ~= nil then
				table.insert(notes, "tab " .. tostring(ticket.tab))
			end
			if ticket.pane ~= nil then
				table.insert(notes, "pane " .. tostring(ticket.pane))
			end
			table.insert(cells, { { t = table.concat(notes, " · "), s = "muted" } })
		end
		return {
			id = row_id(ticket, display_index),
			cells = cells,
			-- Full title as the row tooltip: narrow truncation is lossy.
			title = ticket.title,
			menu = { "dispatch", "cycle-status", "block", "draft", "approve", "research", "edit", "done" },
		}
	end

	local function table_cols(flags: ColFlags, with_heads: boolean): { any }
		local cols: { any } = {
			{ id = "ticket", head = "Ticket", mono = true, priority = 2 },
			{ id = "title", head = "Title", grow = 1, truncate = "end", priority = 3 },
			{ id = "pri", head = "Pri", mono = true, priority = 2 },
		}
		if flags.project then
			table.insert(cols, { id = "project", head = "Project", priority = 1 })
		end
		if flags.milestone then
			table.insert(cols, { id = "milestone", head = "Milestone", mono = true, priority = 0 })
		end
		if flags.notes then
			table.insert(cols, { id = "notes", head = "Links", priority = 0 })
		end
		if not with_heads then
			-- Header row exists only when some column has a non-empty head;
			-- groups after the first go headless to save vertical space.
			for _, col in cols do
				col.head = ""
			end
		end
		return cols
	end

	local function status_counts(state: State): { [string]: number }
		local counts: { [string]: number } = {}
		for _, ticket in state.tickets do
			local g = group_of(ticket)
			counts[g] = (counts[g] or 0) + 1
		end
		return counts
	end

	local function stats_row(state: State): any
		local counts = status_counts(state)
		local items: { any } = {}
		for _, g in model.GROUPS do
			table.insert(items, {
				label = { { t = capitalize(g), s = "muted" } },
				value = { { t = tostring(counts[g] or 0), s = "strong" } },
				tone = status_tone(g),
			})
		end
		return ui.stats(items)
	end

	-- Narrow panes (right split): tiles stack one-per-row and eat the
	-- screen; one wrapping counts line carries the same information.
	local function stats_line(state: State): any
		local counts = status_counts(state)
		local spans: { any } = {}
		for i, g in model.GROUPS do
			if i > 1 then
				table.insert(spans, { t = " · ", s = "muted" })
			end
			table.insert(spans, { t = capitalize(g) .. " ", s = "muted" })
			table.insert(spans, { t = tostring(counts[g] or 0), s = "strong" })
		end
		return ui.text(spans)
	end

	-- Mid widths (84-109): kv-inline wraps between pairs only, so a label
	-- never orphans from its count (hand-spanned text line can split them).
	local function stats_inline(state: State): any
		local counts = status_counts(state)
		local items: { any } = {}
		for _, g in model.GROUPS do
			table.insert(items, {
				k = { { t = capitalize(g), s = "muted" } },
				v = { { t = tostring(counts[g] or 0), s = "strong" } },
			})
		end
		return ui.node("kv", { key = "stats", items = items, layout = "inline" })
	end

	-- Split out so the narrow-mode overlay reuses the same body instead of
	-- nesting a card inside the overlay card.
	local function detail_parts(state: State, tiny: boolean): ({ any }, model.Ticket?)
		local ticket = selected_ticket(state)
		if ticket == nil then
			return { ui.text({ { t = "No ticket selected.", s = "muted" } }) }, nil
		end
		local ticket = selected_ticket(state)
		if ticket == nil then
			return ui.card({ { t = "Ticket Board", s = "strong" } }, {
				ui.text({ { t = "No ticket selected.", s = "muted" } }),
			}, { icon = "list" })
		end
		local status = ticket.status or "open"
		local function kv_row(label: string, value: string?): any?
			if value == nil or value == "" then
				return nil
			end
			return { { { t = label, s = "muted" } }, { { t = value, s = "" } } }
		end
		local rows: { any } = {}
		local function add(row: any?)
			if row ~= nil then
				table.insert(rows, row)
			end
		end
		add(kv_row("Priority", ticket.priority))
		add(kv_row("Project", ticket.project))
		if not tiny then
			add(kv_row("Milestone", ticket.milestone))
		end
		add(kv_row("GitHub", if ticket.issue ~= nil then "#" .. tostring(ticket.issue) else nil))
		add(kv_row("Agent tab", if ticket.tab ~= nil then tostring(ticket.tab) else nil))
		add(kv_row("Agent pane", if ticket.pane ~= nil then tostring(ticket.pane) else nil))
		add(kv_row("Blocked from", if ticket.status == "blocked" then ticket.prev_status else nil))
		if not tiny then
			add(kv_row("Labels", if ticket.labels ~= nil and #ticket.labels > 0 then table.concat(ticket.labels, ", ") else nil))
			add(kv_row("After", if ticket.after ~= nil and #ticket.after > 0 then table.concat(ticket.after, ", ") else nil))
		end
		add(kv_row("Agent", ticket.agent))
		add(kv_row("Raw", if ticket.raw ~= nil and ticket.raw ~= ticket.title then ticket.raw else nil))
		local draft_project_guess = ""
		if ticket.draft_project ~= nil then
			local confirmed = false
			for _, f in ticket.draft_confirmed or {} do
				if f == "project" then
					confirmed = true
				end
			end
			draft_project_guess = ticket.draft_project .. (if confirmed then "" else " ⚠ guess (c to confirm)")
		end
		add(kv_row("Draft title", ticket.draft_title))
		add(kv_row("Draft project", if draft_project_guess ~= "" then draft_project_guess else nil))
		if not tiny then
			add(kv_row("Draft questions", if ticket.draft_questions ~= nil and #ticket.draft_questions > 0 then #ticket.draft_questions .. " open" else nil))
			add(kv_row("Draft at", ticket.draft_at))
			add(kv_row("Researched", ticket.researched_at))
			add(kv_row("Sources", if ticket.sources ~= nil and #ticket.sources > 0 then #ticket.sources .. " recorded" else nil))
		end
		add(kv_row("Agent done", ticket.hb_done))
		add(kv_row("Checks", if ticket.hb_checks ~= nil then #ticket.hb_checks .. " recorded" else nil))
		add(kv_row("Agent blocked", if ticket.status == "blocked" then ticket.hb_why else nil))
		add(kv_row("Hand-back", ticket.hb_at))
		add(kv_row("Dispatch file", (ticket.id or "ticket") .. ".md"))
		add(kv_row("Press s", "→ " .. model.next_status(ticket.status)))
		local body: { any } = {
			ui.row({
				ui.badge(status, status_tone(status)),
				ui.text({ { t = ticket.priority or "", s = "mono muted" } }),
				ui.text({ { t = ticket.project or "", s = "muted" } }),
			}, { gap = "sm", align = "center" }),
			ui.text({ { t = ticket.title or "(untitled)", s = "strong" } }),
		}
		if #rows > 0 then
			table.insert(body, ui.kv(rows))
		end
		-- Draft feed: the proposal in full, marked as NOT applied, so the
		-- async `d` agent has a visible result beyond count rows.
		if ticket.status == "draft" and ticket.draft_title ~= nil then
			table.insert(body, ui.rule({ { t = "Draft · not applied (a approves)", s = "muted" } }))
			table.insert(body, ui.text({
				{ t = "title  ", s = "muted" },
				{ t = ticket.title or "?", s = "del" },
				{ t = " → ", s = "muted" },
				{ t = ticket.draft_title, s = "ins" },
			}))
			if ticket.draft_scope ~= nil then
				table.insert(body, ui.text({ { t = ticket.draft_scope, s = "muted" } }))
			end
			for _, item in ticket.draft_acceptance or {} do
				table.insert(body, ui.text({ { t = "☐ ", s = "muted" }, { t = item, s = "" } }))
			end
			for _, question in ticket.draft_questions or {} do
				table.insert(body, ui.text({ { t = "? ", s = "warning" }, { t = question, s = "warning" } }))
			end
		end
		table.insert(body, ui.rule({ { t = "Actions", s = "muted" } }))
		-- One wrapping row (CSS flex-wrap via role): fixed rows clip at
		-- narrow pane widths; buttons keep their keycaps at every width.
		table.insert(
			body,
			ui.node("row", { role = "tb.actions", gap = "sm" }, {
				ui.button("Dispatch", { variant = "primary", size = "sm", keys = { "↵" }, actions = { click = "dispatch" } }),
				ui.button("Status", { size = "sm", keys = { "s" }, actions = { click = "cycle" } }),
				ui.button("Block", { size = "sm", keys = { "b" }, actions = { click = "block" } }),
				ui.button("Draft", { size = "sm", keys = { "d" }, actions = { click = "draft" } }),
				ui.button("Approve", { size = "sm", keys = { "a" }, actions = { click = "approve" } }),
				ui.button("Research", { size = "sm", keys = { "⇧R" }, actions = { click = "research" } }),
				ui.button("Edit", { size = "sm", keys = { "e" }, actions = { click = "edit" } }),
				ui.button("Confirm", { size = "sm", keys = { "c" }, actions = { click = "confirm" } }),
				ui.button("Done", { size = "sm", keys = { "⌃d" }, actions = { click = "done" } }),
			})
		)
		return body, ticket
	end

	local function detail_card(state: State, tiny: boolean): any
		local body, ticket = detail_parts(state, tiny)
		if ticket == nil then
			return ui.card({ { t = "Ticket Board", s = "strong" } }, body, { icon = "list" })
		end
		return ui.card(
			{ { t = ticket.id or "?", s = "mono strong" } },
			body,
			{ icon = "list", meta = { { t = capitalize(ticket.status or "open"), s = "muted" } } }
		)
	end

	local function groups_view(state: State, cols: number): any
		if #state.tickets == 0 then
			return ui.text({ { t = "No tickets yet — press n for a new one.", s = "muted" } })
		end
		local display = display_tickets(state)
		local sel = model.clamp_selected(state.selected, #display)
		local selected_id = row_id(display[sel], sel)
		local flags: ColFlags = { project = false, milestone = false, notes = false }
		for _, ticket in state.tickets do
			if ticket.project ~= nil and ticket.project ~= "" then
				flags.project = true
			end
			if ticket.milestone ~= nil and ticket.milestone ~= "" then
				flags.milestone = true
			end
			if ticket.issue ~= nil or ticket.tab ~= nil or ticket.pane ~= nil then
				flags.notes = true
			end
		end
		local cols_headed = table_cols(flags, true)
		local cols_bare = table_cols(flags, false)
		local sections: { any } = {}
		local first_group = true
		for _, group in model.GROUPS do
			local rows: { any } = {}
			for index, ticket in display do
				if group_of(ticket) == group then
					table.insert(rows, table_row(ticket, index, flags))
				end
			end
			if #rows > 0 then
				local in_group = false
				for _, row in rows do
					if row.id == selected_id then
						in_group = true
					end
				end
				-- Only the first rendered group carries column heads.
				local use_cols = if first_group then cols_headed else cols_bare
				first_group = false
				table.insert(
					sections,
					ui.section(
						{ { t = capitalize(group), s = "strong" }, { t = " · " .. #rows, s = "muted" } },
						{ ui.table(use_cols, rows, { selectable = true, selected = if in_group then selected_id else nil }) }
					)
				)
			end
		end
		return ui.col(sections, { gap = "md", key = "groups" })
	end

	-- Below ~84 cols the side-by-side split (list + 320px detail) cannot
	-- fit: stack instead. Keyed on pane cols (cx.cols), not window width --
	-- CSS media queries see the WINDOW, so a narrow right split inside a
	-- wide window would never trigger them.
	local NARROW_COLS = 84

	local function view(state: State, cols: number): any
		local narrow = cols < NARROW_COLS
		local tiny = cols < 56
		local head_spans: { any } = {}
		if cols >= 70 then
			table.insert(head_spans, { t = #state.tickets .. " tickets", s = "muted" })
			if not narrow then
				table.insert(head_spans, { t = "  ·  tickets.jsonl", s = "mono muted" })
			end
		end
		local head_right: { any } = {}
		if #head_spans > 0 then
			table.insert(head_right, ui.text(head_spans))
		end
		table.insert(head_right, ui.button("New", { variant = "primary", size = "sm", icon = "plus", keys = { "n" }, actions = { click = "new" } }))
		local head = ui.row({
			ui.text({ { t = "Ticket Board", s = "title" } }),
			ui.row(head_right, { gap = "md", align = "center" }),
		}, { gap = "md", align = "center", justify = "between" })

		local body: { any } = { head }
		if state.error ~= nil then
			table.insert(body, ui.text({ { t = state.error, s = "error" } }))
		else
			-- Tiles need ~150px each (7 groups): >=110 cols tiles, 84-109
			-- kv-inline (wraps between pairs only), <84 hand-spanned line.
			if cols >= 110 then
				table.insert(body, stats_row(state))
			elseif narrow then
				table.insert(body, stats_line(state))
			else
				table.insert(body, stats_inline(state))
			end
			if narrow then
				-- Same keyed path as wide (main.split.stack.groups) so list
				-- view state survives threshold crossings.
				table.insert(body, ui.col({ ui.col({ groups_view(state, cols), detail_card(state, tiny) }, { gap = "md", key = "stack" }) }, { key = "split" }))
			else
				table.insert(
					body,
					ui.el("div", { class = "tb-split", key = "split" }, {
						ui.el("div", { class = "tb-list", key = "stack" }, { groups_view(state, cols) }),
						ui.el("div", { class = "tb-detail" }, { detail_card(state, tiny) }),
					})
				)
			end
		end

		local dock_lines: { any } = {}
		if state.mode ~= nil then
			local label = if state.mode == "new"
				then "New ticket"
				elseif state.mode == "draft-title" then "Draft title"
				else "Edit title"
			table.insert(dock_lines, ui.text({
				{ t = label .. ": ", s = "strong" },
				{ t = state.draft, s = "" },
				{ t = "▌", s = "muted" },
				{ t = "   ↵ save · esc cancel", s = "muted" },
			}))
		elseif state.message ~= nil then
			table.insert(dock_lines, ui.text({ { t = state.message, s = if state.message_error then "error" else "muted" } }))
		end
		-- Graded dock hints by pane width (scheduler pattern): keys keep
		-- working at every tier; only the teaching text shrinks.
		local hint = "↑↓/jk move · s status · b blocked · n new · d draft · a approve · c confirm · ⇧R research · e edit · ↵ dispatch · ⌃d done · r reload"
		if tiny then
			hint = "n new · d draft · a approve · ↵ dispatch · s status"
		elseif narrow then
			hint = "↑↓/jk · s status · b block · n/d/a/c · ⇧R research · e edit · ↵ dispatch · ⌃d done · r reload"
		end
		table.insert(
			dock_lines,
			ui.text({
				{
					t = hint,
					s = "muted",
				},
			})
		)

		local result: any = {
			main = ui.col(body, { gap = "md" }),
			dock = ui.col(dock_lines, { gap = "sm" }),
		}
		if state.detail_open then
			local ticket = selected_ticket(state)
			local parts, _ = detail_parts(state, tiny)
			result.layer = ui.col({
				ui.node("overlay", {
					head = { { t = (ticket ~= nil and ticket.id) or "?", s = "mono strong" } },
					size = "full",
					modal = true,
					actions = { outside = "close-detail" },
				}, { ui.col(parts, { gap = "md" }) }),
			})
		end
		return result
	end

	local function drop_last_char(s: string): string
		if s == "" then
			return s
		end
		local pos = utf8.offset(s, -1)
		if pos ~= nil then
			return string.sub(s, 1, pos - 1)
		end
		return string.sub(s, 1, -2)
	end

	local function draft_key(state: State, k: any, cx: any): boolean
		if k.ctrl and k.name == "c" then
			state.mode = nil
			state.draft = ""
			return true
		end
		if k.name == "escape" then
			state.mode = nil
			state.draft = ""
			return true
		end
		if k.name == "enter" then
			commit_draft(state, cx)
			return true
		end
		if k.name == "backspace" then
			state.draft = drop_last_char(state.draft)
			return true
		end
		if k.ctrl or k.meta or k.alt then
			return false
		end
		if k.name == "paste" and k.text ~= nil then
			state.draft = state.draft .. string.gsub(k.text, "[\r\n]+", " ")
			return true
		end
		if k.text ~= nil then
			state.draft = state.draft .. k.text
			return true
		end
		return false
	end

	-- One verb table for keys, buttons and row menus, so clicking does
	-- exactly what the keyboard does. Returns true when the verb ran.
	local function perform(state: State, cx: any, act: string, ticket: model.Ticket?): boolean
		if act == "new" then
			state.mode = "new"
			state.draft = ""
			state.message = nil
			return true
		end
		if ticket == nil then
			return false
		end
		if act == "dispatch" then
			-- Approval gate: unapproved work never reaches an agent.
			if ticket.status == "inbox" or ticket.status == "draft" then
				state.message = (ticket.id or "?") .. " is not approved — draft it (d), approve with a, or cycle s to open raw"
				state.message_error = false
				cx:render()
			else
				dispatch(state, cx, ticket, "impl")
			end
		elseif act == "draft" then
			if ticket.status == "inbox" or ticket.status == "draft" then
				dispatch(state, cx, ticket, "draft")
			else
				state.message = "draft only from inbox (found " .. (ticket.status or "?") .. ")"
				state.message_error = false
				cx:render()
			end
		elseif act == "research" then
			if ticket.status == "open" then
				dispatch(state, cx, ticket, "research")
			else
				state.message = "research runs on approved (open) tickets — approve with a first"
				state.message_error = false
				cx:render()
			end
		elseif act == "confirm" then
			-- Confirm the guessed project (the one guess an approval would
			-- otherwise withhold); toggles `project` in draft_confirmed.
			if ticket.draft_confirmed == nil then
				ticket.draft_confirmed = {}
			end
			local at = nil
			for i, f in ticket.draft_confirmed do
				if f == "project" then
					at = i
				end
			end
			if at ~= nil then
				table.remove(ticket.draft_confirmed, at)
				state.message = "project guess un-confirmed"
			else
				table.insert(ticket.draft_confirmed, "project")
				state.message = "project guess confirmed — `a` will apply it"
			end
			state.message_error = false
			persist(state, cx)
		elseif act == "approve" then
			if ticket.status ~= "draft" then
				state.message = "nothing to approve — draft first with d"
				state.message_error = false
				cx:render()
			else
				local base = tern.sha256(ticket.raw or ticket.title or "")
				if ticket.draft_base == nil or ticket.draft_base ~= base then
					state.message = "draft is stale or unbased (raw changed?) — re-draft with d"
					state.message_error = true
					cx:render()
				else
					local confirmed: { [string]: boolean } = {}
					for _, f in ticket.draft_confirmed or {} do
						confirmed[f] = true
					end
					if ticket.draft_title ~= nil then
						ticket.title = ticket.draft_title
					end
					if ticket.draft_scope ~= nil then
						ticket.scope = ticket.draft_scope
					end
					if ticket.draft_acceptance ~= nil then
						ticket.acceptance = ticket.draft_acceptance
					end
					if ticket.draft_labels ~= nil then
						ticket.labels = ticket.draft_labels
					end
					-- Guessed routing fields apply only when human-confirmed.
					if confirmed.project and ticket.draft_project ~= nil then
						ticket.project = ticket.draft_project
					end
					if confirmed.priority and ticket.draft_priority ~= nil then
						ticket.priority = ticket.draft_priority
					end
					if confirmed.milestone and ticket.draft_milestone ~= nil then
						ticket.milestone = ticket.draft_milestone
					end
					ticket.draft_title = nil
					ticket.draft_scope = nil
					ticket.draft_acceptance = nil
					ticket.draft_project = nil
					ticket.draft_priority = nil
					ticket.draft_milestone = nil
					ticket.draft_type = nil
					ticket.draft_labels = nil
					ticket.draft_questions = nil
					ticket.draft_confirmed = nil
					ticket.draft_at = nil
					ticket.draft_base = nil
					ticket.status = "open"
					ticket.approved_at = now_iso()
					model.add_checkpoint(ticket, "approved", "you", ticket.approved_at)
					state.selected = index_of_ticket(state, ticket) or state.selected
					state.message = (ticket.id or "?") .. " approved → open"
					state.message_error = false
					persist(state, cx)
				end
			end
		elseif act == "cycle" or act == "cycle-status" then
			if ticket.status == "draft" then
				state.message = "draft: approve with a first (s cannot leave draft)"
				state.message_error = false
				cx:render()
				return true
			end
			local old_status = ticket.status
			ticket.status = model.next_status(ticket.status)
			ticket.prev_status = nil
			-- Human move clears stale agent claims (kept only on ->done).
			model.clear_handback(ticket, ticket.status == "done")
			if ticket.status == "done" and old_status ~= "done" then
				model.add_checkpoint(ticket, "completed", "you", now_iso())
			end
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx)
		elseif act == "block" then
			-- draft -> blocked -> s -> open would bypass the approval gate.
			if ticket.status == "draft" then
				state.message = "draft: approve (a) or decline first; b cannot bypass approval"
				state.message_error = false
				cx:render()
				return true
			end
			model.toggle_blocked(ticket)
			model.clear_handback(ticket, ticket.status == "review")
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx)
		elseif act == "edit" then
			-- On a draft, `e` edits the proposal itself (draft_title), not the
			-- canonical title: editing the canonical one would leave a stale
			-- proposal that overwrites the human's edit on approve.
			if ticket.status == "draft" and ticket.draft_title ~= nil then
				state.mode = "draft-title"
				state.draft = ticket.draft_title
			else
				state.mode = "edit"
				state.draft = ticket.title or ""
			end
			state.message = nil
		elseif act == "done" then
			model.mark_done(ticket)
			model.clear_handback(ticket, true) -- provenance survives done; hb_why goes
			model.add_checkpoint(ticket, "completed", "you", now_iso())
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx)
		else
			return false
		end
		return true
	end

	-- Re-read the store when its bytes changed (agent hand-back, editor,
	-- another board). Selection is preserved by ticket id; while the human
	-- is typing a draft or a save is in flight the poll defers instead.
	local function reload_from_disk(state: State, force: boolean): boolean
		if state.saving then
			return false
		end
		local raw, err = read_raw(state.path)
		if raw == nil then
			if force then
				state.error = err
			end
			return false
		end
		local sig = sig_of(raw)
		if not force and sig == state.sig then
			return false
		end
		local current = selected_ticket(state)
		local selected_id = nil
		if current ~= nil then
			selected_id = row_id(current, state.selected)
		end
		state.tickets = parse_tickets(raw)
		state.error = nil
		state.sig = sig
		state.projects = load_projects(projects_path(state.path))
		if selected_id ~= nil then
			local idx = index_of_row(state, selected_id)
			if idx ~= nil then
				state.selected = idx
			end
		end
		state.selected = model.clamp_selected(state.selected, #state.tickets)
		return true
	end

	-- Self-rescheduling 250ms poll (tsk's StoreWatch shape). Stops when
	-- this block's pane is gone; retained cx alone does not keep it alive.
	local function start_auto_reload(state: State, cx: any)
		local stopped = false
		local function tick()
			local ok = pcall(function()
				local alive = false
				for _, p in ipairs(tern.pane.list()) do
					if p.pane == cx.pane then
						alive = true
					end
				end
				if not alive then
					stopped = true
					return
				end
				if state.mode == nil and reload_from_disk(state, false) then
					cx:render()
				end
			end)
			if not ok then
				-- keep the chain alive across transient failures
			end
			if not stopped then
				tern.timer(250, tick)
			end
		end
		tern.timer(250, tick)
	end

	local function board_key(state: State, k: any, cx: any): boolean
		if state.mode ~= nil then
			return draft_key(state, k, cx)
		end
		if k.ctrl and k.name == "d" then
			perform(state, cx, "done", selected_ticket(state))
			return true
		end
		if k.ctrl or k.meta or k.alt then
			return false
		end
		if k.name == "escape" and state.detail_open then
			state.detail_open = false
			return true
		end
		if k.name == "space" then
			state.detail_open = not state.detail_open
			return true
		end
		local sel = model.clamp_selected(state.selected, #state.tickets)
		if k.name == "down" or k.name == "j" then
			state.selected = model.clamp_selected(sel + 1, #state.tickets)
			return true
		end
		if k.name == "up" or k.name == "k" then
			state.selected = model.clamp_selected(sel - 1, #state.tickets)
			return true
		end
		if k.name == "r" and not k.shift then
			reload_from_disk(state, true)
			return true
		end
		local ticket = selected_ticket(state)
		-- "new" needs no ticket; the rest act on the selected one.
		if k.name == "n" then
			return perform(state, cx, "new", ticket)
		end
		if ticket == nil then
			return false
		end
		if k.name == "d" then
			return perform(state, cx, "draft", ticket)
		elseif k.name == "a" then
			return perform(state, cx, "approve", ticket)
		elseif k.name == "c" then
			return perform(state, cx, "confirm", ticket)
		elseif k.name == "r" and k.shift then
			return perform(state, cx, "research", ticket)
		elseif k.name == "s" then
			return perform(state, cx, "cycle", ticket)
		elseif k.name == "b" then
			return perform(state, cx, "block", ticket)
		elseif k.name == "e" then
			return perform(state, cx, "edit", ticket)
		elseif k.name == "enter" then
			return perform(state, cx, "dispatch", ticket)
		end
		return false
	end

	tern.block.define("board", {
		mode = "screen",
		font = "sans",
		init = function(cx: any, args: any, saved: any)
			local path = (args and args[1]) or DEFAULT_PATH
			local raw, err = read_raw(path)
			local tickets: { model.Ticket } = {}
			local sig = ""
			if raw ~= nil then
				tickets = parse_tickets(raw)
				sig = sig_of(raw)
			end
			local selected = 1
			if type(saved) == "table" and type(saved.selected) == "number" then
				selected = saved.selected
			end
			local state: State = {
				path = path,
				tickets = tickets,
				error = err,
				selected = model.clamp_selected(selected, #tickets),
				draft = "",
				message_error = false,
				saving = false,
				dirty = false,
				sig = sig,
				projects = load_projects(projects_path(path)),
				detail_open = false,
			}
			start_auto_reload(state, cx)
			return state
		end,
		view = function(state: State, cx: any)
			return view(state, (cx ~= nil and cx.cols) or 120)
		end,
		title = function(state: State)
			if state.error ~= nil then
				return "Ticket Board (error)"
			end
			return "Ticket Board"
		end,
		key = function(state: State, k: any, cx: any)
			return board_key(state, k, cx)
		end,
		event = function(state: State, ev: any, cx: any)
			if ev.ev == "action" and ev.act == "close-detail" then
				state.detail_open = false
			elseif ev.ev == "action" and ev.act ~= nil then
				-- A row menu carries its row in `item`; buttons act on the
				-- selected ticket (`new` needs neither).
				local ticket = selected_ticket(state)
				local index = index_of_row(state, ev.item)
				if index ~= nil then
					state.selected = index
					ticket = display_tickets(state)[index]
				end
				perform(state, cx, ev.act, ticket)
			elseif ev.ev == "select" or ev.ev == "activate" then
				local index = index_of_row(state, ev.item)
				if index ~= nil then
					state.selected = index
					if ev.ev == "activate" then
						-- Same verb table as Enter: double-click must not
						-- bypass the approval gate.
						perform(state, cx, "dispatch", display_tickets(state)[index])
					end
				end
			end
		end,
		save = function(state: State)
			return { selected = state.selected }
		end,
	})
end

return board
