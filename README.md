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

## Design: idea → task → issue

Captured from tsk (`smarzban/tsk`, MIT) and Linear's scope model.

**Model.** Human status is the source of truth, never derived from agent state:
`inbox → open → ready → started → blocked → review → done`. Every ticket gets a board-wide
number (`T12`) that is never reused. A ticket carries: title, scope (why + what changes),
acceptance criteria, steps, blocker (`after`), project, milestone (`YYYY-MM`), and one
GitHub issue number.

**Flow.**
1. `n` in the panel writes a raw line — the whole thought, no fields (`inbox`).
2. An agent drafts scope: title, why, what changes, acceptance criteria → `open`.
3. You press `a` to approve. Approval is the only gate; nothing reaches GitHub without it.
4. On approval the local ticket becomes `ready` and `gh issue create` runs; the issue
   number is written back and shown as `#42` in the panel.
5. `Enter` on a ticket dispatches it: `tern new tab -- omp @<ticket>.md`, tab id stored
   on the ticket. `ctrl+d` marks done; cleanup only closes what it opened.

**GitHub.** Dry-run is the default (`kv["live"] ~= true`); every call is logged shell-quoted
to `pending-gh.log`. Token comes from `GH_TOKEN` → `tern.secrets` → ambient `gh auth`, never
argv. Idempotent via title search before create; exit codes follow tsk's contract
(`0` done, `1` refusals, `2` usage, `3` storage — read back before retrying).

**Why not just tsk.** tsk is its own TUI. This runs inside Tern as a block panel, beside the
agent pane, with the ticket dispatched into that same window.
