# tern-ticket

A native ticket board **inside Tern**, the Luau plugin terminal. Not a separate app, not a palette command: a real block panel in the window, backed by one local `tickets.jsonl`.

Linear-like flow without an account, a server, or a network call.

## Status

Prototype, read-only. The panel renders a list from `~/.local/state/tern/plugin-data/ticket-board/tickets.jsonl`; `r` re-reads it. Nothing is written yet.

## Install

```sh
git clone https://github.com/SemihMutlu07/tern-ticket ~/dev/tern-ticket
tern plugin link ~/dev/tern-ticket
tern plugin list | grep ticket-board      # expect: 1 blocks … ready
mkdir -p ~/.local/state/tern/plugin-data/ticket-board
```

Open with `Ctrl+Shift+P` → **Open Ticket Board**. (`Alt+Shift+T` is bound but unverified — see TODO.)

## Data

`tern.plugin.data .. "/tickets.jsonl"`, one JSON object per line:

```json
{"id":"T-001","title":"…","status":"doing","priority":"P0"}
```

Statuses: `open`, `doing`, `review`, `done`, `blocked`. Writes will go through `tern.fs.write(path..".tmp")` + `mv -f`, never in place.

## TODO

- [ ] status cycle with a key (`s`), persisted atomically
- [ ] new ticket (`n`), edit title (`e`)
- [ ] `Enter` → `tern new tab -- omp @<ticket>.md`, remember the tab id
- [ ] project labels and monthly milestone (`YYYY-MM`) grouping
- [ ] verify `Alt+Shift+T`; if a preset owns it, use `keybinds` in `settings.json`
- [ ] optional GitHub sync, dry-run by default, token never in argv
- [ ] tests under plain `luau` with stubbed `tern`

## Prior art

Same problem, solved elsewhere — nothing here is a Tern block panel:

| Project | Mechanism | Difference |
| --- | --- | --- |
| [tsk](https://github.com/smarzban/tsk) | TUI + CLI, shared queue for agents | own terminal, not in-Tern |
| [kanbn](https://github.com/basementuniverse/kanbn) | Kanban in the terminal, files as store | CLI, no GUI panel |
| [Ordna](https://github.com/FreHilm/ordna) | git-based Kanban, agent-ready | CLI + web |
| [tickets.md](https://github.com/stepandel/tickets.md) | markdown files as ticket store | self-hosted service |
| [kanban-tui](https://github.com/LeonY117/kanban-tui) | terminal kanban for humans + agents | own TUI |
| [MK](https://syntax-syllogism.github.io/mk) | markdown → kanban | local web app |

## Limits

Panels are panes; the Tern sidebar is chrome and cannot host a plugin. Hiding the sidebar also removes session switching.
