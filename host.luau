--!strict
-- Ticket Board: one block, a static list read from a jsonl file (one JSON object per line).
-- The file path is the block's first launch argument, defaulting to /tmp/lab-tp/tickets.jsonl.

local ui = tern.ui

local DEFAULT_PATH = tern.plugin.data .. "/tickets.jsonl"

type Ticket = {
	id: string?,
	title: string?,
	status: string?,
	priority: string?,
}

local function read_tickets(path: string): ({ Ticket }, string?)
	local tickets: { Ticket } = {}
	local ok, err = pcall(function()
		local raw = tern.fs.read(path)
		for line in string.gmatch(raw, "[^\r\n]+") do
			local text = string.gsub(line, "^%s*(.-)%s*$", "%1")
			if text ~= "" then
				local good, decoded = pcall(tern.json.decode, text)
				if good and type(decoded) == "table" then
					table.insert(tickets, decoded)
				end
			end
		end
	end)
	if not ok then
		return tickets, tostring(err)
	end
	return tickets, nil
end

local function status_tone(status: string?): string
	if status == "done" then
		return "success"
	elseif status == "blocked" then
		return "error"
	elseif status == "review" then
		return "info"
	end
	return "warning"
end

local function ticket_row(ticket: Ticket, index: number): Node
	local id = ticket.id or ("#" .. index)
	local title = ticket.title or "(untitled)"
	local status = ticket.status or "open"
	local priority = ticket.priority or ""
	return ui.row({
		ui.text({ { t = id, s = "mono muted" } }),
		ui.text({ title }),
		ui.badge(status, status_tone(status)),
		ui.text({ { t = priority, s = "muted" } }),
	}, { key = id, gap = "md", align = "center" })
end

local function view(state: any): Node
	local head = ui.row({
		ui.text({ { t = "Ticket Board", s = "title" } }),
		ui.text({
			{ t = #state.tickets .. " tickets", s = "muted" },
			{ t = "  ·  " .. state.path, s = "mono muted" },
		}),
	}, { gap = "md", align = "center", justify = "between" })

	local body: { Node } = {}
	if state.error ~= nil then
		body = { ui.text({ { t = state.error, s = "error" } }) }
	elseif #state.tickets == 0 then
		body = { ui.text({ { t = "No tickets in " .. state.path, s = "muted" } }) }
	else
		for index, ticket in state.tickets do
			table.insert(body, ticket_row(ticket, index))
		end
	end

	return ui.col({
		head,
		ui.col(body, { gap = "sm" }),
	}, { gap = "md" })
end

tern.block.define("board", {
	mode = "screen",
	font = "sans",
	init = function(_cx, args, _saved)
		local path = (args and args[1]) or DEFAULT_PATH
		local tickets, err = read_tickets(path)
		return { path = path, tickets = tickets, error = err }
	end,
	view = function(state, _cx)
		return { main = view(state) }
	end,
	title = function(state)
		if state.error ~= nil then
			return "Ticket Board (error)"
		end
		return "Ticket Board"
	end,
	key = function(state, k, _cx)
		if k.ctrl or k.meta or k.alt then
			return false
		end
		if k.name == "r" then
			local tickets, err = read_tickets(state.path)
			state.tickets = tickets
			state.error = err
			return true
		end
		return false
	end,
})
