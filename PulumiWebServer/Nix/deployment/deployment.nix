# The stage of a server's life: whether it's the live server, or a new one which will become live, or
# one which rehearses a restore and never will.
#
# A new server holds the real data and credentials once it's restored, perhaps with accounts or
# tokens which were revoked after the backup, so until it goes live it admits only SSH from outside.
# That's enforced here for every service: the firewall opens only SSH's ports, and no port is
# forwarded to a container, since forwarded packets never meet the firewall's rules for the host.
# Ports opened, or interfaces trusted, on anything but a container's link would escape that, so a
# configuration with them is refused.
# The modules fence the rest themselves: a server which isn't live takes no backups, orders only
# staging certificates, and its Gitea doesn't mirror.
#
# A rehearsal also has the real data and credentials, but nothing it does may reach anything else.
# The units which would act elsewhere, listed in externalUnits by the modules which define them,
# are masked, so that nothing can start them, by hand or by a restore; and Gitea neither sends mail
# nor delivers webhooks.
{
  config,
  lib,
  ...
}: let
  cfg = config.services.deployment;
  ssh = config.services.openssh;
  fw = config.networking.firewall;
  # The host's end of a container's link, on which the containers reach the host's services.
  containerLink = name: lib.hasPrefix "ve-" name;
  openOutside = lib.attrNames (lib.filterAttrs (name: rules:
    !containerLink name
    && (rules.allowedTCPPorts != [] || rules.allowedUDPPorts != [] || rules.allowedTCPPortRanges != [] || rules.allowedUDPPortRanges != []))
  fw.interfaces);
  trustedOutside = lib.filter (name: name != "lo" && !containerLink name) fw.trustedInterfaces;
  # What reaches the server from outside, after every definition is merged: another mkForce at the
  # fence's priority adds to its lists rather than replacing them.
  sshPorts = lib.optionals ssh.openFirewall ssh.ports;
  admittedOutside =
    lib.subtractLists sshPorts fw.allowedTCPPorts
    ++ fw.allowedUDPPorts
    ++ map builtins.toJSON (fw.allowedTCPPortRanges ++ fw.allowedUDPPortRanges);
  nat = config.networking.nat;
  forwardingContainers = lib.attrNames (lib.filterAttrs (_: c: c.forwardPorts != []) config.containers);
in {
  options.services.deployment = {
    stage = lib.mkOption {
      type = lib.types.enum ["live" "pre-live" "rehearsal"];
      description = lib.mdDoc ''
        - `live`: the server which DNS points at.
        - `pre-live`: a server which will replace the live one, or one which was lost, until DNS
          points at it.
        - `rehearsal`: a server which checks that the backup restores, and which never goes live.

        There's no default, so that every server says which it is.
      '';
    };

    externalUnits = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching ".+\\.service");
      default = [];
      description = lib.mdDoc ''
        Units which act elsewhere under the server's identity or with its credentials: on an
        external account, or towards other machines, as Syncthing does with your devices. A
        rehearsal masks them.
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.stage != "live") {
      assertions = [
        {
          assertion = config.networking.firewall.enable;
          message = "services.deployment.stage: a server which isn't live must have a firewall, which admits only SSH";
        }
        {
          assertion = openOutside == [];
          message = "services.deployment.stage: a server which isn't live admits only SSH, but networking.firewall.interfaces opens ports on ${toString openOutside}";
        }
        {
          assertion = ssh.openFirewall;
          message = "services.deployment.stage: a server which isn't live admits only the ports which SSH opens itself, so services.openssh.openFirewall must be set, or it couldn't be reached";
        }
        {
          assertion = admittedOutside == [];
          message = "services.deployment.stage: a server which isn't live admits only SSH, but its firewall also admits ${toString admittedOutside}";
        }
        {
          assertion = nat.forwardPorts == [] && nat.dmzHost == null && forwardingContainers == [];
          message = "services.deployment.stage: a server which isn't live forwards no port, but networking.nat.forwardPorts, networking.nat.dmzHost or the forwardPorts of ${toString forwardingContainers} forward some";
        }
        {
          assertion = trustedOutside == [];
          message = "services.deployment.stage: a server which isn't live admits only SSH, but networking.firewall.trustedInterfaces trusts ${toString trustedOutside}";
        }
      ];
      networking.firewall.allowedTCPPorts = lib.mkForce sshPorts;
      networking.firewall.allowedTCPPortRanges = lib.mkForce [];
      networking.firewall.allowedUDPPorts = lib.mkForce [];
      networking.firewall.allowedUDPPortRanges = lib.mkForce [];
      networking.nat.forwardPorts = lib.mkForce [];
    })
    (lib.mkIf (cfg.stage == "rehearsal") {
      systemd.services = lib.genAttrs (map (lib.removeSuffix ".service") cfg.externalUnits) (_: {
        enable = false;
      });
    })
  ];
}
