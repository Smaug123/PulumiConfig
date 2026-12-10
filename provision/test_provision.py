"""Property tests for parsing a DigitalOcean droplet's metadata into the description the Nix module reads."""

import argparse
import tempfile
import ipaddress
import json
import os
import subprocess
from pathlib import Path
from typing import Any

import pytest
from hypothesis import given, settings, strategies as st

from provision import (
    Droplet,
    droplet_json,
    droplet_mismatches,
    existing_droplet,
    extra_file_path,
    ed25519_host_key,
    known_hosts_line,
    known_hosts_name,
    open_directories,
    pinned_ssh_options,
    trust_host_key,
    parse_metadata,
    public_ipv4,
    secrets_ciphertext,
    write_host_key,
)

REPO = Path(__file__).resolve().parent.parent


IPv4 = tuple[ipaddress.IPv4Address, ipaddress.IPv4Network, ipaddress.IPv4Address]
IPv6 = tuple[ipaddress.IPv6Address, ipaddress.IPv6Network, ipaddress.IPv6Address]


def host_in(draw: st.DrawFn, network: ipaddress.IPv4Network | ipaddress.IPv6Network) -> Any:
    return network.network_address + draw(st.integers(1, network.num_addresses - 2))


@st.composite
def ipv4s(draw: st.DrawFn) -> tuple[dict[str, Any], IPv4]:
    network = ipaddress.IPv4Network((draw(st.ip_addresses(v=4)), draw(st.integers(8, 30))), strict=False)
    address, gateway = host_in(draw, network), host_in(draw, network)
    return {"ip_address": str(address), "netmask": str(network.netmask), "gateway": str(gateway)}, (address, network, gateway)


def written(draw: st.DrawFn, address: ipaddress.IPv6Address) -> str:
    """An IPv6 address as DigitalOcean might write it: compressed or exploded, in either case."""
    text = draw(st.sampled_from([str(address), address.exploded]))
    return text.upper() if draw(st.booleans()) else text


@st.composite
def ipv6s(draw: st.DrawFn) -> tuple[dict[str, Any], IPv6]:
    network = ipaddress.IPv6Network((draw(st.ip_addresses(v=6)), draw(st.integers(8, 126))), strict=False)
    address, gateway = host_in(draw, network), host_in(draw, network)
    raw = {"ip_address": written(draw, address), "cidr": network.prefixlen, "gateway": written(draw, gateway)}
    return raw, (address, network, gateway)


@st.composite
def macs(draw: st.DrawFn) -> str:
    mac = ":".join(f"{b:02x}" for b in draw(st.binary(min_size=6, max_size=6)))
    return mac.upper() if draw(st.booleans()) else mac


@st.composite
def metadatas(draw: st.DrawFn) -> tuple[dict[str, Any], dict[str, Any]]:
    """DigitalOcean's metadata, and what each address in it should parse to."""
    expected: dict[str, Any] = {}

    def interface(kind: str) -> dict[str, Any]:
        raw: dict[str, Any] = {"mac": draw(macs()), "type": kind}
        expected[f"{kind}.mac"] = raw["mac"].lower()
        raw["ipv4"], expected[f"{kind}.ipv4"] = draw(ipv4s())
        if kind == "public" and draw(st.booleans()):
            raw["ipv6"], expected[f"{kind}.ipv6"] = draw(ipv6s())
        if kind == "public" and draw(st.booleans()):
            raw["anchor_ipv4"], expected[f"{kind}.anchor_ipv4"] = draw(ipv4s())
        return raw

    interfaces = {"public": [interface("public")]}
    if draw(st.booleans()):
        interfaces["private"] = [interface("private")]
    metadata = {"interfaces": interfaces, "dns": {"nameservers": ["10.0.0.2"]}, "droplet_id": 1}
    return metadata, expected


def parsed(metadata: dict[str, Any]) -> Droplet:
    result = parse_metadata(metadata)
    assert isinstance(result, Droplet), result
    return result


@given(metadatas())
def test_every_address_keeps_its_value_and_network_in_canonical_form(case: tuple[dict[str, Any], dict[str, Any]]) -> None:
    metadata, expected = case
    droplet = parsed(metadata)
    interfaces = {"public": droplet.public, "private": droplet.private}
    for key, value in expected.items():
        kind, field = key.split(".")
        interface = interfaces[kind]
        assert interface is not None
        if field == "mac":
            assert interface.mac == value
            continue
        address = getattr(interface, field)
        assert address is not None, key
        want_address, want_network, want_gateway = value
        assert ipaddress.ip_interface(f"{address.address}/{address.prefix_length}").network == want_network
        assert ipaddress.ip_address(address.address) == want_address
        assert ipaddress.ip_address(address.gateway) == want_gateway
        assert str(ipaddress.ip_address(address.address)) == address.address
        assert str(ipaddress.ip_address(address.gateway)) == address.gateway
    assert (droplet.private is None) == ("private.mac" not in expected)
    assert (droplet.public.ipv6 is None) == ("public.ipv6" not in expected)
    assert (droplet.public.anchor_ipv4 is None) == ("public.anchor_ipv4" not in expected)


@given(metadatas())
def test_the_description_is_plain_json(case: tuple[dict[str, Any], dict[str, Any]]) -> None:
    description = droplet_json(parsed(case[0]))
    assert json.loads(json.dumps(description)) == description


def edited(metadata: dict[str, Any], kind: str, field: str, key: str, value: Any) -> dict[str, Any]:
    metadata = json.loads(json.dumps(metadata))
    metadata["interfaces"][kind][0][field][key] = value
    return metadata


@given(metadatas(), st.ip_addresses(v=4))
def test_a_gateway_outside_its_network_is_kept(case: tuple[dict[str, Any], dict[str, Any]], gateway: ipaddress.IPv4Address) -> None:
    """The module routes to the gateway explicitly, so it needn't lie inside the interface's network."""
    metadata, _ = case
    droplet = parsed(edited(metadata, "public", "ipv4", "gateway", str(gateway)))
    assert droplet.public.ipv4.gateway == str(gateway)


EXAMPLE = {
    "interfaces": {
        "public": [
            {
                "mac": "02:00:00:00:00:01",
                "type": "public",
                "ipv4": {"ip_address": "192.0.2.10", "netmask": "255.255.255.0", "gateway": "192.0.2.1"},
                "ipv6": {"ip_address": "2001:0DB8:0000:0000:0000:0000:0000:0010", "cidr": 64, "gateway": "2001:db8::1"},
            }
        ]
    }
}


@pytest.mark.parametrize(
    "metadata, error",
    [
        ({"interfaces": {"public": []}}, "one public interface"),
        ({"interfaces": {"public": EXAMPLE["interfaces"]["public"] * 2}}, "one public interface"),
        ({"interfaces": {**EXAMPLE["interfaces"], "private": [EXAMPLE["interfaces"]["public"][0]] * 2}}, "at most one private"),
        (edited(EXAMPLE, "public", "ipv4", "netmask", "255.0.255.0"), "netmask"),
        (edited(EXAMPLE, "public", "ipv4", "netmask", "0.0.0.255"), "netmask"),
        (edited(EXAMPLE, "public", "ipv4", "ip_address", "not an address"), "address"),
        (edited(EXAMPLE, "public", "ipv6", "ip_address", "192.0.2.10"), "address"),
        (edited(EXAMPLE, "public", "ipv4", "gateway", "2001:db8::1"), "address"),
        ({}, "unexpected"),
        ({"interfaces": None}, "unexpected"),
        ({"interfaces": {"public": [{"type": "public", "ipv4": EXAMPLE["interfaces"]["public"][0]["ipv4"]}]}}, "unexpected"),
        (edited(EXAMPLE, "public", "ipv4", "gateway", None), "unexpected"),
    ],
)
def test_invalid_metadata_is_rejected(metadata: dict[str, Any], error: str) -> None:
    result = parse_metadata(metadata)
    assert isinstance(result, list) and any(error in e for e in result), result


def test_the_example_configurations_droplet_is_what_this_writes_for_the_example_metadata() -> None:
    """Ties this tool's output to the Nix module, whose option types CI checks by evaluating the
    example configuration."""
    metadata = json.loads((Path(__file__).parent / "example-metadata.json").read_text())
    example = json.loads((REPO / "PulumiWebServer/Nix/example/droplet.json").read_text())
    assert droplet_json(parsed(metadata)) == example


def test_the_public_address_is_read_from_doctls_output() -> None:
    droplet = {
        "id": 1,
        "networks": {
            "v4": [
                {"ip_address": "10.110.0.2", "type": "private"},
                {"ip_address": "192.0.2.10", "type": "public"},
            ],
            "v6": [{"ip_address": "2001:db8::10", "type": "public"}],
        },
    }
    assert public_ipv4([droplet]) == "192.0.2.10"
    assert isinstance(public_ipv4([droplet, droplet]), list)
    assert isinstance(public_ipv4([{"networks": {"v4": []}}]), list)
    assert isinstance(public_ipv4({}), list)


@given(metadatas())
def test_a_droplet_matches_its_own_description(case: tuple[dict[str, Any], dict[str, Any]]) -> None:
    droplet = parsed(case[0])
    assert droplet_mismatches(droplet_json(droplet), droplet) == []


@given(metadatas(), macs())
def test_a_droplet_with_another_mac_address_does_not_match(case: tuple[dict[str, Any], dict[str, Any]], mac: str) -> None:
    metadata, _ = case
    droplet = parsed(metadata)
    other = json.loads(json.dumps(metadata))
    other["interfaces"]["public"][0]["mac"] = mac
    if mac.lower() != droplet.public.mac:
        mismatches = droplet_mismatches(droplet_json(droplet), parsed(other))
        assert any("public.mac" in m for m in mismatches), mismatches


@pytest.mark.parametrize(
    "path, expected",
    [("/etc/age-key.txt", "etc/age-key.txt"), ("/var/lib/secrets/secrets.json.age", "var/lib/secrets/secrets.json.age")],
)
def test_a_configured_path_becomes_a_path_under_the_new_root(path: str, expected: str) -> None:
    assert extra_file_path(path) == Path(expected)


@pytest.mark.parametrize("path", ["etc/age-key.txt", "/etc/../root/key", "/", ""])
def test_a_configured_path_must_be_an_absolute_file_path(path: str) -> None:
    with pytest.raises(ValueError):
        extra_file_path(path)


def test_an_existing_droplet_of_the_same_name_is_found() -> None:
    droplets = [{"id": 1, "name": "server"}, {"id": 2, "name": "rehearsal"}]
    assert existing_droplet(droplets, "rehearsal") == 2
    assert existing_droplet(droplets, "other") is None
    assert existing_droplet([], "rehearsal") is None


def age_key(directory: Path, name: str) -> Path:
    key = directory / name
    subprocess.run(["age-keygen", "-o", str(key)], capture_output=True, check=True)
    return key


def encrypted_to(key: Path, plaintext: bytes) -> bytes:
    recipient = subprocess.run(["age-keygen", "-y", str(key)], capture_output=True, text=True, check=True).stdout.strip()
    return subprocess.run(["age", "-r", recipient], input=plaintext, capture_output=True, check=True).stdout


def decrypted_with(key: Path, ciphertext: bytes) -> bytes:
    return subprocess.run(["age", "-d", "-i", str(key)], input=ciphertext, capture_output=True, check=True).stdout


def install_args(key: Path, secrets: Path | None = None, encrypted: Path | None = None) -> argparse.Namespace:
    return argparse.Namespace(age_key=key, secrets=secrets, encrypted_secrets=encrypted)


SECRETS = b'{"radicale": {"user": "someone"}}'


def test_plaintext_secrets_are_encrypted_to_the_key(tmp_path: Path) -> None:
    key = age_key(tmp_path, "key")
    (tmp_path / "secrets.json").write_bytes(SECRETS)
    assert decrypted_with(key, secrets_ciphertext(install_args(key, secrets=tmp_path / "secrets.json"))) == SECRETS


def test_encrypted_secrets_are_passed_on_unchanged(tmp_path: Path) -> None:
    key = age_key(tmp_path, "key")
    ciphertext = encrypted_to(key, SECRETS)
    (tmp_path / "secrets.json.age").write_bytes(ciphertext)
    assert secrets_ciphertext(install_args(key, encrypted=tmp_path / "secrets.json.age")) == ciphertext


def test_secrets_encrypted_to_another_key_are_rejected(tmp_path: Path) -> None:
    key, other = age_key(tmp_path, "key"), age_key(tmp_path, "other")
    (tmp_path / "secrets.json.age").write_bytes(encrypted_to(other, SECRETS))
    with pytest.raises(RuntimeError, match="don't decrypt"):
        secrets_ciphertext(install_args(key, encrypted=tmp_path / "secrets.json.age"))


def test_secrets_which_are_not_json_are_rejected(tmp_path: Path) -> None:
    key = age_key(tmp_path, "key")
    (tmp_path / "secrets.json.age").write_bytes(encrypted_to(key, b"radicale_user: ENC[AES256_GCM,data:...]"))
    with pytest.raises(RuntimeError, match="not to JSON"):
        secrets_ciphertext(install_args(key, encrypted=tmp_path / "secrets.json.age"))
    (tmp_path / "secrets.json").write_text("not json")
    with pytest.raises(ValueError):
        secrets_ciphertext(install_args(key, secrets=tmp_path / "secrets.json"))


def test_the_ed25519_host_key_is_the_one_installed() -> None:
    host_keys: list[dict[str, Any]] = [
        {"bits": 4096, "path": "/etc/ssh/ssh_host_rsa_key", "type": "rsa"},
        {"path": "/etc/ssh/ssh_host_ed25519_key", "type": "ed25519"},
    ]
    assert ed25519_host_key(host_keys) == "/etc/ssh/ssh_host_ed25519_key"


def test_a_configuration_without_an_ed25519_host_key_is_refused() -> None:
    with pytest.raises(ValueError, match="ed25519"):
        ed25519_host_key([{"bits": 4096, "path": "/etc/ssh/ssh_host_rsa_key", "type": "rsa"}])


def test_a_generated_host_key_is_private_and_matches_its_public_key(tmp_path: Path) -> None:
    public = write_host_key(tmp_path, "/etc/ssh/ssh_host_ed25519_key")
    private = tmp_path / "etc/ssh/ssh_host_ed25519_key"
    assert private.stat().st_mode & 0o777 == 0o600
    assert (tmp_path / "etc/ssh/ssh_host_ed25519_key.pub").stat().st_mode & 0o777 == 0o644
    derived = subprocess.run(["ssh-keygen", "-y", "-f", str(private)], capture_output=True, text=True, check=True).stdout
    assert derived.split()[:2] == public.split()[:2]
    assert public.startswith("ssh-ed25519 ")


@pytest.fixture(scope="module")
def host_public_key(tmp_path_factory: pytest.TempPathFactory) -> str:
    return write_host_key(tmp_path_factory.mktemp("host-key"), "/etc/ssh/ssh_host_ed25519_key")


@pytest.fixture(scope="module")
def other_public_key(tmp_path_factory: pytest.TempPathFactory) -> str:
    return write_host_key(tmp_path_factory.mktemp("other-key"), "/etc/ssh/ssh_host_ed25519_key")


def effective(destination: str, *options: str) -> str:
    """What SSH would use for destination, given no configuration file but these options."""
    return subprocess.run(["ssh", "-F", "/dev/null", *options, "-G", destination], capture_output=True, text=True, check=True).stdout


def found(known_hosts: str, name: str) -> list[str]:
    """The keys, as `type base64`, which ssh-keygen finds for name in known_hosts."""
    result = subprocess.run(["ssh-keygen", "-F", name, "-f", "/dev/stdin"], input=known_hosts, capture_output=True, text=True)
    return [" ".join(line.split()[1:3]) for line in result.stdout.splitlines() if line and not line.startswith("#")]


users = st.one_of(st.none(), st.from_regex(r"[a-z_][a-z0-9_-]{0,15}", fullmatch=True))
ports = st.one_of(st.just(22), st.integers(min_value=1, max_value=65535))
aliases = st.one_of(st.none(), st.from_regex(r"[a-z][a-z0-9-]{0,20}", fullmatch=True))


# Each example runs ssh and ssh-keygen, whose time varies.
@settings(deadline=None, max_examples=50)
@given(st.ip_addresses(), users, ports, aliases)
def test_ssh_finds_the_key_under_the_name_it_looks_up(
    host_public_key: str, address: Any, user: str | None, port: int, alias: str | None
) -> None:
    destination = str(address) if user is None else f"{user}@{address}"
    options = ["-o", f"Port={port}"] + ([] if alias is None else ["-o", f"HostKeyAlias={alias}"])
    name = known_hosts_name(effective(destination, *options))
    expected = alias or (str(address) if port == 22 else f"[{address}]:{port}")
    assert found(known_hosts_line(name, host_public_key) + "\n", expected) == [" ".join(host_public_key.split()[:2])]


def test_the_name_comes_from_an_aliased_hosts_real_address(host_public_key: str, tmp_path: Path) -> None:
    config = tmp_path / "config"
    config.write_text("Host new-droplet\n  HostName 203.0.113.7\n")
    output = subprocess.run(["ssh", "-F", str(config), "-G", "root@new-droplet"], capture_output=True, text=True, check=True).stdout
    assert known_hosts_name(output) == "203.0.113.7"


def test_pinned_options_ignore_global_known_hosts_and_shared_connections(tmp_path: Path) -> None:
    config = tmp_path / "config"
    config.write_text(
        "Host *\n  ControlMaster auto\n  ControlPath ~/.ssh/%C\n  GlobalKnownHostsFile /etc/ssh/ssh_known_hosts\n"
        + "  StrictHostKeyChecking no\n  KnownHostsCommand /bin/echo\n  VerifyHostKeyDNS yes\n"
    )
    pinned = pinned_ssh_options(tmp_path / "known_hosts")
    output = subprocess.run(["ssh", "-F", str(config), *pinned, "-G", "root@203.0.113.7"], capture_output=True, text=True, check=True).stdout
    settings_ = dict(line.split(" ", 1) for line in output.splitlines() if " " in line)
    assert settings_["controlmaster"] == "false"
    # ssh -G leaves out a ControlPath of none.
    assert settings_.get("controlpath", "none") == "none"
    assert settings_["globalknownhostsfile"] == "/dev/null"
    assert settings_["stricthostkeychecking"] in ("true", "yes")
    assert settings_["userknownhostsfile"] == str(tmp_path / "known_hosts")
    # ssh -G leaves out a KnownHostsCommand of none.
    assert settings_.get("knownhostscommand", "none") == "none"
    assert settings_["verifyhostkeydns"] in ("false", "no")


def test_recording_options_accept_only_a_new_key_into_that_file(tmp_path: Path) -> None:
    pinned = pinned_ssh_options(tmp_path / "known_hosts", accept_new=True)
    output = subprocess.run(["ssh", "-F", "/dev/null", *pinned, "-G", "root@203.0.113.7"], capture_output=True, text=True, check=True).stdout
    settings_ = dict(line.split(" ", 1) for line in output.splitlines() if " " in line)
    assert settings_["stricthostkeychecking"] == "accept-new"
    assert settings_["globalknownhostsfile"] == "/dev/null"
    assert settings_["controlmaster"] == "false"


@settings(deadline=None, max_examples=30)
@given(st.lists(st.ip_addresses(), min_size=1, max_size=4, unique=True), st.booleans())
def test_trusting_a_key_keeps_other_hosts_and_replaces_or_adds_to_this_ones(
    host_public_key: str, other_public_key: str, addresses: list[Any], replace: bool
) -> None:
    target, *others = (str(a) for a in addresses)
    with tempfile.TemporaryDirectory() as directory:
        known_hosts = Path(directory) / "known_hosts"
        known_hosts.write_text("".join(known_hosts_line(name, other_public_key) + "\n" for name in [target, *others]))
        trust_host_key(known_hosts, target, host_public_key, replace=replace)
        text = known_hosts.read_text()
        assert sorted(os.listdir(directory)) == ["known_hosts"]
    new, old = (" ".join(k.split()[:2]) for k in (host_public_key, other_public_key))
    assert sorted(found(text, target)) == sorted([new] if replace else [new, old])
    for name in others:
        assert found(text, name) == [old]


def test_staged_directories_get_their_modes_on_nixos_whatever_the_umask(tmp_path: Path) -> None:
    previous = os.umask(0o077)
    try:
        write_host_key(tmp_path, "/etc/ssh/ssh_host_ed25519_key")
        (tmp_path / "etc/secrets.json.age").write_bytes(b"x")
        os.chmod(tmp_path / "etc/secrets.json.age", 0o600)
    finally:
        os.umask(previous)
    open_directories(tmp_path)
    for directory in [tmp_path, tmp_path / "etc", tmp_path / "etc/ssh"]:
        assert directory.stat().st_mode & 0o777 == 0o755, directory
    assert (tmp_path / "etc/ssh/ssh_host_ed25519_key").stat().st_mode & 0o777 == 0o600
    assert (tmp_path / "etc/secrets.json.age").stat().st_mode & 0o777 == 0o600


def test_files_staged_in_any_other_directory_are_refused(tmp_path: Path) -> None:
    (tmp_path / "var/lib/private").mkdir(parents=True)
    (tmp_path / "var/lib/private/age-key.txt").write_bytes(b"x")
    with pytest.raises(ValueError, match="var/lib/private"):
        open_directories(tmp_path)
