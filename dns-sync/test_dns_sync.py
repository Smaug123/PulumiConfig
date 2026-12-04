"""
Property tests for dns_sync's planning, against a model of a Cloudflare zone.

The model enforces the rules Cloudflare enforces that a plan could break: a CNAME can't share its
name with any other record, an A, AAAA or CNAME record can't share its name with an NS record (except
at the zone's apex, where the NS records describe the zone itself), and no two records can be
identical. Cloudflare does accept a record below a delegating NS record, but resolvers never see it,
so the properties about what answers for a name count the delegation instead.
"""

import dataclasses
import ipaddress
from collections.abc import Iterable

import pytest
from hypothesis import assume, given, settings, strategies as st

from dns_sync import (
    MARKER,
    Create,
    Delete,
    Desired,
    DesiredZone,
    Existing,
    Planned,
    Refused,
    Update,
    parse_desired,
    parse_existing,
    plan,
)

ZONE = "z.test"
NAMES = [ZONE, f"a.{ZONE}", f"b.{ZONE}", f"c.a.{ZONE}"]
CONTENTS = ["192.0.2.1", "192.0.2.2", "2001:db8::1", f"a.{ZONE}", "v=spf1 -all", "ns1.example.net"]
COMMENTS = [MARKER, None, "someone else's"]


# A model of a zone: records by id.
Zone = dict[str, Existing]


def zone_errors(zone: Iterable[Existing]) -> list[str]:
    records = list(zone)
    errors = []
    for r in records:
        others = [o for o in records if o.id != r.id and o.name == r.name]
        if r.type == "CNAME" and others:
            errors.append(f"CNAME {r.name} shares its name with {len(others)} other record(s)")
        if r.type == "NS" and r.name != ZONE and any(o.type in ("A", "AAAA", "CNAME") for o in others):
            errors.append(f"NS {r.name} shares its name with an address or CNAME")
        if any(o.type == r.type and o.content == r.content for o in others):
            errors.append(f"{r.type} {r.name} {r.content} is duplicated")
    return errors


def apply_change(zone: Zone, change: Create | Update | Delete, new_id: str) -> Zone:
    zone = dict(zone)
    match change:
        case Create(record=d):
            zone[new_id] = Existing(new_id, d.name, d.type, d.content, d.ttl, d.proxied, MARKER, (f"modified-{new_id}", None))
        case Update(before=e, after=d):
            assert e.id in zone, "updated a record which doesn't exist"
            zone[e.id] = Existing(e.id, d.name, d.type, d.content, d.ttl, d.proxied, MARKER, (f"modified-{new_id}", None))
        case Delete(record=e):
            assert e.id in zone, "deleted a record which doesn't exist"
            del zone[e.id]
    errors = zone_errors(zone.values())
    assert not errors, f"Cloudflare would reject {change}: {errors}"
    return zone


def apply_plan(zone: Zone, changes: Iterable[Create | Update | Delete]) -> Zone:
    for i, change in enumerate(changes):
        zone = apply_change(zone, change, f"new-{i}")
    return zone


def as_desired(e: Existing) -> Desired:
    return Desired(e.name, e.type, e.content, e.ttl, e.proxied)


def managed(zone: Zone) -> set[Desired]:
    return {as_desired(e) for e in zone.values() if e.comment == MARKER}


def unmanaged(zone: Zone) -> dict[str, Existing]:
    return {i: e for i, e in zone.items() if e.comment != MARKER}


def delegates(e: Existing, name: str) -> bool:
    return e.type == "NS" and e.name != ZONE and (name == e.name or name.endswith(f".{e.name}"))


def collides(d: Desired, e: Existing) -> bool:
    return delegates(e, d.name) or (e.name == d.name and (e.type == d.type or "CNAME" in (e.type, d.type)))


def has_cname_loop(records: Iterable[Desired]) -> bool:
    targets = {d.name: d.content for d in records if d.type == "CNAME"}
    for name in targets:
        seen = set()
        while name in targets:
            if name in seen:
                return True
            seen.add(name)
            name = targets[name]
    return False


@st.composite
def desired_zones(draw: st.DrawFn) -> DesiredZone:
    records = []
    for name in NAMES:
        match draw(st.sampled_from(["none", "cname", "addresses"])):
            case "none":
                pass
            case "cname":
                target = draw(st.sampled_from(NAMES + ["elsewhere.example.net"]))
                records.append(Desired(name, "CNAME", target, 60, False))
            case "addresses":
                if draw(st.booleans()):
                    records.append(Desired(name, "A", draw(st.sampled_from(CONTENTS[:2])), 60, False))
                if draw(st.booleans()):
                    records.append(Desired(name, "AAAA", CONTENTS[2], draw(st.sampled_from([60, 300])), False))
    assume(not has_cname_loop(records))
    return DesiredZone(ZONE, frozenset(records))


@st.composite
def zones(draw: st.DrawFn) -> Zone:
    """Valid zones, with names and contents drawn from small sets so that records often clash."""
    records: list[Existing] = []
    for name in NAMES:
        def record(type_: str) -> Existing:
            return Existing(
                id=f"r{len(records)}",
                name=name,
                type=type_,
                content=draw(st.sampled_from(CONTENTS)),
                ttl=draw(st.sampled_from([1, 60])),
                proxied=draw(st.booleans()),
                comment=draw(st.sampled_from(COMMENTS)),
                revision=("original", None),
            )

        if draw(st.booleans()):
            if draw(st.booleans()):
                records.append(record("CNAME"))
        else:
            for _ in range(draw(st.integers(0, 4))):
                candidate = record(draw(st.sampled_from(["A", "AAAA", "TXT", "MX", "NS"])))
                if not zone_errors(records + [candidate]):
                    records.append(candidate)
    assert not zone_errors(records)
    return {r.id: r for r in records}


@settings(max_examples=1000)
@given(desired_zones(), zones(), st.booleans())
def test_a_plan_converges_and_every_step_is_accepted(desired: DesiredZone, zone: Zone, adopt: bool) -> None:
    result = plan(desired, list(zone.values()), adopt=adopt)
    if isinstance(result, Planned):
        after = apply_plan(zone, result.changes)
        assert managed(after) == set(desired.records)
        assert plan(desired, list(after.values()), adopt=adopt) == Planned(())


@settings(max_examples=1000)
@given(desired_zones(), zones(), st.booleans())
def test_after_a_plan_each_desired_name_resolves_only_to_its_record(
    desired: DesiredZone, zone: Zone, adopt: bool
) -> None:
    result = plan(desired, list(zone.values()), adopt=adopt)
    if isinstance(result, Planned):
        after = apply_plan(zone, result.changes)
        for d in desired.records:
            answering = {as_desired(e) for e in after.values() if collides(d, e)}
            assert answering == {d}


@settings(max_examples=1000)
@given(desired_zones(), zones())
def test_without_adopt_unmanaged_records_are_untouched(desired: DesiredZone, zone: Zone) -> None:
    result = plan(desired, list(zone.values()), adopt=False)
    if isinstance(result, Planned):
        assert unmanaged(apply_plan(zone, result.changes)) == unmanaged(zone)


@settings(max_examples=1000)
@given(desired_zones(), zones())
def test_adopt_only_takes_over_records_of_a_desired_name_and_type(desired: DesiredZone, zone: Zone) -> None:
    result = plan(desired, list(zone.values()), adopt=True)
    if isinstance(result, Planned):
        after = apply_plan(zone, result.changes)
        desired_keys = {(d.name, d.type) for d in desired.records}
        for i, e in unmanaged(zone).items():
            assert i in after, "an unmanaged record was deleted"
            if after[i] != e:
                assert after[i].comment == MARKER and (e.name, e.type) in desired_keys


@settings(max_examples=1000)
@given(desired_zones(), zones())
def test_without_adopt_refuses_exactly_when_an_unmanaged_record_collides(desired: DesiredZone, zone: Zone) -> None:
    clashes = {
        (d, e) for d in desired.records for e in zone.values() if e.comment != MARKER and collides(d, e)
    }
    result = plan(desired, list(zone.values()), adopt=False)
    match result:
        case Planned():
            assert not clashes
        case Refused(collisions=collisions):
            assert {(c.wanted, c.existing) for c in collisions} == clashes


@settings(max_examples=1000)
@given(desired_zones(), zones())
def test_adopt_refuses_only_when_a_collision_cannot_be_adopted(desired: DesiredZone, zone: Zone) -> None:
    result = plan(desired, list(zone.values()), adopt=True)
    if isinstance(result, Refused):
        for c in result.collisions:
            lone_same_type = (
                c.existing.type == c.wanted.type
                and [e for e in zone.values() if collides(c.wanted, e)] == [c.existing]
            )
            assert not lone_same_type, f"{c} could have been adopted"


@given(desired_zones())
def test_an_empty_zone_needs_only_creates(desired: DesiredZone) -> None:
    result = plan(desired, [], adopt=False)
    assert isinstance(result, Planned)
    assert sorted(result.changes, key=repr) == sorted((Create(d) for d in desired.records), key=repr)


def cloudflare_json(e: Existing, **overrides: object) -> dict[str, object]:
    return {**dataclasses.asdict(e), "proxiable": True, "zone_name": ZONE, **overrides}


@given(st.ip_addresses(v=6), st.booleans(), st.booleans())
def test_equal_records_written_differently_need_no_changes(
    address: ipaddress.IPv6Address, exploded_in_nix: bool, trailing_dots: bool
) -> None:
    nix_name = f"A.{ZONE}." if trailing_dots else f"a.{ZONE}"
    desired = parse_desired(
        ZONE,
        [
            {
                "name": nix_name,
                "type": "AAAA",
                "content": address.exploded if exploded_in_nix else str(address),
                "ttl": 60,
                "proxied": False,
            },
            {"name": f"www.{ZONE}", "type": "CNAME", "content": nix_name.upper(), "ttl": 60, "proxied": False},
        ],
    )
    assert isinstance(desired, DesiredZone)
    actual = [
        parse_existing(
            {
                "id": "1",
                "name": f"a.{ZONE}",
                "type": "AAAA",
                "content": str(address),
                "ttl": 60,
                "proxied": False,
                "comment": MARKER,
                "modified_on": "2026-12-04T00:00:00Z",
            }
        ),
        parse_existing(
            {
                "id": "2",
                "name": f"www.{ZONE}",
                "type": "CNAME",
                "content": f"a.{ZONE}",
                "ttl": 60,
                "proxied": False,
                "comment": MARKER,
                "modified_on": "2026-12-04T00:00:00Z",
            }
        ),
    ]
    assert plan(desired, actual, adopt=False) == Planned(())


def record_json(name: str, type_: str = "A", content: str = "192.0.2.1") -> dict[str, object]:
    return {"name": name, "type": type_, "content": content, "ttl": 60, "proxied": False}


@pytest.mark.parametrize(
    "records, error",
    [
        ([record_json(f"a.{ZONE}"), record_json(f"a.{ZONE}", content="192.0.2.2")], "more than one"),
        ([record_json(f"a.{ZONE}"), record_json(f"a.{ZONE}", "CNAME", ZONE)], "CNAME"),
        ([record_json("a.example.org")], "outside the zone"),
        ([record_json(f"a{ZONE}")], "outside the zone"),
        ([record_json(f"a.{ZONE}", "TXT", "hello")], "type"),
        ([record_json(f"a.{ZONE}", content="not an address")], "address"),
        ([record_json(f"a.{ZONE}", "AAAA", "192.0.2.1")], "address"),
        ([record_json(f"café.{ZONE}")], "isn't a valid DNS name"),
        ([record_json(f"a..{ZONE}")], "isn't a valid DNS name"),
        ([record_json(f"-a.{ZONE}")], "isn't a valid DNS name"),
        ([record_json(f"{'a' * 64}.{ZONE}")], "isn't a valid DNS name"),
        ([record_json(f"a.{ZONE}", "CNAME", "")], "isn't a valid DNS name"),
        ([record_json(f"a.{ZONE}", "CNAME", "b c.example.org")], "isn't a valid DNS name"),
        ([record_json(f"a.{ZONE}", "CNAME", "café.example.org")], "isn't a valid DNS name"),
        ([record_json(f"a.*.{ZONE}")], "isn't a valid DNS name"),
        ([record_json(f"a.{ZONE}", "CNAME", f"*.{ZONE}")], "isn't a valid DNS name"),
        ([record_json(f"a.{ZONE}", "CNAME", f"a.{ZONE}")], "loop"),
        ([record_json(f"a.{ZONE}", "CNAME", f"b.{ZONE}"), record_json(f"b.{ZONE}", "CNAME", f"a.{ZONE}")], "loop"),
        ([record_json(f"a.{ZONE}", "AAAA", "2001:db8::1%eth0")], "address"),
        ([record_json(f"a.{ZONE}", "CNAME", "192.0.2.1")], "an IP address"),
    ],
)
def test_invalid_desired_records_are_rejected(records: list[dict[str, object]], error: str) -> None:
    result = parse_desired(ZONE, records)
    assert isinstance(result, list) and any(error in e for e in result), result


def test_a_wildcard_owner_is_accepted() -> None:
    result = parse_desired(ZONE, [record_json(f"*.{ZONE}"), record_json(f"a.{ZONE}", "CNAME", "elsewhere.example.net")])
    assert isinstance(result, DesiredZone), result
