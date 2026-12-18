--!strict
-- Ticket Board block logic. `define(tern)` registers the block against the
-- host runtime handed in, so tests/run.luau can drive the real block under
-- plain `luau` with a stubbed `tern`; host.luau just calls `define(tern)`.
--
-- Linear-inspired workspace over one local tickets.jsonl: left navigation
-- rail with projects & store health footer, attention-first grouped issue
-- rows with live agent telemetry, and a docked right inspector with handoff,
-- agent claims, properties, activity timeline, and context-aware actions.

local model = require("./model")

local board = {}

type State = {
	path: string,
	tickets: { model.Ticket },
	error: string?,
	selected: number, -- index into display order
	mode: string?, -- "new" | "edit" | "draft-title" | "revise" while typing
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
	doctor_open: boolean, -- ! or clicking health chip opens integrity diagnostics overlay
	view: string, -- "my" | "inbox" | "project" | "all"
	project_filter: string?, -- slug while view == "project"; nil = every project
	status_filter: string?, -- optional status pill filter ("review"|"doing"|...)
	live_panes: { [string]: any }, -- pane id string -> live snapshot published by window.luau
	live_sig: string, -- signature of live_panes to avoid needless re-renders
	image_blobs: { [string]: string }, -- PNG digest -> blob id sent to this pane
	image_missing: { [string]: boolean }, -- digest whose bounded read failed; retried on reload
}

function board.define(tern: any)
	local ui = tern.ui
	local el = ui.el
	local DEFAULT_PATH = tern.plugin.data .. "/tickets.jsonl"

	local MAX_STORE_BYTES = 4 * 1024 * 1024
	local MAX_IMAGE_BYTES = 8 * 1024 * 1024

	local function sig_of(raw: string): string
		return #raw .. ":" .. tern.sha256(raw)
	end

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
		return "1970-01-01T00:00:00Z"
	end

	local function short_path(p: string?): string
		if p == nil or p == "" then
			return "—"
		end
		return (string.gsub(p, "^/home/[^/]+", "~"))
	end

	local function short_time(iso: string?): string
		if type(iso) ~= "string" or #iso < 16 then
			return iso or ""
		end
		return string.sub(iso, 6, 10) .. " " .. string.sub(iso, 12, 16)
	end

	local function projects_path(tickets_path: string): string
		local dir = string.match(tickets_path, "^(.*)/[^/]*$") or "."
		return dir .. "/projects.jsonl"
	end

	local function load_projects(path: string): { [string]: any }
		local raw = read_raw(path)
		if raw == nil then
			return {}
		end
		local map: { [string]: any } = {}
		for line in string.gmatch(raw, "[^\r\n]+") do
			local text = model.trim(line)
			if text ~= "" then
				local good, decoded = pcall(tern.json.decode, text)
				if good and type(decoded) == "table" and type(decoded.slug) == "string" then
					map[decoded.slug] = decoded
				end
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
		for slug in state.projects do
			add(slug)
		end
		for _, ticket in state.tickets do
			add(ticket.project)
		end
		table.sort(out)
		return out
	end

	local function read_live_panes(): ({ [string]: any }, string)
		if tern.kv == nil or type(tern.kv.get) ~= "function" then
			return {}, ""
		end
		local ok, snap = pcall(tern.kv.get, "live-panes")
		if not ok or type(snap) ~= "table" then
			return {}, ""
		end
		local keys: { string } = {}
		for k in snap do
			table.insert(keys, tostring(k))
		end
		table.sort(keys)
		local parts: { string } = {}
		for _, k in keys do
			local v = snap[k]
			if type(v) == "table" then
				table.insert(parts, k .. ":" .. tostring(v.alive) .. ":" .. tostring(v.state) .. ":" .. tostring(v.busy) .. ":" .. tostring(v.last_message or ""))
			end
		end
		return snap, table.concat(parts, "|")
	end

	local function live_info_for(state: State, ticket: model.Ticket): (string, string?, number?)
		local pane_id = ticket.pane or (ticket.resume and ticket.resume.pane)
		if pane_id == nil then
			return "none", nil, nil
		end
		if next(state.live_panes) == nil then
			return "unknown", nil, pane_id
		end
		local info = state.live_panes[tostring(pane_id)]
		if type(info) ~= "table" or info.exited ~= nil or info.alive == false then
			return "dead", nil, pane_id
		end
		if info.state == "waiting_input" then
			return "wait", info.last_message, pane_id
		end
		if info.state == "working" or info.busy == true then
			return "work", info.last_message, pane_id
		end
		return "idle", info.last_message, pane_id
	end

	local function count_live_agents(state: State): (number, number)
		local live = 0
		local waiting = 0
		for _, info in state.live_panes do
			if type(info) == "table" and info.alive ~= false and info.exited == nil then
				if info.state == "waiting_input" then
					live += 1
					waiting += 1
				elseif info.state == "working" or info.busy == true then
					live += 1
				end
			end
		end
		return live, waiting
	end

	local function fail(state: State, cx: any, what: string)
		state.message = what
		state.message_error = true
		if cx ~= nil then
			cx:toast("error", "Ticket Board", what)
			cx:render()
		end
	end

	-- Persist only changed tickets through handback.py under flock.
	local function flush(state: State, cx: any)
		if state.saving then
			return
		end
		local id, ticket = next(state.dirty)
		if not id then
			return
		end
		local line = tern.json.encode(ticket)
		local cmd = { "python3", (tern.plugin.dir or "") .. "/handback.py", "--store", state.path,
			"board-save", state.versions[id] or "new" }
		state.saving = true
		state.dirty[id] = nil
		local ran, err = pcall(tern.process.run, cmd, { stdin = line, timeout_ms = 8000 }, function(res: any)
			state.saving = false
			if res.status == 0 then
				state.versions[id] = tern.sha256(line)
			else
				fail(state, cx, "save failed: " .. model.trim(res.stderr or ""))
				if res.status ~= 1 then
					state.dirty[id] = ticket
					return
				end
			end
			state.sig = ""
			flush(state, cx)
			if cx ~= nil then
				cx:render()
			end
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

	local VIEW_ORDER = { "my", "inbox", "project", "all" }

	local function group_of(ticket: model.Ticket): string
		return model.GROUPS[model.status_rank(ticket.status)]
	end

	local function matches_view(state: State, ticket: model.Ticket, view: string, project: string?): boolean
		local status = group_of(ticket)
		if view == "my" then
			return status == "open" or status == "doing" or status == "blocked" or status == "review"
		elseif view == "inbox" then
			return status == "inbox" or status == "draft"
		elseif view == "project" then
			if ticket.project == nil or ticket.project == "" then
				return false
			end
			return project == nil or ticket.project == project
		end
		return true
	end

	local function project_slugs(state: State): { string }
		return known_project_slugs(state)
	end

	local function display_tickets(state: State): { model.Ticket }
		local out: { model.Ticket } = {}
		for _, ticket in state.tickets do
			local ok_view = if state.status_filter ~= nil
				then group_of(ticket) == state.status_filter
				else matches_view(state, ticket, state.view, state.project_filter)
			if ok_view then
				if state.status_filter ~= nil and state.view == "project" and state.project_filter ~= nil then
					if ticket.project == state.project_filter then
						table.insert(out, ticket)
					end
				else
					table.insert(out, ticket)
				end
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

	local function set_view(state: State, view: string, project: string?)
		local current = selected_ticket(state)
		state.view = view
		state.project_filter = project
		state.status_filter = nil
		if current ~= nil then
			state.selected = index_of_ticket(state, current) or 1
		else
			state.selected = 1
		end
	end

	local function set_status_filter(state: State, status: string?)
		local current = selected_ticket(state)
		if status ~= nil and state.status_filter == status then
			state.status_filter = nil
		else
			state.status_filter = status
		end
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

	local function resolve_cwd(state: State, ticket: model.Ticket): string
		local dir = string.match(state.path, "^(.*)/[^/]*$") or "."
		local project_row = state.projects[ticket.project or ticket.draft_project or ""]
		return ticket.cwd or (project_row ~= nil and project_row.cwd) or (ticket.resume and ticket.resume.cwd) or dir
	end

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
		local cwd = resolve_cwd(state, ticket)
		state.message = "opening " .. agent .. " tab for " .. (ticket.id or "?") .. " in " .. short_path(cwd) .. " (" .. kind .. ")…"
		state.message_error = false
		cx:render()
		tern.kv.set("dispatch-result", nil)
		tern.kv.set("dispatch-intent", { ticket = ticket.id, md = md, cwd = cwd, kind = kind, agent = agent })
		local deadline = tern.now() + 10000
		local function poll()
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
			if type(res) == "table" and res.ticket == ticket.id then
				if type(res.error) == "string" and res.error ~= "" then
					state.dispatching = false
					tern.kv.set("dispatch-result", nil)
					fail(state, cx, "dispatch failed: " .. res.error)
					return
				end
				if type(res.pane) == "number" then
					state.dispatching = false
					tern.kv.set("dispatch-result", nil)
					ticket.pane = res.pane
					if kind == "impl" then
						if ticket.status ~= "doing" then
							ticket.status = "doing"
							model.clear_handback(ticket, false)
							state.selected = index_of_ticket(state, ticket) or state.selected
						end
						model.add_checkpoint(ticket, "dispatched", "you", now_iso(), { pane = res.pane, agent = agent })
					end
					state.message = "dispatched " .. (ticket.id or "?") .. " (" .. kind .. ") → " .. agent .. " pane #" .. tostring(res.pane) .. " (focus kept)"
					state.message_error = false
					persist(state, cx, ticket)
					cx:render()
					return
				end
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
		if title == "" and mode ~= "revise" then
			return
		end
		if mode == "new" then
			local ticket = model.new_ticket(model.next_id(state.tickets), title)
			ticket.raw = title
			ticket.created_at = now_iso()
			if state.view == "project" and state.project_filter ~= nil then
				ticket.project = state.project_filter
			end
			model.add_checkpoint(ticket, "created", "you", ticket.created_at)
			table.insert(state.tickets, ticket)
			state.view = "inbox"
			state.project_filter = nil
			state.status_filter = nil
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

	local function capitalize(s: string): string
		return string.upper(string.sub(s, 1, 1)) .. string.sub(s, 2)
	end

	local function status_glyph(status: string): any
		local glyph_text = if status == "done" then "✓" elseif status == "blocked" then "!" else nil
		return el("span", { class = "tb-glyph tb-glyph-" .. status, text = glyph_text })
	end

	local function priority_chip(priority: string?): any?
		if priority == nil or priority == "" then
			return nil
		end
		local cls = "tb-pri"
		if priority == "P0" then
			cls ..= " tb-pri-p0"
		elseif priority == "P1" then
			cls ..= " tb-pri-p1"
		elseif priority == "P2" then
			cls ..= " tb-pri-p2"
		end
		return el("span", { class = cls, text = priority })
	end

	local function project_name(state: State, slug: string): string
		local row = state.projects[slug]
		if row ~= nil and type(row.name) == "string" and row.name ~= "" then
			return row.name
		end
		return capitalize(slug)
	end

	local function status_counts(state: State): { [string]: number }
		local counts: { [string]: number } = {}
		for _, ticket in state.tickets do
			local g = group_of(ticket)
			counts[g] = (counts[g] or 0) + 1
		end
		return counts
	end

	-- Forward declaration: image_node is defined with the blob cache below.
	local image_node: (State, any, any, string, string) -> any

	local function filter_strip(state: State, narrow: boolean): any
		local counts = status_counts(state)
		local chips: { any } = {}
		if narrow then
			local spans: { any } = {}
			for i, g in model.GROUPS do
				if i > 1 then
					table.insert(spans, { t = " · ", s = "muted" })
				end
				table.insert(spans, { t = capitalize(g) .. " " .. tostring(counts[g] or 0), s = if (counts[g] or 0) > 0 then "" else "muted" })
			end
			return ui.text(spans)
		end
		table.insert(chips, el("div", {
			class = "tb-fpill" .. (if state.status_filter == nil then " tb-on" else ""),
			key = "filter-all",
			actions = { click = "filter:clear" },
		}, {
			el("span", { text = "All" }),
			el("span", { class = "tb-fpill-n", text = tostring(#state.tickets) }),
		}))
		for _, g in model.GROUPS do
			local n = counts[g] or 0
			local cls = "tb-fpill"
			if state.status_filter == g then
				cls ..= " tb-on"
			elseif n == 0 then
				cls ..= " tb-zero"
			end
			table.insert(chips, el("div", {
				class = cls,
				key = "filter-" .. g,
				actions = { click = "filter:" .. g },
			}, {
				status_glyph(g),
				el("span", { text = capitalize(g) }),
				el("span", { class = "tb-fpill-n", text = tostring(n) }),
			}))
		end
		return el("div", { class = "tb-filter-strip", key = "filter-strip" }, chips)
	end

	local function ticket_row_view(state: State, ticket: model.Ticket, display_index: number, is_selected: boolean, compact: boolean): any
		local status = group_of(ticket)
		local id = row_id(ticket, display_index)
		local live_kind, live_msg = live_info_for(state, ticket)

		local l1: { any } = { status_glyph(status) }
		local pri = priority_chip(ticket.priority)
		if pri ~= nil then
			table.insert(l1, pri)
		end
		table.insert(l1, el("span", { class = "tb-title", text = ticket.title or "(untitled)" }))
		table.insert(l1, el("span", { class = "tb-id", text = ticket.id or "?" }))

		-- Runtime / trust badges on right of line 1
		if live_kind == "wait" then
			table.insert(l1, el("span", { class = "tb-chip tb-chip-wait", text = "◉ Needs you" }))
		elseif live_kind == "work" then
			table.insert(l1, el("span", { class = "tb-chip tb-chip-live", text = "● Working" }))
		elseif status == "doing" and live_kind ~= "idle" then
			table.insert(l1, el("span", { class = "tb-chip tb-chip-stale", text = "⚠ No live pane" }))
		elseif status == "draft" and ticket.draft_title ~= nil then
			table.insert(l1, el("span", { class = "tb-chip", text = "Proposal ready" }))
		elseif ticket.visual then
			table.insert(l1, el("span", {
				class = "tb-chip",
				text = if ticket.revision_note ~= nil and ticket.revision_note ~= "" then "visual · revise" else "visual",
			}))
		elseif not compact and ticket.resume and ticket.resume.session then
			local src = if string.sub(ticket.resume.session, 1, 4) == "ses_" then "OpenCode" else "OMP"
			table.insert(l1, el("span", { class = "tb-chip", text = src .. " · g" }))
		end

		if not compact and ticket.project ~= nil and ticket.project ~= "" and not (state.view == "project" and state.project_filter == ticket.project) then
			table.insert(l1, el("span", { class = "tb-chip tb-chip-proj", text = project_name(state, ticket.project) }))
		end
		if not compact and ticket.milestone ~= nil and ticket.milestone ~= "" then
			table.insert(l1, el("span", { class = "tb-chip tb-chip-ms", text = ticket.milestone }))
		end

		local children: { any } = { el("div", { class = "tb-row-l1" }, l1) }

		-- Single high-signal recovery/activity subtitle line (zero clutter)
		local sub_text: string? = nil
		local sub_cls = "tb-sub"
		if live_kind == "wait" and live_msg ~= nil and live_msg ~= "" then
			sub_text = live_msg
			sub_cls = "tb-sub tb-sub-warn"
		elseif ticket.hb_why ~= nil and ticket.hb_why ~= "" then
			sub_text = "Blocked: " .. ticket.hb_why
			sub_cls = "tb-sub tb-sub-err"
		elseif status == "review" and ticket.hb_done ~= nil and ticket.hb_done ~= "" then
			sub_text = ticket.hb_done
		elseif status == "draft" and ticket.draft_title ~= nil and ticket.draft_title ~= "" then
			sub_text = "Draft → " .. ticket.draft_title
		elseif status ~= "done" and ticket.resume ~= nil and ticket.resume.next ~= nil and ticket.resume.next ~= "" then
			sub_text = "Next: " .. ticket.resume.next
		elseif status ~= "done" and ticket.description ~= nil and ticket.description ~= "" then
			sub_text = ticket.description
		elseif status ~= "done" and ticket.scope ~= nil and ticket.scope ~= "" then
			sub_text = ticket.scope
		end
		if sub_text ~= nil then
			table.insert(children, el("div", { class = "tb-row-l2" }, {
				el("span", { class = sub_cls, text = sub_text }),
			}))
		end

		local cls = "tb-row"
		if is_selected then
			cls ..= " tb-sel"
		end
		if status == "done" then
			cls ..= " tb-done-row"
		end
		return el("div", {
			class = cls,
			key = "row-" .. id,
			actions = { click = "select:" .. id },
		}, children)
	end

	local GROUP_HINTS: { [string]: string } = {
		review = "waiting for your decision",
		blocked = "needs unblock",
		doing = "active work",
		open = "approved & ready",
		draft = "proposals waiting for approval (a)",
		inbox = "raw captures",
		done = "completed",
	}

	local function groups_view(state: State, cols: number): any
		if #state.tickets == 0 then
			return el("div", { class = "tb-empty", text = "No tickets yet — press n to capture your first idea." })
		end
		local display = display_tickets(state)
		if #display == 0 then
			local empty = if state.status_filter ~= nil
				then "No tickets with status " .. capitalize(state.status_filter) .. ". Click All to reset."
				elseif state.view == "inbox" then "Inbox is clear — press n to capture a new idea."
				elseif state.view == "project" and state.project_filter ~= nil then "No tickets in " .. project_name(state, state.project_filter) .. "."
				elseif state.view == "project" then "No tickets are linked to a project yet."
				else "No active tickets in My issues — check Inbox or press n."
			return el("div", { class = "tb-empty", text = empty })
		end

		local sel = model.clamp_selected(state.selected, #display)
		local selected_id = row_id(display[sel], sel)
		local compact = cols < 96
		local sections: { any } = {}
		for _, group in model.GROUPS do
			local rows: { any } = {}
			for index, ticket in display do
				if group_of(ticket) == group then
					local id = row_id(ticket, index)
					table.insert(rows, ticket_row_view(state, ticket, index, id == selected_id, compact))
				end
			end
			if #rows > 0 then
				local group_nodes: { any } = {
					el("div", { class = "tb-group-head" }, {
						status_glyph(group),
						el("span", { text = capitalize(group) }),
						el("span", { class = "tb-group-count", text = tostring(#rows) }),
						el("span", { class = "tb-group-hint", text = if compact then "" else (GROUP_HINTS[group] or "") }),
					}),
				}
				for _, r in rows do
					table.insert(group_nodes, r)
				end
				table.insert(sections, el("div", { class = "tb-group", key = "group-" .. group }, group_nodes))
			end
		end
		return ui.col(sections, { gap = "sm", key = "groups" })
	end

	local function detail_parts(state: State, tiny: boolean, cx: any): ({ any }, model.Ticket?)
		local ticket = selected_ticket(state)
		if ticket == nil then
			return { el("div", { class = "tb-empty", text = "Select a ticket or press n to create one." }) }, nil
		end
		local status = group_of(ticket)
		local live_kind, live_msg, live_pane = live_info_for(state, ticket)
		local runner = ticket.agent or "omp"
		local cwd = resolve_cwd(state, ticket)
		local body: { any } = {}

		-- 1. Crisp inspector header (no duplicate status text!)
		local head_left: { any } = {
			status_glyph(status),
			el("span", { class = "tb-ins-id", text = ticket.id or "?" }),
			ui.badge(status, status_tone(status)),
		}
		if ticket.visual then
			table.insert(head_left, ui.badge("visual", "info"))
		end
		local head_right: { any } = {}
		if not state.detail_open then
			table.insert(head_right, ui.button("Expand", { size = "sm", variant = "quiet", keys = { "space" }, actions = { click = "open-detail" } }))
		end
		table.insert(body, el("div", { class = "tb-ins-head" }, {
			el("div", { class = "tb-ins-id-row" }, head_left),
			ui.row(head_right, { gap = "xs" }),
		}))

		-- 2. Title
		table.insert(body, el("div", { class = "tb-ins-title", text = ticket.title or "(untitled)" }))

		-- 2b. Layer 1 · Human 3-second summary (What / Why / Done when — zero jargon)
		local function section_block(label: string, value: string?)
			if value ~= nil and value ~= "" then
				table.insert(body, el("div", { class = "tb-sec" }, {
					el("div", { class = "tb-micro", text = string.upper(label) }),
					el("div", { class = "tb-sec-body", text = value }),
				}))
			end
		end
		section_block("What", ticket.scope)
		section_block("Why / Due", ticket.description)
		if ticket.acceptance ~= nil and #ticket.acceptance > 0 then
			local acc_nodes: { any } = { el("div", { class = "tb-micro", text = "DONE WHEN" }) }
			for _, item in ticket.acceptance do
				table.insert(acc_nodes, el("div", { class = "tb-check-item" }, {
					el("span", { text = if status == "done" then "☑" else "☐" }),
					el("span", { text = item }),
				}))
			end
			table.insert(body, el("div", { class = "tb-sec" }, acc_nodes))
		end

		-- 3. Agent claim / blocked callout (unmistakable human-vs-agent boundary)
		if ticket.hb_done ~= nil or (ticket.hb_why ~= nil and ticket.hb_why ~= "") then
			local claim_nodes: { any } = {}
			if ticket.hb_done ~= nil then
				table.insert(claim_nodes, el("div", {
					class = "tb-claim-head",
					text = "AGENT CLAIM · NOT ACCEPTED (human owns Done)",
				}))
				table.insert(claim_nodes, el("div", { class = "tb-sec-body", text = ticket.hb_done }))
				for _, check in ticket.hb_checks or {} do
					table.insert(claim_nodes, ui.text({ { t = "✓ ", s = "success" }, { t = check, s = "muted" } }))
				end
				if status == "review" then
					table.insert(claim_nodes, ui.row({
						ui.button("Accept → Done", { size = "sm", variant = "primary", keys = { "^d" }, actions = { click = "done" } }),
						ui.button("Send back to Doing", { size = "sm", actions = { click = "send-back" } }),
					}, { gap = "sm" }))
				end
			end
			if ticket.hb_why ~= nil and ticket.hb_why ~= "" then
				table.insert(claim_nodes, el("div", { class = "tb-claim-head", text = "BLOCKED BY AGENT" }))
				table.insert(claim_nodes, el("div", { class = "tb-sec-body", text = ticket.hb_why }))
			end
			table.insert(body, el("div", { class = "tb-claim" }, claim_nodes))
		end

		-- 4. Live agent message if waiting for input
		if live_kind == "wait" and live_msg ~= nil and live_msg ~= "" then
			table.insert(body, el("div", { class = "tb-claim" }, {
				el("div", { class = "tb-claim-head", text = "◉ LIVE AGENT WAITING FOR YOU (pane #" .. tostring(live_pane) .. ")" }),
				el("div", { class = "tb-sec-body", text = live_msg }),
			}))
		end

		-- 5. Handoff box (Next + Resume; noisy LAST prose tucked behind Expand/Space)
		if ticket.resume ~= nil then
			local h_nodes: { any } = {}
			if state.detail_open and ticket.resume.last ~= nil and ticket.resume.last ~= "" then
				table.insert(h_nodes, el("div", { class = "tb-micro", text = "LAST" }))
				table.insert(h_nodes, el("div", { class = "tb-handoff-text", text = ticket.resume.last }))
			end
			if ticket.resume.next ~= nil and ticket.resume.next ~= "" then
				table.insert(h_nodes, el("div", { class = "tb-next-box" }, {
					el("div", { class = "tb-micro", text = "NEXT" }),
					el("div", { class = "tb-next-text", text = ticket.resume.next }),
				}))
			end
			if ticket.resume.session ~= nil then
				local src = if string.sub(ticket.resume.session, 1, 4) == "ses_" then "OpenCode" else "OMP"
				local btn_label = if live_kind == "work" or live_kind == "wait" or live_kind == "idle"
					then "Focus live " .. src .. " pane"
					else "Resume " .. src .. " session"
				table.insert(h_nodes, ui.row({
					ui.button(btn_label, { size = "sm", keys = { "g" }, actions = { click = "resume" } }),
				}, { gap = "sm" }))
			end
			if #h_nodes > 0 then
				table.insert(body, el("div", { class = "tb-handoff" }, h_nodes))
			end
		end

		-- 6. Interactive Properties Card (single source of truth, zero duplication)
		local prop_rows: { any } = {}
		local function prop(label: string, val_nodes: { any })
			table.insert(prop_rows, el("div", { class = "tb-prop-row" }, {
				el("span", { class = "tb-prop-k", text = label }),
				el("div", { class = "tb-prop-v" }, val_nodes),
			}))
		end

		-- Priority (clickable to cycle P0/P1/P2/none)
		local pri_label = ticket.priority or "None"
		prop("Priority", {
			el("div", {
				class = "tb-prop-btn",
				actions = { click = "cycle-priority" },
			}, {
				el("span", { text = pri_label }),
			}),
		})

		-- Project (clickable to cycle registered projects + shows dev folder)
		local proj_label = if ticket.project ~= nil and ticket.project ~= ""
			then project_name(state, ticket.project)
			else "Unassigned"
		local proj_vals: { any } = {
			el("div", {
				class = "tb-prop-btn",
				actions = { click = "cycle-ticket-project" },
			}, {
				el("span", { text = proj_label }),
			}),
		}
		if ticket.draft_project ~= nil and ticket.project == nil then
			local confirmed = false
			for _, f in ticket.draft_confirmed or {} do
				if f == "project" then
					confirmed = true
				end
			end
			table.insert(proj_vals, el("span", {
				class = "tb-chip",
				text = "guess: " .. ticket.draft_project .. (if confirmed then " ✓" else " (c)"),
			}))
		end
		prop("Project", proj_vals)

		if ticket.milestone ~= nil and ticket.milestone ~= "" then
			prop("Milestone", { el("span", { class = "tb-chip tb-chip-ms", text = ticket.milestone }) })
		end

		-- Runner & exact resolved folder (trust: know what Dispatch will run & where)
		prop("Runner", {
			el("div", {
				class = "tb-prop-btn",
				actions = { click = "agent" },
			}, {
				el("span", { text = runner }),
			}),
			el("span", { class = "tb-mono-path", text = short_path(cwd) }),
		})

		-- Live runtime status (shown when actively running/waiting, or in Expand view)
		if state.detail_open or live_kind == "wait" or live_kind == "work" then
			local rt_nodes: { any } = {}
			if live_kind == "wait" then
				table.insert(rt_nodes, el("span", { class = "tb-chip tb-chip-wait", text = "◉ Needs you · #" .. tostring(live_pane) }))
			elseif live_kind == "work" then
				table.insert(rt_nodes, el("span", { class = "tb-chip tb-chip-live", text = "● Working · #" .. tostring(live_pane) }))
			elseif live_kind == "idle" then
				table.insert(rt_nodes, el("span", { class = "tb-chip", text = "○ Idle · pane #" .. tostring(live_pane) }))
			elseif live_kind == "dead" then
				table.insert(rt_nodes, el("span", { class = "tb-chip tb-chip-stale", text = "◌ Pane #" .. tostring(live_pane) .. " closed" }))
			elseif status == "doing" then
				table.insert(rt_nodes, el("span", { class = "tb-chip tb-chip-stale", text = "⚠ No live pane" }))
			else
				table.insert(rt_nodes, el("span", { class = "tb-mono-path", text = "Not running" }))
			end
			if state.detail_open and ticket.resume ~= nil and ticket.resume.session ~= nil then
				local sid = ticket.resume.session
				local short_sid = if #sid > 14 then string.sub(sid, 1, 14) .. "…" else sid
				table.insert(rt_nodes, el("span", { class = "tb-mono-path", text = short_sid }))
			end
			prop("Runtime", rt_nodes)
		end

		if ticket.issue ~= nil then
			prop("GitHub", { el("span", { class = "tb-chip", text = "#" .. tostring(ticket.issue) }) })
		end
		if ticket.prev_status ~= nil then
			prop("Was", { el("span", { class = "tb-mono-path", text = ticket.prev_status }) })
		end
		table.insert(body, el("div", { class = "tb-props" }, prop_rows))

		-- 7. Draft proposal diff card
		if status == "draft" and ticket.draft_title ~= nil then
			local d_nodes: { any } = {
				el("div", { class = "tb-micro", text = "DRAFT PROPOSAL · NOT APPLIED (a approves)" }),
				ui.text({
					{ t = "title  ", s = "muted" },
					{ t = ticket.title or "?", s = "del" },
					{ t = " → ", s = "muted" },
					{ t = ticket.draft_title, s = "ins" },
				}),
			}
			if ticket.draft_scope ~= nil then
				table.insert(d_nodes, el("div", { class = "tb-sec-body", text = ticket.draft_scope }))
			end
			for _, item in ticket.draft_acceptance or {} do
				table.insert(d_nodes, el("div", { class = "tb-check-item" }, {
					el("span", { text = "☐" }),
					el("span", { text = item }),
				}))
			end
			for _, question in ticket.draft_questions or {} do
				table.insert(d_nodes, ui.text({ { t = "? ", s = "warning" }, { t = question, s = "warning" } }))
			end
			table.insert(body, el("div", { class = "tb-draft-box" }, d_nodes))
		end

		-- 8. Visual proposal assets (selected ticket only)
		if ticket.visual then
			local heading = if status == "draft"
				then "Visual · proposal not applied (a approves)"
				elseif status == "review" then "Visual · before / proposal / after"
				else "Visual plan"
			local v_nodes: { any } = { el("div", { class = "tb-micro", text = heading }) }
			if ticket.revision_note ~= nil and ticket.revision_note ~= "" then
				table.insert(v_nodes, ui.text({
					{ t = "Revision requested  ", s = "warning" },
					{ t = ticket.revision_note, s = "warning" },
				}))
				table.insert(v_nodes, ui.text({
					{ t = "d redrafts with this note; a stays blocked until a fresh draft clears it.", s = "muted" },
				}))
			end
			local function picture(label: string, digest: any)
				local node = image_node(state, cx, digest, label .. " — " .. (ticket.id or "ticket"), label)
				if node ~= nil then
					table.insert(v_nodes, ui.text({ { t = label, s = "muted" } }))
					table.insert(v_nodes, node)
				end
			end
			picture("Before", ticket.before_png)
			picture("Proposal", ticket.proposal_png)
			if status == "review" then
				if ticket.after_png == nil or ticket.after_png == "" then
					table.insert(v_nodes, ui.text({
						{ t = "After image missing — the review hand-back must copy one with --after.", s = "warning" },
					}))
				else
					picture("After", ticket.after_png)
				end
			end
			if status == "draft" and not valid_png_digest(ticket.proposal_png) then
				table.insert(v_nodes, ui.text({
					{ t = "No proposal image recorded — approval stays blocked until a draft hand-back copies one.", s = "warning" },
				}))
			end
			if ticket.preserve ~= nil and ticket.preserve ~= "" then
				table.insert(v_nodes, ui.text({ { t = "Preserve", s = "strong" }, { t = "  " .. ticket.preserve, s = "" } }))
			end
			table.insert(body, el("div", { class = "tb-sec" }, v_nodes))
		end

		-- 9. Layer 2 · Agent Details (Steps, Research, Activity — shown in Expand / Space view)
		if state.detail_open then
			if ticket.steps ~= nil and #ticket.steps > 0 then
				local step_nodes: { any } = { el("div", { class = "tb-micro", text = "STEPS" }) }
				for i, step in ticket.steps do
					table.insert(step_nodes, el("div", { class = "tb-check-item" }, {
						el("span", { text = tostring(i) .. "." }),
						el("span", { text = step }),
					}))
				end
				table.insert(body, el("div", { class = "tb-sec" }, step_nodes))
			end
			if ticket.research ~= nil and ticket.research ~= "" then
				local r_nodes: { any } = {
					el("div", { class = "tb-micro", text = "RESEARCH" }),
					el("div", { class = "tb-sec-body", text = ticket.research }),
				}
				for _, source in ticket.sources or {} do
					table.insert(r_nodes, ui.text({ { t = "↳ ", s = "muted" }, { t = source, s = "muted" } }))
				end
				table.insert(body, el("div", { class = "tb-sec" }, r_nodes))
			end
			if (ticket :: any).resolution ~= nil and (ticket :: any).resolution ~= "" then
				section_block("Resolution", (ticket :: any).resolution)
			end

			-- 10. Activity / Audit Timeline (last 5 checkpoints)
			if type(ticket.checkpoints) == "table" and #ticket.checkpoints > 0 then
				local act_nodes: { any } = { el("div", { class = "tb-micro", text = "ACTIVITY (" .. tostring(#ticket.checkpoints) .. ")" }) }
				local start_idx = math.max(1, #ticket.checkpoints - 4)
				for i = #ticket.checkpoints, start_idx, -1 do
					local cp = ticket.checkpoints[i]
					local detail_str = ""
					if type(cp.detail) == "table" then
						if type(cp.detail.reason) == "string" and cp.detail.reason ~= "" then
							detail_str = " — " .. cp.detail.reason
						elseif type(cp.detail.agent) == "string" then
							detail_str = " (" .. cp.detail.agent .. ")"
						end
					end
					table.insert(act_nodes, el("div", { class = "tb-activity-item" }, {
						el("span", { class = "tb-activity-time", text = short_time(cp.at) }),
						el("span", { class = "tb-activity-actor", text = tostring(cp.by or "?") }),
						el("span", { text = tostring(cp.kind or "?") .. detail_str }),
					}))
				end
				table.insert(body, el("div", { class = "tb-sec" }, act_nodes))
			end
		end

		-- 11. Context-aware, truth-telling actions bar
		local actions: { any } = {}
		local function action(label: string, act: string, variant: string?, keys: { string }?)
			table.insert(actions, ui.button(label, { variant = variant, size = "sm", keys = keys, actions = { click = act } }))
		end

		if status == "draft" then
			action("Approve", "approve", "primary", { "a" })
			if ticket.draft_project ~= nil then
				action("Confirm project", "confirm", nil, { "c" })
			end
			action("Re-draft", "draft", nil, { "d" })
			if ticket.visual then
				action(if ticket.revision_note ~= nil and ticket.revision_note ~= "" then "Edit revision" else "Revise", "revise")
			else
				action("Visual draft", "visual-draft")
			end
		elseif status == "inbox" then
			action("Draft", "draft", "primary", { "d" })
			action("Visual draft", "visual-draft")
			action("→ Open", "cycle", nil, { "s" })
		else
			if status == "review" then
				action("Accept → Done", "done", "primary", { "^d" })
				action("Send back", "send-back")
			else
				action("Dispatch (" .. runner .. ")", "dispatch", "primary", { "enter" })
			end
			local next_st = model.next_status(status)
			action("→ " .. capitalize(next_st), "cycle", nil, { "s" })
			action(if status == "blocked" then "Unblock" else "Block", "block", nil, { "b" })
			if status == "open" then
				action("Research", "research", nil, { "⇧R" })
			end
		end
		action("Edit", "edit", nil, { "e" })
		if status ~= "review" and status ~= "done" then
			action("Done", "done", nil, { "^d" })
		end

		table.insert(body, el("div", { class = "tb-sec" }, {
			el("div", { class = "tb-micro", text = "ACTIONS" }),
			ui.node("row", { role = "tb.actions", gap = "sm" }, actions),
		}))

		return body, ticket
	end

	local function detail_panel(state: State, narrow: boolean, tiny: boolean, cx: any): any
		local body = detail_parts(state, tiny, cx)
		return el("div", { class = if narrow then "tb-detail-narrow" else "tb-detail" }, body)
	end

	local function count_view(state: State, view: string): number
		local n = 0
		for _, ticket in state.tickets do
			if matches_view(state, ticket, view, nil) then
				n += 1
			end
		end
		return n
	end

	local function count_project(state: State, slug: string): number
		local n = 0
		for _, ticket in state.tickets do
			if ticket.project == slug and group_of(ticket) ~= "done" then
				n += 1
			end
		end
		return n
	end

	local function diag_summary(diags: { model.Diagnostic }): (number, number, number)
		local errs, warns, infos = 0, 0, 0
		for _, d in diags do
			if d.severity == "error" then
				errs += 1
			elseif d.severity == "warning" then
				warns += 1
			else
				infos += 1
			end
		end
		return errs, warns, infos
	end

	local function nav_view(state: State, rail: boolean, diags: { model.Diagnostic }): any
		local function nav_item(label: string, count: number?, act: string, active: boolean)
			local children: { any } = { el("span", { class = "tb-nav-label", text = label }) }
			if count ~= nil then
				table.insert(children, el("span", { class = "tb-nav-count", text = tostring(count) }))
			end
			return el("div", {
				class = "tb-nav-item" .. (if active then " tb-active" else ""),
				actions = { click = act },
			}, children)
		end

		local counts = status_counts(state)
		local inbox_total = (counts.inbox or 0) + (counts.draft or 0)

		if not rail then
			local row_items: { any } = {
				ui.button("My issues " .. tostring(count_view(state, "my")), {
					size = "sm",
					variant = if state.view == "my" and state.status_filter == nil then "primary" else "quiet",
					actions = { click = "view-my" },
				}),
				ui.button("Inbox " .. tostring(inbox_total), {
					size = "sm",
					variant = if state.view == "inbox" and state.status_filter == nil then "primary" else "quiet",
					actions = { click = "view-inbox" },
				}),
				ui.button(
					if state.view == "project" and state.project_filter ~= nil
						then "Project: " .. project_name(state, state.project_filter)
						else "Projects",
					{
						size = "sm",
						variant = if state.view == "project" then "primary" else "quiet",
						actions = { click = "project-next" },
					}
				),
				ui.button("All " .. tostring(#state.tickets), {
					size = "sm",
					variant = if state.view == "all" and state.status_filter == nil then "primary" else "quiet",
					actions = { click = "view-all" },
				}),
			}
			return ui.node("row", { role = "tb.nav", gap = "xs" }, row_items)
		end

		local primary: { any } = {
			nav_item("My issues", count_view(state, "my"), "view-my", state.view == "my" and state.status_filter == nil),
			nav_item("Inbox", inbox_total, "view-inbox", state.view == "inbox" and state.status_filter == nil),
			nav_item("All issues", #state.tickets, "view-all", state.view == "all" and state.status_filter == nil),
		}

		local proj_nodes: { any } = {
			el("div", { class = "tb-rail-head", text = "PROJECTS" }),
			nav_item("All projects", count_view(state, "project"), "view-project", state.view == "project" and state.project_filter == nil),
		}
		for _, slug in project_slugs(state) do
			table.insert(proj_nodes, nav_item(
				project_name(state, slug),
				count_project(state, slug),
				"project:" .. slug,
				state.view == "project" and state.project_filter == slug
			))
		end

		-- Trust footer in rail: sync status + live agent count + integrity check link
		local errs, warns = diag_summary(diags)
		local live_n, wait_n = count_live_agents(state)
		local store_label = if state.saving
			then "Saving changes…"
			elseif next(state.dirty) ~= nil then "Unsaved edits (r)"
			elseif errs > 0 then tostring(errs) .. " store error(s) (!)"
			elseif warns > 0 then tostring(warns) .. " check(s) (!)"
			else "Store synced"
		local live_label = if wait_n > 0
			then "◉ " .. tostring(wait_n) .. " agent waiting"
			elseif live_n > 0 then "● " .. tostring(live_n) .. " agent(s) live"
			else "○ 0 live agents"

		local foot = el("div", { class = "tb-rail-foot" }, {
			el("div", { class = "tb-trust-line", actions = { click = "toggle-doctor" } }, {
				el("span", { class = "tb-health-dot" }),
				el("span", { text = store_label }),
			}),
			el("div", { class = "tb-trust-line", actions = { click = "toggle-doctor" } }, {
				el("span", { text = live_label }),
			}),
		})

		return el("div", { class = "tb-rail", key = "rail" }, {
			el("div", { class = "tb-rail-group" }, primary),
			el("div", { class = "tb-rail-group" }, proj_nodes),
			foot,
		})
	end

	local function doctor_overlay(state: State, diags: { model.Diagnostic }): any
		local errs, warns, infos = diag_summary(diags)
		local items: { any } = {
			ui.text({
				{ t = "Fail-closed integrity check — read-only inspection of ", s = "muted" },
				{ t = short_path(state.path), s = "mono" },
				{ t = ". Never rewrites human status automatically.", s = "muted" },
			}),
			ui.text({
				{ t = tostring(errs) .. " error(s)", s = if errs > 0 then "error" else "muted" },
				{ t = " · ", s = "muted" },
				{ t = tostring(warns) .. " warning(s)", s = if warns > 0 then "warning" else "muted" },
				{ t = " · ", s = "muted" },
				{ t = tostring(infos) .. " info", s = "muted" },
			}),
		}
		if #diags == 0 then
			table.insert(items, el("div", { class = "tb-empty", text = "All checks passed. Store is healthy." }))
		else
			for i, d in diags do
				local act = if d.ticket ~= nil then "jump:" .. d.ticket else "close-doctor"
				table.insert(items, el("div", {
					class = "tb-diag-row",
					key = "diag-" .. tostring(i),
					actions = { click = act },
				}, {
					el("span", { class = "tb-diag-sev tb-diag-" .. d.severity, text = d.severity }),
					el("span", { class = "tb-id", text = d.ticket or "store" }),
					el("span", { class = "tb-title", text = d.message }),
					el("span", { class = "tb-mono-path", text = d.code }),
				}))
			end
		end
		table.insert(items, el("div", { class = "tb-sec" }, {
			el("div", { class = "tb-micro", text = "CLI REPAIR PREVIEW (BACKUP FIRST)" }),
			ui.text({ { t = "python3 ~/dev/tern-ticket/handback.py doctor --repair --dry-run", s = "mono muted" } }),
		}))
		return ui.col({
			ui.node("overlay", {
				head = { { t = "Ticket Store Health & Integrity", s = "strong" } },
				size = "full",
				modal = true,
				actions = { outside = "close-doctor" },
			}, { ui.col(items, { gap = "sm" }) }),
		})
	end

	local function view(state: State, cols: number, cx: any): any
		local narrow = cols < 84
		local tiny = cols < 52
		local diags = model.diagnose(state.tickets, state.projects, state.live_panes)
		local errs, warns = diag_summary(diags)

		-- View subtitle for topbar
		local subtitle = if state.status_filter ~= nil
			then "Status: " .. capitalize(state.status_filter)
			elseif state.view == "my" then "My issues · " .. tostring(count_view(state, "my")) .. " active"
			elseif state.view == "inbox" then "Inbox · " .. tostring(count_view(state, "inbox")) .. " to triage"
			elseif state.view == "project" and state.project_filter ~= nil then
				project_name(state, state.project_filter) .. " · " .. short_path(state.projects[state.project_filter] and state.projects[state.project_filter].cwd)
			elseif state.view == "project" then "Projects"
			else "All issues · " .. tostring(#state.tickets)

		local health_cls = "tb-health"
		local health_text = "Synced"
		if errs > 0 then
			health_cls ..= " tb-err"
			health_text = tostring(errs) .. " error" .. (if errs == 1 then "" else "s")
		elseif warns > 0 then
			health_cls ..= " tb-warn"
			health_text = tostring(warns) .. " check" .. (if warns == 1 then "" else "s")
		end

		local head_right: { any } = {}
		if not tiny then
			table.insert(head_right, el("div", {
				class = health_cls,
				actions = { click = "toggle-doctor" },
			}, {
				el("span", { class = "tb-health-dot" }),
				el("span", { text = health_text }),
			}))
		end
		table.insert(head_right, ui.button("+ New", { variant = "primary", size = "sm", keys = { "n" }, actions = { click = "new" } }))

		local topbar = el("div", { class = "tb-topbar", key = "topbar" }, {
			el("div", { class = "tb-topbar-left" }, {
				el("span", { class = "tb-brand", text = "Ticket Board" }),
				el("span", { class = "tb-view-meta", text = subtitle }),
			}),
			el("div", { class = "tb-topbar-right" }, head_right),
		})

		local body: { any } = { topbar }
		if state.error ~= nil then
			table.insert(body, ui.text({ { t = state.error, s = "error" } }))
		else
			if narrow then
				table.insert(body, nav_view(state, false, diags))
				table.insert(body, filter_strip(state, true))
				table.insert(body, ui.col({
					ui.col({ groups_view(state, cols), detail_panel(state, true, tiny, cx) }, { gap = "md", key = "stack" }),
				}, { key = "split" }))
			else
				table.insert(
					body,
					el("div", { class = "tb-workspace", key = "workspace" }, {
						nav_view(state, true, diags),
						el("div", { class = "tb-main", key = "main" }, {
							filter_strip(state, false),
							el("div", { class = "tb-split", key = "split" }, {
								el("div", { class = "tb-list", key = "stack" }, { groups_view(state, cols) }),
								detail_panel(state, false, tiny, cx),
							}),
						}),
					})
				)
			end
		end

		-- Clean context-aware dock
		local dock_lines: { any } = {}
		if narrow and state.mode == nil then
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

		local sel_ticket = selected_ticket(state)
		local sel_status = if sel_ticket ~= nil then group_of(sel_ticket) else nil
		local hint: string
		if tiny then
			hint = "g resume · n new · v view · ↵ dispatch · s status"
		elseif narrow then
			hint = "↑↓/jk · Space details · v view · g resume · n new · s status · ↵ dispatch"
		elseif sel_status == "draft" then
			hint = "a approve · c confirm project · d re-draft · e edit proposal · Space full view · ! health"
		elseif sel_status == "review" then
			hint = "^d accept done · s send back · g resume · Space inspect claim · ! health"
		else
			hint = "j/k move · Space expand · n new · e edit · P priority · s status · ↵ dispatch · g resume · ! health"
		end
		table.insert(dock_lines, ui.text({ { t = hint, s = "muted" } }))

		local result: any = {
			main = ui.col(body, { gap = "sm" }),
			dock = ui.col(dock_lines, { gap = "sm" }),
		}
		if state.doctor_open then
			result.layer = doctor_overlay(state, diags)
		elseif state.detail_open then
			local ticket = selected_ticket(state)
			local parts = detail_parts(state, tiny, cx)
			result.layer = ui.col({
				ui.node("overlay", {
					head = { { t = (ticket ~= nil and ticket.id) or "?", s = "mono strong" } },
					size = "full",
					modal = true,
					actions = { outside = "close-detail" },
				}, { ui.col(parts, { gap = "sm" }) }),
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

	-- One verb table for keys, buttons and row clicks.
	local function perform(state: State, cx: any, act: string, ticket: model.Ticket?): boolean
		if act == "new" then
			state.mode = "new"
			state.draft = ""
			state.message = nil
			return true
		end
		if act == "open-detail" then
			state.detail_open = true
			return true
		end
		if act == "close-detail" then
			state.detail_open = false
			return true
		end
		if act == "toggle-doctor" then
			state.doctor_open = not state.doctor_open
			return true
		end
		if act == "close-doctor" then
			state.doctor_open = false
			return true
		end
		if string.sub(act, 1, 5) == "jump:" then
			local target_id = string.sub(act, 6)
			state.doctor_open = false
			state.status_filter = nil
			local idx = index_of_row(state, target_id)
			if idx == nil then
				state.view = "all"
				state.project_filter = nil
				idx = index_of_row(state, target_id)
			end
			if idx ~= nil then
				state.selected = idx
			end
			return true
		end
		if string.sub(act, 1, 7) == "select:" then
			local target_id = string.sub(act, 8)
			local idx = index_of_row(state, target_id)
			if idx ~= nil then
				state.selected = idx
			end
			return true
		end
		if act == "filter:clear" then
			set_status_filter(state, nil)
			return true
		end
		if string.sub(act, 1, 7) == "filter:" then
			set_status_filter(state, string.sub(act, 8))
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
				local payload = {
					ticket = ticket.id,
					session = ticket.resume.session,
					cwd = ticket.resume.cwd or resolve_cwd(state, ticket),
					pane = ticket.pane or ticket.resume.pane,
					last = ticket.resume.last,
					next = ticket.resume.next,
				}
				tern.kv.set("resume-result", nil)
				tern.kv.set("resume-intent", payload)
				state.message = "resuming " .. (ticket.id or "?") .. "…"
				state.message_error = false
			else
				fail(state, cx, "No saved conversation for " .. (ticket.id or "?"))
			end
		elseif act == "agent" then
			ticket.agent = if ticket.agent == "opencode" then "omp" else "opencode"
			state.message = (ticket.id or "?") .. " runner: " .. ticket.agent
			state.message_error = false
			persist(state, cx, ticket)
		elseif act == "cycle-priority" then
			ticket.priority = model.cycle_priority(ticket.priority)
			state.message = (ticket.id or "?") .. " priority: " .. (ticket.priority or "none")
			state.message_error = false
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx, ticket)
		elseif act == "cycle-ticket-project" then
			local slugs = project_slugs(state)
			if #slugs == 0 then
				state.message = "no projects in projects.jsonl"
				state.message_error = false
				return true
			end
			local at = nil
			for i, slug in slugs do
				if slug == ticket.project then
					at = i
				end
			end
			ticket.project = if at == nil then slugs[1] elseif at == #slugs then nil else slugs[at + 1]
			state.message = (ticket.id or "?") .. " project: " .. (if ticket.project then project_name(state, ticket.project) else "none")
			state.message_error = false
			persist(state, cx, ticket)
		elseif act == "send-back" then
			ticket.status = "doing"
			ticket.prev_status = nil
			model.clear_handback(ticket, false)
			state.selected = index_of_ticket(state, ticket) or state.selected
			state.message = (ticket.id or "?") .. " sent back → doing (agent claim cleared)"
			state.message_error = false
			persist(state, cx, ticket)
		elseif act == "dispatch" then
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
			model.clear_handback(ticket, ticket.status == "done")
			if ticket.status == "done" and old_status ~= "done" then
				model.add_checkpoint(ticket, "completed", "you", now_iso())
			end
			if state.view == "inbox" and (ticket.status == "open" or ticket.status == "doing") then
				state.view = "my"
				state.project_filter = nil
			end
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx, ticket)
		elseif act == "block" then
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
			model.clear_handback(ticket, true)
			model.add_checkpoint(ticket, "completed", "you", now_iso())
			state.selected = index_of_ticket(state, ticket) or state.selected
			persist(state, cx, ticket)
		else
			return false
		end
		return true
	end

	local prune_image_cache: (State) -> ()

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

	local function check_resume_result(state: State): boolean
		if tern.kv == nil or type(tern.kv.get) ~= "function" then
			return false
		end
		local ok, res = pcall(tern.kv.get, "resume-result")
		if not ok or type(res) ~= "table" then
			return false
		end
		pcall(tern.kv.set, "resume-result", nil)
		local tid = tostring(res.ticket or "ticket")
		if res.ok then
			if res.mode == "focused" then
				state.message = tid .. ": focused live " .. tostring(res.source or "") .. " pane #" .. tostring(res.pane)
			elseif res.mode == "recreated" then
				state.message = tid .. ": previous pane closed — reopened " .. tostring(res.source or "") .. " in pane #" .. tostring(res.pane)
			else
				state.message = tid .. ": reopened " .. tostring(res.source or "") .. " in pane #" .. tostring(res.pane)
			end
			state.message_error = false
		else
			state.message = tid .. " resume failed: " .. tostring(res.error or "unknown error")
			state.message_error = true
		end
		return true
	end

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
				local changed = false
				if state.mode == nil and reload_from_disk(state, false) then
					changed = true
				end
				local snap, lsig = read_live_panes()
				if lsig ~= state.live_sig then
					state.live_panes = snap
					state.live_sig = lsig
					changed = true
				end
				if check_resume_result(state) then
					changed = true
				end
				if changed then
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
		if k.name == "escape" then
			if state.doctor_open then
				state.doctor_open = false
				return true
			end
			if state.detail_open then
				state.detail_open = false
				return true
			end
			if state.status_filter ~= nil then
				set_status_filter(state, nil)
				return true
			end
			return false
		end
		if k.text == "!" or (k.name == "1" and k.shift) then
			state.doctor_open = not state.doctor_open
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
		if k.name == "n" then
			return perform(state, cx, "new", ticket)
		end
		if k.name == "v" then
			cycle_view(state, 1)
			return true
		end
		if k.name == "p" and not k.shift then
			cycle_project(state)
			return true
		end
		if ticket == nil then
			return false
		end
		if k.name == "p" and k.shift then
			return perform(state, cx, "cycle-priority", ticket)
		elseif k.name == "g" then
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
			local snap, lsig = read_live_panes()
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
				doctor_open = false,
				view = "my",
				project_filter = nil,
				status_filter = nil,
				live_panes = snap,
				live_sig = lsig,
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
			elseif ev.ev == "action" and ev.act == "close-doctor" then
				state.doctor_open = false
			elseif ev.ev == "action" and ev.act ~= nil then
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
