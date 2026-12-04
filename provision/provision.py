#!/usr/bin/env python3
"""
Create a DigitalOcean droplet and install a NixOS configuration on it.

Usage:
    ./provision.py create NAME FLAKE/NAME/droplet.json --ssh-key FINGERPRINT
    # Commit droplet.json, and give FLAKE a nixosConfigurations.NAME which uses it with
    # nixosModules.digitalocean-disk; then:
    ./provision.py install FLAKE NAME root@IP --known-hosts FLAKE/NAME/known_hosts --encrypted-secrets SECRETS.json.age

    ./provision.py metadata root@203.0.113.7 droplet.json   # describe an existing droplet

`create` makes an Ubuntu droplet (nixos-anywhere replaces Ubuntu, but needs something running to
start from), waits for SSH, records the droplet's host key in known_hosts beside the description,
and describes the droplet's network interfaces. DigitalOcean doesn't run
DHCP for droplets' public addresses, so a NixOS droplet configures them statically: this fetches the
droplet's metadata over SSH (it's only served to the droplet itself), checks it, and writes just the
interfaces' MAC addresses, addresses, prefix lengths and gateways, in canonical form, for the
digitalocean-networking module.

`install` erases the droplet's disk, so first it checks, over SSH authenticated by the recorded host
key, that the droplet's metadata matches the configuration's droplet description. It builds the
configuration on BUILD_HOST (as deploy.sh does) and copies it here, then runs nixos-anywhere, which
partitions the disk with disko and installs the system. This store must trust BUILD_HOST's
signatures (see the builder's signing key in the nix-darwin configuration). It puts the age key and
the secrets, encrypted to that key, where the configuration's json-secrets module reads them, so that
they decrypt on first boot. The secrets can be given as plaintext JSON (--secrets), or already
encrypted to the key (--encrypted-secrets), such as another server's /etc/secrets.json.age. Either
way, install first checks that they decrypt with the key to valid JSON.

nixos-anywhere turns off host key checking for all its own connections (booting its installer by
kexec changes the host key), including the one which carries the age key and the encrypted secrets,
so the check above authenticates the droplet only before installation starts. An attacker able to
intercept SSH to the droplet's address during the install would receive the age key, and with it
the secrets.

`create` needs doctl, authenticated with `doctl auth init`; `install` needs nixos-anywhere and age.
The repository's dev shell has them all.
"""

import argparse
import ipaddress
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import Any

METADATA_URL = "http://169.254.169.254/metadata/v1.json"
# As Pulumi created the droplet: nixos-anywhere replaces the image, which only has to boot.
DROPLET_IMAGE = "ubuntu-24-04-x64"
MAC = re.compile(r"[0-9a-f]{2}(:[0-9a-f]{2}){5}")


@dataclass(frozen=True)
class Address:
    """An address with its network's prefix length, and its gateway; both in canonical form. The
    gateway needn't lie inside the network: the module routes to it explicitly."""

    address: str
    prefix_length: int
    gateway: str


@dataclass(frozen=True)
class Interface:
    mac: str
    ipv4: Address
    ipv6: Address | None
    anchor_ipv4: Address | None


@dataclass(frozen=True)
class Droplet:
    public: Interface
    private: Interface | None


def strings(where: str, raw: Any, keys: list[str]) -> None:
    """Raises ShapeError unless `raw` is an object whose `keys` are strings."""
    if not isinstance(raw, dict):
        raise ShapeError(f"{where}: expected an object, found {raw!r}")
    for key in keys:
        if not isinstance(raw.get(key), str):
            raise ShapeError(f"{where}.{key}: expected a string, found {raw.get(key)!r}")


class ShapeError(Exception):
    """Metadata which isn't shaped as DigitalOcean documents it; parse_metadata turns it into an error."""


def parse_address(where: str, version: int, raw: dict[str, Any]) -> Address | list[str]:
    strings(where, raw, ["ip_address", "gateway"] + (["netmask"] if version == 4 else []))
    if version == 6 and not isinstance(raw.get("cidr"), int):
        raise ShapeError(f"{where}.cidr: expected an integer, found {raw.get('cidr')!r}")
    try:
        if version == 4:
            ipaddress.IPv4Address(raw["netmask"])
            interface: ipaddress.IPv4Interface | ipaddress.IPv6Interface = ipaddress.IPv4Interface(
                f"{raw['ip_address']}/{raw['netmask']}"
            )
            gateway: ipaddress.IPv4Address | ipaddress.IPv6Address = ipaddress.IPv4Address(raw["gateway"])
        else:
            interface = ipaddress.IPv6Interface(f"{raw['ip_address']}/{raw['cidr']}")
            gateway = ipaddress.IPv6Address(raw["gateway"])
    except ipaddress.NetmaskValueError as e:
        return [f"{where}: invalid netmask: {e}"]
    except ValueError as e:
        return [f"{where}: invalid IPv{version} address: {e}"]
    # IPv4Interface also accepts a host mask such as 0.0.0.255, meaning /24.
    if version == 4 and interface.netmask != ipaddress.IPv4Address(raw["netmask"]):
        return [f"{where}: invalid netmask {raw['netmask']!r}"]
    return Address(str(interface.ip), interface.network.prefixlen, str(gateway))


def parse_interface(where: str, raw: dict[str, Any]) -> Interface | list[str]:
    strings(where, raw, ["mac"])
    errors = []
    mac = raw["mac"].lower()
    if not MAC.fullmatch(mac):
        errors.append(f"{where}: invalid MAC address {raw['mac']!r}")

    def optional(key: str, version: int) -> Address | None:
        if key not in raw:
            return None
        result = parse_address(f"{where}.{key}", version, raw[key])
        if isinstance(result, list):
            errors.extend(result)
            return None
        return result

    ipv4 = optional("ipv4", 4)
    if "ipv4" not in raw:
        errors.append(f"{where}: no IPv4 address")
    ipv6 = optional("ipv6", 6)
    anchor_ipv4 = optional("anchor_ipv4", 4)
    if errors or ipv4 is None:
        return errors
    return Interface(mac, ipv4, ipv6, anchor_ipv4)


def parse_metadata(metadata: Any) -> Droplet | list[str]:
    try:
        return parse_shaped_metadata(metadata)
    except ShapeError as e:
        return [f"unexpected metadata: {e}"]


def parse_shaped_metadata(metadata: Any) -> Droplet | list[str]:
    if not isinstance(metadata, dict) or not isinstance(metadata.get("interfaces"), dict):
        raise ShapeError("expected an object with an `interfaces` object")
    interfaces = metadata["interfaces"]
    public = interfaces.get("public", [])
    private = interfaces.get("private", [])
    if not isinstance(public, list) or not isinstance(private, list):
        raise ShapeError("interfaces.public and interfaces.private must be lists")
    errors = []
    if len(public) != 1:
        errors.append(f"expected exactly one public interface, found {len(public)}")
    if len(private) > 1:
        errors.append(f"expected at most one private interface, found {len(private)}")
    if errors:
        return errors

    parsed_public = parse_interface("public", public[0])
    parsed_private = parse_interface("private", private[0]) if private else None
    for result in (parsed_public, parsed_private):
        if isinstance(result, list):
            errors.extend(result)
    if errors:
        return errors
    assert isinstance(parsed_public, Interface)
    assert parsed_private is None or isinstance(parsed_private, Interface)
    return Droplet(parsed_public, parsed_private)


def droplet_json(droplet: Droplet) -> dict[str, Any]:
    """The description the digitalocean-networking module's `droplet` option takes."""

    def address(a: Address | None) -> dict[str, Any] | None:
        return None if a is None else {"address": a.address, "prefixLength": a.prefix_length, "gateway": a.gateway}

    def interface(i: Interface | None) -> dict[str, Any] | None:
        if i is None:
            return None
        return {"mac": i.mac, "ipv4": address(i.ipv4), "ipv6": address(i.ipv6), "anchorIPv4": address(i.anchor_ipv4)}

    return {"public": interface(droplet.public), "private": interface(droplet.private)}


def public_ipv4(droplets: Any) -> str | list[str]:
    """The public IPv4 address of the one droplet in `doctl compute droplet create --output json`."""
    try:
        [droplet] = droplets
        addresses = [n["ip_address"] for n in droplet["networks"]["v4"] if n["type"] == "public"]
    except (ValueError, KeyError, TypeError) as e:
        return [f"unexpected output from doctl: {e!r}"]
    if len(addresses) != 1:
        return [f"expected one public IPv4 address, found {addresses}"]
    return str(ipaddress.IPv4Address(addresses[0]))


def existing_droplet(droplets: list[dict[str, Any]], name: str) -> int | None:
    """The ID of a droplet named `name` in `doctl compute droplet list --output json`, if any."""
    return next((d["id"] for d in droplets if d["name"] == name), None)


def droplet_mismatches(expected: Any, actual: Droplet) -> list[str]:
    """Where `expected`, a configuration's digitalocean-networking droplet description, differs from
    the droplet `actual`."""

    def flatten(value: Any, prefix: str) -> dict[str, Any]:
        if not isinstance(value, dict):
            return {prefix: value}
        return {k: v for key, child in value.items() for k, v in flatten(child, f"{prefix}.{key}" if prefix else key).items()}

    wanted, found = flatten(expected, ""), flatten(droplet_json(actual), "")
    return [
        f"{key}: the configuration has {wanted.get(key)!r}, the droplet {found.get(key)!r}"
        for key in sorted(wanted.keys() | found.keys())
        if wanted.get(key) != found.get(key)
    ]


def extra_file_path(path: str) -> Path:
    """Where an absolute path on the new system goes in nixos-anywhere's --extra-files directory."""
    posix = PurePosixPath(path)
    if not posix.is_absolute() or ".." in posix.parts or len(posix.parts) < 2:
        raise ValueError(f"expected an absolute path to a file, found {path!r}")
    return Path(*posix.parts[1:])


# Everything below performs effects.


def run(argv: list[str], timeout: int | None = None) -> str:
    try:
        result = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"{argv[0]} took more than {timeout} seconds")
    if result.returncode != 0:
        raise RuntimeError(f"{argv[0]} failed:\n{result.stderr}")
    return result.stdout


def fetch_metadata(host: str, ssh_options: list[str]) -> dict[str, Any]:
    command = ["ssh", *ssh_options, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, f"curl -fsS --max-time 30 {METADATA_URL}"]
    metadata: dict[str, Any] = json.loads(run(command, timeout=60))
    return metadata


def describe(host: str, ssh_options: list[str], output: Path) -> int:
    droplet = parse_metadata(fetch_metadata(host, ssh_options))
    if isinstance(droplet, list):
        print("The droplet's metadata isn't as expected:", *droplet, sep="\n  ", file=sys.stderr)
        return 1
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(droplet_json(droplet), indent=2) + "\n")
    print(f"Wrote {output}")
    return 0


def wait_for_ssh(host: str, ssh_options: list[str], attempts: int = 30, delay: int = 10) -> None:
    command = ["ssh", *ssh_options, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, "true"]
    for _ in range(attempts):
        try:
            if subprocess.run(command, capture_output=True, timeout=30).returncode == 0:
                return
        except subprocess.TimeoutExpired:
            pass
        time.sleep(delay)
    raise RuntimeError(f"couldn't SSH to {host} after {attempts} attempts")


def create(args: argparse.Namespace) -> int:
    # DigitalOcean allows several droplets of one name, so a retry after a failure would otherwise
    # pay for a second droplet.
    existing = existing_droplet(json.loads(run(["doctl", "compute", "droplet", "list", "--output", "json"])), args.name)
    if existing is not None:
        print(
            f"A droplet named {args.name} already exists (ID {existing}). Describe it with "
            f"`provision.py metadata ... --known-hosts ...`, or delete it with `doctl compute droplet delete {existing}`.",
            file=sys.stderr,
        )
        return 1
    droplets = json.loads(
        run(
            [
                "doctl", "compute", "droplet", "create", args.name,
                "--region", args.region, "--size", args.size, "--image", DROPLET_IMAGE,
                "--ssh-keys", ",".join(args.ssh_key), "--enable-ipv6", "--wait", "--output", "json",
            ]
        )
    )
    ip = public_ipv4(droplets)
    if isinstance(ip, list):
        print(*ip, sep="\n", file=sys.stderr)
        return 1
    print(f"Created {args.name} at {ip}")
    host = f"root@{ip}"
    # Trust the new droplet's Ubuntu host key on first use, recording it beside the description for
    # `install` to check, rather than in ~/.ssh/known_hosts: installing NixOS replaces it.
    known_hosts = args.output.with_name("known_hosts")
    known_hosts.parent.mkdir(parents=True, exist_ok=True)
    ssh_options = ["-o", "StrictHostKeyChecking=accept-new", "-o", f"UserKnownHostsFile={known_hosts}"]
    try:
        wait_for_ssh(host, ssh_options)
        print(f"Recorded the droplet's host key in {known_hosts}")
        if describe(host, ssh_options, args.output) == 0:
            return 0
    except Exception as e:
        print(e, file=sys.stderr)
    [droplet_id] = [d["id"] for d in droplets]
    print(
        f"The droplet {args.name} (ID {droplet_id}) exists, and is billed, but describing it failed. Retry with\n"
        f"  provision.py metadata {host} {args.output} --known-hosts {known_hosts}\n"
        f"or delete it with `doctl compute droplet delete {droplet_id}`.",
        file=sys.stderr,
    )
    return 1


# What `install` needs from the configuration, evaluated together.
INSTALL_VALUES = """c: let
  networking = c.services.digitalocean-networking;
  secrets = c.services.json-secrets;
in {
  droplet = if networking.enable then networking.droplet else null;
  ageKeyFile = toString secrets.ageKeyFile;
  encryptedSecretsFile = toString secrets.encryptedSecretsFile;
  toplevel = c.system.build.toplevel.drvPath;
  disko = c.system.build.diskoScript.drvPath;
}"""


def secrets_ciphertext(args: argparse.Namespace) -> bytes:
    """The secrets, encrypted to the age key. Raises unless they decrypt with the key to JSON, so that
    a wrong key or a corrupt file stops install before it erases anything. The plaintext stays in
    memory."""
    if args.secrets is not None:
        json.loads(args.secrets.read_text())
        recipient = run(["age-keygen", "-y", str(args.age_key)]).strip()
        ciphertext = subprocess.run(["age", "-r", recipient, str(args.secrets)], capture_output=True, check=True).stdout
    else:
        ciphertext = args.encrypted_secrets.read_bytes()
    decrypted = subprocess.run(["age", "-d", "-i", str(args.age_key)], input=ciphertext, capture_output=True)
    if decrypted.returncode != 0:
        raise RuntimeError(f"the secrets don't decrypt with {args.age_key}:\n{decrypted.stderr.decode()}")
    try:
        json.loads(decrypted.stdout)
    except ValueError as e:
        raise RuntimeError(f"the secrets decrypt with {args.age_key}, but not to JSON: {e}")
    return ciphertext


def realise(build_host: str, drv: str) -> str:
    [out] = run(["ssh", build_host, "nix-store", "--realise", drv]).split()
    return out


def install(args: argparse.Namespace) -> int:
    # One evaluation, so that what's checked and what's installed come from the same snapshot of the
    # flake, even if its checkout changes meanwhile.
    evaluated = json.loads(
        run(
            [
                "nix", "eval", "--json", f"{args.flake}#nixosConfigurations.{json.dumps(args.configuration)}.config",
                "--apply", INSTALL_VALUES,
            ]
        )
    )
    if evaluated["droplet"] is None:
        print(f"{args.configuration} doesn't enable digitalocean-networking, so it wouldn't be reachable; not installing.", file=sys.stderr)
        return 1
    expected = evaluated["droplet"]
    key_path, secrets_path = extra_file_path(evaluated["ageKeyFile"]), extra_file_path(evaluated["encryptedSecretsFile"])

    ssh_options = ["-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={args.known_hosts}"]
    droplet = parse_metadata(fetch_metadata(args.host, ssh_options))
    if isinstance(droplet, list):
        print("The droplet's metadata isn't as expected:", *droplet, sep="\n  ", file=sys.stderr)
        return 1
    mismatches = droplet_mismatches(expected, droplet)
    if mismatches:
        print(f"{args.host} isn't the droplet {args.configuration} describes; not erasing it:", *mismatches, sep="\n  ", file=sys.stderr)
        return 1
    encrypted = secrets_ciphertext(args)

    # Build on the builder rather than dispatching to it from here, for the reason deploy.sh gives.
    drvs = [evaluated["toplevel"], evaluated["disko"]]
    builder = f"ssh-ng://{args.build_host}"
    run(["nix", "copy", "--derivation", "--to", builder, *drvs])
    toplevel, disko = (realise(args.build_host, drv) for drv in drvs)
    # nixos-anywhere reads the system from the local filesystem, so the outputs have to be here.
    run(["nix", "copy", "--from", builder, toplevel, disko])

    with tempfile.TemporaryDirectory() as extra:
        key, secrets = Path(extra) / key_path, Path(extra) / secrets_path
        for path in (key, secrets):
            path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(args.age_key, key)
        secrets.write_bytes(encrypted)
        for path in (key, secrets):
            os.chmod(path, 0o600)
        result = subprocess.run(["nixos-anywhere", "--store-paths", disko, toplevel, "--extra-files", extra, args.host])
    if result.returncode != 0:
        return result.returncode
    print(f"Installed. {args.known_hosts} holds the droplet's Ubuntu host key, which no longer applies.")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)

    create_parser = commands.add_parser("create", help="create a droplet and describe its network interfaces")
    create_parser.add_argument("name", help="the droplet's name")
    create_parser.add_argument("output", type=Path, help="where to write the droplet's description")
    create_parser.add_argument(
        "--ssh-key", action="append", required=True,
        help="the fingerprint of an SSH key in your DigitalOcean account (`doctl compute ssh-key list`); repeatable",
    )
    create_parser.add_argument("--region", default="lon1")
    create_parser.add_argument("--size", default="s-1vcpu-2gb")

    install_parser = commands.add_parser("install", help="install a NixOS configuration on a droplet, erasing it")
    install_parser.add_argument("flake", help="the flake holding the configuration")
    install_parser.add_argument("configuration", help="which of the flake's nixosConfigurations")
    install_parser.add_argument("host", help="where to SSH to, such as root@203.0.113.7")
    install_parser.add_argument(
        "--known-hosts", type=Path, required=True, help="the droplet's host key, as `create` recorded it"
    )
    secrets = install_parser.add_mutually_exclusive_group(required=True)
    secrets.add_argument("--secrets", type=Path, help="the plaintext secrets JSON")
    secrets.add_argument(
        "--encrypted-secrets", type=Path,
        help="the secrets JSON already encrypted to the age key, such as another server's /etc/secrets.json.age",
    )
    install_parser.add_argument(
        "--age-key", type=Path, default=Path.home() / ".age" / "secrets-key.txt",
        help="the age key the server decrypts the secrets with (default: ~/.age/secrets-key.txt)",
    )
    install_parser.add_argument(
        "--build-host", default=os.environ.get("BUILD_HOST", "root@rosetta-builder"),
        help="where to build; must build x86_64-linux and aarch64-linux (default: $BUILD_HOST or root@rosetta-builder)",
    )

    metadata_parser = commands.add_parser("metadata", help="describe an existing droplet's network interfaces")
    metadata_parser.add_argument("host", help="where to SSH to, such as root@203.0.113.7")
    metadata_parser.add_argument("output", type=Path, help="where to write the droplet's description")
    metadata_parser.add_argument(
        "--known-hosts", type=Path, help="check the droplet's host key against this file, recording it if it's new"
    )

    args = parser.parse_args()
    match args.command:
        case "create":
            return create(args)
        case "install":
            return install(args)
        case "metadata":
            known_hosts = [] if args.known_hosts is None else [
                "-o", "StrictHostKeyChecking=accept-new", "-o", f"UserKnownHostsFile={args.known_hosts}"
            ]
            return describe(args.host, known_hosts, args.output)
    raise AssertionError(args.command)


if __name__ == "__main__":
    sys.exit(main())
