"""Collect a dedicated Maildir for offline review. No message can attest to its own delivery."""

from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import sys
from typing import Iterator

SLOTS = (".dmarc-a", ".dmarc-b")


class CollectionError(ValueError):
    """Only fixed diagnostics safe to put in the journal."""


@contextmanager
def directory(path: Path) -> Iterator[int]:
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        yield fd
    finally:
        os.close(fd)


def copy_message(folder: int, name: str, messages: Path, expires: float, remaining: int) -> int:
    # A reader can rename new/key to cur/key:2,flags during a scan. Keep distinct
    # deliveries of identical bytes, but only one copy per Maildir unique name.
    key = hashlib.sha256(os.fsencode(name.partition(":")[0])).hexdigest()
    destination = messages / (key + ".eml")
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    with os.fdopen(fd, "rb") as source:
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode):
            raise CollectionError("Expected a regular message file.")
        if before.st_mtime <= expires:
            return 0

        existing = destination.exists()
        if not existing and before.st_size > remaining:
            raise CollectionError("Archive byte budget exceeded.")

        # Never hard-link the mailbox. A changed delivery under an existing key
        # would silently replace evidence, so compare it with the retained copy.
        with destination.open("rb" if existing else "xb") as target:
            if not existing:
                os.fchmod(target.fileno(), 0o600)
            left = before.st_size
            while left:
                chunk = source.read(min(left, 65536))
                if not chunk:
                    raise CollectionError("Message changed during collection.")
                if existing:
                    if target.read(len(chunk)) != chunk:
                        raise CollectionError("Maildir key reused for different bytes.")
                else:
                    target.write(chunk)
                left -= len(chunk)
            if existing and target.read(1):
                raise CollectionError("Maildir key reused for different bytes.")
            after = os.fstat(fd)
            if (after.st_size, after.st_mtime_ns) != (before.st_size, before.st_mtime_ns):
                raise CollectionError("Message changed during collection.")

    if existing:
        return 0
    # Maildir mtime is a retention hint only. It is never a trusted receipt.
    os.utime(destination, ns=(before.st_mtime_ns, before.st_mtime_ns))
    return before.st_size


def retain(previous: Path, messages: Path, expires: float) -> int:
    used = 0
    count = 0
    size = 0
    for path in (previous / "messages").iterdir():
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
            raise CollectionError("Expected private regular files in the archive.")
        count += 1
        size += info.st_size
        if info.st_mtime > expires:
            # Only the two private generations share inodes.
            os.link(path, messages / path.name)
            used += info.st_size

    record = json.loads((previous / "collection.json").read_bytes())
    if record["messages"] != count or record["bytes"] != size:
        raise CollectionError("Incomplete previous archive.")
    return used


def collect(maildir: Path, state: Path, days: int, budget: int, now: datetime | None = None) -> None:
    maildir = maildir.resolve(strict=True)
    state = state.resolve(strict=True)
    if state.is_relative_to(maildir) or maildir.is_relative_to(state):
        raise CollectionError("Use separate Maildir and state directories.")
    info = state.stat()
    if info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise CollectionError("Expected private collector-owned state.")
    if not 1 <= days <= 36500 or budget <= 0:
        raise CollectionError("Invalid retention or byte budget.")
    expires = ((now or datetime.now(timezone.utc)) - timedelta(days=days)).timestamp()

    with directory(state) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        current = state / "current"
        pending = state / ".dmarc-next"
        active = os.readlink(current) if current.is_symlink() else None
        if active is not None and active not in SLOTS:
            raise CollectionError("Invalid archive pointer.")
        previous = state / active if active else None
        stage = state / (SLOTS[1] if active == SLOTS[0] else SLOTS[0])

        # A killed writer may have left a partially populated inactive slot.
        if pending.is_symlink():
            pending.unlink()
        if stage.exists():
            shutil.rmtree(stage)
        stage.mkdir(mode=0o700)
        messages = stage / "messages"
        messages.mkdir(mode=0o700)
        try:
            used = retain(previous, messages, expires) if previous else 0
            if used > budget:
                raise CollectionError("Archive byte budget exceeded.")
            for subdir in ("new", "cur"):
                with directory(maildir / subdir) as folder:
                    for name in os.listdir(folder):
                        if not name.startswith("."):
                            used += copy_message(folder, name, messages, expires, budget - used)

            completed = now or datetime.now(timezone.utc)
            status = {
                "mode": "review",
                "lastSuccess": completed.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "messages": sum(1 for _ in messages.iterdir()),
                "bytes": used,
            }
            with (stage / "collection.json").open("x") as output:
                os.fchmod(output.fileno(), 0o600)
                json.dump(status, output)
            pending.symlink_to(stage.name)
            os.replace(pending, current)
        except Exception:
            if pending.is_symlink():
                pending.unlink()
            shutil.rmtree(stage)
            raise
        if previous:
            # The new success time is already visible. Cleanup is retried before
            # the next collection can reuse this slot.
            try:
                shutil.rmtree(previous)
            except OSError:
                print("DMARC archive published, cleanup failed. Retry collection.", file=sys.stderr)


def main() -> int:
    try:
        _, source, state, days, budget = sys.argv
        collect(Path(source), Path(state), int(days), int(budget))
    except CollectionError as error:
        print(f"DMARC collection failed. {error}", file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"DMARC collection failed ({type(error).__name__}). Check the Maildir and archive.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
