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
import re
import shutil
import stat
import struct
import sys
import tempfile
import time
import zlib
from datetime import datetime, timezone

LOCK_TIMEOUT_S = 5.0
MAX_PNG_BYTES = 4 * 1024 * 1024
MAX_PNG_DIM = 8192
MAX_PNG_PIXELS = 50_000_000
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


class VisualError(Exception):
    pass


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


def visuals_dir(store):
    return os.path.join(os.path.dirname(os.path.abspath(store)), "visuals")


def inspect_png(path):
    """Validate a complete local PNG and return its lowercase sha256 digest.

    Bounded to MAX_PNG_BYTES, must be a regular file whose chunk stream is
    well formed: signature, leading IHDR with sane dimensions, valid chunk
    CRCs, at least one IDAT, and a final IEND. A header-only or truncated
    file is not an image, so it can never be stored as evidence.
    """
    if not path:
        raise VisualError("image path is empty")
    try:
        info = os.stat(path)
    except OSError as exc:
        raise VisualError(f"cannot read image {path}: {exc.strerror or exc}")
    if not stat.S_ISREG(info.st_mode):
        raise VisualError(f"not a regular file: {path}")
    if info.st_size > MAX_PNG_BYTES:
        raise VisualError(f"image larger than {MAX_PNG_BYTES} bytes: {path}")
    if info.st_size < 33:
        raise VisualError(f"not a PNG: {path}")
    try:
        with open(path, "rb") as fh:
            data = fh.read(MAX_PNG_BYTES + 1)
    except OSError as exc:
        raise VisualError(f"cannot read image {path}: {exc.strerror or exc}")
    if len(data) > MAX_PNG_BYTES:
        raise VisualError(f"image larger than {MAX_PNG_BYTES} bytes: {path}")
    if not data.startswith(PNG_SIGNATURE) or len(data) < 33:
        raise VisualError(f"not a PNG: {path}")
    if data[8:12] != b"\x00\x00\x00\r" or data[12:16] != b"IHDR":
        raise VisualError(f"PNG has no leading IHDR chunk: {path}")
    width, height = struct.unpack(">II", data[16:24])
    if width == 0 or height == 0:
        raise VisualError(f"PNG has zero dimensions: {path}")
    if (width > MAX_PNG_DIM or height > MAX_PNG_DIM
            or width * height > MAX_PNG_PIXELS):
        raise VisualError(
            f"PNG dimensions {width}x{height} exceed "
            f"{MAX_PNG_DIM}x{MAX_PNG_DIM}/{MAX_PNG_PIXELS}px: {path}"
        )
    offset = 8
    saw_idat = False
    last = None
    while offset < len(data):
        if offset + 12 > len(data):
            raise VisualError(f"truncated PNG chunk: {path}")
        length = struct.unpack(">I", data[offset:offset + 4])[0]
        kind = data[offset + 4:offset + 8]
        end = offset + 12 + length
        if end > len(data):
            raise VisualError(f"truncated PNG chunk: {path}")
        body = data[offset + 8:offset + 8 + length]
        crc = struct.unpack(">I", data[end - 4:end])[0]
        if crc != (zlib.crc32(kind + body) & 0xFFFFFFFF):
            raise VisualError(f"PNG chunk CRC mismatch: {path}")
        if kind == b"IDAT":
            saw_idat = True
        if kind == b"IEND" and length != 0:
            raise VisualError(f"PNG has a malformed IEND chunk: {path}")
        last = kind
        offset = end
    if last != b"IEND" or offset != len(data):
        raise VisualError(f"incomplete PNG (no final IEND chunk): {path}")
    if not saw_idat:
        raise VisualError(f"incomplete PNG (no IDAT data): {path}")
    return hashlib.sha256(data).hexdigest()


def _copy_png(store, path, digest):
    """Atomically put validated bytes at <store-dir>/visuals/<digest>.png."""
    target_dir = visuals_dir(store)
    try:
        os.makedirs(target_dir, exist_ok=True)
    except OSError as exc:
        raise VisualError(f"cannot create visuals directory: {exc.strerror or exc}")
    dest = os.path.join(target_dir, digest + ".png")
    if os.path.exists(dest):
        return digest
    try:
        with open(path, "rb") as fh:
            data = fh.read(MAX_PNG_BYTES + 1)
    except OSError as exc:
        raise VisualError(f"cannot read image {path}: {exc.strerror or exc}")
    if hashlib.sha256(data).hexdigest() != digest:
        raise VisualError(f"image changed while copying: {path}")
    fd, tmp = tempfile.mkstemp(prefix=".vis.tmp.", dir=target_dir)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, dest)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return digest


def store_visuals(store, paths):
    """Validate every PNG before copying any, so a bad input leaves no clutter."""
    digests = [inspect_png(path) for path in paths]
    return [_copy_png(store, path, digest) for path, digest in zip(paths, digests)]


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


def cmd_board_save(args):
    """Compare and replace one board row, never a stale whole-file snapshot."""
    line = sys.stdin.read().rstrip("\n")
    try:
        row = json.loads(line)
        ticket_id = row.get("id") if isinstance(row, dict) else None
        if not isinstance(ticket_id, str) or not ticket_id or "\n" in line:
            raise ValueError("expected one ticket with an id")
        fd = acquire_lock(args.store)
        if fd is None:
            raise StoreError("store lock timeout")
        try:
            lines = [] if args.revision == "new" and not os.path.exists(args.store) else read_lines(args.store)
            index, _ = find_target(lines, ticket_id)
            revision = "new" if index is None else hashlib.sha256(
                lines[index].strip().encode("utf-8")
            ).hexdigest()
            if revision != args.revision:
                if index is not None and lines[index] == line:
                    return 0
                with tempfile.NamedTemporaryFile(
                    mode="w", encoding="utf-8", dir=os.path.dirname(os.path.abspath(args.store)),
                    prefix="conflict-", suffix=".jsonl", delete=False,
                ) as recovery:
                    recovery.write(line + "\n")
                err(f"{ticket_id} changed elsewhere; local edit saved to {recovery.name}")
                return 1
            if index is None:
                lines.append(line)
            else:
                lines[index] = line
            write_atomically(args.store, lines)
            return 0
        finally:
            os.close(fd)
    except (ValueError, OSError, StoreError) as exc:
        err(str(exc))
        return 3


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
        if any(not c or not c.strip() for c in args.check):
            err("review --check values must not be blank")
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
            visual = bool(obj.get("visual"))
            if visual and not args.after:
                err(f"visual review requires --after (an implementation screenshot)")
                return 2
            if args.after and not visual:
                err("--after only applies to visual tickets")
                return 2
            after_digest = None
            if args.after:
                try:
                    after_digest = inspect_png(args.after)
                except VisualError as exc:
                    err(str(exc))
                    return 2
                if after_digest in (obj.get("before_png"), obj.get("proposal_png")):
                    err("--after matches the before/proposal image; "
                        "hand back the implemented result instead")
                    return 2
            if current == "doing":
                pass
            elif current == "review":
                if (obj.get("hb_done") == args.done
                        and obj.get("hb_checks") == args.check
                        and (not visual or obj.get("after_png") == after_digest)):
                    print(f"{args.ticket} already recorded as review")
                    return 0
                err(f"refused: {args.ticket} is already in review with a different "
                    "hand-back; a human must reopen it before another review")
                return 1
            else:
                err(f"refused: agent cannot move {args.ticket} from {current} to review "
                    "(only doing -> review; a human unblocks or dispatches first)")
                return 1
            if after_digest:
                try:
                    _copy_png(store, args.after, after_digest)
                except VisualError as exc:
                    err(str(exc))
                    return 2
            obj["status"] = "review"
            obj["hb_done"] = args.done
            obj["hb_checks"] = list(args.check)
            if after_digest:
                obj["after_png"] = after_digest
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


def cmd_checkpoint(args):
    """Save a resumable handoff without approving or changing ticket status."""
    if not args.last.strip() or not args.next.strip():
        err("checkpoint needs both --last and --next")
        return 2

    def mutate(obj):
        note = {"last": args.last.strip(), "next": args.next.strip()}
        if args.session:
            note["session"] = args.session
            note["cwd"] = os.path.abspath(args.cwd)
            if args.pane:
                note["pane"] = args.pane
        elif obj.get("resume"):
            note = {**obj["resume"], **note}
        if obj.get("resume") != note:
            obj["resume"] = note
            append_checkpoint(obj, "handoff", note)
        return 0

    code, _ = _locked_update(args.store, args.ticket, mutate)
    if code == 0:
        print(f"{args.ticket} checkpoint saved")
    return code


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
    if any(not a or not a.strip() for a in args.acceptance):
        err("draft --acceptance values must not be blank")
        return 2
    if any(not v or not v.strip() for v in args.label):
        err("draft --label values must not be blank")
        return 2
    if any(not v or not v.strip() for v in args.question):
        err("draft --question values must not be blank")
        return 2
    visual_args = bool(args.before or args.proposal or args.preserve)
    if visual_args and not (args.before and args.proposal
                            and args.preserve and args.preserve.strip()):
        err("visual draft requires --before, --proposal and --preserve together")
        return 2

    def mutate(obj):
        current = obj.get("status") or "open"
        if current not in ("inbox", "draft"):
            err(f"refused: agent can only draft inbox tickets (found {current}); "
                "a human approves or reopens first")
            return 1
        wants_visual = bool(obj.get("visual")) or visual_args
        if wants_visual and not visual_args:
            err("visual ticket requires --before, --proposal and --preserve")
            return 2
        digests = None
        if visual_args:
            try:
                digests = store_visuals(args.store, (args.before, args.proposal))
            except VisualError as exc:
                err(str(exc))
                return 2
        raw = obj.get("raw") or obj.get("title") or ""
        # A re-draft replaces the whole proposal: stale optionals and
        # confirmations must not survive it (a human edit of the old draft
        # is recoverable from the md diff, a silently confirmed guess is not).
        for key in [k for k in obj if k.startswith("draft_")]:
            del obj[key]
        # A fresh proposal has no verified implementation yet; the previous
        # cycle's after image must not linger as evidence for it.
        obj.pop("after_png", None)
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
        if digests is not None:
            obj["visual"] = True
            obj["before_png"], obj["proposal_png"] = digests
            obj["preserve"] = args.preserve.strip()
        obj["draft_base"] = hashlib.sha256(raw.encode("utf-8")).hexdigest()
        obj["draft_at"] = now_iso()
        # A fresh visual draft answers the human's revision note; a partial,
        # invalid or failed draft must leave the note and old images in place.
        obj.pop("revision_note", None)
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
    if any(not s or not s.strip() for s in args.source):
        err("research --source values must not be blank")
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


KNOWN_STATUSES = {"inbox", "draft", "open", "doing", "blocked", "review", "done"}
_OPENCODE_RE = re.compile(r"^ses_[A-Za-z0-9_-]+$")
_OMP_UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")


def _valid_session_id(val):
    return isinstance(val, str) and bool(_OPENCODE_RE.match(val) or _OMP_UUID_RE.match(val))


def _load_projects_map(store):
    proj_path = os.path.join(os.path.dirname(os.path.abspath(store)), "projects.jsonl")
    projects = {}
    if not os.path.exists(proj_path):
        return projects
    try:
        with open(proj_path, "r", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                obj = json.loads(line)
                if isinstance(obj, dict) and isinstance(obj.get("slug"), str):
                    projects[obj["slug"]] = obj
    except (OSError, ValueError):
        pass
    return projects


def diagnose_store(store):
    """Fail-closed store inspection (T-015). Pure read-only; returns (diagnostics, safe_repairs)."""
    diagnostics = []
    repairs = []

    def add(severity, code, ticket_id, message):
        diagnostics.append({
            "severity": severity,
            "code": code,
            "ticket": ticket_id,
            "message": message,
        })

    if not os.path.exists(store):
        add("error", "missing-store", None, f"Store file does not exist: {store}")
        return diagnostics, repairs

    store_dir = os.path.dirname(os.path.abspath(store))
    projects = _load_projects_map(store)

    # Check unresolved conflict-*.jsonl files beside store
    try:
        for name in sorted(os.listdir(store_dir)):
            if name.startswith("conflict-") and name.endswith(".jsonl"):
                add("warning", "conflict-file", None, f"Unresolved conflict file beside store: {name}")
    except OSError:
        pass

    try:
        raw_lines = read_lines(store)
    except OSError as exc:
        add("error", "unreadable-store", None, f"Cannot read store: {exc}")
        return diagnostics, repairs

    seen_ids = set()
    for lineno, raw in enumerate(raw_lines, start=1):
        if not raw.strip():
            continue
        try:
            obj = json.loads(raw)
        except ValueError as exc:
            add("error", "invalid-json", None, f"Line {lineno} is not valid JSON: {exc}")
            continue
        if not isinstance(obj, dict):
            add("error", "invalid-row", None, f"Line {lineno} is not a JSON object")
            continue

        tid = obj.get("id")
        if not isinstance(tid, str) or not tid.strip():
            add("error", "missing-id", None, f"Line {lineno} is missing a ticket id")
            tid = None
        else:
            if tid in seen_ids:
                add("error", "duplicate-id", tid, f"{tid} appears more than once in tickets.jsonl")
            seen_ids.add(tid)

        status = obj.get("status")
        if status not in KNOWN_STATUSES:
            add("error", "invalid-status", tid, f"Unknown status: {status!r}")

        # JSONL vs sibling <id>.md drift
        if tid:
            md_path = os.path.join(store_dir, f"{tid}.md")
            if os.path.exists(md_path):
                try:
                    md_text = open(md_path, "r", encoding="utf-8").read()
                except OSError:
                    md_text = ""
                m_status = re.search(r"^- Status:\s*(\S+)", md_text, re.MULTILINE)
                if m_status and m_status.group(1) != status:
                    add(
                        "warning",
                        "md-status-drift",
                        tid,
                        f"{tid}.md says status {m_status.group(1)!r} while tickets.jsonl says {status!r}",
                    )
                m_title = re.search(r"^#\s+" + re.escape(tid) + r":\s*(.+)$", md_text, re.MULTILINE)
                if m_title and obj.get("title") and m_title.group(1).strip() != str(obj.get("title")).strip():
                    add("info", "md-title-drift", tid, f"{tid}.md heading differs from tickets.jsonl title")

        # Duplicate checkpoints and invalid transitions
        cps = obj.get("checkpoints")
        if isinstance(cps, list) and cps:
            dupes = 0
            has_completed = False
            prev_sig = None
            for cp in cps:
                if not isinstance(cp, dict):
                    continue
                if cp.get("kind") == "completed":
                    has_completed = True
                detail = cp.get("detail") if isinstance(cp.get("detail"), dict) else {}
                has_detail = bool(detail)
                sig = None if has_detail else (cp.get("kind"), cp.get("by"))
                if prev_sig is not None and sig is not None and sig == prev_sig:
                    dupes += 1
                prev_sig = sig
            if dupes > 0:
                add("warning", "duplicate-checkpoints", tid, f"{dupes} duplicate detail-less checkpoint(s)")
                if tid:
                    repairs.append({
                        "ticket": tid,
                        "action": "dedupe-checkpoints",
                        "description": f"Remove {dupes} consecutive detail-less duplicate checkpoint(s) on {tid}",
                    })
            if has_completed and status in ("inbox", "draft"):
                add("error", "invalid-transition", tid, f"Status is {status!r} but history contains a completed checkpoint")

        if status == "inbox" and isinstance(obj.get("draft_confirmed"), list) and obj.get("draft_confirmed"):
            add("warning", "orphan-draft-confirmed", tid, "Inbox ticket carries stale draft_confirmed metadata")
            if tid:
                repairs.append({
                    "ticket": tid,
                    "action": "clear-orphan-draft-confirmed",
                    "description": f"Remove stale draft_confirmed from inbox ticket {tid}",
                })

        if not obj.get("created_at"):
            add("info", "missing-created-at", tid, "Missing created_at timestamp")
            earliest = None
            if isinstance(cps, list):
                for cp in cps:
                    if isinstance(cp, dict) and isinstance(cp.get("at"), str) and cp["at"]:
                        earliest = cp["at"]
                        break
            if tid and earliest:
                repairs.append({
                    "ticket": tid,
                    "action": "backfill-created-at",
                    "value": earliest,
                    "description": f"Backfill created_at={earliest} from earliest checkpoint on {tid}",
                })

        if status == "doing":
            pane = obj.get("pane") or ((obj.get("resume") or {}).get("pane") if isinstance(obj.get("resume"), dict) else None)
            if pane is None:
                add("warning", "stale-doing", tid, "In doing with no linked agent pane")

        if status in ("open", "doing"):
            if not (isinstance(obj.get("scope"), str) and obj.get("scope").strip()):
                add("info", "empty-scope", tid, "Active ticket has empty scope")
            if not (isinstance(obj.get("acceptance"), list) and len(obj.get("acceptance")) > 0):
                add("info", "empty-acceptance", tid, "Active ticket has empty acceptance criteria")

        proj = obj.get("project")
        if proj and projects and proj not in projects:
            add("warning", "unknown-project", tid, f"Project {proj!r} is not registered in projects.jsonl")

        # Dead cwd / malformed session link checks
        cwd = obj.get("cwd")
        if isinstance(cwd, str) and cwd.strip() and not os.path.isdir(os.path.expanduser(cwd)):
            add("warning", "dead-cwd", tid, f"Ticket cwd does not exist: {cwd}")

        resume = obj.get("resume")
        if isinstance(resume, dict):
            sid = resume.get("session")
            if sid is not None and not _valid_session_id(sid):
                add("warning", "invalid-session", tid, f"Malformed saved session id: {sid!r}")
            rcwd = resume.get("cwd")
            if isinstance(rcwd, str) and rcwd.strip() and not os.path.isdir(os.path.expanduser(rcwd)):
                add("warning", "dead-session-cwd", tid, f"Saved session cwd does not exist: {rcwd}")

        if status == "done":
            has_evidence = bool(obj.get("hb_done")) or bool(obj.get("hb_checks")) or bool(obj.get("resolution"))
            if not has_evidence:
                add("info", "done-without-evidence", tid, "Done ticket has no recorded evidence or resolution")

    sev_rank = {"error": 0, "warning": 1, "info": 2}
    diagnostics.sort(key=lambda d: (sev_rank.get(d["severity"], 9), d["ticket"] or "", d["code"]))
    return diagnostics, repairs


def _apply_safe_repairs(store, repairs):
    """Apply only deterministic metadata repairs under flock with a backup first.
    NEVER mutates human `status`."""
    if not repairs:
        return None, 0
    by_ticket = {}
    for rep in repairs:
        by_ticket.setdefault(rep["ticket"], []).append(rep)

    lock = acquire_lock(store)
    if lock is None:
        raise OSError("could not acquire store lock")
    try:
        ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        backup_path = os.path.join(
            os.path.dirname(os.path.abspath(store)),
            f"tickets.backup-{ts}.jsonl",
        )
        shutil.copy2(store, backup_path)
        lines = read_lines(store)
        out_lines = []
        changed = 0
        for raw in lines:
            if not raw.strip():
                continue
            try:
                obj = json.loads(raw)
            except ValueError:
                out_lines.append(raw)
                continue
            tid = obj.get("id") if isinstance(obj, dict) else None
            actions = by_ticket.get(tid)
            if not actions:
                out_lines.append(raw)
                continue
            orig_status = obj.get("status")
            row_changed = False
            for act in actions:
                kind = act["action"]
                if kind == "dedupe-checkpoints" and isinstance(obj.get("checkpoints"), list):
                    deduped = []
                    prev_sig = None
                    for cp in obj["checkpoints"]:
                        if not isinstance(cp, dict):
                            deduped.append(cp)
                            continue
                        detail = cp.get("detail") if isinstance(cp.get("detail"), dict) else {}
                        has_detail = bool(detail)
                        sig = None if has_detail else (cp.get("kind"), cp.get("by"))
                        if prev_sig is not None and sig is not None and sig == prev_sig:
                            row_changed = True
                            continue
                        prev_sig = sig
                        deduped.append(cp)
                    for idx, cp in enumerate(deduped, start=1):
                        if isinstance(cp, dict):
                            cp["seq"] = idx
                    obj["checkpoints"] = deduped
                elif kind == "clear-orphan-draft-confirmed" and obj.get("status") == "inbox":
                    if "draft_confirmed" in obj:
                        obj.pop("draft_confirmed", None)
                        row_changed = True
                elif kind == "backfill-created-at" and not obj.get("created_at"):
                    obj["created_at"] = act["value"]
                    row_changed = True
            # Fail-closed invariant: repair NEVER rewrites human status.
            assert obj.get("status") == orig_status, "doctor repair must never change human status"
            if row_changed:
                changed += 1
                out_lines.append(json.dumps(obj, ensure_ascii=False, separators=(",", ":")))
            else:
                out_lines.append(raw)
        write_atomically(store, out_lines)
        return backup_path, changed
    finally:
        fcntl.flock(lock, fcntl.LOCK_UN)
        os.close(lock)


def cmd_doctor(args):
    diagnostics, repairs = diagnose_store(args.store)
    if args.confirm and not args.repair:
        err("--confirm requires --repair")
        return 2

    if args.repair:
        if args.dry_run or not args.confirm:
            if args.json:
                print(json.dumps({"dry_run": True, "diagnostics": diagnostics, "repairs": repairs}, indent=2))
            else:
                if not repairs:
                    print("doctor: no safe automated repairs needed.")
                else:
                    print(f"doctor: {len(repairs)} safe repair(s) previewed (human status untouched):")
                    for rep in repairs:
                        print(f"  - [{rep['ticket']}] {rep['description']}")
                    print("Re-run with --repair --confirm to create a backup and apply.")
            return 1 if (diagnostics or repairs) else 0
        try:
            backup_path, changed = _apply_safe_repairs(args.store, repairs)
        except OSError as exc:
            err(f"repair failed: {exc}")
            return 3
        after_diags, _ = diagnose_store(args.store)
        if args.json:
            print(json.dumps({
                "repaired_rows": changed,
                "backup": backup_path,
                "remaining_diagnostics": after_diags,
            }, indent=2))
        else:
            if backup_path:
                print(f"doctor: backup saved to {backup_path}")
            print(f"doctor: repaired {changed} row(s); {len(after_diags)} diagnostic(s) remain.")
        return 0 if not after_diags else 1

    if args.json:
        print(json.dumps({"diagnostics": diagnostics, "repairs": repairs}, indent=2))
    else:
        if not diagnostics:
            print("doctor: OK (0 diagnostics)")
        else:
            for d in diagnostics:
                tid = d["ticket"] or "store"
                print(f"[{d['severity'].upper()}] {tid} ({d['code']}): {d['message']}")
    return 0 if not diagnostics else 1


def main(argv=None):
    parser = argparse.ArgumentParser(prog="handback", description="tern-ticket agent hand-back")
    parser.add_argument("--store", default=os.environ.get("TERN_TICKET_STORE") or default_store(),
                        help="path to tickets.jsonl")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_save = sub.add_parser("board-save", help="save one JSON ticket from the panel on stdin")
    p_save.add_argument("revision", help="SHA-256 of the original row, or new")

    p_note = sub.add_parser("checkpoint", help="record where to resume, without changing status")
    p_note.add_argument("ticket")
    p_note.add_argument("--last", required=True)
    p_note.add_argument("--next", required=True)
    p_note.add_argument("--session", help="OpenCode ses_ id or OMP UUID")
    p_note.add_argument("--cwd", default=".")
    p_note.add_argument("--pane", type=int)

    p_status = sub.add_parser("status", help="move a ticket to review or blocked")
    p_status.add_argument("ticket")
    p_status.add_argument("status_to", choices=["review", "blocked"])
    p_status.add_argument("--done", default="")
    p_status.add_argument("--check", action="append", default=[])
    p_status.add_argument("--why", default="")
    p_status.add_argument("--after", default="", help="implementation screenshot (visual tickets)")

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
    p_draft.add_argument("--before", default="", help="current-state PNG (visual draft)")
    p_draft.add_argument("--proposal", default="", help="proposal PNG (visual draft)")
    p_draft.add_argument("--preserve", default="", help="what stays unchanged (visual draft)")

    p_research = sub.add_parser("research", help="record findings on an approved ticket")
    p_research.add_argument("ticket")
    p_research.add_argument("--summary", default="")
    p_research.add_argument("--source", action="append", default=[])

    p_doctor = sub.add_parser("doctor", help="fail-closed integrity check (read-only unless --repair --confirm)")
    p_doctor.add_argument("--json", action="store_true", help="emit JSON diagnostics")
    p_doctor.add_argument("--repair", action="store_true", help="preview or apply safe metadata repairs (never rewrites status)")
    p_doctor.add_argument("--dry-run", action="store_true", help="preview repairs without modifying the store")
    p_doctor.add_argument("--confirm", action="store_true", help="apply safe repairs after writing a timestamped backup")

    args = parser.parse_args(argv)
    # argparse exits 2 on its own usage errors, matching the contract.
    if args.cmd == "board-save":
        return cmd_board_save(args)
    if args.cmd == "checkpoint":
        return cmd_checkpoint(args)
    if args.cmd == "show":
        return cmd_show(args)
    if args.cmd == "draft":
        return cmd_draft(args)
    if args.cmd == "research":
        return cmd_research(args)
    if args.cmd == "doctor":
        return cmd_doctor(args)
    return cmd_status(args)


if __name__ == "__main__":
    sys.exit(main())
