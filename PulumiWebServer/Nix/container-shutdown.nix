# Gives every container longer to shut down than a service in it has to stop. Otherwise the host
# kills a container just as the systemd inside it gives up on a service which won't stop, and a
# container which was killed leaves a mount behind, on which its next start fails.
{
  config,
  lib,
  ...
}: {
  systemd.services = lib.mapAttrs' (container: _:
    lib.nameValuePair "container@${container}" {
      # systemd's default, which the containers have, is 90 seconds for a service to stop, and as long
      # again to die if it's aborted, as Gitea is. This leaves a minute for the rest of the container.
      serviceConfig.TimeoutStopSec = "4min";
    })
  config.containers;
}
