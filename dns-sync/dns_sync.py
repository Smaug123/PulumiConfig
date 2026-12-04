#!/usr/bin/env python3
"""
Make a Cloudflare zone hold the DNS records which a NixOS configuration's public-dns module computes.

Usage:
    CLOUDFLARE_API_TOKEN=... ./dns_sync.py ~/Documents/GitHub/server-config            # dry run
    CLOUDFLARE_API_TOKEN=... ./dns_sync.py ~/Documents/GitHub/server-config --apply

The tool owns exactly the records whose Cloudflare comment is MARKER: it creates records with that
comment, and only ever updates or deletes records which carry it. If a record it wants would clash
with a record it doesn't own (the same name and type, or a CNAME sharing a name with anything), it
changes nothing and stops, unless --adopt is given, in which case it takes over a record of the same
name and type by updating it and adding the comment. Every other clash, including an NS record
delegating a name it wants or one of that name's ancestors, is left for a human.

Guarantees: a dry run makes no changes, to the zone or to the flake. With --apply, the changes are
made one at a time, so if one fails, the zone is left part-way through the plan; the plan is computed
afresh from the zone on every run, so running again continues from wherever it stopped. Just before
updating or deleting a record, dns-sync fetches it again and stops if it has changed since the plan
was made. Cloudflare's API has no conditional writes, though, so this narrows the window rather than
closing it: nobody else should edit the zone while dns-sync applies a plan.

The token needs the Zone:Read and DNS:Edit permissions for the zone.
"""

import argparse
import ipaddress
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Iterable, Sequence
from dataclasses import dataclass
from typing import Any

MARKER = "managed-by: dns-sync"
DESIRED_TYPES = ("A", "AAAA", "CNAME")
# A DNS name in ASCII, as Cloudflare returns names: labels of letters, digits, hyphens and
# underscores, which neither start nor end with a hyphen.
LABEL = re.compile(r"[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?")


@dataclass(frozen=True, order=True)
class Desired:
    name: str
    type: str
    content: str
    ttl: int
    proxied: bool


@dataclass(frozen=True)
class DesiredZone:
    """Records which parse_desired has checked: each name and type at most once, a CNAME alone at
    its name, every name inside the zone, no CNAME loop among these records (a chain through records
    dns-sync doesn't own, which can change at any time, isn't checked), and names and contents in
    Cloudflare's normal form."""

    zone: str
    records: frozenset[Desired]


@dataclass(frozen=True)
class Existing:
    """A record in Cloudflare, of any type, with its name and content in Cloudflare's normal form.
    `revision` holds Cloudflare's modified_on and tags_modified_on, which between them change
    whenever anything about the record does, including fields not modelled here."""

    id: str
    name: str
    type: str
    content: str
    ttl: int
    proxied: bool
    comment: str | None
    revision: tuple[str, str | None]

    @property
    def managed(self) -> bool:
        return self.comment == MARKER


@dataclass(frozen=True)
class Create:
    record: Desired


@dataclass(frozen=True)
class Update:
    """Overwrite `before` with `after`, marking it as managed. If `before` wasn't managed already,
    this adopts it."""

    before: Existing
    after: Desired


@dataclass(frozen=True)
class Delete:
    record: Existing


Change = Create | Update | Delete


@dataclass(frozen=True)
class Collision:
    wanted: Desired
    existing: Existing


@dataclass(frozen=True)
class Planned:
    """Changes to make, in order: all deletions, then updates, then creations."""

    changes: tuple[Change, ...]


@dataclass(frozen=True)
class Refused:
    collisions: tuple[Collision, ...]


def normalise_name(name: str) -> str:
    return name.lower().removesuffix(".")


def is_dns_name(name: str, wildcard: bool = False) -> bool:
    """Whether a normalised name is a DNS name dns-sync will write; with `wildcard`, its leftmost
    label may be `*`. Internationalised names must be given in their ASCII (Punycode) form, which is
    the form Cloudflare returns."""
    labels = name.split(".")
    if wildcard and labels[0] == "*":
        labels = labels[1:]
    return len(name) <= 253 and all(LABEL.fullmatch(label) for label in labels)


def is_ip_address(name: str) -> bool:
    try:
        ipaddress.ip_address(name)
        return True
    except ValueError:
        return False


def cname_loops(records: Iterable[Desired]) -> list[str]:
    """The names whose CNAME chain, within `records`, comes back round to a name already on it."""
    targets = {d.name: d.content for d in records if d.type == "CNAME"}
    looping = []
    for start in sorted(targets):
        seen = []
        name = start
        while name in targets and name not in seen:
            seen.append(name)
            name = targets[name]
        if name in seen:
            looping.append(start)
    return looping


def normalise_content(type_: str, content: str) -> str:
    """Raises ValueError if an A or AAAA record's content isn't an address of the right version."""
    match type_:
        case "A":
            return str(ipaddress.IPv4Address(content))
        case "AAAA":
            address = ipaddress.IPv6Address(content)
            if address.scope_id is not None:
                raise ValueError(f"an AAAA record can't hold a scoped address: {content}")
            return str(address)
        case "CNAME":
            return normalise_name(content)
        case _:
            return content


def parse_desired(zone: str, records: Sequence[dict[str, Any]]) -> DesiredZone | list[str]:
    zone = normalise_name(zone)
    errors = []
    parsed = []
    for r in records:
        name = normalise_name(r["name"])
        type_ = r["type"]
        if not is_dns_name(name, wildcard=True):
            errors.append(f"{name!r} isn't a valid DNS name in ASCII")
            continue
        if type_ not in DESIRED_TYPES:
            errors.append(f"{name}: can't manage records of type {type_}, only {', '.join(DESIRED_TYPES)}")
            continue
        if name != zone and not name.endswith(f".{zone}"):
            errors.append(f"{name}: outside the zone {zone}")
            continue
        try:
            content = normalise_content(type_, r["content"])
        except ValueError:
            errors.append(f"{name}: {r['content']!r} isn't an address for a {type_} record")
            continue
        if type_ == "CNAME" and not is_dns_name(content):
            errors.append(f"{name}: the CNAME's target {content!r} isn't a valid DNS name in ASCII")
            continue
        if type_ == "CNAME" and is_ip_address(content):
            errors.append(f"{name}: the CNAME's target {content!r} is an IP address")
            continue
        parsed.append(Desired(name, type_, content, int(r["ttl"]), bool(r["proxied"])))

    names = [d.name for d in parsed]
    keys = [(d.name, d.type) for d in parsed]
    for name, type_ in sorted(set(keys)):
        if keys.count((name, type_)) > 1:
            errors.append(f"{name}: wants more than one {type_} record")
    for d in parsed:
        if d.type == "CNAME" and names.count(d.name) > 1:
            errors.append(f"{d.name}: a CNAME can't share its name with other records")
    for name in cname_loops(parsed):
        errors.append(f"{name}: its CNAME chain is a loop")

    if errors:
        return errors
    return DesiredZone(zone, frozenset(parsed))


def parse_existing(record: dict[str, Any]) -> Existing:
    return Existing(
        id=record["id"],
        name=normalise_name(record["name"]),
        type=record["type"],
        content=normalise_content(record["type"], record["content"]),
        ttl=int(record["ttl"]),
        proxied=bool(record.get("proxied", False)),
        comment=record.get("comment"),
        revision=(record["modified_on"], record.get("tags_modified_on")),
    )


def collides(zone: str, wanted: Desired, existing: Existing) -> bool:
    """Whether `existing` would answer queries for `wanted`'s name and type, or Cloudflare would
    refuse to hold both. An NS record below the apex delegates its name and everything under it
    elsewhere, so resolvers never see records there; at the apex, NS records describe the zone itself."""
    delegates = (
        existing.type == "NS"
        and existing.name != zone
        and (wanted.name == existing.name or wanted.name.endswith(f".{existing.name}"))
    )
    return delegates or (
        existing.name == wanted.name and (existing.type == wanted.type or "CNAME" in (existing.type, wanted.type))
    )


def as_desired(e: Existing) -> Desired:
    return Desired(e.name, e.type, e.content, e.ttl, e.proxied)


def plan(desired: DesiredZone, actual: Iterable[Existing], adopt: bool) -> Planned | Refused:
    actual = list(actual)
    managed = sorted((e for e in actual if e.managed), key=lambda e: e.id)
    unmanaged = [e for e in actual if not e.managed]
    managed_keys = {(e.name, e.type) for e in managed}

    collisions: list[Collision] = []
    adoptions: dict[Desired, Existing] = {}
    for d in sorted(desired.records):
        hits = [e for e in unmanaged if collides(desired.zone, d, e)]
        if adopt and len(hits) == 1 and hits[0].type == d.type and (d.name, d.type) not in managed_keys:
            adoptions[d] = hits[0]
        else:
            collisions.extend(Collision(d, e) for e in hits)
    if collisions:
        return Refused(tuple(collisions))

    # For each desired record, keep one managed record of its name and type, preferring one which
    # already matches; delete every other managed record.
    kept: dict[Desired, Existing] = {}
    for d in sorted(desired.records):
        same_key = [e for e in managed if (e.name, e.type) == (d.name, d.type)]
        if same_key:
            kept[d] = next((e for e in same_key if as_desired(e) == d), same_key[0])
    kept_ids = {e.id for e in kept.values()}
    deletions = [Delete(e) for e in managed if e.id not in kept_ids]

    updates = [Update(e, d) for d, e in kept.items() if as_desired(e) != d]
    updates += [Update(e, d) for d, e in adoptions.items()]
    creations = [Create(d) for d in sorted(desired.records) if d not in kept and d not in adoptions]

    changes: list[Change] = [*deletions, *updates, *creations]
    return Planned(tuple(changes))


def describe(change: Change) -> str:
    def show(r: Desired | Existing) -> str:
        return f"{r.type} {r.name} {r.content} (ttl {r.ttl}, {'proxied' if r.proxied else 'not proxied'})"

    match change:
        case Create(record=d):
            return f"create {show(d)}"
        case Update(before=e, after=d) if not e.managed:
            return f"adopt  {show(e)}, which becomes {show(d)}"
        case Update(before=e, after=d):
            return f"update {show(e)}, which becomes {show(d)}"
        case Delete(record=e):
            return f"delete {show(e)}"


# Everything below performs effects.


def eval_desired(flake: str, configuration: str) -> tuple[str, list[dict[str, Any]]]:
    # Quoted, so that a configuration named like a domain is one attribute rather than a path.
    attribute = f"{flake}#nixosConfigurations.{json.dumps(configuration)}.config.services.public-dns"
    result = subprocess.run(
        ["nix", "eval", "--json", "--no-update-lock-file", attribute, "--apply", "c: if c.enable then {inherit (c) zone records;} else null"],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise RuntimeError(f"nix eval failed:\n{result.stderr}")
    value = json.loads(result.stdout)
    if value is None:
        raise RuntimeError(f"services.public-dns isn't enabled in {attribute}")
    return value["zone"], value["records"]


class Cloudflare:
    def __init__(self, token: str) -> None:
        self._token = token

    def _request(self, method: str, path: str, body: dict[str, Any] | None = None) -> Any:
        request = urllib.request.Request(
            f"https://api.cloudflare.com/client/v4{path}",
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"Authorization": f"Bearer {self._token}", "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                payload = json.load(response)
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"{method} {path} failed: {e.code} {e.read().decode()}") from e
        if not payload.get("success"):
            raise RuntimeError(f"{method} {path} failed: {payload.get('errors')}")
        return payload

    def zone_id(self, zone: str) -> str:
        zones = self._request("GET", f"/zones?name={urllib.parse.quote(zone)}")["result"]
        if len(zones) != 1:
            raise RuntimeError(f"expected one Cloudflare zone named {zone}, found {len(zones)}")
        return str(zones[0]["id"])

    def records(self, zone_id: str) -> list[dict[str, Any]]:
        records = []
        page = 1
        while True:
            payload = self._request("GET", f"/zones/{zone_id}/dns_records?per_page=100&page={page}")
            records.extend(payload["result"])
            if page >= payload["result_info"]["total_pages"]:
                return records
            page += 1

    def _check_unchanged(self, zone_id: str, record: Existing) -> None:
        # Existing includes the revision, so this also catches changes to fields dns-sync doesn't model.
        current = parse_existing(self._request("GET", f"/zones/{zone_id}/dns_records/{record.id}")["result"])
        if current != record:
            raise RuntimeError(f"{record.type} {record.name} changed after the plan was made; stopping. Now: {current}")

    def make(self, zone_id: str, change: Change) -> None:
        # PATCH rather than PUT on updates: PUT replaces the whole record, losing any tags and
        # type-specific settings, which dns-sync doesn't manage.
        def body(d: Desired) -> dict[str, Any]:
            return {"name": d.name, "type": d.type, "content": d.content, "ttl": d.ttl, "proxied": d.proxied, "comment": MARKER}

        match change:
            case Create(record=d):
                self._request("POST", f"/zones/{zone_id}/dns_records", body(d))
            case Update(before=e, after=d):
                self._check_unchanged(zone_id, e)
                self._request("PATCH", f"/zones/{zone_id}/dns_records/{e.id}", body(d))
            case Delete(record=e):
                self._check_unchanged(zone_id, e)
                self._request("DELETE", f"/zones/{zone_id}/dns_records/{e.id}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("flake", help="the flake holding the server's NixOS configuration")
    parser.add_argument("--configuration", default="default", help="which of the flake's nixosConfigurations")
    parser.add_argument("--apply", action="store_true", help="make the changes, rather than only printing them")
    parser.add_argument("--adopt", action="store_true", help="take over existing records of a wanted name and type")
    args = parser.parse_args()

    token = os.environ.get("CLOUDFLARE_API_TOKEN")
    if not token:
        print("CLOUDFLARE_API_TOKEN isn't set", file=sys.stderr)
        return 2

    zone, records = eval_desired(args.flake, args.configuration)
    desired = parse_desired(zone, records)
    if isinstance(desired, list):
        print("The configuration's records are invalid:", *desired, sep="\n  ", file=sys.stderr)
        return 1

    cloudflare = Cloudflare(token)
    zone_id = cloudflare.zone_id(desired.zone)
    actual = [parse_existing(r) for r in cloudflare.records(zone_id)]

    unwanted = sorted(
        {(e.type, e.name) for e in actual if not e.managed and e.type in DESIRED_TYPES}
        - {(d.type, d.name) for d in desired.records}
    )
    if unwanted:
        print("Not owned by dns-sync, and not in the configuration, so left alone:")
        for type_, name in unwanted:
            print(f"  {type_} {name}")

    match plan(desired, actual, adopt=args.adopt):
        case Refused(collisions=collisions):
            print("Refusing, because records which dns-sync doesn't own are in the way:", file=sys.stderr)
            for c in collisions:
                print(f"  wanted {c.wanted.type} {c.wanted.name}, found {c.existing.type} {c.existing.content}", file=sys.stderr)
            if not args.adopt:
                print("Pass --adopt to take over existing records of the same name and type.", file=sys.stderr)
            return 1
        case Planned(changes=()):
            print(f"{desired.zone} already holds the configuration's records.")
            return 0
        case Planned(changes=changes):
            for change in changes:
                print(describe(change))
            if not args.apply:
                print("Dry run; pass --apply to make these changes.")
                return 0
            for change in changes:
                cloudflare.make(zone_id, change)
                print(f"done: {describe(change)}")
            return 0


if __name__ == "__main__":
    sys.exit(main())
