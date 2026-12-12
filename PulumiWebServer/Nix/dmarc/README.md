# Collect a local Maildir for DMARC review

This optional service copies complete deliveries into a private, flat archive
for the offline [DMARC scanner](https://github.com/Smaug123/dmarc-fsharp).
It is disabled by default. It has no network access, timer or credentials.

## Set up a dedicated source

Arrange for the receiving system to deliver only aggregate reports to a
dedicated [Maildir](https://www.courier-mta.org/maildir.html). Confirm the
address and folder in the private site configuration. The collector reads
`new` and `cur`, ignores dotfiles and never opens `tmp`. Delivery must place
a complete message in `new` atomically. Keep the original delivery key when
moving a file or changing its flags.

Add the following to the site's NixOS configuration after arranging delivery.
The path must be a string. Place the Maildir outside home directories, the
Nix store, Git and the collector's state directory.

```nix
services.dmarc-collection = {
  enable = true;
  maildir = "/srv/dmarc/Maildir";
  retentionDays = 90;
  maxBytes = 512 * 1024 * 1024;
};
```

Grant the `dmarc-collection` group search access through the parent directories,
read and search on `new` and `cur`, and read on existing and future deliveries.
Keep write access with the delivery agent. Use a dedicated folder since the
collector copies every message, regardless of its headers.

## Review a collection

Run the oneshot manually, then inspect the status and run the scanner privately
as the collector user. Substitute the installed scanner path and the actual
policy domain and report address.

```sh
systemctl start dmarc-collection.service
cd /var/lib/dmarc-collection/current
cat collection.json
runuser -u dmarc-collection -- /path/to/dmarc messages example.org reports@example.org
```

`collection.json` records review mode, the last successful UTC collection time,
message count and payload bytes. An empty scan is a success. A failure before
publication leaves the previous archive and time unchanged. Check
`systemctl status dmarc-collection` for failure. Serialize manual review or
backup with collection because the next run retires the previous directory.

No header establishes provenance. Even an apparent local `Authentication-Results`
pass remains unverified. The collector creates no delivery attestations. Keep
the scanner in offline mode until the receiving system's [trust boundary](https://www.rfc-editor.org/rfc/rfc8601.html#section-5)
has been checked, including a test that forged local results are removed and
the actual recipient, receipt time and aligned pass can be bound to the exact
message bytes. Offline output contains private details.

## Retain and restore copies

Each run builds a private replacement under `/var/lib/dmarc-collection` and
switches the relative `current` link atomically. Do not modify the managed
directories. The collector retains copies even when mail disappears upstream.
Expiry uses the original file modification time as a retention hint. This
time is unverified. Confirm that the delivery system preserves it across
flag changes. Only copies expire, on the next successful collection.

The limit applies to the combined message bytes in the new archive. Allow
extra disk space for the previous archive, filesystem overhead and temporary
files. Unchanged copies share storage between generations. A full disk,
an exceeded budget or a reused key with different content aborts the run.
Fix the cause and run the service again. If cleanup fails after publication,
the service logs a warning and retries cleanup on the next run.

For a private backup copy the entire state directory while idle, preserving
permissions, timestamps, ownership and symbolic links. Restore it into an
empty private directory with the same ownership. Check the status, counts
and sample bytes before replaying it. Test restoration and expiry on copies.
No backups or retention changes are made to the source Maildir.
