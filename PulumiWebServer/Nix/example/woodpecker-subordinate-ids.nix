# Woodpecker's rootless Docker maps its containers' users onto a reserved range of host IDs. A
# configuration which would let anything else have part of that range must be refused when it's
# evaluated, rather than deployed with the daemon running on as it was: another user's subordinate
# range, a second range for the daemon's own user, or a host user or group with an ID in it. The
# example, which has none of these, must still evaluate, or the refusals would prove nothing.
{
  lib,
  pkgs,
  example,
}: let
  start = 1879048192;
  evaluates = configuration: (builtins.tryEval configuration.config.system.build.toplevel.drvPath).success;
  with' = module: example.extendModules {modules = [module];};
  intruder = extra: {
    users.users.intruder =
      {
        isSystemUser = true;
        group = "nogroup";
      }
      // extra;
  };
  shared = {
    "another user's subordinate UIDs in the range" = intruder {
      subUidRanges = [
        {
          startUid = start + 100;
          count = 10;
        }
      ];
    };
    "another user's subordinate GIDs in the range" = intruder {
      subGidRanges = [
        {
          startGid = start + 100;
          count = 10;
        }
      ];
    };
    "a second subordinate range for the daemon's user" = {
      users.users.woodpecker-agent.subUidRanges = lib.mkBefore [
        {
          startUid = 100000;
          count = 10;
        }
      ];
    };
    "a host user ID in the range" = intruder {uid = start;};
    "a host group ID in the range" = {users.groups.intruder.gid = start + 1;};
  };
  accepted = lib.attrNames (lib.filterAttrs (_: module: evaluates (with' module)) shared);
in
  if !(evaluates example)
  then throw "the example doesn't evaluate, so its refusals prove nothing"
  else if accepted != []
  then throw "configurations which share Woodpecker's Docker's IDs evaluated: ${lib.concatStringsSep "; " accepted}"
  else pkgs.runCommand "woodpecker-subordinate-ids" {} "touch $out"
