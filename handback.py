#!/usr/bin/env python3
"""Agent hand-back CLI for tern-ticket (tsk-style cooperative protocol).

The dispatched agent never edits tickets.jsonl by hand and never marks a
ticket done. When finished it runs:

    python3 handback.py --store <tickets.jsonl> status T-001 review \
        --done "<what you completed>" --check "<a check and result>"
    python3 handback.py --store <tickets.jsonl> status T-001 blocked \
        --why "<what blocks you, and what you need>"

Exit codes: 0 recorded (verified by re-read), 1 refused (no retry),
2 usage error (fix args, rerun once), 3 storage problem (run `show`
to read back, retry once). Human status remains the source of truth:
agents may only move doing -> review or -> blocked.
"""

import argparse
import fcntl
import hashlib
import json
import os
import sys
import tempfile
import time
from datetime import datetime, timezone

LOCK_TIMEOUT_S = 5.0


def err(msg):
    print(f"handback: {msg}", file=sys.stderr)


def actor():
    return os.environ.get("TERN_TICKET_AGENT") or "agent"


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def append_checkpoint(obj, kind, detail=None):
    """Append-only audit entry, written in the same atomic save."""
    cps = obj.get("checkpoints")
    if not isinstance(cps, list):
        cps = []
    entry = {"seq": len(cps) + 1, "kind": kind, "at": now_iso(), "by": actor()}
    if detail:
        entry["detail"] = detail
    cps.append(entry)
    obj["checkpoints"] = cps


def default_store():
    xdg = os.environ.get("XDG_STATE_HOME")
    base = xdg or os.path.join(os.path.expanduser("~"), ".local", "state")
    return os.path.join(base, "tern", "plugin-data", "ticket-board", "tickets.jsonl")


def acquire_lock(store):
    """Exclusive flock on <store>.lock with a deadline; None on timeout."""
    lock_path = store + ".lock"
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o644)
    deadline = time.monotonic() + LOCK_TIMEOUT_S
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except BlockingIOError:
            if time.monotonic() >= deadline:
                os.close(fd)
                return None
            time.sleep(0.05)


def read_lines(store):
    with open(store, "rb") as fh:
        raw = fh.read()
    text = raw.decode("utf-8")
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def find_target(lines, ticket_id):
    """Return (index, dict). Exit 3 shapes raise StoreError."""
    found = []
    for i, line in enumerate(lines):
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except Exception:
            if f'"{ticket_id}"' in line:
                raise StoreError(
                    f"target line for {ticket_id} is unparseable (line {i + 1}); "
                    "refusing to guess — fix the store by hand"
                )
            continue  # non-target noise is preserved, never parsed strictly
        if isinstance(obj, dict) and obj.get("id") == ticket_id:
            found.append((i, obj))
    if len(found) > 1:
        raise StoreError(f"duplicate id {ticket_id} in store")
    if not found:
        return None, None
    return found[0]


class StoreError(Exception):
    pass


def write_atomically(store, lines):
    data = ("\n".join(lines) + ("\n" if lines else "")).encode("utf-8")
    directory = os.path.dirname(os.path.abspath(store))
    fd, tmp = tempfile.mkstemp(prefix=".hb.tmp.", dir=directory)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, store)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def cmd_show(args):
    store = args.store
    if not os.path.exists(store):
        err(f"store not found: {store}")
        return 3
    try:
        lines = read_lines(store)
        index, obj = find_target(lines, args.ticket)
    except StoreError as exc:
        err(str(exc))
        return 3
    except Exception as exc:
        err(f"cannot read store: {exc}")
        return 3
    if obj is None:
        err(f"unknown ticket {args.ticket}")
        return 1
    print(json.dumps(obj, ensure_ascii=False))
    return 0


def cmd_status(args):
    target = args.status_to
    # Usage validation (exit 2) before touching the store.
    if target == "review":
        if not args.done or not args.done.strip():
            err("review requires --done")
            return 2
        if not args.check:
            err("review requires at least one --check")
            return 2
    if target == "blocked" and (not args.why or not args.why.strip()):
        err("blocked requires --why")
        return 2

    store = args.store
    if not os.path.exists(store):
        err(f"store not found: {store}")
        return 3
    lock_fd = acquire_lock(store)
    if lock_fd is None:
        err("store lock timeout (5s); another writer may be stuck")
        return 3
    try:
        try:
            lines = read_lines(store)
            index, obj = find_target(lines, args.ticket)
        except StoreError as exc:
            err(str(exc))
            return 3
        except Exception as exc:
            err(f"cannot read store: {exc}")
            return 3
        if obj is None:
            err(f"unknown ticket {args.ticket}")
            return 1

        current = obj.get("status") or "open"
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        if target == "review":
            if current == "doing":
                pass
            elif current == "review":
                if obj.get("hb_done") == args.done and obj.get("hb_checks") == args.check:
                    print(f"{args.ticket} already recorded as review")
                    return 0
            else:
                err(f"refused: agent cannot move {args.ticket} from {current} to review "
                    "(only doing -> review; a human unblocks or dispatches first)")
                return 1
            obj["status"] = "review"
            obj["hb_done"] = args.done
            obj["hb_checks"] = list(args.check)
            obj.pop("hb_why", None)
            obj["hb_at"] = now
            append_checkpoint(obj, "review_opened")
        else:  # blocked
            if current not in ("doing", "review", "blocked"):
                err(f"refused: agent cannot move {args.ticket} from {current} to blocked "
                    "(only doing/review -> blocked)")
                return 1
            obj["status"] = "blocked"
            obj.pop("hb_done", None)
            if args.check:
                obj["hb_checks"] = list(args.check)
            obj["hb_why"] = args.why
            obj["hb_at"] = now
            append_checkpoint(obj, "blocked_opened")

        lines[index] = json.dumps(obj, separators=(",", ":"), ensure_ascii=False)
        try:
            write_atomically(store, lines)
        except Exception as exc:
            err(f"cannot write store: {exc}")
            return 3

        # Verify by re-reading under the same lock.
        try:
            check_lines = read_lines(store)
            _, verify = find_target(check_lines, args.ticket)
        except Exception as exc:
            err(f"verify failed, read back before retrying: {exc}")
            return 3
        if verify is None or verify.get("status") != target:
            err("verify mismatch after write; read back before retrying")
            return 3
        print(f"{args.ticket} -> {target} (hand-back recorded)")
        return 0
    finally:
        os.close(lock_fd)


def _locked_update(store, ticket_id, mutate):
    """Lock, read, mutate (returns exit code), atomic write, verify by re-read.

    Returns (exit_code, obj_or_none). Mutate must set err() itself on refusal.
    """
    if not os.path.exists(store):
        err(f"store not found: {store}")
        return 3, None
    lock_fd = acquire_lock(store)
    if lock_fd is None:
        err("store lock timeout (5s); another writer may be stuck")
        return 3, None
    try:
        try:
            lines = read_lines(store)
            index, obj = find_target(lines, ticket_id)
        except StoreError as exc:
            err(str(exc))
            return 3, None
        except Exception as exc:
            err(f"cannot read store: {exc}")
            return 3, None
        if obj is None:
            err(f"unknown ticket {ticket_id}")
            return 1, None
        code = mutate(obj)
        if code != 0:
            return code, None
        lines[index] = json.dumps(obj, separators=(",", ":"), ensure_ascii=False)
        try:
            write_atomically(store, lines)
        except Exception as exc:
            err(f"cannot write store: {exc}")
            return 3, None
        try:
            _, verify = find_target(read_lines(store), ticket_id)
        except Exception as exc:
            err(f"verify failed, read back before retrying: {exc}")
            return 3, None
        if verify is None or verify.get("status") != obj.get("status"):
            err("verify mismatch after write; read back before retrying")
            return 3, None
        return 0, obj
    finally:
        os.close(lock_fd)


def cmd_draft(args):
    if not args.title or not args.title.strip():
        err("draft requires --title")
        return 2
    if not args.scope or not args.scope.strip():
        err("draft requires --scope")
        return 2
    if not args.acceptance:
        err("draft requires at least one --acceptance")
        return 2

    def mutate(obj):
        current = obj.get("status") or "open"
        if current not in ("inbox", "draft"):
            err(f"refused: agent can only draft inbox tickets (found {current}); "
                "a human approves or reopens first")
            return 1
        raw = obj.get("raw") or obj.get("title") or ""
        # A re-draft replaces the whole proposal: stale optionals and
        # confirmations must not survive it (a human edit of the old draft
        # is recoverable from the md diff, a silently confirmed guess is not).
        for key in [k for k in obj if k.startswith("draft_")]:
            del obj[key]
        obj["status"] = "draft"
        obj["draft_title"] = args.title
        obj["draft_scope"] = args.scope
        obj["draft_acceptance"] = list(args.acceptance)
        if args.project:
            obj["draft_project"] = args.project
        if args.priority:
            obj["draft_priority"] = args.priority
        if args.type:
            obj["draft_type"] = args.type
        if args.milestone:
            obj["draft_milestone"] = args.milestone
        if args.label:
            obj["draft_labels"] = list(args.label)
        if args.question:
            obj["draft_questions"] = list(args.question)
        obj["draft_base"] = hashlib.sha256(raw.encode("utf-8")).hexdigest()
        obj["draft_at"] = now_iso()
        append_checkpoint(obj, "drafted", {"fields": ["title", "scope", "acceptance"]})
        return 0

    code, _ = _locked_update(args.store, args.ticket, mutate)
    if code == 0:
        print(f"{args.ticket} -> draft (proposal recorded; human approves with a)")
    return code


def cmd_research(args):
    if not args.summary or not args.summary.strip():
        err("research requires --summary")
        return 2

    def mutate(obj):
        current = obj.get("status") or "open"
        if current != "open":
            err(f"refused: research runs on approved tickets only (found {current}); approve first")
            return 1
        obj["research"] = args.summary
        if args.source:
            obj["sources"] = list(args.source)
        obj["researched_at"] = now_iso()
        append_checkpoint(obj, "researched",
                          {"sources": len(obj.get("sources") or [])})
        return 0

    code, _ = _locked_update(args.store, args.ticket, mutate)
    if code == 0:
        print(f"{args.ticket} researched (findings recorded)")
    return code


def main(argv=None):
    parser = argparse.ArgumentParser(prog="handback", description="tern-ticket agent hand-back")
    parser.add_argument("--store", default=os.environ.get("TERN_TICKET_STORE") or default_store(),
                        help="path to tickets.jsonl")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_status = sub.add_parser("status", help="move a ticket to review or blocked")
    p_status.add_argument("ticket")
    p_status.add_argument("status_to", choices=["review", "blocked"])
    p_status.add_argument("--done", default="")
    p_status.add_argument("--check", action="append", default=[])
    p_status.add_argument("--why", default="")

    p_show = sub.add_parser("show", help="print one ticket as JSON")
    p_show.add_argument("ticket")

    p_draft = sub.add_parser("draft", help="agent proposal for an inbox ticket (never sets open)")
    p_draft.add_argument("ticket")
    p_draft.add_argument("--title", default="")
    p_draft.add_argument("--scope", default="")
    p_draft.add_argument("--acceptance", action="append", default=[])
    p_draft.add_argument("--project", default="")
    p_draft.add_argument("--priority", default="")
    p_draft.add_argument("--type", default="")
    p_draft.add_argument("--milestone", default="")
    p_draft.add_argument("--label", action="append", default=[])
    p_draft.add_argument("--question", action="append", default=[])

    p_research = sub.add_parser("research", help="record findings on an approved ticket")
    p_research.add_argument("ticket")
    p_research.add_argument("--summary", default="")
    p_research.add_argument("--source", action="append", default=[])

    args = parser.parse_args(argv)
    # argparse exits 2 on its own usage errors, matching the contract.
    if args.cmd == "show":
        return cmd_show(args)
    if args.cmd == "draft":
        return cmd_draft(args)
    if args.cmd == "research":
        return cmd_research(args)
    return cmd_status(args)


if __name__ == "__main__":
    sys.exit(main())
