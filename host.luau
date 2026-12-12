--!strict
-- Host entry: register the board block (see board.luau). The split exists
-- so tests/run.luau can drive the real block under plain `luau` with a
-- stubbed `tern` — required modules there do not share this file's globals.
require("./board").define(tern)
