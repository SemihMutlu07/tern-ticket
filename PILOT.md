# Five-day everyday-use pilot

Ticket: `T-018`. Goal: prove the board is usable for daily agent work before adding
more Linear surface. One store only: `~/.local/state/tern/plugin-data/ticket-board/tickets.jsonl`.

## Baseline (fill on day 0)

| Metric | Baseline | Target |
| --- | ---: | ---: |
| Median time to find the right ticket/state | | < 1 min |
| Lost-context incidents per day | | lower than baseline |
| Stale `doing` tickets at end of day | | 0 |
| `done` without evidence/check | | 0 |
| Duplicate/conflicting tickets | | 0 |
| Minutes spent maintaining the board | | <= 10 |

## Daily 10-minute routine

Morning (5 min): clear stale doing, verify yesterday's done, pick today's tickets,
link the active conversations.

Evening (5 min): move only evidenced work to done, block or park stuck work, close
duplicates, write tomorrow's first ticket.

## Log

Copy one block per day. Do not invent a metric; write `?` and why.

```text
## YYYY-MM-DD

- Retrieval time:
- Lost-context incidents:
- Stale doing:
- Unverified done:
- Duplicates/conflicts:
- Maintenance time:
- What hurt most:
- One change for tomorrow:
```

## Pause / no-go rules

Pause and fix the process (do not add fields) when any of these happens twice in a
row: retrieval over 3 minutes, 3+ stale doing tickets, 2+ unverified done tickets,
2+ duplicate tickets, or the routine takes over 10 minutes.

Day-5 go/no-go: go only if lost-context incidents and stale doing fell against the
baseline, the final day had zero unverified done, the routine stayed within 10
minutes, and exactly one store was in active use.
