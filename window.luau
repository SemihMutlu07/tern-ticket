--!strict
-- Window half: one palette command that opens the board block beside the focused pane.
tern.command({
	id = "open",
	title = "Open Ticket Board",
	icon = "list",
	run = function(cx)
		cx:new_block("ticket-board.board")
	end,
})

tern.bind("alt+shift+t", "plugin.ticket-board.open")
