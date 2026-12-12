# tern-ticket

A native ticket board **inside Tern**, the Luau plugin terminal. Not a separate app, not a palette command: a real block panel in the window, backed by one local `tickets.jsonl`.

Linear-like flow without an account, a server, or a network call.

## Status

The panel opens on **My issues** and groups tickets by status. Press `v` to cycle **My issues → Inbox → Projects → All issues**; `p` advances the project filter in Projects, and **All issues** keeps the original table. **Last** and **Next** on a ticket are the saved handoff. Press `g` to return to its conversation without sending a prompt. This is distinct from `Enter`, which starts work.

| Key | Action |
| --- | --- |
| `↑`/`↓` or `j`/`k`, click | move selection |
| `v` | cycle views: My issues → Inbox → Projects → All issues |
| `p` | next project filter (Projects view) |
| `g` | focus the linked pane or reopen the saved OpenCode/OMP session |
| `o` | switch this ticket's dispatch runner between OpenCode and OMP |
| `s` | cycle status `inbox → open → doing → review → done` |
| `b` | block / unblock (remembers `prev_status`) |
| `ctrl+d` | mark done |
| `n` / `e` | new ticket / edit title — type inline in the dock, `Enter` saves, `esc` cancels |
| `d` / `a` / `c` | draft (agent proposes `draft_*`, status stays inbox until it writes) / approve (`draft → open`, guesses apply only if confirmed) / confirm guessed project |
| `⇧R` | research pass on an approved ticket (status unchanged, findings recorded) |
| `Enter` | dispatch: writes `<id>.md` next to the data file (hand-back section regenerated each dispatch), opens the ticket's agent (`omp`/`opencode`/`agy`, project cwd from `projects.jsonl`) in a new tab **without stealing focus**, remembers the agent pane id. Refused from `inbox`/`draft` — approve first |
| `r` | re-read the file |

Tests (run from the repo root):

```sh
luau tests/run.luau            # model + board, with a stubbed `tern`
python3 tests/handback_test.py # CLI wording, exit codes, and store writes
# the window half is spliced in rather than required, so assemble it first:
awk 'index($0, "-- @@WINDOW@@")==1 { system("cat window.luau"); next } { print }' \
  tests/window_test.luau > /tmp/tern-window-test.luau && luau /tmp/tern-window-test.luau
```

`luau tests/run.luau` needs no arguments, package manager, or Tern process (plain `luau`, stubbed `tern`; logic split `host.luau` → `board.luau` + pure `model.luau` so the real block runs under the stub).

**Agent hand-back (tsk-style):** the dispatched agent never edits `tickets.jsonl` and never sets `done`. The ticket file's generated hand-back section tells it to run `python3 handback.py --store <store> status <id> review --done "…" --check "…"` (or `blocked --why "…"`; visual tickets also pass `--after` on review — see **Visual tickets**); exit codes `0` recorded / `1` refused / `2` usage / `3` storage. The panel polls the store (length+hash, 250 ms) and picks hand-backs up without `r` — human status stays the source of truth, and `done` is always the human's key. Note: Settings › Agents › Notifications → **Bring to the middle** off, or a waiting agent in another tab takes the keyboard.

**Draft pipeline (Linear-lite):** `n` captures a raw thought (`raw` kept verbatim, `inbox`) → `d` sends a drafting agent that only writes `draft_*` fields via `handback.py draft` (status → `draft`; guessed project/priority stay unapplied) → `c` confirms the project guess → `a` approves (`draft → open`, canonical fields applied, stale drafts refused by `draft_base` hash) → optional `⇧R` research (`handback.py research`, open only) → `Enter` launches the ticket's agent in its project cwd. Dispatch cwd comes from an optional `projects.jsonl` registry beside the store (`{slug,name,cwd,aliases,milestones[]}`); every transition appends a `checkpoints[]` entry in the same atomic save, so the pipeline is resumable from the ticket line alone.

**Visual tickets (optional, same pipeline):** the board's **Visual draft** action on an inbox or draft ticket sets `visual: true` and dispatches the normal drafting agent with one change: it must show the result before code exists. It investigates read-only, captures a **before** screenshot, draws a **proposal** `.png` mockup, and states what must stay — all inside an isolated `oma-use bg` session (its own hidden Wayland seat, cursor, keyboard and clipboard; never the live desktop). It hands back with all three visual flags:

```sh
python3 handback.py --store <store> draft T-042 --title "…" --scope "…" \
  --acceptance "…" --before /abs/before.png --proposal /abs/proposal.png \
  --preserve "what stays: …"
```

A visual draft requires `--before`, `--proposal` and `--preserve` (absolute `.png` paths, quoted if they contain spaces); passing them also opts in without the board action. `--preserve` is plain text and the mockup must show it. The helper copies bounded PNGs into `<store-dir>/visuals/<sha256>.png` and stores only the digest on the ticket, so the board and the generated Markdown resolve the same path from the store. There is no fake "after": the proposal is a mockup, not a result.

The human then:

- presses **Revise** on a visual draft to attach a `revision_note` — status stays `draft`, the previous images stay, `d` redrafts with the note visible in the ticket file, and `a` refuses until a fresh draft clears it;
- presses `a` to approve, which retains `visual`, the before/proposal digests and `preserve`;
- or drops the visual idea and edits the raw ask as usual.

After approval, `Enter` dispatches implementation exactly as for any ticket, but a visual ticket's hand-back also needs a verified **after** screenshot:

```sh
python3 handback.py --store <store> status T-042 review \
  --done "…" --check "…" --after /abs/after.png
```

The generated hand-back section carries the approved scope, acceptance, `preserve`, and the before/proposal paths, and says to capture the after in the same isolated `oma-use bg` session, never to reuse the proposal as the after, never to claim an unrun visual check, and to hand back `blocked --why` when it cannot verify. Review shows before, proposal and after; only a human sets done. Text-only tickets keep every existing verb, field and hand-back unchanged.

## Install

```sh
git clone https://github.com/SemihMutlu07/tern-ticket ~/dev/tern-ticket
tern plugin link ~/dev/tern-ticket
tern plugin list | grep ticket-board      # expect: 1 blocks … ready
mkdir -p ~/.local/state/tern/plugin-data/ticket-board
touch ~/.local/state/tern/plugin-data/ticket-board/tickets.jsonl
```

Open with `Ctrl+Shift+P` → **Open Ticket Board** or `Ctrl+Alt+O` (physical `key_o` for the tr layout): it opens in its own tab, never over the focused pane, so after closing the tab the same command brings it back. Running it while the board is already in its own tab just reveals that tab; when the board shares a split it is moved to its own tab with the same block and state, leaving the other panes where they are; a parked board is given its own tab too. No second board is ever created. The **Tickets** widget-bar button instead opens the board as a vertical split on the right of the current tab. Rows are clickable (select, double-click to dispatch, right-click menu), and the detail card has Dispatch/Status/Block/Edit/Done buttons.

## Data

`tern.plugin.data .. "/tickets.jsonl"`, one JSON object per line:

```json
{"id":"T-001","title":"…","status":"doing","priority":"P0"}
```

Record a handoff on an existing ticket from its project directory (Python 3 on Unix):

```sh
python3 ~/dev/tern-ticket/handback.py checkpoint T-001 --last "Tests pass" --next "Review the diff" --session "$SESSION_ID" --pane "$TERN_PANE"
```

`--session` is an OpenCode `ses_…` ID or OMP UUID. Omit `--pane` outside Tern. Omit both to update just the notes. Status stays unchanged. Saves share a lock; a conflicting edit to the same ticket goes into a `conflict-*.jsonl` file beside the store for manual recovery. Press `r` to retry a failed storage write.

## TODO

- [x] status cycle with a key (`s`), persisted atomically
- [x] new ticket (`n`), edit title (`e`)
- [x] `Enter` → `tern new tab -- omp @<ticket>.md`, remember the tab id
- [x] grouping by status (sections per status; optional `project`/`milestone` columns appear only when a ticket uses them)
- [ ] grouping/filtering by project label and monthly milestone (`YYYY-MM`)
- [x] reopen chord: `Ctrl+Alt+O` (+ physical `key_o` for the tr layout) gives the board its own tab (promoting an existing split, never duplicating), verified free in every layer and registered without a left-out warning; `Alt+Shift+T` is eaten by the XKB layout switch on this machine
- [ ] optional GitHub sync, dry-run by default, token never in argv
- [x] tests under plain `luau` with stubbed `tern` (`luau tests/run.luau`, plus the spliced window test — see **Tests**)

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
