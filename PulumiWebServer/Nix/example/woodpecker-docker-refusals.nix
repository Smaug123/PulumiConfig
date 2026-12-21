# Configurations which Woodpecker's rootless Docker can't honour must be refused when they're
# evaluated, rather than deployed to fail, or to be silently ignored.
#
# The daemon maps its containers' users onto a reserved range of host IDs, so nothing else may
# have part of that range: another user's subordinate range, a second range for the daemon's own
# user, automatic ranges for it (which NixOS adds besides the configured ones), or a host user or
# group with an ID in it.
#
# Without systemd's cgroup driver, which a system service can't use, rootless Docker has no cgroup
# driver at all, so it can't enforce a pipeline step's resource limits, and would run steps
# without them, by whichever of Woodpecker's names for them they're given. A limit of 0, or an
# empty CPU set, is none, so it's allowed. The size of a step's /dev/shm isn't one of those
# limits: it's a mount's size, which Docker sets without cgroups.
#
# The example, which has none of these, must still evaluate, as must the example with what's
# allowed, or the refusals would prove nothing.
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
  refused = {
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
    "automatic subordinate ranges for the daemon's user" = {
      users.users.woodpecker-agent.autoSubUidGidRange = true;
    };
    "a host user ID in the range" = intruder {uid = start;};
    "a host group ID in the range" = {users.groups.intruder.gid = start + 1;};
    "a step memory limit, which Docker can't enforce" = {
      services.woodpecker-agents.agents.docker-agent.environment.WOODPECKER_BACKEND_DOCKER_LIMIT_MEM = "1073741824";
    };
    "a step memory limit by Woodpecker's older name" = {
      services.woodpecker-agents.agents.docker-agent.environment.WOODPECKER_LIMIT_MEM = "1073741824";
    };
    "a step CPU set of 0, which is the first CPU" = {
      services.woodpecker-agents.agents.docker-agent.environment.WOODPECKER_BACKEND_DOCKER_LIMIT_CPU_SET = "0";
    };
  };
  allowed = {
    "a step's /dev/shm size" = {
      services.woodpecker-agents.agents.docker-agent.environment.WOODPECKER_BACKEND_DOCKER_LIMIT_SHM_SIZE = "268435456";
    };
    "a step memory limit of 0, which is none" = {
      services.woodpecker-agents.agents.docker-agent.environment.WOODPECKER_BACKEND_DOCKER_LIMIT_MEM = "0";
    };
    "an empty step CPU set, which is none" = {
      services.woodpecker-agents.agents.docker-agent.environment.WOODPECKER_LIMIT_CPU_SET = "";
    };
  };
  accepted = lib.attrNames (lib.filterAttrs (_: module: evaluates (with' module)) refused);
  rejected = lib.attrNames (lib.filterAttrs (_: module: !(evaluates (with' module))) allowed);
in
  if !(evaluates example)
  then throw "the example doesn't evaluate, so its refusals prove nothing"
  else if accepted ++ rejected != []
  then throw "configurations which Woodpecker's Docker can't honour evaluated: [${lib.concatStringsSep "; " accepted}]; ones it can didn't: [${lib.concatStringsSep "; " rejected}]"
  else pkgs.runCommand "woodpecker-docker-refusals" {} "touch $out"
