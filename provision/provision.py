#!/usr/bin/env python3
"""
Describe a DigitalOcean droplet's network interfaces for the digitalocean-networking NixOS module.

Usage:
    ./provision.py metadata root@203.0.113.7 ~/Documents/GitHub/server-config/droplet.json

DigitalOcean doesn't run DHCP for droplets' public addresses, so a NixOS droplet configures them
statically. This fetches the droplet's metadata over SSH (it's only served to the droplet itself),
checks it, and writes just the interfaces' MAC addresses, addresses, prefix lengths and gateways,
with addresses in canonical form.
"""

import argparse
import ipaddress
import json
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

METADATA_URL = "http://169.254.169.254/metadata/v1.json"
MAC = re.compile(r"[0-9a-f]{2}(:[0-9a-f]{2}){5}")


@dataclass(frozen=True)
class Address:
    """An address with its network's prefix length, and a gateway inside that network; both in
    canonical form."""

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


def parse_address(where: str, version: int, raw: dict[str, Any]) -> Address | list[str]:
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
    if gateway not in interface.network:
        return [f"{where}: the gateway {gateway} is outside the network {interface.network}"]
    return Address(str(interface.ip), interface.network.prefixlen, str(gateway))


def parse_interface(where: str, raw: dict[str, Any]) -> Interface | list[str]:
    errors = []
    mac = str(raw["mac"]).lower()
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


def parse_metadata(metadata: dict[str, Any]) -> Droplet | list[str]:
    interfaces = metadata["interfaces"]
    public = interfaces.get("public", [])
    private = interfaces.get("private", [])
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


# Everything below performs effects.


def fetch_metadata(host: str) -> dict[str, Any]:
    result = subprocess.run(["ssh", host, f"curl -fsS {METADATA_URL}"], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"couldn't fetch the metadata from {host}:\n{result.stderr}")
    metadata: dict[str, Any] = json.loads(result.stdout)
    return metadata


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    metadata = commands.add_parser("metadata", help="describe a running droplet's network interfaces")
    metadata.add_argument("host", help="where to SSH to, such as root@203.0.113.7")
    metadata.add_argument("output", type=Path, help="the file to write, such as droplet.json in the server's flake")
    args = parser.parse_args()

    droplet = parse_metadata(fetch_metadata(args.host))
    if isinstance(droplet, list):
        print("The droplet's metadata isn't as expected:", *droplet, sep="\n  ", file=sys.stderr)
        return 1
    args.output.write_text(json.dumps(droplet_json(droplet), indent=2) + "\n")
    print(f"Wrote {args.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
