#!/usr/bin/env python3
"""Tests for handback.py: `python3 tests/handback_test.py` from the repo root."""

import hashlib
import glob
import json
import os
import struct
import subprocess
import sys
import tempfile
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HELPER = os.path.join(ROOT, "handback.py")

checks = 0


def eq(actual, expected, label):
    global checks
    checks += 1
    if actual != expected:
        raise AssertionError(f"FAIL {label}: expected {expected!r}, got {actual!r}")


def run(store, *args, stdin=None):
    proc = subprocess.run(
        [sys.executable, HELPER, "--store", store, *args],
        capture_output=True, text=True, input=stdin,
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


def png_chunk(kind, data):
    return (struct.pack(">I", len(data)) + kind + data
            + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))


def png_header(width, height, pad=0):
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + b"\x00" * pad


def write_png(path, width=2, height=2, pad=0):
    raw = b"".join(b"\x00" + b"\xff\x00\x00" * width for _ in range(height))
    data = (b"\x89PNG\r\n\x1a\n"
            + png_chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + png_chunk(b"IDAT", zlib.compress(raw))
            + png_chunk(b"IEND", b"") + b"\x00" * pad)
    with open(path, "wb") as fh:
        fh.write(data)
    return hashlib.sha256(data).hexdigest()


def is_digest(value):
    return (isinstance(value, str) and len(value) == 64
            and all(c in "0123456789abcdef" for c in value))


def main():
    with tempfile.TemporaryDirectory() as tmp:
        store = os.path.join(tmp, "tickets.jsonl")
        write_store(store, [
            {"id": "T-001", "title": "Doing one", "status": "doing", "priority": "P0"},
            {"id": "T-002", "title": "Open one", "status": "open"},
            {"id": "T-003", "title": "Done one", "status": "done"},
            {"id": "T-004", "title": "Raw idea", "status": "inbox"},
            {"id": "T-005", "title": "Another raw idea", "status": "inbox"},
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
        reviewed = open(store, "rb").read()
        code, _, _ = run(store, "status", "T-001", "review",
                         "--done", "a different claim", "--check", "tests → pass")
        eq(code, 1, "different hand-back on a pending review refused")
        eq(open(store, "rb").read(), reviewed, "refused pending review byte-identical")
        eq(load(store, "T-001")["hb_done"], "added retry", "original hand-back kept")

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

        # blank required prose is a usage error and never reaches the store
        blank_base = open(store, "rb").read()
        eq(run(store, "draft", "T-005", "--title", "t", "--scope", "s",
               "--acceptance", "   ")[0], 2, "blank acceptance is usage error")
        eq(open(store, "rb").read(), blank_base, "blank acceptance leaves store untouched")
        eq(run(store, "draft", "T-005", "--title", "t", "--scope", "s",
               "--acceptance", "a", "--label", " ")[0], 2,
           "blank label is usage error")
        eq(open(store, "rb").read(), blank_base, "blank label leaves store untouched")
        eq(run(store, "draft", "T-005", "--title", "t", "--scope", "s",
               "--acceptance", "a", "--question", "  ")[0], 2,
           "blank question is usage error")
        eq(open(store, "rb").read(), blank_base, "blank question leaves store untouched")
        eq(run(store, "status", "T-002", "review", "--done", "x",
               "--check", "  ")[0], 2, "blank check is usage error")
        eq(open(store, "rb").read(), blank_base, "blank check leaves store untouched")
        eq(run(store, "status", "T-002", "review", "--done", "   ",
               "--check", "ok")[0], 2, "blank done is usage error")
        eq(open(store, "rb").read(), blank_base, "blank done leaves store untouched")

        # research refused before approval (draft), allowed after (open)
        code, _, _ = run(store, "research", "T-004", "--summary", "s")
        eq(code, 1, "research on draft refused")
        # human approves out-of-band in this fixture: flip status directly
        rows = [json.loads(l) if l.strip().startswith("{") else l for l in open(store)]
        for r in rows:
            if isinstance(r, dict) and r.get("id") == "T-004":
                r["status"] = "open"
        write_store(store, rows)
        approved = open(store, "rb").read()
        eq(run(store, "research", "T-004", "--summary", "s",
               "--source", "  ")[0], 2, "blank source is usage error")
        eq(open(store, "rb").read(), approved, "blank source leaves store untouched")
        code, _, _ = run(store, "research", "T-004",
                         "--summary", "vault says X; repo confirms",
                         "--source", "PROJELER.md:76")
        eq(code, 0, "research on open exit 0")
        t2 = load(store, "T-004")
        eq(t2["status"], "open", "research does not change status")
        eq(t2["sources"], ["PROJELER.md:76"], "research sources recorded")
        eq([c["kind"] for c in t2["checkpoints"]], ["drafted", "researched"], "research checkpoint")

        fresh = os.path.join(tmp, "fresh.jsonl")
        eq(run(fresh, "board-save", "new", stdin='{"id":"T-001","title":"first"}')[0], 0, "first capture")
        eq(load(fresh, "T-001")["title"], "first", "first capture creates missing store")

        # Board snapshots taken before a hand-back must never erase it.
        first = '{"id":"T-001","status":"doing"}'
        second = '{"id":"T-002","status":"open"}'
        write_store(store, [first, second, "damaged row"])
        revision = lambda line: hashlib.sha256(line.encode()).hexdigest()
        args = ("checkpoint", "T-001", "--session", "ses_xyz", "--last", "Scoped", "--next", "Check UX")
        eq(run(store, *args)[0], 0, "checkpoint persisted")
        eq(run(store, *args)[0], 0, "repeated checkpoint")
        eq(run(store, "checkpoint", "T-001", "--last", "  ", "--next", "x")[0], 2,
           "blank checkpoint --last rejected")
        t = load(store, "T-001")
        eq(len(t["checkpoints"]), 1, "does not duplicate a handoff")
        eq(t["status"], "doing", "handoff does not change status")
        eq(run(store, "status", "T-001", "review", "--done", "ready", "--check", "ok")[0], 0, "agent saves")
        changed = '{"id":"T-002","status":"doing"}'
        eq(run(store, "board-save", revision(second), stdin=changed)[0], 0, "unrelated edit saved")
        eq(load(store, "T-002")["status"], "doing", "board edit landed")
        eq(load(store, "T-001")["resume"]["next"], "Check UX", "resume data survives handback")
        eq("damaged row" in open(store).read(), True, "unreadable row not dropped")
        edit = '{"id":"T-001","title":"local change"}'
        eq(run(store, "board-save", revision(first), stdin=edit)[0], 1, "same-row conflict")
        eq(load(store, "T-001")["hb_done"], "ready", "new handback not overwritten")
        recovery, = glob.glob(os.path.join(tmp, "conflict-*.jsonl"))
        eq(load(recovery, "T-001")["title"], "local change", "local edit recoverable")
        eq(run(store, "board-save", "new", stdin='{"id":"T-003","title":"new"}')[0], 0, "new row")
        eq(run(store, "board-save", "new", stdin='{"id":"T-003","title":"other"}')[0], 1, "id collision refused")

        # corrupt target line -> exit 3, store untouched
        write_store(store, ['{"id":"T-009","title":broken'])
        before = open(store).read()
        code, _, _ = run(store, "status", "T-009", "blocked", "--why", "w")
        eq(code, 3, "corrupt store is storage error")
        eq(open(store).read(), before, "corrupt store untouched")

        # missing store -> exit 3
        code, _, _ = run(os.path.join(tmp, "nope.jsonl"), "show", "T-001")
        eq(code, 3, "missing store is storage error")

        # ---- visual tickets: bounded PNGs, revision notes, review probe ----
        vdir = os.path.join(tmp, "visual")
        os.makedirs(vdir)
        vstore = os.path.join(vdir, "tickets.jsonl")
        assets = os.path.join(tmp, "assets")
        os.makedirs(assets)
        before = os.path.join(assets, "before.png")
        proposal = os.path.join(assets, "proposal.png")
        after = os.path.join(assets, "after.png")
        before2 = os.path.join(assets, "before2.png")
        proposal2 = os.path.join(assets, "proposal2.png")
        before_digest = write_png(before, 2, 2)
        proposal_digest = write_png(proposal, 3, 2)
        after_digest = write_png(after, 2, 3)
        before2_digest = write_png(before2, 4, 2)
        proposal2_digest = write_png(proposal2, 2, 4)
        bad = os.path.join(assets, "bad.txt")
        with open(bad, "w") as fh:
            fh.write("not a png")
        header_only = os.path.join(assets, "header_only.png")
        with open(header_only, "wb") as fh:
            fh.write(png_header(2, 2))
        no_iend = os.path.join(assets, "no_iend.png")
        with open(no_iend, "wb") as fh:
            fh.write(b"\x89PNG\r\n\x1a\n"
                     + png_chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0))
                     + png_chunk(b"IDAT", zlib.compress(b"\x00\xff\x00\x00" * 2)))
        truncated = os.path.join(assets, "truncated.png")
        with open(truncated, "wb") as fh:
            fh.write(b"\x89PNG\r\n\x1a\n"
                     + png_chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0))
                     + struct.pack(">I", 100) + b"IDAT" + b"\x00" * 10)
        bad_crc = os.path.join(assets, "bad_crc.png")
        png_bytes = open(before, "rb").read()
        with open(bad_crc, "wb") as fh:
            fh.write(png_bytes[:-1] + bytes([png_bytes[-1] ^ 0xFF]))
        missing = os.path.join(assets, "missing.png")
        huge = os.path.join(assets, "huge.png")
        with open(huge, "wb") as fh:
            fh.write(png_header(2, 2, pad=4 * 1024 * 1024))
        tiny_dim = os.path.join(assets, "tiny.png")
        with open(tiny_dim, "wb") as fh:
            fh.write(png_header(0, 2))
        wide = os.path.join(assets, "wide.png")
        with open(wide, "wb") as fh:
            fh.write(png_header(9000, 1))
        evil = os.path.join(assets, "..evil.png")
        evil_digest = write_png(evil, 5, 5)
        write_store(vstore, [
            {"id": "V-1", "title": "Visual idea", "status": "inbox", "visual": True},
            {"id": "V-2", "title": "Plain idea", "status": "inbox"},
            {"id": "V-3", "title": "Visual doing", "status": "doing", "visual": True,
             "before_png": before_digest, "proposal_png": proposal_digest,
             "preserve": "sidebar stays"},
            {"id": "V-4", "title": "Visual revision", "status": "draft", "visual": True,
             "before_png": before_digest, "proposal_png": proposal_digest,
             "preserve": "header stays", "draft_title": "old",
             "after_png": after_digest, "revision_note": "make the button blue"},
            {"id": "V-5", "title": "Visual pending", "status": "inbox", "visual": True},
            {"id": "V-6", "title": "Plain doing", "status": "doing"},
        ])
        vvisuals = os.path.join(vdir, "visuals")

        def snapshot():
            return open(vstore, "rb").read()

        def visual_files():
            return sorted(os.listdir(vvisuals)) if os.path.exists(vvisuals) else []

        # visual draft: all three inputs required and copied content-addressed
        code, out, ec = run(vstore, "draft", "V-1", "--title", "Visual idea",
                            "--scope", "Ask: idea", "--acceptance", "looks right",
                            "--before", before, "--proposal", proposal,
                            "--preserve", "the top bar")
        eq(code, 0, f"visual draft exit 0: {ec}")
        t = load(vstore, "V-1")
        eq(t["status"], "draft", "visual draft keeps draft status")
        eq(t["visual"], True, "visual draft sets visual")
        eq(t["before_png"], before_digest, "before digest stored")
        eq(t["proposal_png"], proposal_digest, "proposal digest stored")
        eq(is_digest(t["before_png"]) and is_digest(t["proposal_png"]), True,
           "visual fields are lowercase sha256 digests")
        eq(t["preserve"], "the top bar", "preserve recorded")
        eq("after_png" in t, False, "draft does not invent an after image")
        eq(open(os.path.join(vvisuals, before_digest + ".png"), "rb").read(),
           open(before, "rb").read(), "before copied into the store")
        eq(open(os.path.join(vvisuals, proposal_digest + ".png"), "rb").read(),
           open(proposal, "rb").read(), "proposal copied into the store")

        # flags opt a plain ticket into visual mode
        code, _, _ = run(vstore, "draft", "V-2", "--title", "Now visual",
                         "--scope", "Ask: x", "--acceptance", "y",
                         "--before", before2, "--proposal", proposal2,
                         "--preserve", "list stays")
        eq(code, 0, "flags opt in to visual draft")
        t = load(vstore, "V-2")
        eq(t["visual"], True, "opt-in sets visual")
        eq(t["before_png"], before2_digest, "opt-in before digest")

        # missing / partial required inputs are usage errors with no mutation
        base = snapshot()
        eq(run(vstore, "draft", "V-5", "--title", "t", "--scope", "s",
               "--acceptance", "a")[0], 2, "visual draft without images rejected")
        eq(run(vstore, "draft", "V-5", "--title", "t", "--scope", "s",
               "--acceptance", "a", "--before", before)[0], 2,
           "partial visual flags rejected")
        eq(run(vstore, "draft", "V-5", "--title", "t", "--scope", "s",
               "--acceptance", "a", "--before", before, "--proposal", proposal)[0], 2,
           "visual draft without preserve rejected")
        eq(run(vstore, "draft", "V-5", "--title", "t", "--scope", "s",
               "--acceptance", "a", "--before", before, "--proposal", proposal,
               "--preserve", "   ")[0], 2, "blank preserve rejected")
        eq(snapshot(), base, "invalid visual drafts do not mutate the store")

        # invalid images are rejected before any store change
        for path, label in [(bad, "non-PNG"), (missing, "missing"), (huge, "oversize"),
                            (tiny_dim, "zero dimension"), (wide, "oversize dimension"),
                            (header_only, "header-only"), (no_iend, "no IEND"),
                            (truncated, "truncated chunk"), (bad_crc, "bad CRC")]:
            eq(run(vstore, "draft", "V-5", "--title", "t", "--scope", "s",
                   "--acceptance", "a", "--before", path, "--proposal", proposal,
                   "--preserve", "x")[0], 2, f"{label} image rejected")
            eq(snapshot(), base, f"{label} image leaves store untouched")
        eq(sorted(os.listdir(vvisuals)), sorted(d + ".png" for d in {
            before_digest, proposal_digest, before2_digest, proposal2_digest}),
           "rejected images leave no partial copies")

        # revision note survives a failed redraft, clears on a successful one
        eq(run(vstore, "draft", "V-4", "--title", "no images", "--scope", "s",
               "--acceptance", "a")[0], 2, "revision redraft without images rejected")
        eq(load(vstore, "V-4")["revision_note"], "make the button blue",
           "note kept when redraft is missing required images")
        eq(run(vstore, "draft", "V-4", "--title", "still old", "--scope", "s",
               "--acceptance", "a", "--before", bad, "--proposal", proposal,
               "--preserve", "h")[0], 2, "failed revision redraft rejected")
        t = load(vstore, "V-4")
        eq(t["revision_note"], "make the button blue", "note kept on failed redraft")
        eq(t["before_png"], before_digest, "old before kept on failed redraft")
        eq(t["proposal_png"], proposal_digest, "old proposal kept on failed redraft")
        eq(t["after_png"], after_digest, "old after kept on failed redraft")
        eq(t["status"], "draft", "failed redraft stays draft")
        eq(run(vstore, "draft", "V-4", "--title", "blue button", "--scope", "s",
               "--acceptance", "a", "--before", before2, "--proposal", proposal2,
               "--preserve", "header stays")[0], 0, "fresh visual redraft accepted")
        t = load(vstore, "V-4")
        eq("revision_note" in t, False, "revision note cleared on fresh draft")
        eq(t["draft_title"], "blue button", "fresh draft fields recorded")
        eq(t["before_png"], before2_digest, "fresh before replaces old")
        eq(t["proposal_png"], proposal2_digest, "fresh proposal replaces old")
        eq("after_png" in t, False, "fresh draft drops the stale after image")
        eq(t["status"], "draft", "fresh draft still waits for approval")

        # a PNG named like a traversal attempt still lands under visuals/<digest>.png
        code, _, _ = run(vstore, "draft", "V-5", "--title", "safe", "--scope", "s",
                         "--acceptance", "a", "--before", evil,
                         "--proposal", proposal2, "--preserve", "x")
        eq(code, 0, "traversal-looking input copied safely")
        eq(os.path.exists(os.path.join(vvisuals, evil_digest + ".png")), True,
           "content-addressed destination is inside visuals/")
        eq(os.path.exists(os.path.join(vdir, "evil.png")), False,
           "input filename does not escape the visuals directory")

        # visual review requires an after image and records it
        base = snapshot()
        eq(run(vstore, "status", "V-3", "review", "--done", "built", "--check", "ok")[0],
           2, "visual review without --after rejected")
        eq(snapshot(), base, "rejected visual review leaves store untouched")
        eq(run(vstore, "status", "V-3", "review", "--done", "built", "--check", "ok",
               "--after", bad)[0], 2, "visual review with bad after rejected")
        eq(snapshot(), base, "bad after image leaves store untouched")
        review_files = visual_files()
        eq(run(vstore, "status", "V-3", "review", "--done", "built", "--check", "ok",
               "--after", before)[0], 2, "before image cannot stand in for after")
        eq(snapshot(), base, "fake before-as-after leaves store untouched")
        eq(run(vstore, "status", "V-3", "review", "--done", "built", "--check", "ok",
               "--after", proposal)[0], 2, "proposal image cannot stand in for after")
        eq(snapshot(), base, "fake proposal-as-after leaves store untouched")
        eq(visual_files(), review_files, "refused after images copy nothing")
        code, _, _ = run(vstore, "status", "V-3", "review", "--done", "built",
                         "--check", "tests pass", "--after", after)
        eq(code, 0, "visual review exit 0")
        t = load(vstore, "V-3")
        eq(t["status"], "review", "visual review flips status")
        eq(t["after_png"], after_digest, "after digest recorded")
        eq(t["before_png"], before_digest, "before retained on review")
        eq(t["proposal_png"], proposal_digest, "proposal retained on review")
        eq(t["hb_done"], "built", "visual review done recorded")
        eq(t["hb_checks"], ["tests pass"], "visual review checks recorded")
        eq(os.path.exists(os.path.join(vvisuals, after_digest + ".png")), True,
           "after image copied into the store")
        stored = snapshot()
        stored_files = visual_files()
        after2 = os.path.join(assets, "after2.png")
        write_png(after2, 3, 3)
        eq(run(vstore, "status", "V-3", "review", "--done", "other claim",
               "--check", "tests pass", "--after", after)[0], 1,
           "changed done on pending review refused")
        eq(snapshot(), stored, "changed done leaves store untouched")
        eq(run(vstore, "status", "V-3", "review", "--done", "built",
               "--check", "other check", "--after", after)[0], 1,
           "changed check on pending review refused")
        eq(snapshot(), stored, "changed check leaves store untouched")
        eq(run(vstore, "status", "V-3", "review", "--done", "built",
               "--check", "tests pass", "--after", after2)[0], 1,
           "changed after on pending review refused")
        eq(snapshot(), stored, "changed after leaves store untouched")
        eq(visual_files(), stored_files, "refused retry copies no image")
        eq(load(vstore, "V-3")["after_png"], after_digest,
           "pending review keeps its original after")
        code, _, _ = run(vstore, "status", "V-3", "review", "--done", "built",
                         "--check", "tests pass", "--after", after)
        eq(code, 0, "visual review is idempotent")
        eq(snapshot(), stored, "exact visual retry writes nothing")

        # --after is visual-only; plain reviews keep their old contract
        eq(run(vstore, "status", "V-6", "review", "--done", "x", "--check", "y",
               "--after", after)[0], 2, "--after refused on non-visual ticket")

    # ── T-015: Fail-closed ticket integrity doctor ─────────────────────────
    with tempfile.TemporaryDirectory() as dtmp:
        # 1. Valid store produces zero diagnostics (exit 0)
        clean_store = os.path.join(dtmp, "clean.jsonl")
        with open(clean_store, "w", encoding="utf-8") as fh:
            fh.write(json.dumps({
                "id": "T-100",
                "title": "Healthy ticket",
                "status": "open",
                "scope": "Clear scope",
                "acceptance": ["Works"],
                "created_at": "2026-12-12T00:00:00Z",
                "checkpoints": [{"seq": 1, "kind": "created", "by": "you", "at": "2026-12-12T00:00:00Z"}],
            }) + "\n")
        code, out, _ = run(clean_store, "doctor", "--json")
        eq(code, 0, "doctor exits 0 on valid store")
        data = json.loads(out)
        eq(len(data["diagnostics"]), 0, "valid store produces zero diagnostics")

        # 2. Drift fixture covering every 2026-12-12 recovery issue
        drift_dir = os.path.join(dtmp, "drift")
        os.makedirs(drift_dir)
        drift_store = os.path.join(drift_dir, "tickets.jsonl")
        with open(os.path.join(drift_dir, "conflict-123.jsonl"), "w", encoding="utf-8") as fh:
            fh.write("{}\n")
        with open(os.path.join(drift_dir, "T-002.md"), "w", encoding="utf-8") as fh:
            fh.write("# T-002: Old title\n- Status: review\n")
        rows = [
            {
                "id": "T-002",
                "title": "New title",
                "status": "blocked",
                "scope": "",
                "acceptance": [],
            },
            {
                "id": "T-005",
                "title": "Inbox with dupe checkpoints",
                "status": "inbox",
                "draft_confirmed": ["project"],
                "checkpoints": [
                    {"seq": 1, "kind": "completed", "by": "you", "at": "2026-12-11T23:12:27Z"},
                    {"seq": 2, "kind": "completed", "by": "you", "at": "2026-12-11T23:12:28Z"},
                    {"seq": 3, "kind": "completed", "by": "you", "at": "2026-12-11T23:12:29Z"},
                ],
            },
            {
                "id": "T-006",
                "title": "Stale doing with dead session cwd",
                "status": "doing",
                "resume": {"last": "x", "next": "y", "session": "bad-session", "cwd": "/nonexistent/path/xyz"},
            },
            {
                "id": "T-007",
                "title": "Done without evidence",
                "status": "done",
                "created_at": "2026-12-12T00:00:00Z",
            },
        ]
        with open(drift_store, "w", encoding="utf-8") as fh:
            for r in rows:
                fh.write(json.dumps(r) + "\n")

        code, out, _ = run(drift_store, "doctor", "--json")
        eq(code, 1, "doctor exits 1 when issues exist")
        codes = {d["code"] for d in json.loads(out)["diagnostics"]}
        for expected in (
            "conflict-file",
            "md-status-drift",
            "md-title-drift",
            "duplicate-checkpoints",
            "invalid-transition",
            "orphan-draft-confirmed",
            "missing-created-at",
            "stale-doing",
            "empty-scope",
            "empty-acceptance",
            "invalid-session",
            "dead-session-cwd",
            "done-without-evidence",
        ):
            eq(expected in codes, True, f"doctor detects {expected}")

        # 3. --repair without --confirm previews only and touches nothing
        before_bytes = open(drift_store, "rb").read()
        code, out, _ = run(drift_store, "doctor", "--repair", "--dry-run", "--json")
        eq(code, 1, "doctor repair dry-run exits 1 with pending repairs")
        eq(open(drift_store, "rb").read(), before_bytes, "dry-run leaves store untouched")
        eq(len(json.loads(out)["repairs"]) > 0, True, "dry-run previews safe repairs")

        # --confirm without --repair is a usage error (exit 2)
        eq(run(drift_store, "doctor", "--confirm")[0], 2, "--confirm without --repair exits 2")

        # 4. --repair --confirm creates a backup, fixes metadata, and NEVER rewrites status
        code, out, _ = run(drift_store, "doctor", "--repair", "--confirm", "--json")
        rep = json.loads(out)
        eq(os.path.exists(rep["backup"]), True, "repair creates timestamped backup")
        eq(open(rep["backup"], "rb").read(), before_bytes, "backup matches pre-repair bytes")
        t5 = load(drift_store, "T-005")
        eq(t5["status"], "inbox", "repair NEVER silently rewrites human status")
        eq(len(t5["checkpoints"]), 1, "repair deduplicates consecutive detail-less checkpoints")
        eq("draft_confirmed" not in t5, True, "repair clears orphan draft_confirmed on inbox")
        eq(t5["created_at"], "2026-12-11T23:12:27Z", "repair backfills created_at from earliest checkpoint")
        t6 = load(drift_store, "T-006")
        eq(t6["status"], "doing", "repair never changes stale doing status")

    print(f"PASS {checks} checks")


if __name__ == "__main__":
    main()
