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
	resume: { last: string, next: string, session: string?, cwd: string?, pane: number? }?,
	created_at: string?,
	-- Agent hand-back record (set by handback.py, never by editing by hand):
	hb_done: string?, -- what the agent claims it completed (status review)
	hb_checks: { string }?, -- checks the agent ran, with results
	hb_why: string?, -- why the agent is blocked (status blocked)
	hb_at: string?, -- ISO-8601 UTC of the last hand-back
	-- Visual pipeline (approved on a draft like any ticket; `a` retains these):
	visual: boolean?, -- visual proposal required before implementation
	before_png: string?, -- sha256 of the captured BEFORE screenshot (visual)
	proposal_png: string?, -- sha256 of the proposed mockup screenshot (visual)
	after_png: string?, -- sha256 of the verified AFTER screenshot (visual, review)
	preserve: string?, -- what must not change, stated by the human/agent draft
	revision_note: string?, -- human "Revise" note; `a` is gated until a fresh draft
}

local model = {}

-- The main flow `s` walks. `blocked` is a side state `b` toggles, remembering
-- where it came from in `prev_status`; it is not part of the cycle. The
-- design doc's `ready`/`started` are not used here: `doing` covers started,
-- and approval/`ready` arrives with the GitHub gate still TODO.
model.FLOW = { "inbox", "open", "doing", "review", "done" }

-- Board group order for display: work needing human attention first
-- (review, blocked), then active work (doing), approved queue (open),
-- proposals (draft), raw inbox, and completed work last.
model.GROUPS = { "review", "blocked", "doing", "open", "draft", "inbox", "done" }

function model.status_rank(status: string?): number
	for i, s in model.GROUPS do
		if s == status then
			return i
		end
	end
	return 4 -- unknown statuses sit with `open`
end

function model.priority_rank(priority: string?): number
	if priority == "P0" then
		return 1
	elseif priority == "P1" then
		return 2
	elseif priority == "P2" then
		return 3
	end
	return 4
end

function model.cycle_priority(priority: string?): string?
	if priority == nil or priority == "" then
		return "P0"
	elseif priority == "P0" then
		return "P1"
	elseif priority == "P1" then
		return "P2"
	end
	return nil
end

local function group_of(t: Ticket): string
	for _, g in model.GROUPS do
		if g == t.status then
			return g
		end
	end
	return "open"
end

-- Tickets in board order: grouped by attention-first status, then priority
-- (P0 -> P1 -> P2 -> none), keeping file order for ties.
function model.grouped(tickets: { Ticket }): { Ticket }
	local out: { Ticket } = {}
	for _, group in model.GROUPS do
		local bucket: { { t: Ticket, idx: number, pri: number } } = {}
		for idx, t in tickets do
			if group_of(t) == group then
				table.insert(bucket, { t = t, idx = idx, pri = model.priority_rank(t.priority) })
			end
		end
		table.sort(bucket, function(a, b)
			if a.pri ~= b.pri then
				return a.pri < b.pri
			end
			return a.idx < b.idx
		end)
		for _, item in bucket do
			table.insert(out, item.t)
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

-- Directory holding the store; screenshots live beside it in `visuals/`.
local function store_dir(store: string): string
	return string.match(store, "^(.*)/[^/]*$") or "."
end

-- Only a real sha256 hex digest may become a path (never a traversal).
function model.is_png_digest(digest: string?): boolean
	return digest ~= nil and #digest == 64 and string.match(digest, "^[0-9a-f]+$") ~= nil
end

-- Resolve one screenshot digest to `<store-dir>/visuals/<sha256>.png`.
-- Board and Markdown both use this; nil means there is no usable image.
function model.visual_path(store: string, digest: string?): string?
	if not model.is_png_digest(digest) then
		return nil
	end
	return store_dir(store) .. "/visuals/" .. (digest :: string) .. ".png"
end

function model.trim(s: string): string
	return (string.gsub(s, "^%s*(.-)%s*$", "%1"))
end

-- Collapse a captured thought to the single line shown back as the ask.
local function one_line(s: string): string
	return model.trim((string.gsub(s, "%s+", " ")))
end

-- Draft sections are ordered for readability; the visual variant is defined
-- beside the plain one and called through this forward declaration.
local visual_draft_section: (Ticket, string, string, string) -> string

-- The cooperative hand-back contract embedded in every dispatched ticket
-- file (tsk-style): the agent reports review/blocked itself via
-- handback.py and stops; a human sets done. Regenerated on each dispatch
-- between the markers, so agent edits elsewhere in the file survive.
function model.handback_section(t: Ticket, helper: string, store: string): string
	local id = t.id or "T-000"
	local hb = "python3 " .. shell_quote(helper) .. " --store " .. shell_quote(store)
	local visual = t.visual == true
	local lines: { string } = {
		model.HANDBACK_START,
		"## Hand-back — run this when you finish (or get blocked)",
		"",
	}
	if visual then
		local scope = if t.scope ~= nil and t.scope ~= "" then t.scope else "(none recorded)"
		local acceptance = "(none recorded)"
		if t.acceptance ~= nil and #t.acceptance > 0 then
			local items: { string } = {}
			for _, criterion in t.acceptance do
				table.insert(items, "- [ ] " .. criterion)
			end
			acceptance = table.concat(items, "\n")
		end
		local preserve = if t.preserve ~= nil and t.preserve ~= "" then t.preserve else "(none recorded)"
		local before = model.visual_path(store, t.before_png) or "(not recorded)"
		local proposal = model.visual_path(store, t.proposal_png) or "(not recorded)"
		for _, line in {
			"## Approved visual contract — implement exactly this, then prove it",
			"",
			"This is a visual ticket. Build the approved proposal; do not redesign",
			"it in code, and do not silently change the scope, acceptance or",
			"`What stays` text below.",
			"",
			"Scope:",
			"",
			scope,
			"",
			"Acceptance:",
			"",
			acceptance,
			"",
			"What stays: " .. preserve,
			"",
			"Before: " .. before,
			"Proposal: " .. proposal,
			"",
			"Visual checks run only in an isolated oma-use background session —",
			"never on the live desktop, never with the user's cursor, keyboard or",
			"clipboard:",
			"",
			"    oma-use bg start --session ticket-" .. id,
			"    oma-use bg run --wait -- <app or command>",
			"    oma-use bg shot --out \"/abs/after.png\"",
			"",
		} do
			table.insert(lines, line)
		end
	end
	local review = "    " .. hb .. " status " .. id .. " review --done \"<what you completed>\" --check \"<a check you ran and its result>\""
	if visual then
		review = review .. " --after \"/abs/after.png\""
	end
	for _, line in {
		"Human status is the source of truth: you never mark a ticket done, and",
		"you never edit tickets.jsonl yourself. Hand your result back with:",
		"",
		"Before pausing, save a concise checkpoint (add --session <id> if known):",
		"",
		"    " .. hb .. " checkpoint " .. id .. " --last \"<verified state>\" --next \"<one action>\"",
		"",
		"Finished, ready for human review:",
		"",
		review,
		"",
		"Blocked:",
		"",
		"    " .. hb .. " status " .. id .. " blocked --why \"<what blocks you, and what you need>\"",
		"",
		"Rules:",
		"- review requires --done and at least one --check (--check is repeatable;",
		"  send the full list each time, it replaces the previous one).",
	} do
		table.insert(lines, line)
	end
	if visual then
		for _, line in {
			"- Visual review also requires --after: a fresh absolute .png captured",
			"  AFTER the change in the isolated bg session. Never reuse the before",
			"  or proposal image, and never claim a visual check you did not run.",
			"- If you cannot verify visually (no bg session, the app will not start,",
			"  the approved proposal is unclear), hand back blocked with --why —",
			"  never fake an after.",
		} do
			table.insert(lines, line)
		end
	end
	for _, line in {
		"- blocked requires --why.",
		"- Exit 0: recorded — stop and summarise in chat. Exit 1: refused — do not",
		"  retry; say why in chat. Exit 2: your arguments were wrong — fix and rerun",
		"  once. Exit 3: store problem — run `" .. hb .. " show " .. id .. "` to read",
		"  the ticket back, then retry once; if it still fails, stop and report it.",
		"- If `python3` is not found, stop and report in chat — never edit",
		"  tickets.jsonl by hand, and never paste secrets into --done/--why.",
		"- Never set done. A human sets done after review.",
		model.HANDBACK_END,
		"",
	} do
		table.insert(lines, line)
	end
	return table.concat(lines, "\n")
end

model.DRAFT_START = "<!-- tern-ticket-draft:start -->"
model.DRAFT_END = "<!-- tern-ticket-draft:end -->"
model.RESEARCH_START = "<!-- tern-ticket-research:start -->"
model.RESEARCH_END = "<!-- tern-ticket-research:end -->"
model.BODY_START = "<!-- tern-ticket-body:start -->"
model.BODY_END = "<!-- tern-ticket-body:end -->"

-- The drafting contract: the agent proposes draft_* fields via
-- `handback.py draft` and stops; a human approves with `a`. Guessed
-- project/priority/milestone need evidence or stay blank.
function model.draft_section(t: Ticket, helper: string, store: string, projects: { string }): string
	local id = t.id or "T-000"
	local hb = "python3 " .. shell_quote(helper) .. " --store " .. shell_quote(store)
	local known = if #projects > 0 then table.concat(projects, ", ") else "(none registered)"
	if t.visual then
		return visual_draft_section(t, hb, store, known)
	end
	return table.concat({
		model.DRAFT_START,
		"## Draft — turn this raw thought into a proper issue (then stop)",
		"",
		"Read the ticket above and the repo it belongs to. Do NOT implement.",
		"Propose a better title, scope, and acceptance criteria by running:",
		"",
		"    " .. hb .. " draft " .. id .. " --title \"<verb-first outcome>\" --scope \"<why + what changes>\" --acceptance \"<testable criterion>\" --acceptance \"<another>\"",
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
		"  Exit 3: run `" .. hb .. " show " .. id .. "`, read back, retry once.",
		"- Never set done, never edit tickets.jsonl by hand, never implement.",
		model.DRAFT_END,
		"",
	}, "\n")
end

-- A visual ticket drafts a screenshot proposal instead of only text: the
-- agent captures the current state, draws a .png mockup, and states what must
-- stay. Nothing is implemented until a human approves the draft.
function visual_draft_section(t: Ticket, hb: string, store: string, known: string): string
	local id = t.id or "T-000"
	local ask = one_line(t.raw or t.title or "")
	local lines: { string } = {
		model.DRAFT_START,
		"## Draft — visual proposal first (then stop)",
		"",
		"This is a visual ticket: the human asked for a look before any code.",
		"Investigate read-only, capture the current state, and propose a visual",
		"mockup. Do NOT implement — do not change the app or its files — before",
		"a human approves this draft.",
		"",
	}
	if ask ~= "" then
		table.insert(lines, "Ask (verbatim, one line): " .. ask)
		table.insert(lines, "")
	end
	if t.revision_note ~= nil and t.revision_note ~= "" then
		for _, line in {
			"Human revision note — this redraft must address it:",
			"",
			"    " .. model.trim(t.revision_note),
			"",
		} do
			table.insert(lines, line)
		end
	end
	local before_prior = model.visual_path(store, t.before_png)
	local proposal_prior = model.visual_path(store, t.proposal_png)
	if before_prior ~= nil or proposal_prior ~= nil then
		table.insert(lines, "Previous submission (kept until this redraft lands; improve it):")
		if before_prior ~= nil then
			table.insert(lines, "- Before: " .. before_prior)
		end
		if proposal_prior ~= nil then
			table.insert(lines, "- Proposal: " .. proposal_prior)
		end
		if t.preserve ~= nil and t.preserve ~= "" then
			table.insert(lines, "- What stays: " .. t.preserve)
		end
		table.insert(lines, "")
	end
	for _, line in {
		"1. Inspect the repo and the current screen/state read-only.",
		"2. Capture the BEFORE and the proposal only in an isolated oma-use",
		"   background session (hidden Wayland seat, own cursor/keyboard/clipboard):",
		"",
		"       oma-use bg start --session ticket-" .. id,
		"       oma-use bg run --wait -- <app or command>",
		"       oma-use bg shot --out \"/abs/before.png\"",
		"",
		"   Never screenshot or drive the live desktop.",
		"3. Draw the proposal as a real .png mockup of the intended result: real",
		"   layout and labels, with the words that must stay written on it. No",
		"   fake \"after\" — the after exists only after approved implementation.",
		"4. If one decision blocks a good proposal, ask it in one line (one",
		"   --question); never invent the answer.",
		"",
		"Hand back the proposal (then stop):",
		"",
		"    " .. hb .. " draft " .. id .. " --title \"<verb-first outcome>\" \\",
		"      --scope \"<Ask: … then why + what changes>\" \\",
		"      --acceptance \"<testable criterion>\" --acceptance \"<another>\" \\",
		"      --before \"/abs/before.png\" --proposal \"/abs/proposal.png\" \\",
		"      --preserve \"what stays: …\"",
		"",
		"Rules:",
		"- A visual draft requires all three: --before, --proposal and --preserve.",
		"  Pass absolute .png paths (quote them if they contain spaces). The",
		"  board's \"Visual draft\" action sets this mode explicitly; passing these",
		"  flags also opts in.",
		"- --before is the real current state; --proposal is the mockup. Keep the",
		"  before, proposal and preserve from the previous round unless the human",
		"  asks for a different approach.",
		"- --preserve plainly states what must not change; the mockup must show it.",
		"- Keep the user's words verbatim at the top of --scope under `Ask:`;",
		"  ground every claim in the repo (cite path:line if you can).",
		"- At least one --acceptance, each checkable afterwards; for visual work",
		"  include how before/proposal/after will be compared.",
		"- Project MAY be one of: " .. known .. ". Pass --project <slug> only with",
		"  evidence in the raw text; otherwise omit it (blank beats a guess).",
		"- Optional: --type bug|feature|chore|research, --priority P0|P1|P2,",
		"  --milestone YYYY-MM, --label kind:bug (repeatable), --question \"…\".",
		"- Exit 0: draft recorded for human approval — stop and summarise.",
		"  Exit 1: refused — do not retry; say why. Exit 2: fix args, rerun once.",
		"  Exit 3: run `" .. hb .. " show " .. id .. "`, read back, retry once.",
		"- Never approve yourself, never set done, never edit tickets.jsonl by",
		"  hand, and never implement before approval.",
		model.DRAFT_END,
		"",
	} do
		table.insert(lines, line)
	end
	return table.concat(lines, "\n")
end

model.visual_draft_section = visual_draft_section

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

-- The authoritative ticket body: title, every field the board knows, and the
-- canonical problem/scope/acceptance/steps/research. It sits between managed
-- markers so a re-dispatch can regenerate it without touching text the human
-- or agent wrote outside the block.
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
	local visual = ""
	if t.visual then
		visual = "- Visual: yes (before/proposal required; after required on review)\n"
	end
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
		.. visual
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
	local managed = model.BODY_START .. "\n" .. md .. model.BODY_END .. "\n"
	if opts ~= nil then
		managed = managed .. "\n" .. model.handback_section(t, opts.helper, opts.store)
	end
	return managed
end

-- Text worth keeping from a pre-managed dispatch file: drop the generated
-- title and field lines, keep everything else (notes, edits, headings).
function model.legacy_notes(existing: string): string
	local fields = { Status = true, Priority = true, Project = true, Milestone = true, Agent = true, Visual = true, Labels = true, After = true, GitHub = true }
	local generated = { Problem = true, Scope = true, ["Acceptance criteria"] = true, Steps = true, Research = true }
	local lines: { string } = {}
	for line in string.gmatch(existing .. "\n", "(.-)\r?\n") do
		table.insert(lines, line)
	end
	local kept: { string } = {}
	local first_content = true
	local i = 1
	while i <= #lines do
		local line = lines[i]
		local trimmed = model.trim(line)
		local heading = string.match(trimmed, "^##%s+(.+)$")
		if heading ~= nil and generated[model.trim(heading)] then
			-- A generated section with no body is pure stale skeleton: drop it.
			-- Non-empty bodies may be human edits, so keep those verbatim.
			local j = i + 1
			local nonempty = false
			while j <= #lines and string.match(model.trim(lines[j]), "^##%s+") == nil do
				if model.trim(lines[j]) ~= "" then
					nonempty = true
				end
				j += 1
			end
			if nonempty then
				for k = i, j - 1 do
					table.insert(kept, lines[k])
				end
			end
			i = j
		else
			local drop = false
			if first_content and trimmed ~= "" then
				first_content = false
				if string.match(trimmed, "^#%s*[%w%-]+:") ~= nil then
					drop = true
				end
			end
			local field = string.match(trimmed, "^%- ([%a]+):")
			if field ~= nil and fields[field] then
				drop = true
			end
			if not drop then
				table.insert(kept, line)
			end
			i += 1
		end
	end
	return model.trim(table.concat(kept, "\n"))
end

local function put_section(existing: string, section: string, start_marker: string, end_marker: string): string
	if string.find(existing, start_marker, 1, true) ~= nil then
		return model.splice_section(existing, section, start_marker, end_marker)
	end
	local out = existing
	if out ~= "" and string.sub(out, -1) ~= "\n" then
		out = out .. "\n"
	end
	if out ~= "" and string.sub(out, -2) ~= "\n\n" then
		out = out .. "\n"
	end
	return out .. section
end

-- One dispatch write: regenerate the managed body from the current ticket,
-- keep text outside the markers, and leave only the active kind's
-- instructions (hand-back for impl, draft for draft, research for research).
-- Existing pre-managed files are migrated in place without losing notes.
function model.dispatch_markdown(
	existing: string?,
	t: Ticket,
	opts: { helper: string, store: string, projects: { string }? },
	kind: string?
): string
	kind = kind or "impl"
	local out: string
	if existing == nil or model.trim(existing) == "" then
		out = model.ticket_markdown(t) .. "\n"
	elseif string.find(existing, model.BODY_START, 1, true) ~= nil then
		out = model.splice_section(existing, model.ticket_markdown(t), model.BODY_START, model.BODY_END)
	else
		local legacy = model.splice_section(existing, "", model.DRAFT_START, model.DRAFT_END)
		legacy = model.splice_section(legacy, "", model.RESEARCH_START, model.RESEARCH_END)
		legacy = model.splice_section(legacy, "", model.HANDBACK_START, model.HANDBACK_END)
		local notes = model.legacy_notes(legacy)
		out = model.ticket_markdown(t) .. "\n"
		if notes ~= "" then
			out = out .. notes .. "\n"
		end
	end
	out = model.splice_section(out, "", model.DRAFT_START, model.DRAFT_END)
	out = model.splice_section(out, "", model.RESEARCH_START, model.RESEARCH_END)
	out = model.splice_section(out, "", model.HANDBACK_START, model.HANDBACK_END)
	if kind == "draft" then
		out = put_section(out, model.draft_section(t, opts.helper, opts.store, opts.projects or {}), model.DRAFT_START, model.DRAFT_END)
	elseif kind == "research" then
		out = put_section(out, model.research_section(t, opts.helper, opts.store), model.RESEARCH_START, model.RESEARCH_END)
	else
		out = put_section(out, model.handback_section(t, opts.helper, opts.store), model.HANDBACK_START, model.HANDBACK_END)
	end
	return out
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

export type Diagnostic = {
	severity: string, -- "error" | "warning" | "info"
	code: string,
	ticket: string?,
	message: string,
}

local function is_valid_session_id(id: any): boolean
	if type(id) ~= "string" then
		return false
	end
	if string.match(id, "^ses_[%w_%-]+$") ~= nil then
		return true
	end
	if #id == 36 and string.match(id, "^%x+%-%x+%-%x+%-%x+%-%x+$") ~= nil then
		return true
	end
	return false
end

local function known_status(status: any): boolean
	for _, g in model.GROUPS do
		if g == status then
			return true
		end
	end
	return false
end

-- Pure fail-closed store diagnostics (T-015): never mutates tickets, never
-- invents state. `live_panes` is an optional map of tostring(pane) -> { alive, state, exited }.
function model.diagnose(
	tickets: { Ticket },
	projects: { [string]: any }?,
	live_panes: { [string]: any }?
): { Diagnostic }
	local out: { Diagnostic } = {}
	local seen_ids: { [string]: boolean } = {}
	local has_live = type(live_panes) == "table" and next(live_panes) ~= nil

	local function add(severity: string, code: string, ticket_id: string?, message: string)
		table.insert(out, {
			severity = severity,
			code = code,
			ticket = ticket_id,
			message = message,
		})
	end

	for _, t in tickets do
		local id = t.id
		if id == nil or id == "" then
			add("error", "missing-id", nil, "Ticket row is missing an id")
		else
			if seen_ids[id] then
				add("error", "duplicate-id", id, id .. " appears more than once in tickets.jsonl")
			end
			seen_ids[id] = true
		end

		local status = t.status
		if not known_status(status) then
			add("error", "invalid-status", id, "Unknown status: " .. tostring(status))
		end

		if status == "doing" then
			local pane_id = t.pane or (t.resume and t.resume.pane)
			if pane_id == nil then
				add("warning", "stale-doing", id, "In doing with no linked agent pane")
			elseif has_live then
				local info = (live_panes :: any)[tostring(pane_id)]
				if info == nil or info.exited ~= nil or info.alive == false then
					add("warning", "stale-doing", id, "In doing, but pane #" .. tostring(pane_id) .. " is not running")
				end
			end
		end

		if t.pane ~= nil and has_live and status ~= "done" then
			local info = (live_panes :: any)[tostring(t.pane)]
			if info == nil or info.exited ~= nil or info.alive == false then
				add("info", "dead-pane", id, "Linked pane #" .. tostring(t.pane) .. " is no longer open")
			end
		end

		if status == "draft" then
			if t.draft_title == nil or t.draft_title == "" then
				add("warning", "incomplete-draft", id, "Draft ticket has no proposed title")
			end
			if t.draft_base == nil or t.draft_base == "" then
				add("warning", "missing-draft-base", id, "Draft lacks draft_base hash (approval will refuse)")
			end
			if t.visual and not model.is_png_digest(t.proposal_png) then
				add("warning", "visual-missing-proposal", id, "Visual draft is missing a proposal screenshot")
			end
		end

		if status == "review" and t.visual and not model.is_png_digest(t.after_png) then
			add("warning", "visual-missing-after", id, "Visual review is missing an after screenshot")
		end

		if (status == "open" or status == "doing") and (t.scope == nil or model.trim(t.scope) == "") then
			add("info", "empty-scope", id, "Active ticket has no scope recorded")
		end

		if (status == "open" or status == "doing") and (t.acceptance == nil or #t.acceptance == 0) then
			add("info", "empty-acceptance", id, "Active ticket has no acceptance criteria")
		end

		if t.created_at == nil or t.created_at == "" then
			add("info", "missing-created-at", id, "Missing created_at timestamp")
		end

		if t.project ~= nil and t.project ~= "" and projects ~= nil and next(projects) ~= nil and projects[t.project] == nil then
			add("warning", "unknown-project", id, "Project '" .. t.project .. "' is not in projects.jsonl")
		end

		if t.resume ~= nil and t.resume.session ~= nil and not is_valid_session_id(t.resume.session) then
			add("warning", "invalid-session", id, "Malformed saved session id: " .. tostring(t.resume.session))
		end

		if type(t.checkpoints) == "table" and #t.checkpoints > 0 then
			local dupes = 0
			local has_completed = false
			local prev_sig: string? = nil
			for _, cp in t.checkpoints do
				if cp.kind == "completed" then
					has_completed = true
				end
				local has_detail = type(cp.detail) == "table" and next(cp.detail) ~= nil
				local sig = if has_detail then nil else (tostring(cp.kind) .. "|" .. tostring(cp.by))
				if prev_sig ~= nil and sig ~= nil and sig == prev_sig then
					dupes += 1
				end
				prev_sig = sig
			end
			if dupes > 0 then
				add("warning", "duplicate-checkpoints", id, tostring(dupes) .. " duplicate detail-less checkpoint(s)")
			end
			if has_completed and (status == "inbox" or status == "draft") then
				add("error", "invalid-transition", id, "Status is " .. tostring(status) .. " but history contains a completed checkpoint")
			end
		end

		if status == "inbox" and type(t.draft_confirmed) == "table" and #t.draft_confirmed > 0 then
			add("warning", "orphan-draft-confirmed", id, "Inbox ticket carries stale draft_confirmed metadata")
		end

		if status == "done" then
			local has_evidence = (t.hb_done ~= nil and t.hb_done ~= "")
				or (type(t.hb_checks) == "table" and #t.hb_checks > 0)
				or ((t :: any).resolution ~= nil and (t :: any).resolution ~= "")
			if not has_evidence then
				add("info", "done-without-evidence", id, "Done ticket has no recorded evidence or resolution")
			end
		end
	end

	local rank: { [string]: number } = { error = 1, warning = 2, info = 3 }
	table.sort(out, function(a, b)
		local ra = rank[a.severity] or 9
		local rb = rank[b.severity] or 9
		if ra ~= rb then
			return ra < rb
		end
		return tostring(a.ticket or "") < tostring(b.ticket or "")
	end)
	return out
end

return model
