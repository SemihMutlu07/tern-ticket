#!/usr/bin/env python3
"""Tests for handback.py: `python3 tests/handback_test.py` from the repo root."""

import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HELPER = os.path.join(ROOT, "handback.py")

checks = 0


def eq(actual, expected, label):
    global checks
    checks += 1
    if actual != expected:
        raise AssertionError(f"FAIL {label}: expected {expected!r}, got {actual!r}")


def run(store, *args):
    proc = subprocess.run(
        [sys.executable, HELPER, "--store", store, *args],
        capture_output=True, text=True,
    )
    return proc.returncode, proc.stdout, proc.stderr


def write_store(path, rows):
    with open(path, "w") as fh:
        for row in rows:
            fh.write(row if isinstance(row, str) else json.dumps(row, separators=(",", ":")))
            fh.write("\n")


def load(path, ticket_id):
    for line in open(path):
        obj = json.loads(line)
        if obj.get("id") == ticket_id:
            return obj
    raise AssertionError(f"{ticket_id} missing")


def main():
    with tempfile.TemporaryDirectory() as tmp:
        store = os.path.join(tmp, "tickets.jsonl")
        write_store(store, [
            {"id": "T-001", "title": "Doing one", "status": "doing", "priority": "P0"},
            {"id": "T-002", "title": "Open one", "status": "open"},
            {"id": "T-003", "title": "Done one", "status": "done"},
            {"id": "T-004", "title": "Raw idea", "status": "inbox"},
            "not json at all",
        ])

        # happy path: doing -> review with done + checks
        code, out, _ = run(store, "status", "T-001", "review",
                           "--done", "added retry", "--check", "tests → pass")
        eq(code, 0, "review exit 0")
        t = load(store, "T-001")
        eq(t["status"], "review", "status flipped")
        eq(t["hb_done"], "added retry", "hb_done recorded")
        eq(t["hb_checks"], ["tests → pass"], "hb_checks recorded")
        eq("hb_at" in t, True, "hb_at recorded")

        # idempotent re-run
        code, _, _ = run(store, "status", "T-001", "review",
                         "--done", "added retry", "--check", "tests → pass")
        eq(code, 0, "idempotent review exit 0")

        # usage errors (exit 2)
        code, _, _ = run(store, "status", "T-001", "review", "--done", "x")
        eq(code, 2, "review without check is usage error")
        code, _, _ = run(store, "status", "T-001", "review", "--check", "y")
        eq(code, 2, "review without done is usage error")
        code, _, _ = run(store, "status", "T-001", "blocked")
        eq(code, 2, "blocked without why is usage error")

        # refusals (exit 1): agent cannot claim open/done tickets, cannot unblock
        code, _, _ = run(store, "status", "T-002", "review", "--done", "x", "--check", "y")
        eq(code, 1, "open ticket refused")
        code, _, _ = run(store, "status", "T-003", "blocked", "--why", "w")
        eq(code, 1, "done ticket refused")
        code, _, _ = run(store, "status", "T-999", "blocked", "--why", "w")
        eq(code, 1, "unknown ticket refused")

        # review -> blocked (bounced back), hb_done cleared, checks kept
        code, _, _ = run(store, "status", "T-001", "blocked", "--why", "need prod access")
        eq(code, 0, "review->blocked exit 0")
        t = load(store, "T-001")
        eq(t["status"], "blocked", "now blocked")
        eq(t.get("hb_done"), None, "hb_done cleared on blocked")
        eq(t.get("hb_why"), "need prod access", "hb_why recorded")
        eq(t.get("hb_checks"), ["tests → pass"], "checks kept on blocked")

        # blocked -> review refused (human unblocks first)
        code, _, _ = run(store, "status", "T-001", "review", "--done", "x", "--check", "y")
        eq(code, 1, "blocked->review refused for agent")

        # show round-trip
        code, out, _ = run(store, "show", "T-001")
        eq(code, 0, "show exit 0")
        eq(json.loads(out)["hb_why"], "need prod access", "show prints ticket")

        # checkpoints recorded for hand-backs
        kinds = [c["kind"] for c in load(store, "T-001")["checkpoints"]]
        eq(kinds, ["review_opened", "blocked_opened"], "status checkpoints appended")

        # draft: inbox -> draft with proposal fields
        code, out, _ = run(store, "draft", "T-004",
                           "--title", "Raw idea properly",
                           "--scope", "Ask: Raw idea\nWhy: test\nWhat: change it",
                           "--acceptance", "it works",
                           "--project", "tern-ticket", "--priority", "P1",
                           "--label", "kind:feature", "--question", "which env?")
        eq(code, 0, f"draft exit 0 (stderr checked): {out}")
        t2 = load(store, "T-004")
        eq(t2["status"], "draft", "draft flips status to draft")
        eq(t2["draft_title"], "Raw idea properly", "draft title recorded")
        eq(t2["draft_acceptance"], ["it works"], "draft acceptance recorded")
        eq(t2["draft_labels"], ["kind:feature"], "draft labels recorded")
        eq("draft_base" in t2, True, "draft_base recorded")
        eq([c["kind"] for c in t2["checkpoints"]], ["drafted"], "draft checkpoint")

        # draft usage errors
        code, _, _ = run(store, "draft", "T-004", "--title", "x", "--scope", "y")
        eq(code, 2, "draft without acceptance is usage error")

        # research refused before approval (draft), allowed after (open)
        code, _, _ = run(store, "research", "T-004", "--summary", "s")
        eq(code, 1, "research on draft refused")
        # human approves out-of-band in this fixture: flip status directly
        rows = [json.loads(l) if l.strip().startswith("{") else l for l in open(store)]
        for r in rows:
            if isinstance(r, dict) and r.get("id") == "T-004":
                r["status"] = "open"
        write_store(store, rows)
        code, _, _ = run(store, "research", "T-004",
                         "--summary", "vault says X; repo confirms",
                         "--source", "PROJELER.md:76")
        eq(code, 0, "research on open exit 0")
        t2 = load(store, "T-004")
        eq(t2["status"], "open", "research does not change status")
        eq(t2["sources"], ["PROJELER.md:76"], "research sources recorded")
        eq([c["kind"] for c in t2["checkpoints"]], ["drafted", "researched"], "research checkpoint")

        # corrupt target line -> exit 3, store untouched
        write_store(store, ['{"id":"T-009","title":broken'])
        before = open(store).read()
        code, _, _ = run(store, "status", "T-009", "blocked", "--why", "w")
        eq(code, 3, "corrupt store is storage error")
        eq(open(store).read(), before, "corrupt store untouched")

        # missing store -> exit 3
        code, _, _ = run(os.path.join(tmp, "nope.jsonl"), "show", "T-001")
        eq(code, 3, "missing store is storage error")

    print(f"PASS {checks} checks")


if __name__ == "__main__":
    main()
