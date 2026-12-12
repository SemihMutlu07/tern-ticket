--!strict
-- Pure ticket logic: no `tern` global, no I/O. host.luau owns the file and
-- the view; tests/run.luau exercises this under plain `luau` with a stubbed
-- `tern`, and this module on its own needs no stub at all.

export type Checkpoint = {
	seq: number,
	kind: string, -- created|drafted|approved|researched|dispatched|review_opened|blocked_opened|completed
	at: string,
	by: string, -- "you" | agent profile ("omp" etc.)
	detail: { [string]: any }?,
}

export type Ticket = {
	id: string?,
	title: string?,
	status: string?,
	priority: string?,
	project: string?, -- slug into projects.jsonl registry (see board.luau)
	milestone: string?, -- YYYY-MM, only meaningful with project
	issue: number?, -- GitHub issue number, once approved/synced
	tab: number?, -- Tern tab id a dispatch opened, once dispatched
	pane: number?, -- Tern pane id of the dispatched agent (host events key on this)
	prev_status: string?, -- status `b` blocked from, restored on unblock
	agent: string?, -- preferred agent for dispatch: omp|opencode|agy (nil = omp)
	cwd: string?, -- explicit dispatch cwd override (registry wins otherwise)
	raw: string?, -- verbatim captured thought, never overwritten by drafting
	labels: { string }?, -- kind:/area:/effort: taxonomy (see handback.py draft)
	after: { string }?, -- blocker ticket ids; dispatch warns while any not done
	description: string?, -- problem/why (canonical, set on approval)
	scope: string?, -- what changes (canonical)
	acceptance: { string }?, -- testable criteria (canonical)
	steps: { string }?, -- ordered work plan (canonical, optional)
	-- Agent draft proposal (status draft; applied to canonical on approve):
	draft_title: string?,
	draft_scope: string?,
	draft_acceptance: { string }?,
	draft_project: string?,
	draft_priority: string?,
	draft_milestone: string?,
	draft_type: string?, -- bug|feature|chore|research
	draft_labels: { string }?,
	draft_questions: { string }?,
	draft_confirmed: { string }?, -- field names the human confirmed (guess transport)
	draft_at: string?,
	draft_base: string?, -- hash of raw at draft time; stale drafts refuse approval
	approved_at: string?,
	-- Research pass (after approval; status stays open):
	research: string?,
	sources: { string }?,
	researched_at: string?,
	checkpoints: { Checkpoint }?,
	created_at: string?,
	-- Agent hand-back record (set by handback.py, never by editing by hand):
	hb_done: string?, -- what the agent claims it completed (status review)
	hb_checks: { string }?, -- checks the agent ran, with results
	hb_why: string?, -- why the agent is blocked (status blocked)
	hb_at: string?, -- ISO-8601 UTC of the last hand-back
}

local model = {}

-- The main flow `s` walks. `blocked` is a side state `b` toggles, remembering
-- where it came from in `prev_status`; it is not part of the cycle. The
-- design doc's `ready`/`started` are not used here: `doing` covers started,
-- and approval/`ready` arrives with the GitHub gate still TODO.
model.FLOW = { "inbox", "open", "doing", "review", "done" }

-- Board group order for display: the flow, with `draft` (agent proposal
-- awaiting approval) after `inbox` and `blocked` between `doing`/`review`.
model.GROUPS = { "inbox", "draft", "open", "doing", "blocked", "review", "done" }

function model.status_rank(status: string?): number
	for i, s in model.GROUPS do
		if s == status then
			return i
		end
	end
	return 2 -- unknown statuses sit with `open`
end

local function group_of(t: Ticket): string
	for _, g in model.GROUPS do
		if g == t.status then
			return g
		end
	end
	return "open"
end

-- Tickets in board order: grouped by status, file order kept within a group.
function model.grouped(tickets: { Ticket }): { Ticket }
	local out: { Ticket } = {}
	for _, group in model.GROUPS do
		for _, t in tickets do
			if group_of(t) == group then
				table.insert(out, t)
			end
		end
	end
	return out
end

function model.is_flow_status(status: string?): boolean
	for _, s in model.FLOW do
		if s == status then
			return true
		end
	end
	return false
end

-- Next status in the flow; `done` wraps to `inbox`, an unknown or `blocked`
-- status goes to `open` (unblocking via `s` forgets `prev_status`).
-- `draft` is NOT in the cycle: only `a` (approve) may leave it, so `s` on a
-- draft is a no-op here and the board messages instead.
function model.next_status(status: string?): string
	if status == "draft" then
		return "draft"
	end
	for i, s in model.FLOW do
		if s == status then
			return model.FLOW[i % #model.FLOW + 1]
		end
	end
	return "open"
end

-- Append a checkpoint (same atomic save as the transition it describes).
function model.add_checkpoint(t: Ticket, kind: string, by: string, at: string, detail: { [string]: any }?)
	if t.checkpoints == nil then
		t.checkpoints = {}
	end
	local cp: Checkpoint = { seq = #t.checkpoints + 1, kind = kind, at = at, by = by }
	if detail ~= nil then
		cp.detail = detail
	end
	table.insert(t.checkpoints, cp)
end

-- Toggle the side state: `` -> remembers, `blocked` -> restores.
function model.toggle_blocked(ticket: Ticket)
	if ticket.status == "blocked" then
		ticket.status = ticket.prev_status or "open"
		ticket.prev_status = nil
	else
		ticket.prev_status = ticket.status or "open"
		ticket.status = "blocked"
	end
end

function model.mark_done(ticket: Ticket)
	ticket.status = "done"
	ticket.prev_status = nil
end

-- A board-wide id that is never reused: one past the largest numeric suffix
-- among existing ids (`T-001`, or the design doc's bare `T12`).
function model.next_id(tickets: { Ticket }): string
	local max = 0
	for _, t in tickets do
		local id = t.id or ""
		local n = string.match(id, "^T%-(%d+)$") or string.match(id, "^T(%d+)$")
		if n then
			local v = tonumber(n)
			if v and v > max then
				max = v
			end
		end
	end
	return string.format("T-%03d", max + 1)
end

function model.new_ticket(id: string, title: string): Ticket
	return { id = id, title = title, status = "inbox" }
end

-- Human transitions clear stale agent claims: `hb_why` always goes;
-- `hb_done`/`hb_checks` survive only when `keep_done` (human -> done, or
-- landing back on review). See handback.py for the agent side.
function model.clear_handback(t: Ticket, keep_done: boolean)
	t.hb_why = nil
	if not keep_done then
		t.hb_done = nil
		t.hb_checks = nil
	end
end

model.HANDBACK_START = "<!-- tern-ticket-handback:start -->"
model.HANDBACK_END = "<!-- tern-ticket-handback:end -->"

local function shell_quote(s: string): string
	return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

-- The cooperative hand-back contract embedded in every dispatched ticket
-- file (tsk-style): the agent reports review/blocked itself via
-- handback.py and stops; a human sets done. Regenerated on each dispatch
-- between the markers, so agent edits elsewhere in the file survive.
function model.handback_section(t: Ticket, helper: string, store: string): string
	local id = t.id or "T-000"
	-- Define the command once (HB=); every later use is $HB. Saves ~70
	-- tokens per dispatch vs repeating the full prefix three times.
	local hb = "HB=python3 " .. shell_quote(helper) .. " --store " .. shell_quote(store)
	return table.concat({
		model.HANDBACK_START,
		"## Hand-back — run this when you finish (or get blocked)",
		"",
		"Human status is the source of truth: you never mark a ticket done, and",
		"you never edit tickets.jsonl yourself. Hand your result back with:",
		"",
		"    " .. hb,
		"",
		"Finished, ready for human review:",
		"",
		"    $HB status " .. id .. " review --done \"<what you completed>\" --check \"<a check you ran and its result>\"",
		"",
		"Blocked:",
		"",
		"    $HB status " .. id .. " blocked --why \"<what blocks you, and what you need>\"",
		"",
		"Rules:",
		"- review requires --done and at least one --check (--check is repeatable;",
		"  send the full list each time, it replaces the previous one).",
		"- blocked requires --why.",
		"- Exit 0: recorded — stop and summarise in chat. Exit 1: refused — do not",
		"  retry; say why in chat. Exit 2: your arguments were wrong — fix and rerun",
		"  once. Exit 3: store problem — run `$HB show " .. id .. "` to read",
		"  the ticket back, then retry once; if it still fails, stop and report it.",
		"- If `python3` is not found, stop and report in chat — never edit",
		"  tickets.jsonl by hand, and never paste secrets into --done/--why.",
		"- Never set done. A human sets done after review.",
		model.HANDBACK_END,
		"",
	}, "\n")
end

model.DRAFT_START = "<!-- tern-ticket-draft:start -->"
model.DRAFT_END = "<!-- tern-ticket-draft:end -->"
model.RESEARCH_START = "<!-- tern-ticket-research:start -->"
model.RESEARCH_END = "<!-- tern-ticket-research:end -->"

-- The drafting contract: the agent proposes draft_* fields via
-- `handback.py draft` and stops; a human approves with `a`. Guessed
-- project/priority/milestone need evidence or stay blank.
function model.draft_section(t: Ticket, helper: string, store: string, projects: { string }): string
	local id = t.id or "T-000"
	local hb = "HB=python3 " .. shell_quote(helper) .. " --store " .. shell_quote(store)
	local known = if #projects > 0 then table.concat(projects, ", ") else "(none registered)"
	return table.concat({
		model.DRAFT_START,
		"## Draft — turn this raw thought into a proper issue (then stop)",
		"",
		"Read the ticket above and the repo it belongs to. Do NOT implement.",
		"Propose a better title, scope, and acceptance criteria by running:",
		"",
		"    " .. hb,
		"    $HB draft " .. id .. " --title \"<verb-first outcome>\" --scope \"<why + what changes>\" --acceptance \"<testable criterion>\" --acceptance \"<another>\"",
		"",
		"Rules:",
		"- Keep the user's words: put the raw ask verbatim at the top of --scope",
		"  under `Ask:`; never invent owners, deadlines, or business rules.",
		"- Ground every claim in the repo (cite path:line in --scope if you can).",
		"- At least one --acceptance item; each must be checkable afterwards.",
		"- Project MAY be one of: " .. known .. ". Pass --project <slug> only with",
		"  evidence in the raw text; otherwise omit it (blank beats a guess).",
		"- Optional: --type bug|feature|chore|research, --priority P0|P1|P2,",
		"  --milestone YYYY-MM, --label kind:bug (repeatable), --question \"…\"",
		"  for anything the raw thought genuinely does not answer.",
		"- Exit 0: draft recorded for human approval — stop and summarise.",
		"  Exit 1: refused — do not retry; say why. Exit 2: fix args, rerun once.",
		"  Exit 3: run `$HB show " .. id .. "`, read back, retry once.",
		"- Never set done, never edit tickets.jsonl by hand, never implement.",
		model.DRAFT_END,
		"",
	}, "\n")
end

function model.research_section(t: Ticket, helper: string, store: string): string
	local id = t.id or "T-000"
	local cmd = "python3 " .. shell_quote(helper) .. " --store " .. shell_quote(store)
	return table.concat({
		model.RESEARCH_START,
		"## Research — ground this approved ticket before anyone builds it",
		"",
		"Search the vault, this repo/system, and the internet as needed so the",
		"scope and acceptance criteria rest on evidence, then record findings:",
		"",
		"    " .. cmd .. " research " .. id .. " --summary \"<what you found that changes the plan>\" --source \"<path or URL>\"",
		"",
		"Rules:",
		"- Cite every source (vault path, repo file:line, or URL). No uncited claims.",
		"- If research contradicts the approved scope, say so in --summary; do",
		"  not silently rewrite what was approved.",
		"- Exit 0: recorded — stop. Exit 1: wrong state — do not retry.",
		model.RESEARCH_END,
		"",
	}, "\n")
end

-- Replace a marked section in an existing dispatch file, or append it.
function model.splice_section(existing: string, section: string, start_marker: string, end_marker: string): string
	local first = string.find(existing, start_marker, 1, true)
	local last = string.find(existing, end_marker, 1, true)
	if first ~= nil and last ~= nil and last > first then
		local tail_end = last + #end_marker
		return string.sub(existing, 1, first - 1) .. section .. string.sub(existing, tail_end + 1)
	end
	if string.find(existing, "\n", 1, true) == nil and existing ~= "" then
		return existing .. "\n" .. section
	end
	return existing .. section
end

function model.splice_handback(existing: string, section: string): string
	return model.splice_section(existing, section, model.HANDBACK_START, model.HANDBACK_END)
end

-- The file `Enter` hands to the agent (`omp @<this>`): title, the fields the
-- board knows, and empty scope sections for the agent to draft into.
function model.ticket_markdown(t: Ticket, opts: { helper: string, store: string }?): string
	local function field(label: string, value: any): string
		if value == nil or value == "" then
			return ""
		end
		return string.format("- %s: %s\n", label, tostring(value))
	end
	local issue = ""
	if t.issue ~= nil then
		issue = string.format("- GitHub: #%s\n", tostring(t.issue))
	end
	local labels = ""
	if t.labels ~= nil and #t.labels > 0 then
		labels = "- Labels: " .. table.concat(t.labels, ", ") .. "\n"
	end
	local after = ""
	if t.after ~= nil and #t.after > 0 then
		after = "- After: " .. table.concat(t.after, ", ") .. "\n"
	end
	local agent = field("Agent", t.agent)
	local problem = ""
	if t.description ~= nil and t.description ~= "" then
		problem = "\n## Problem\n\n" .. t.description .. "\n"
	elseif t.raw ~= nil and t.raw ~= "" then
		problem = "\n## Problem\n\nAsk: " .. t.raw .. "\n"
	end
	local scope = t.scope or ""
	local acceptance = ""
	if t.acceptance ~= nil and #t.acceptance > 0 then
		local items: { string } = {}
		for _, criterion in t.acceptance do
			table.insert(items, "- [ ] " .. criterion)
		end
		acceptance = table.concat(items, "\n")
	end
	local steps = ""
	if t.steps ~= nil and #t.steps > 0 then
		local items: { string } = {}
		for i, step in t.steps do
			table.insert(items, string.format("%d. %s", i, step))
		end
		steps = "\n## Steps\n\n" .. table.concat(items, "\n") .. "\n"
	end
	local research = ""
	if t.research ~= nil and t.research ~= "" then
		research = "\n## Research\n\n" .. t.research .. "\n"
	end
	local md = "# " .. (t.id or "?") .. ": " .. (t.title or "(untitled)") .. "\n\n"
		.. field("Status", t.status)
		.. field("Priority", t.priority)
		.. field("Project", t.project)
		.. field("Milestone", t.milestone)
		.. agent
		.. labels
		.. after
		.. issue
		.. problem
		.. "\n## Scope\n\n" .. scope .. "\n"
		.. "\n## Acceptance criteria\n\n" .. acceptance .. "\n"
		.. steps
		.. research
	if string.sub(md, -2) ~= "\n\n" then
		md = md .. "\n"
	end
	if opts ~= nil then
		md = md .. "\n" .. model.handback_section(t, opts.helper, opts.store)
	end
	return md
end

function model.trim(s: string): string
	return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

-- Clamp a deliberately simple, non-wrapping selection to a list length.
function model.clamp_selected(selected: number, count: number): number
	if count <= 0 then
		return 1
	end
	if selected < 1 then
		return 1
	end
	if selected > count then
		return count
	end
	return selected
end

return model
