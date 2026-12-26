#!/usr/bin/env bats
# Checks on what `docker compose config` makes of compose.yml. Needs docker compose and jq.
# Nothing is started or pulled.

# The names of the VM-only settings in /opt/openkat/.env.
KEYS="POSTGRES_PASSWORD RABBITMQ_DEFAULT_USER RABBITMQ_DEFAULT_PASS QUEUE_URI BYTES_USERNAME BYTES_PASSWORD \
SECRET_KEY ROCKY_DB_PASSWORD KATALOGUS_DB_PASSWORD KATALOGUS_DB_URI BYTES_SECRET BYTES_DB_PASSWORD BYTES_DB_URI \
SCHEDULER_DB_PASSWORD SCHEDULER_DB_URI"

setup() {
    DIR="$BATS_TEST_DIRNAME/.."
    FIXTURE="$BATS_TEST_TMPDIR/env"
    for key in $KEYS; do
        # A variable in the caller's shell would win over --env-file.
        unset "$key"
        printf '%s=dummy-%s\n' "$key" "$key"
    done > "$FIXTURE"
}

config() {
    docker compose -p openkat -f "$DIR/compose.yml" --env-file "$FIXTURE" config --format json
}

# holds <jq filter>: the filter is true for the rendered configuration.
holds() {
    config > "$BATS_TEST_TMPDIR/config.json" || return 1
    jq -e "$1" "$BATS_TEST_TMPDIR/config.json"
}

@test "every image is pinned by tag and digest" {
    holds '[.services[].image] | length > 0 and all(test("^[^@]+:[^@]+@sha256:[0-9a-f]{64}$"))'
}

@test "the five OpenKAT images share one version" {
    holds '[.services[].image | select(test("/openkat-")) | split("@")[0] | split(":")]
        | (map(.[0]) | unique | length == 5) and (map(.[1]) | unique == ["v1.23.0"])'
}

@test "only rocky and caddy publish ports" {
    holds '[.services | to_entries[] | select(.value.ports) | .key] | sort == ["caddy", "rocky"]'
    holds '[.services.rocky.ports[] | [.host_ip, .published, .target]] == [["127.0.0.1", "8000", 8000]]'
    holds '[.services.caddy.ports[] | [.host_ip, .published, .target]] | sort == [[null, "443", 443], [null, "80", 80]]'
}

@test "the settings that make it production are in the file" {
    holds '.services.rocky.environment
        | .DEBUG == "False" and .TWOFACTOR_ENABLED == "True"
          and .DJANGO_ALLOWED_HOSTS == "openkat.open-regels.nl"
          and .DJANGO_CSRF_TRUSTED_ORIGINS == "https://openkat.open-regels.nl"'
}

@test "a missing secret stops compose" {
    sed -i '/^POSTGRES_PASSWORD=/d' "$FIXTURE"
    run config
    [ "$status" -ne 0 ]
    [[ "$output" == *"POSTGRES_PASSWORD missing from /opt/openkat/.env"* ]]
}

@test "an empty secret stops compose" {
    sed -i 's/^POSTGRES_PASSWORD=.*/POSTGRES_PASSWORD=/' "$FIXTURE"
    run config
    [ "$status" -ne 0 ]
    [[ "$output" == *"POSTGRES_PASSWORD missing from /opt/openkat/.env"* ]]
}

@test "every secret is required" {
    cp "$FIXTURE" "$BATS_TEST_TMPDIR/all"
    for key in $KEYS; do
        sed "/^$key=/d" "$BATS_TEST_TMPDIR/all" > "$FIXTURE"
        run config
        [ "$status" -ne 0 ] || { echo "$key is not required"; return 1; }
        [[ "$output" == *"$key missing from"* ]] || { echo "$output"; return 1; }
    done
}

@test ".env.example names every setting and holds no value" {
    run grep -v -e '^#' -e '^$' "$DIR/.env.example"
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | sort)" = "$(for key in $KEYS; do echo "$key="; done | sort)" ]
}

@test "every service has a memory limit equal to its swap limit" {
    holds '[.services[] | .mem_limit != null and .mem_limit == .memswap_limit] | length > 0 and all'
    holds '[.services[].mem_limit | tonumber] | add < 14 * 1024 * 1024 * 1024'
}

@test "every service restarts and caps its logs" {
    holds '[.services[] | .restart == "unless-stopped" and .logging.driver == "json-file"
            and .logging.options == {"max-file": "3", "max-size": "10m"}] | length > 0 and all'
}

@test "the boefje network is openkat_boefjes" {
    holds '.networks.boefjes.name == "openkat_boefjes"'
    holds '.services.boefje.environment.BOEFJES_DOCKER_NETWORK == "openkat_boefjes"'
    holds '.services.boefje.networks | has("boefjes")'
}

@test "postgres creates a login and a database for each application" {
    holds '.services.postgres.environment.APPS == "ROCKY BYTES KATALOGUS SCHEDULER"'
    holds '[.services.postgres.configs[] | .target] == ["/docker-entrypoint-initdb.d/init-user-db.sh"]'
    holds '.configs["init-user-db"].content | contains("CREATE DATABASE") and contains("OWNER TO")'
}

@test "the health checks are in place" {
    holds '[.services | to_entries[] | select(.value.healthcheck) | .key] | sort
        == ["bytes", "katalogus", "octopoes_api", "postgres", "rabbitmq", "rocky", "scheduler"]'
    holds '.services.rocky.healthcheck.test | join(" ")
        | contains("Host: openkat.open-regels.nl") and contains("%{http_code}") and endswith("= 200")'
}

@test "caddy waits for a healthy rocky" {
    holds '.services.caddy.depends_on.rocky.condition == "service_healthy"'
}
