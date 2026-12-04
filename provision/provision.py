#!/usr/bin/env python3
"""
Create a DigitalOcean droplet and install a NixOS configuration on it.

Usage:
    ./provision.py create NAME FLAKE/NAME/droplet.json --ssh-key FINGERPRINT
    # Commit droplet.json, and give FLAKE a nixosConfigurations.NAME which uses it with
    # nixosModules.digitalocean-disk; then:
    ./provision.py install FLAKE NAME root@IP --secrets SECRETS.json

    ./provision.py metadata root@203.0.113.7 droplet.json   # describe an existing droplet

`create` makes an Ubuntu droplet (nixos-anywhere replaces Ubuntu, but needs something running to
start from), waits for SSH, and describes the droplet's network interfaces. DigitalOcean doesn't run
DHCP for droplets' public addresses, so a NixOS droplet configures them statically: this fetches the
droplet's metadata over SSH (it's only served to the droplet itself), checks it, and writes just the
interfaces' MAC addresses, addresses, prefix lengths and gateways, in canonical form, for the
digitalocean-networking module.

`install` builds the configuration on BUILD_HOST (as deploy.sh does), then runs nixos-anywhere,
which partitions the disk with disko and installs the system. It puts the age key and the secrets,
encrypted to that key, in /etc, so that they decrypt on first boot. It erases the droplet's disk.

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
from pathlib import Path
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


# Everything below performs effects.


def run(argv: list[str]) -> str:
    result = subprocess.run(argv, capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"{argv[0]} failed:\n{result.stderr}")
    return result.stdout


def fetch_metadata(host: str, ssh_options: list[str]) -> dict[str, Any]:
    metadata: dict[str, Any] = json.loads(run(["ssh", *ssh_options, host, f"curl -fsS {METADATA_URL}"]))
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
    for _ in range(attempts):
        if subprocess.run(["ssh", *ssh_options, "-o", "ConnectTimeout=10", host, "true"], capture_output=True).returncode == 0:
            return
        time.sleep(delay)
    raise RuntimeError(f"couldn't SSH to {host} after {attempts} attempts")


def create(args: argparse.Namespace) -> int:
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
    # Trust the new droplet's Ubuntu host key on first use, but don't record it in ~/.ssh/known_hosts:
    # installing NixOS replaces it.
    with tempfile.TemporaryDirectory() as directory:
        ssh_options = ["-o", "StrictHostKeyChecking=accept-new", "-o", f"UserKnownHostsFile={directory}/known_hosts"]
        wait_for_ssh(host, ssh_options)
        return describe(host, ssh_options, args.output)


def realise(build_host: str, drv: str) -> str:
    [out] = run(["ssh", build_host, "nix-store", "--realise", drv]).split()
    return out


def install(args: argparse.Namespace) -> int:
    build = f"{args.flake}#nixosConfigurations.{json.dumps(args.configuration)}.config.system.build"
    drvs = [run(["nix", "eval", "--raw", f"{build}.{part}.drvPath"]) for part in ("toplevel", "diskoScript")]
    # Build on the builder rather than dispatching to it from here, for the reason deploy.sh gives.
    builder = f"ssh-ng://{args.build_host}"
    run(["nix", "copy", "--derivation", "--to", builder, *drvs])
    toplevel, disko = (realise(args.build_host, drv) for drv in drvs)
    run(["nix", "copy", "--from", builder, toplevel, disko])

    recipient = run(["age-keygen", "-y", str(args.age_key)]).strip()
    with tempfile.TemporaryDirectory() as extra:
        etc = Path(extra) / "etc"
        etc.mkdir()
        key = etc / "age-key.txt"
        shutil.copyfile(args.age_key, key)
        os.chmod(key, 0o600)
        encrypted = subprocess.run(["age", "-r", recipient, str(args.secrets)], capture_output=True, check=True).stdout
        (etc / "secrets.json.age").write_bytes(encrypted)
        os.chmod(etc / "secrets.json.age", 0o600)
        # nixos-anywhere is interactive (it asks to trust the droplet's host key), so it gets the terminal.
        result = subprocess.run(
            ["nixos-anywhere", "--store-paths", disko, toplevel, "--extra-files", extra, args.host]
        )
    if result.returncode != 0:
        return result.returncode
    ip = args.host.split("@")[-1]
    print(f"Installed. The droplet's host key has changed; forget the old one with: ssh-keygen -R {ip}")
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
    install_parser.add_argument("--secrets", type=Path, required=True, help="the plaintext secrets JSON")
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

    args = parser.parse_args()
    match args.command:
        case "create":
            return create(args)
        case "install":
            return install(args)
        case "metadata":
            return describe(args.host, [], args.output)
    raise AssertionError(args.command)


if __name__ == "__main__":
    sys.exit(main())
