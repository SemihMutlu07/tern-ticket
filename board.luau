--!strict
-- Ticket Board block logic. `define(tern)` registers the block against the
-- host runtime handed in, so tests/run.luau can drive the real block under
-- plain `luau` with a stubbed `tern`; host.luau just calls `define(tern)`.
--
-- The board sits over one local tickets.jsonl (one JSON object per line),
-- grouped by status with a detail card for the selected ticket. Read by
-- default; the Python helper checks each changed row under flock. Keys:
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
	mode: string?, -- "new" | "edit" | "draft-title" | "revise" while text is being typed
	draft: string,
	message: string?,
	message_error: boolean,
	saving: boolean,
	dispatching: boolean,
	dirty: { [string]: model.Ticket },
	versions: { [string]: string },
	sig: string, -- signature of the file bytes `tickets` came from (auto-reload poll)
	projects: { [string]: any }, -- slug -> projects.jsonl row (cwd/aliases/milestones)
	detail_open: boolean, -- Space toggles the full-width detail overlay (layer)
	view: string, -- "my" | "inbox" | "project" | "all"
	project_filter: string?, -- slug while view == "project"; nil = every project
	image_blobs: { [string]: string }, -- PNG digest -> blob id sent to this pane (content addressed)
	image_missing: { [string]: boolean }, -- digest whose bounded read failed; retried on reload
}

function board.define(tern: any)
	local ui = tern.ui
	local DEFAULT_PATH = tern.plugin.data .. "/tickets.jsonl"

	local MAX_STORE_BYTES = 4 * 1024 * 1024
	-- Visual proposals are copied into <store-dir>/visuals/<sha256>.png by
	-- handback.py. The board only ever reads those bounded local copies.
	local MAX_IMAGE_BYTES = 8 * 1024 * 1024

	-- No stat/mtime in tern.fs: the auto-reload signature is length+hash of
	-- the full bytes (native calls, exempt from the host Lua budget).
	local function sig_of(raw: string): string
		return #raw .. ":" .. tern.sha256(raw)
	end

	-- PNG references are bare 64-character lowercase SHA-256 digests: never
	-- a path, so a ticket line cannot point the board outside visuals/.
	local function valid_png_digest(value: any): boolean
		return type(value) == "string" and #value == 64 and string.match(value, "^[0-9a-f]+$") ~= nil
	end

	-- inbox/draft work never enters implementation sideways: only `a` (which
	-- applies the approved proposal) may leave a visual draft.
	local function visual_gate(t: model.Ticket, act: string): string?
		if t.visual ~= true then
			return nil
		end
		if t.status == "inbox" or t.status == "draft" then
			return "visual ticket: approve the draft with a first — " .. act .. " cannot bypass the approved proposal"
		end
		return nil
	end

	local function visuals_dir(store_path: string): string
		local dir = string.match(store_path, "^(.*)/[^/]*$") or "."
		return dir .. "/visuals"
	end

	local function read_raw(path: string): (string?, string?)
		local ok, raw_or_err = pcall(tern.fs.read, path, MAX_STORE_BYTES)
		if not ok then
			return nil, tostring(raw_or_err)
		end
		return raw_or_err, nil
	end

	local function parse_tickets(raw: string, versions: { [string]: string }?): { model.Ticket }
		local tickets: { model.Ticket } = {}
		for line in string.gmatch(raw, "[^\r\n]+") do
			local text = model.trim(line)
			if text ~= "" then
				local good, decoded = pcall(tern.json.decode, text)
				if good and type(decoded) == "table" then
					table.insert(tickets, decoded)
					if versions and decoded.id then
						versions[decoded.id] = tern.sha256(text)
					end
				end
			end
		end
		return tickets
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

	local function fail(state: State, cx: any, what: string)
		state.message = what
		state.message_error = true
		cx:toast("error", "Ticket Board", what)
		cx:render()
	end

	-- Queue by id: consecutive edits to one ticket coalesce, never replace
	-- another ticket or a hand-back that landed since the last poll.
	local function flush(state: State, cx: any)
		if state.saving then
			return
		end
		local id, ticket = next(state.dirty)
		if not id then
			return
		end
		local line = tern.json.encode(ticket)
		local cmd = { "python3", tern.plugin.dir .. "/handback.py", "--store", state.path,
			"board-save", state.versions[id] or "new" }
		state.saving = true
		state.dirty[id] = nil
		local ran, err = pcall(tern.process.run, cmd, { stdin = line, timeout_ms = 8000 }, function(res: any)
			state.saving = false
			if res.status == 0 then
				state.versions[id] = tern.sha256(line)
			else
				fail(state, cx, "save failed: " .. model.trim(res.stderr))
				if res.status ~= 1 then
					state.dirty[id] = ticket
					return
				end
			end
			state.sig = ""
			flush(state, cx)
			cx:render()
		end)
		if not ran then
			state.saving = false
			state.dirty[id] = ticket
			fail(state, cx, "save failed: " .. tostring(err))
		end
	end

	local function persist(state: State, cx: any, ticket: model.Ticket)
		if not ticket.id then
			fail(state, cx, "cannot save a ticket without an id")
			return
		end
		state.dirty[ticket.id] = ticket
		flush(state, cx)
	end

	-- Views are filters over the same store, never separate lists: a ticket
	-- moved in one view is the same ticket everywhere. `all` is the original
	-- board, so the table behaviour stays available.
	local VIEW_ORDER = { "my", "inbox", "project", "all" }
	local VIEW_LABEL = { my = "My issues", inbox = "Inbox", project = "Projects", all = "All issues" }

	local function matches_view(state: State, ticket: model.Ticket, view: string, project: string?): boolean
		local status = ticket.status or ""
		if view == "my" then
			-- Active commitments: approved and in flight, not raw intake.
			return status == "open" or status == "doing" or status == "review" or status == "blocked"
		elseif view == "inbox" then
			-- What needs a human: raw capture, agent proposal, agent
			-- hand-back, or a blocker. The agent never accepts its own work.
			return status == "inbox" or status == "draft" or status == "blocked" or status == "review"
		elseif view == "project" then
			if ticket.project == nil or ticket.project == "" then
				return false
			end
			return project == nil or ticket.project == project
		end
		return true
	end

	local function project_slugs(state: State): { string }
		local seen: { [string]: boolean } = {}
		local out: { string } = {}
		local function add(slug: any)
			if type(slug) == "string" and slug ~= "" and not seen[slug] then
				seen[slug] = true
				table.insert(out, slug)
			end
		end
		for slug in state.projects do
			add(slug)
		end
		for _, ticket in state.tickets do
			add(ticket.project)
		end
		table.sort(out)
		return out
	end

	-- Display order is grouped by status (see model.grouped) after the
	-- current view filter; `selected` indexes this list and stays anchored
	-- to its ticket across status moves.
	local function display_tickets(state: State): { model.Ticket }
		local out: { model.Ticket } = {}
		for _, ticket in state.tickets do
			if matches_view(state, ticket, state.view, state.project_filter) then
				table.insert(out, ticket)
			end
		end
		return model.grouped(out)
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

	-- Keep the selected ticket if the new view still shows it, otherwise
	-- land on the first row instead of pointing at a hidden index.
	local function set_view(state: State, view: string, project: string?)
		local current = selected_ticket(state)
		state.view = view
		state.project_filter = project
		if current ~= nil then
			state.selected = index_of_ticket(state, current) or 1
		else
			state.selected = 1
		end
	end

	local function cycle_view(state: State, step: number)
		local at = 1
		for i, v in VIEW_ORDER do
			if v == state.view then
				at = i
			end
		end
		local next_view = VIEW_ORDER[(at - 1 + step) % #VIEW_ORDER + 1]
		set_view(state, next_view, if next_view == "project" then state.project_filter else nil)
	end

	local function cycle_project(state: State)
		local slugs = project_slugs(state)
		if #slugs == 0 then
			state.message = "no projects registered or used by a ticket"
			state.message_error = false
			return
		end
		local at = nil
		for i, slug in slugs do
			if slug == state.project_filter then
				at = i
			end
		end
		local next_project: string? = if at == nil then slugs[1] elseif at == #slugs then nil else slugs[at + 1]
		set_view(state, "project", next_project)
	end

	-- Enter: write `<data>/<id>.md` (regenerating the managed ticket body and
	-- the active kind's instructions, so no stale draft/research command
	-- survives a re-dispatch; text outside the markers is kept), then ask
	-- the WINDOW half (via kv) to open `omp @<file>` in a new tab WITHOUT
	-- focus (`layout:new_tab(..., {focus=false})` -- the host-side
	-- `tern new tab` CLI always reveals, i.e. steals focus). The window
	-- half writes the pane id back to kv; we poll for it here. Dispatching
	-- starts work only after the window reports a successful launch.
	-- kind: "impl" (do the work, flips to doing) | "draft" (agent proposes
	-- draft_* fields, status untouched) | "research" (approved tickets only,
	-- records findings, status untouched).
	local function dispatch(state: State, cx: any, ticket: model.Ticket, kind: string?)
		kind = kind or "impl"
		if state.dispatching then
			fail(state, cx, "Waiting for the previous tab to open")
			return
		end
		local dir = string.match(state.path, "^(.*)/[^/]*$") or "."
		local md = dir .. "/" .. (ticket.id or "ticket") .. ".md"
		local helper = (tern.plugin.dir or "") .. "/handback.py"
		local write_ok, write_err = pcall(function()
			local existing: string? = nil
			if tern.fs.exists(md) then
				existing = tern.fs.read(md)
			end
			local rendered = model.dispatch_markdown(existing, ticket, {
				helper = helper,
				store = state.path,
				projects = known_project_slugs(state),
			}, kind)
			if rendered ~= existing then
				tern.fs.write(md, rendered)
			end
		end)
		if not write_ok then
			fail(state, cx, "dispatch failed, cannot write " .. md .. ": " .. tostring(write_err))
			return
		end
		state.dispatching = true
		local agent = ticket.agent or "omp"
		local project_row = state.projects[ticket.project or ticket.draft_project or ""]
		local cwd = ticket.cwd or (project_row ~= nil and project_row.cwd) or (ticket.resume and ticket.resume.cwd) or dir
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
				state.dispatching = false
				ticket.pane = res.pane
				if kind == "impl" then
					if ticket.status ~= "doing" then
						ticket.status = "doing"
						model.clear_handback(ticket, false)
						state.selected = index_of_ticket(state, ticket) or state.selected
					end
					model.add_checkpoint(ticket, "dispatched", "you", now_iso(), { pane = res.pane, agent = agent })
				end
				state.message = "dispatched " .. (ticket.id or "?") .. " (" .. kind .. ") → agent pane " .. tostring(res.pane) .. " (tab opened without stealing focus)"
				state.message_error = false
				persist(state, cx, ticket)
				cx:render()
				return
			end
			if tern.now() > deadline then
				state.dispatching = false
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
		-- An empty revision note clears a pending revision; other inline
		-- edits ignore an empty value (nothing to save).
		if title == "" and mode ~= "revise" then
			return
		end
		if mode == "new" then
			local ticket = model.new_ticket(model.next_id(state.tickets), title)
			ticket.raw = title -- verbatim, preserved through drafting
			ticket.created_at = now_iso()
			model.add_checkpoint(ticket, "created", "you", ticket.created_at)
			table.insert(state.tickets, ticket)
			-- A raw capture is inbox work: show the queue it landed in instead
			-- of leaving the selection on a hidden row in My issues.
			state.view = "inbox"
			state.project_filter = nil
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx, ticket)
		elseif mode == "edit" then
			local ticket = selected_ticket(state)
			if ticket ~= nil then
				ticket.title = title
				persist(state, cx, ticket)
			end
		elseif mode == "draft-title" then
			local ticket = selected_ticket(state)
			if ticket ~= nil then
				ticket.draft_title = title
				persist(state, cx, ticket)
			end
		elseif mode == "revise" then
			local ticket = selected_ticket(state)
			if ticket ~= nil and ticket.visual and ticket.status == "draft" then
				ticket.revision_note = if title == "" then nil else title
				state.message = if ticket.revision_note == nil
					then "revision note cleared"
					else "revision noted — press d to redraft; approval stays blocked until the fresh proposal lands"
				state.message_error = false
				persist(state, cx, ticket)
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
		-- Title first: the T-id is a stable key, not the name you read.
		local cells: { any } = {
			{ { t = ticket.title or "(untitled)", s = "" } },
		}
		if flags.project then
			table.insert(cells, { { t = ticket.project or "", s = "muted" } })
		end
		table.insert(cells, { { t = ticket.priority or "", s = "mono muted" } })
		if flags.milestone then
			table.insert(cells, { { t = ticket.milestone or "", s = "mono muted" } })
		end
		if flags.notes then
			local notes: { string } = {}
			if ticket.visual then
				table.insert(notes, if ticket.revision_note ~= nil and ticket.revision_note ~= "" then "visual · revise" else "visual")
			end
			if ticket.issue ~= nil then
				table.insert(notes, "#" .. tostring(ticket.issue))
			end
			if ticket.tab ~= nil then
				table.insert(notes, "tab " .. tostring(ticket.tab))
			end
			if ticket.resume and ticket.resume.session then
				local source = if string.sub(ticket.resume.session, 1, 4) == "ses_" then "OpenCode" else "OMP"
				table.insert(notes, source .. " · g")
			elseif ticket.pane ~= nil then
				table.insert(notes, "pane " .. tostring(ticket.pane))
			end
			table.insert(cells, { { t = table.concat(notes, " · "), s = "muted" } })
		end
		table.insert(cells, { { t = ticket.id or "?", s = "mono muted" } })
		return {
			id = row_id(ticket, display_index),
			cells = cells,
			-- Full title as the row tooltip: narrow truncation is lossy.
			title = ticket.title,
			menu = { "dispatch", "cycle-status", "block", "draft", "visual-draft", "approve", "research", "edit", "done" },
		}
	end

	local function table_cols(flags: ColFlags, with_heads: boolean): { any }
		local cols: { any } = {
			{ id = "title", head = "Title", grow = 1, truncate = "end", priority = 3 },
		}
		if flags.project then
			table.insert(cols, { id = "project", head = "Project", priority = 1 })
		end
		table.insert(cols, { id = "pri", head = "Pri", mono = true, priority = 2 })
		if flags.milestone then
			table.insert(cols, { id = "milestone", head = "Milestone", mono = true, priority = 0 })
		end
		if flags.notes then
			table.insert(cols, { id = "notes", head = "Links", priority = 0 })
		end
		table.insert(cols, { id = "ticket", head = "ID", mono = true, priority = 0 })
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

	-- Assigned below, after the safe path resolver; detail_parts only needs
	-- the function value at render time.
	local image_node: (State, any, any, string, string) -> any

	-- Split out so the narrow-mode overlay reuses the same body instead of
	-- nesting a card inside the overlay card.
	local function detail_parts(state: State, tiny: boolean, cx: any): ({ any }, model.Ticket?)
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
		add(kv_row("Agent blocked", if ticket.status == "blocked" then ticket.hb_why else nil))
		add(kv_row("Hand-back", ticket.hb_at))
		local status_row: { any } = {
			ui.badge(status, status_tone(status)),
			ui.text({ { t = ticket.priority or "", s = "mono muted" } }),
			ui.text({ { t = ticket.project or "", s = "muted" } }),
		}
		if ticket.visual then
			table.insert(status_row, ui.badge("visual", "info"))
			if ticket.revision_note ~= nil and ticket.revision_note ~= "" then
				table.insert(status_row, ui.badge("revise", "warning"))
			end
		end
		local body: { any } = {
			ui.row(status_row, { gap = "sm", align = "center" }),
			ui.text({ { t = ticket.title or "(untitled)", s = "strong" } }),
		}
		if ticket.resume then
			table.insert(body, ui.text({ { t = "Last  ", s = "muted" }, { t = ticket.resume.last, s = "" } }))
			table.insert(body, ui.text({ { t = "Next  ", s = "strong" }, { t = ticket.resume.next, s = "" } }))
			if ticket.resume.session then
				table.insert(body, ui.button("Resume conversation", { size = "sm", keys = { "g" }, actions = { click = "resume" } }))
			end
		end
		-- Canonical content is the ticket's prior knowledge: read it here,
		-- not by leaving the board for the generated Markdown file.
		local function section_block(label: string, value: string?)
			if value ~= nil and value ~= "" then
				table.insert(body, ui.rule({ { t = label, s = "muted" } }))
				table.insert(body, ui.text({ { t = value, s = "" } }))
			end
		end
		section_block("Problem", ticket.description)
		section_block("Scope", ticket.scope)
		if ticket.acceptance ~= nil and #ticket.acceptance > 0 then
			table.insert(body, ui.rule({ { t = "Acceptance", s = "muted" } }))
			for _, item in ticket.acceptance do
				table.insert(body, ui.text({ { t = "☐ ", s = "muted" }, { t = item, s = "" } }))
			end
		end
		if ticket.steps ~= nil and #ticket.steps > 0 then
			table.insert(body, ui.rule({ { t = "Steps", s = "muted" } }))
			for i, step in ticket.steps do
				table.insert(body, ui.text({ { t = i .. ". ", s = "muted" }, { t = step, s = "" } }))
			end
		end
		if ticket.research ~= nil and ticket.research ~= "" then
			section_block("Research", ticket.research)
			for _, source in ticket.sources or {} do
				table.insert(body, ui.text({ { t = "↳ ", s = "muted" }, { t = source, s = "muted" } }))
			end
		end
		if ticket.hb_done ~= nil then
			table.insert(body, ui.rule({ { t = "Agent hand-back · claim, not accepted", s = "warning" } }))
			table.insert(body, ui.text({ { t = ticket.hb_done, s = "" } }))
			for _, check in ticket.hb_checks or {} do
				table.insert(body, ui.text({ { t = "✓ ", s = "success" }, { t = check, s = "muted" } }))
			end
		end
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
		-- Visual tickets: the pictures are the proposal. Only the selected
		-- ticket renders here, so a long board never loads every screenshot.
		if ticket.visual then
			local heading = if status == "draft"
				then "Visual · proposal not applied (a approves)"
				elseif status == "review" then "Visual · before / proposal / after"
				else "Visual plan"
			table.insert(body, ui.rule({ { t = heading, s = "muted" } }))
			if ticket.revision_note ~= nil and ticket.revision_note ~= "" then
				table.insert(body, ui.text({
					{ t = "Revision requested  ", s = "warning" },
					{ t = ticket.revision_note, s = "warning" },
				}))
				table.insert(body, ui.text({
					{ t = "d redrafts with this note; a stays blocked until a fresh draft clears it.", s = "muted" },
				}))
			end
			local function picture(label: string, digest: any)
				local node = image_node(state, cx, digest, label .. " — " .. (ticket.id or "ticket"), label)
				if node ~= nil then
					table.insert(body, ui.text({ { t = label, s = "muted" } }))
					table.insert(body, node)
				end
			end
			picture("Before", ticket.before_png)
			picture("Proposal", ticket.proposal_png)
			if status == "review" then
				if ticket.after_png == nil or ticket.after_png == "" then
					table.insert(body, ui.text({
						{ t = "After image missing — the review hand-back must copy one with --after.", s = "warning" },
					}))
				else
					picture("After", ticket.after_png)
				end
			end
			if status == "draft" and not valid_png_digest(ticket.proposal_png) then
				table.insert(body, ui.text({
					{ t = "No proposal image recorded — approval stays blocked until a draft hand-back copies one.", s = "warning" },
				}))
			end
			if ticket.preserve ~= nil and ticket.preserve ~= "" then
				table.insert(body, ui.text({ { t = "Preserve", s = "strong" }, { t = "  " .. ticket.preserve, s = "" } }))
			end
		end
		table.insert(body, ui.rule({ { t = "Actions", s = "muted" } }))
		-- Only actions that can do something in this state: a wall of
		-- no-op buttons reads as noise. One wrapping row (CSS flex-wrap
		-- via role) so fixed rows never clip at narrow pane widths.
		local actions: { any } = {}
		local function action(label: string, act: string, variant: string?)
			table.insert(actions, ui.button(label, { variant = variant, size = "sm", actions = { click = act } }))
		end
		action("Dispatch", "dispatch", "primary")
		action("Status", "cycle")
		action("Block", "block")
		if status == "inbox" or status == "draft" then
			action("Draft", "draft")
			action("Visual draft", "visual-draft")
		end
		if status == "draft" then
			if ticket.visual then
				action(if ticket.revision_note ~= nil and ticket.revision_note ~= "" then "Edit revision" else "Revise", "revise")
			end
			action("Approve", "approve")
			action("Confirm", "confirm")
		end
		if status == "open" then
			action("Research", "research")
		end
		action("Edit", "edit")
		action("Done", "done")
		table.insert(body, ui.node("row", { role = "tb.actions", gap = "sm" }, actions))
		return body, ticket
	end

	local function detail_card(state: State, tiny: boolean, cx: any): any
		local body, ticket = detail_parts(state, tiny, cx)
		if ticket == nil then
			return ui.card({ { t = "Ticket Board", s = "strong" } }, body, { icon = "list" })
		end
		local meta: { any } = { { t = capitalize(ticket.status or "open"), s = "muted" } }
		if ticket.visual then
			table.insert(meta, { t = " · visual", s = "muted" })
		end
		return ui.card(
			{ { t = ticket.id or "?", s = "mono strong" } },
			body,
			{ icon = "list", meta = meta }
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
			if ticket.visual then
				flags.notes = true
			end
			if ticket.project ~= nil and ticket.project ~= "" then
				flags.project = true
			end
			if ticket.milestone ~= nil and ticket.milestone ~= "" then
				flags.milestone = true
			end
			if ticket.issue ~= nil or ticket.tab ~= nil or ticket.pane ~= nil or (ticket.resume and ticket.resume.session) then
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

	local function count_view(state: State, view: string): number
		local n = 0
		for _, ticket in state.tickets do
			if matches_view(state, ticket, view, state.project_filter) then
				n += 1
			end
		end
		return n
	end

	local function project_name(state: State, slug: string): string
		local row = state.projects[slug]
		if type(row) == "table" and type(row.name) == "string" and row.name ~= "" then
			return row.name
		end
		return slug
	end

	-- The in-panel navigation rail. Tern's own sidebar is chrome and cannot
	-- host a plugin, so the Linear hierarchy lives inside the block: the
	-- same filtered store, never a second list. In a split the rail lists
	-- every project; in a stacked narrow pane it shrinks to one row.
	local function nav_view(state: State, rail: boolean): any
		local buttons: { any } = {}
		local function nav_button(label: string, act: string, active: boolean, keys: { string }?)
			table.insert(buttons, ui.button(label, {
				size = "sm",
				on = active,
				variant = if active then "primary" else "quiet",
				keys = keys,
				actions = { click = act },
			}))
		end
		nav_button("My issues " .. tostring(count_view(state, "my")), "view-my", state.view == "my")
		nav_button("Inbox " .. tostring(count_view(state, "inbox")), "view-inbox", state.view == "inbox")
		if rail then
			nav_button("All issues " .. tostring(#state.tickets), "view-all", state.view == "all")
			table.insert(buttons, ui.rule({ { t = "Projects", s = "muted" } }))
			nav_button("All projects", "view-project", state.view == "project" and state.project_filter == nil)
			for _, slug in project_slugs(state) do
				nav_button(project_name(state, slug), "project:" .. slug, state.view == "project" and state.project_filter == slug)
			end
		else
			nav_button("Projects · " .. (state.project_filter or "All"), "view-project", state.view == "project", { "p" })
			nav_button("All issues", "view-all", state.view == "all")
		end
		if rail then
			return ui.col(buttons, { gap = "sm", key = "nav" })
		end
		return ui.node("row", { role = "tb.nav", gap = "sm" }, buttons)
	end

	local function view(state: State, cols: number, cx: any): any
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

		-- Split panes get the Linear reading order: rail, working list,
		-- issue. A stacked narrow pane keeps a compact wrapping nav row.
		local body: { any } = { head }
		if state.error ~= nil then
			table.insert(body, ui.text({ { t = state.error, s = "error" } }))
		else
			-- Tiles need ~150px each (7 groups): >=110 cols tiles, 84-109
			-- kv-inline (wraps between pairs only), <84 hand-spanned line.
			local stats_node = if cols >= 110
				then stats_row(state)
				elseif narrow then stats_line(state)
				else stats_inline(state)
			if narrow then
				table.insert(body, nav_view(state, false))
				table.insert(body, stats_node)
				-- Same keyed path as wide (main.split.stack.groups) so list
				-- view state survives threshold crossings.
				table.insert(body, ui.col({ ui.col({ groups_view(state, cols), detail_card(state, tiny, cx) }, { gap = "md", key = "stack" }) }, { key = "split" }))
			else
				table.insert(
					body,
					ui.el("div", { class = "tb-workspace", key = "workspace" }, {
						ui.el("div", { class = "tb-rail", key = "rail" }, { nav_view(state, true) }),
						ui.el("div", { class = "tb-main", key = "main" }, {
							stats_node,
							ui.el("div", { class = "tb-split", key = "split" }, {
								ui.el("div", { class = "tb-list", key = "stack" }, { groups_view(state, cols) }),
								ui.el("div", { class = "tb-detail" }, { detail_card(state, tiny, cx) }),
							}),
						}),
					})
				)
			end
		end

		local dock_lines: { any } = {}
		if narrow and state.mode == nil then
			-- The full card lives below the list in a split. Keep the next
			-- action in view even when the list is taller than the pane.
			local ticket = selected_ticket(state)
			if ticket and ticket.resume then
				table.insert(dock_lines, ui.text({
					{ t = (ticket.id or "?") .. "  Next  ", s = "strong" },
					{ t = ticket.resume.next, s = "" },
				}))
			end
		end
		if state.mode ~= nil then
			local label = if state.mode == "new"
				then "New ticket"
				elseif state.mode == "draft-title" then "Draft title"
				elseif state.mode == "revise" then "Revision note (d redrafts)"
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
		local hint = "↑↓/jk move · v view · p project · g resume · o agent · s status · b block · n new · d draft · a approve · c confirm · ⇧R research · e edit · ↵ dispatch · ⌃d done · r reload"
		if tiny then
			hint = "g resume · n new · v view · ↵ dispatch · s status"
		elseif narrow then
			hint = "↑↓/jk · Space details · v view · g resume · n new · s status · ↵ dispatch"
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
			local parts, _ = detail_parts(state, tiny, cx)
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
		if act == "view-my" or act == "view-inbox" or act == "view-project" or act == "view-all" then
			set_view(state, string.sub(act, 6), if act == "view-project" then state.project_filter else nil)
			return true
		end
		if act == "project-next" then
			cycle_project(state)
			return true
		end
		if string.sub(act, 1, 8) == "project:" then
			set_view(state, "project", string.sub(act, 9))
			return true
		end
		if ticket == nil then
			return false
		end
		if act == "resume" then
			if ticket.resume and ticket.resume.session then
				tern.kv.set("resume-intent", ticket.resume)
			else
				fail(state, cx, "No saved conversation for " .. (ticket.id or "?"))
			end
		elseif act == "agent" then
			ticket.agent = if ticket.agent == "opencode" then "omp" else "opencode"
			state.message = (ticket.id or "?") .. " dispatch: " .. ticket.agent
			state.message_error = false
			persist(state, cx, ticket)
		elseif act == "dispatch" then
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
		elseif act == "visual-draft" then
			-- Same drafting path as `d`, with the visual contract switched on
			-- before the prompt file is written (model reads ticket.visual).
			if ticket.status == "inbox" or ticket.status == "draft" then
				if state.dispatching then
					fail(state, cx, "Waiting for the previous tab to open")
				else
					ticket.visual = true
					dispatch(state, cx, ticket, "draft")
				end
			else
				state.message = "visual draft only from inbox (found " .. (ticket.status or "?") .. ")"
				state.message_error = false
				cx:render()
			end
		elseif act == "revise" then
			if ticket.visual and ticket.status == "draft" then
				state.mode = "revise"
				state.draft = ticket.revision_note or ""
				state.message = nil
			else
				state.message = "revise applies to a visual draft"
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
			persist(state, cx, ticket)
		elseif act == "approve" then
			if ticket.status ~= "draft" then
				state.message = "nothing to approve — draft first with d"
				state.message_error = false
				cx:render()
			elseif ticket.visual and ticket.revision_note ~= nil and ticket.revision_note ~= "" then
				state.message = "revision pending — press d to redraft; approval is blocked until the fresh proposal lands"
				state.message_error = true
				cx:render()
			elseif ticket.visual and not valid_png_digest(ticket.before_png) then
				state.message = "visual draft has no before image — capture one with d (approval blocked)"
				state.message_error = true
				cx:render()
			elseif ticket.visual and not valid_png_digest(ticket.proposal_png) then
				state.message = "visual draft has no proposal image — re-draft with d (approval blocked)"
				state.message_error = true
				cx:render()
			elseif ticket.visual and (ticket.preserve == nil or model.trim(ticket.preserve) == "") then
				state.message = "visual draft has no preserve text — say what must stay with d (approval blocked)"
				state.message_error = true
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
					if state.view == "inbox" then
						state.view = "my"
						state.project_filter = nil
					end
					state.selected = index_of_ticket(state, ticket) or state.selected
					state.message = (ticket.id or "?") .. " approved → open"
					state.message_error = false
					persist(state, cx, ticket)
				end
			end
		elseif act == "cycle" or act == "cycle-status" then
			local gated = visual_gate(ticket, "s")
			if gated ~= nil then
				state.message = gated
				state.message_error = false
				cx:render()
				return true
			end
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
			-- Opening inbox work moves it to the active queue; keep the same
			-- ticket selected instead of letting the filter hide it.
			if state.view == "inbox" and (ticket.status == "open" or ticket.status == "doing") then
				state.view = "my"
				state.project_filter = nil
			end
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx, ticket)
		elseif act == "block" then
			-- draft -> blocked -> s -> open would bypass the approval gate.
			local gated = visual_gate(ticket, "b")
			if gated ~= nil then
				state.message = gated
				state.message_error = false
				cx:render()
				return true
			end
			if ticket.status == "draft" then
				state.message = "draft: approve (a) or decline first; b cannot bypass approval"
				state.message_error = false
				cx:render()
				return true
			end
			model.toggle_blocked(ticket)
			model.clear_handback(ticket, ticket.status == "review")
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx, ticket)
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
			local gated = visual_gate(ticket, "done")
			if gated ~= nil then
				state.message = gated
				state.message_error = false
				cx:render()
				return true
			end
			model.mark_done(ticket)
			model.clear_handback(ticket, true) -- provenance survives done; hb_why goes
			model.add_checkpoint(ticket, "completed", "you", now_iso())
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx, ticket)
		else
			return false
		end
		return true
	end

	-- Assigned with the image cache helpers below; called by reload.
	local prune_image_cache: (State) -> ()

	-- Re-read the store when its bytes changed (agent hand-back, editor,
	-- another board). Selection is preserved by ticket id; while the human
	-- is typing a draft or a save is in flight the poll defers instead.
	local function reload_from_disk(state: State, force: boolean): boolean
		if state.saving or state.dispatching or next(state.dirty) ~= nil then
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
			state.versions = {}
			state.tickets = parse_tickets(raw, state.versions)
			state.error = nil
			state.sig = sig
			state.projects = load_projects(projects_path(state.path))
			prune_image_cache(state)
		if selected_id ~= nil then
			local idx = index_of_row(state, selected_id)
			state.selected = idx or 1
		end
		state.selected = model.clamp_selected(state.selected, #display_tickets(state))
		-- A fresh hand-back that clears the last pending revision note also
		-- clears the gate message it produced; leaving it would claim
		-- approval is blocked after the board has already unblocked it.
		if state.message ~= nil and string.find(state.message, "revision pending", 1, true) ~= nil then
			local pending = false
			for _, ticket in state.tickets do
				if ticket.revision_note ~= nil and ticket.revision_note ~= "" then
					pending = true
					break
				end
			end
			if not pending then
				state.message = nil
			end
		end
		return true
	end

	-- Blob ids are per-pane and content addressed by digest, so a digest is
	-- read and sent once. A reload retries missing files (the hand-back may
	-- have just copied one in) and drops blobs no ticket references.
	local function referenced_digests(state: State): { [string]: boolean }
		local used: { [string]: boolean } = {}
		for _, ticket in state.tickets do
			for _, digest in { ticket.before_png, ticket.proposal_png, ticket.after_png } do
				if valid_png_digest(digest) then
					used[digest :: string] = true
				end
			end
		end
		return used
	end

	prune_image_cache = function(state: State)
		local used = referenced_digests(state)
		for digest in state.image_blobs do
			if not used[digest] then
				state.image_blobs[digest] = nil
			end
		end
		state.image_missing = {}
	end

	-- One resolver for model and board: model.visual_path owns the
	-- store-relative path once it is available; until then the same safe
	-- <store-dir>/visuals/<digest>.png shape (digest already validated).
	local function png_path(state: State, digest: any): string?
		if not valid_png_digest(digest) then
			return nil
		end
		if type(model.visual_path) == "function" then
			local path = model.visual_path(state.path, digest)
			if type(path) == "string" and path ~= "" then
				return path
			end
			return nil
		end
		return visuals_dir(state.path) .. "/" .. digest .. ".png"
	end

	-- Selected ticket only (detail_parts): list rows never load pictures.
	image_node = function(state: State, cx: any, digest: any, alt: string, label: string): any
		if digest == nil or digest == "" then
			return nil
		end
		if not valid_png_digest(digest) then
			return ui.text({ { t = label .. " image missing (invalid reference)", s = "warning" } })
		end
		local blob = state.image_blobs[digest]
		if blob == nil then
			if state.image_missing[digest] then
				return ui.text({ { t = label .. " image missing", s = "warning" } })
			end
			if cx == nil or type(cx.blob) ~= "function" then
				return ui.text({ { t = label .. " image unavailable here", s = "muted" } })
			end
			local path = png_path(state, digest)
			if path == nil then
				return ui.text({ { t = label .. " image missing", s = "warning" } })
			end
			local read_ok, bytes = pcall(tern.fs.read, path, MAX_IMAGE_BYTES)
			if not read_ok or type(bytes) ~= "string" or bytes == "" then
				state.image_missing[digest] = true
				return ui.text({ { t = label .. " image missing", s = "warning" } })
			end
			local sent, id = pcall(cx.blob, cx, bytes, "image/png")
			if not sent or type(id) ~= "string" then
				state.image_missing[digest] = true
				return ui.text({ { t = label .. " image missing", s = "warning" } })
			end
			state.image_blobs[digest] = id
			blob = id
		end
		return ui.node("image", { blob = blob, alt = alt, max = { h = "10lines" } })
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
		local sel = model.clamp_selected(state.selected, #display_tickets(state))
		if k.name == "down" or k.name == "j" then
			state.selected = model.clamp_selected(sel + 1, #display_tickets(state))
			return true
		end
		if k.name == "up" or k.name == "k" then
			state.selected = model.clamp_selected(sel - 1, #display_tickets(state))
			return true
		end
		if k.name == "r" and not k.shift then
			if next(state.dirty) then
				flush(state, cx)
			else
				reload_from_disk(state, true)
			end
			return true
		end
		local ticket = selected_ticket(state)
		-- "new" needs no ticket; the rest act on the selected one.
		if k.name == "n" then
			return perform(state, cx, "new", ticket)
		end
		if k.name == "v" then
			cycle_view(state, 1)
			return true
		end
		if k.name == "p" then
			cycle_project(state)
			return true
		end
		if ticket == nil then
			return false
		end
		if k.name == "g" then
			return perform(state, cx, "resume", ticket)
		elseif k.name == "o" then
			return perform(state, cx, "agent", ticket)
		elseif k.name == "d" then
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
			local versions = {}
			if raw ~= nil then
				tickets = parse_tickets(raw, versions)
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
				dispatching = false,
				dirty = {},
				versions = versions,
				sig = sig,
				projects = load_projects(projects_path(path)),
				detail_open = false,
				view = "my", -- always land on the working queue; v reaches the others
				project_filter = nil,
				image_blobs = {},
				image_missing = {},
			}
			state.selected = model.clamp_selected(selected, #display_tickets(state))
			start_auto_reload(state, cx)
			return state
		end,
		view = function(state: State, cx: any)
			return view(state, (cx ~= nil and cx.cols) or 120, cx)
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
			-- View is intentionally not restored: an old saved "all" kept
			-- reopening the board on the legacy table.
			return { selected = state.selected }
		end,
	})
end

return board
