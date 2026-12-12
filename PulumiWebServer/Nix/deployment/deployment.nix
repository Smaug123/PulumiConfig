# The stage of a server's life: whether it's the live server, or a new one which will become live, or
# one which rehearses a restore and never will.
{lib, ...}: {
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
  };
}
