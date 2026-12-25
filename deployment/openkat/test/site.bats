#!/usr/bin/env bats
# The routes and response headers of the Caddyfile, served by the pinned Caddy image in the
# throwaway project okt-site on 127.0.0.1:18080 and :18443. Needs docker compose and curl.
#
# The file under test is the release's Caddyfile with one line added: `tls internal` under the
# site name, because Let's Encrypt cannot be used here. Nothing else is changed.

HOST=openkat.open-regels.nl

compose() {
    docker compose -p okt-site -f "$BATS_TEST_DIRNAME/site/compose.yml" "$@"
}

setup_file() {
    dir="$BATS_TEST_DIRNAME/.."
    CADDY_IMAGE=$(grep -o 'caddy:[^ ]*@sha256:[0-9a-f]*' "$dir/compose.yml")
    # Beside the test, not in /tmp, which Docker Desktop does not share.
    SITE_RUN=$(mktemp -d "$BATS_TEST_DIRNAME/site/run.XXXXXX")
    SITE_CADDYFILE="$SITE_RUN/Caddyfile"
    SITE_STATUS="$SITE_RUN/status"
    export CADDY_IMAGE SITE_RUN SITE_CADDYFILE SITE_STATUS

    sed "s/^$HOST {\$/&\n\ttls internal/" "$dir/Caddyfile" > "$SITE_CADDYFILE"
    grep -q 'tls internal' "$SITE_CADDYFILE"

    mkdir "$SITE_STATUS"
    echo '{"result":"fixture"}' > "$SITE_STATUS/deploy-status.json"

    compose up -d --quiet-pull

    # The internal certificate takes a moment.
    for _ in $(seq 30); do
        fetch / -o /dev/null -f && return 0
        sleep 1
    done
    compose logs
    return 1
}

teardown_file() {
    compose down -v
    rm -rf "${SITE_RUN:?}"
}

# fetch <path> [curl option...]: GET over HTTPS as the public host name.
fetch() {
    path=$1
    shift
    curl -sk --max-time 5 --resolve "$HOST:18443:127.0.0.1" "$@" "https://$HOST:18443$path"
}

# headers <path>: the response headers, without carriage returns.
headers() {
    fetch "$1" -D - -o /dev/null | tr -d '\r'
}

# has <name: value>: exactly this line is among $output, the name in any case.
has() {
    grep -qixF -- "$1" <<< "$output" || { echo "missing: $1"; echo "$output"; return 1; }
}

# once <name>: the header occurs one time in $output.
once() {
    [ "$(grep -ci "^$1:" <<< "$output")" -eq 1 ] || { echo "not once: $1"; echo "$output"; return 1; }
}

@test "port 80 answers 404 for any host and redirects nothing" {
    for host in "$HOST" other.example 127.0.0.1; do
        for path in / /deploy-status.json /.well-known/security.txt; do
            run curl -s --max-time 5 -o /dev/null -w '%{http_code} %{redirect_url}' \
                -H "Host: $host" "http://127.0.0.1:18080$path"
            [ "$status" -eq 0 ]
            [ "$output" = "404 " ] || { echo "$host $path: $output"; return 1; }
        done
    done
}

@test "the site proxies to rocky" {
    run fetch /
    [ "$status" -eq 0 ]
    [ "$output" = "rocky" ]
}

@test "the hardening headers are sent" {
    run headers /
    has "Strict-Transport-Security: max-age=31104000"
    has "X-Frame-Options: DENY"
    has "X-Content-Type-Options: nosniff"
    has "Content-Security-Policy: default-src 'self'; object-src 'none'; child-src 'self'; frame-ancestors 'none'; upgrade-insecure-requests; block-all-mixed-content"
    has "X-Permitted-Cross-Domain-Policies: none"
    # Not no-referrer: that makes a browser send `Origin: null` on a form POST, which Django refuses.
    has "Referrer-Policy: same-origin"
    has "Permissions-Policy: accelerometer=(), autoplay=(), camera=(), display-capture=(), document-domain=(), encrypted-media=(), fullscreen=(), geolocation=(), gyroscope=(), magnetometer=(), microphone=(), midi=(), payment=(), picture-in-picture=(), publickey-credentials-get=(), screen-wake-lock=(), sync-xhr=(self), usb=(), web-share=(), xr-spatial-tracking=()"
    has "Cross-Origin-Embedder-Policy: require-corp"
    has "Cross-Origin-Opener-Policy: same-origin"
    has "Cross-Origin-Resource-Policy: same-origin"
    has "Cache-Control: no-store, max-age=0"
    once X-Frame-Options
    once Cache-Control
    run grep -iE '^(server|clear-site-data|expect-ct):' <<< "$output"
    [ "$status" -eq 1 ]
}

@test "rocky's own content security policy stays in force" {
    run headers /
    has "Content-Security-Policy: default-src 'none'"
}

@test "the status file is served with no-store" {
    run fetch /deploy-status.json
    [ "$output" = '{"result":"fixture"}' ]
    run headers /deploy-status.json
    has "Cache-Control: no-store"
    once Cache-Control
    has "X-Content-Type-Options: nosniff"
}

@test "security.txt is served" {
    run fetch /.well-known/security.txt -f
    [ "$status" -eq 0 ]
    has "Canonical: https://$HOST/.well-known/security.txt"
    grep -q '^Contact: ' <<< "$output"
    grep -q '^Expires: ' <<< "$output"
}

@test "no HTTP/3 is advertised" {
    run headers /
    has "X-Frame-Options: DENY"
    run grep -i '^alt-svc:' <<< "$output"
    [ "$status" -eq 1 ]
}

@test "certificates come from Let's Encrypt over HTTP-01 only" {
    # The release's Caddyfile itself, without the test's `tls internal`.
    run docker run --rm -v "$BATS_TEST_DIRNAME/../Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" \
        sh -c 'caddy adapt --config /etc/caddy/Caddyfile 2>/dev/null'
    [ "$status" -eq 0 ]
    [[ "$output" == *'"issuers":[{"challenges":{"tls-alpn":{"disabled":true}},"module":"acme"}]'* ]] ||
        { echo "$output"; return 1; }
}

# Last: it stops the fake rocky, and starts it again.
@test "an error of Caddy's own carries the same headers" {
    compose stop rocky
    run headers /
    compose start rocky
    has "HTTP/2 502 "
    has "Strict-Transport-Security: max-age=31104000"
    has "X-Frame-Options: DENY"
    has "X-Content-Type-Options: nosniff"
    has "Referrer-Policy: same-origin"
    has "Cross-Origin-Opener-Policy: same-origin"
    has "Cache-Control: no-store, max-age=0"
    once X-Frame-Options
    once Content-Security-Policy
    run grep -i '^server:' <<< "$output"
    [ "$status" -eq 1 ]
}
