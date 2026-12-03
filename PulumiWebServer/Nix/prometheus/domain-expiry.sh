# shellcheck shell=bash
# No shebang: writeShellApplication supplies one, along with errexit, nounset and pipefail.
#
# Usage: domain-expiry OUTPUT_DIR DOMAIN...
#
# Looks up each domain's expiry date over RDAP and writes it to OUTPUT_DIR/DOMAIN.prom for node
# exporter's textfile collector. A domain's file is replaced only after a successful lookup, so a
# failure leaves the last good value in place; domain_rdap_last_success_timestamp_seconds says how
# stale that value is. (A stale expiry can only understate the time left: renewal moves it later.)
# Exits non-zero if any lookup failed, so the failure shows up in systemd.

out_dir="$1"
shift

if [ ! -d "$out_dir" ]; then
    echo "Output directory $out_dir does not exist" >&2
    exit 2
fi

# Files from domains we no longer monitor would otherwise be served forever.
for file in "$out_dir"/*.prom; do
    [ -e "$file" ] || continue
    configured=false
    for domain in "$@"; do
        if [ "$file" = "$out_dir/$domain.prom" ]; then
            configured=true
        fi
    done
    if [ "$configured" = false ]; then
        echo "Removing $file: not a configured domain" >&2
        rm -f "$file"
    fi
done

bootstrap=$(curl --fail --silent --show-error --max-time 30 https://data.iana.org/rdap/dns.json)

failed=0
for domain in "$@"; do
    # The domain goes into a URL, a file name and a Prometheus label value unescaped.
    if ! [[ "$domain" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]]; then
        echo "Refusing malformed domain name: $domain" >&2
        failed=1
        continue
    fi

    tld="${domain##*.}"
    base=$(jq --raw-output --arg tld "$tld" \
        '[.services[] | select(any(.[0][]; . == $tld)) | .[1][] | select(startswith("https://"))] | first // empty' \
        <<<"$bootstrap")
    if [ -z "$base" ]; then
        echo "No HTTPS RDAP service for .$tld in the IANA bootstrap registry" >&2
        failed=1
        continue
    fi

    if ! response=$(curl --fail --silent --show-error --max-time 30 "${base%/}/domain/$domain"); then
        echo "RDAP lookup of $domain at $base failed" >&2
        failed=1
        continue
    fi

    expiry=$(jq --raw-output '[.events[]? | select(.eventAction == "expiration") | .eventDate] | if length == 1 then .[0] else empty end' <<<"$response")
    if [ -z "$expiry" ]; then
        echo "RDAP response for $domain did not have exactly one expiration event" >&2
        failed=1
        continue
    fi

    if ! expiry_seconds=$(date --date="$expiry" +%s); then
        echo "Could not parse expiry date of $domain: $expiry" >&2
        failed=1
        continue
    fi

    tmp=$(mktemp "$out_dir/.$domain.XXXXXX")
    cat >"$tmp" <<EOF
# HELP domain_expiry_timestamp_seconds When the domain's registration expires, according to RDAP.
# TYPE domain_expiry_timestamp_seconds gauge
domain_expiry_timestamp_seconds{domain="$domain"} $expiry_seconds
# HELP domain_rdap_last_success_timestamp_seconds When RDAP last answered for the domain.
# TYPE domain_rdap_last_success_timestamp_seconds gauge
domain_rdap_last_success_timestamp_seconds{domain="$domain"} $(date +%s)
EOF
    chmod 0644 "$tmp"
    mv "$tmp" "$out_dir/$domain.prom"
    echo "$domain expires at $expiry"
done

exit "$failed"
