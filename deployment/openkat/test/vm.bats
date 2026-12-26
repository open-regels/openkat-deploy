#!/usr/bin/env bats
# Tests for deployment/openkat/vm/: the scripts that owner.sh sends to the VM with
# `az vm run-command`. OKAT_PREFIX puts every path under a temporary directory and
# keeps the caller's PATH, so docker is a stub; OKAT_USER is the user that stands
# in for openkat. Every other program runs through a wrapper that writes its
# arguments to argv.log, so a password in an argument is seen.
#
# Runs without root. CI runs it as root, where the switch to the other user is a
# real one: then OKAT_USER is openkat when that user exists, else nobody.
# Some tests need docker compose and jq. Nothing is started or pulled.
# The passwords below are made up for these tests.
# shellcheck disable=SC2016,SC2030,SC2031

setup_file() {
    export WRAP="$BATS_FILE_TMPDIR/wrap"
    mkdir "$WRAP"
    printf '%s\n' \
        '#!/bin/sh' \
        'name=${0##*/}' \
        'printf '\''%s\n'\'' "$name $*" >>"${0%/wrap/*}/argv.log"' \
        'case $name in jq | stat | flock | tail) /usr/bin/tr '\''\0'\'' '\''\n'\'' <"/proc/$$/environ" >>"${0%/wrap/*}/env.log" ;; esac' \
        'for dir in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do' \
        '    if [ -x "$dir/$name" ]; then exec "$dir/$name" "$@"; fi' \
        'done' \
        'exit 127' >"$BATS_FILE_TMPDIR/wrapper"
    chmod 755 "$BATS_FILE_TMPDIR/wrapper"
    local name
    for name in awk cat chmod chown cut date docker-compose env flock getent grep head id jq ln mktemp mv openssl \
        rm sed setpriv sh stat tail timeout tr wc; do
        ln -s "$BATS_FILE_TMPDIR/wrapper" "$WRAP/$name"
    done
}

setup() {
    VM="$BATS_TEST_DIRNAME/../vm"
    DIR="$BATS_TEST_DIRNAME/.."
    export OKAT_PREFIX="$BATS_TEST_TMPDIR/prefix"
    ROOT="$OKAT_PREFIX/opt/openkat"
    BIN="$BATS_TEST_TMPDIR/bin"
    LOG="$BATS_TEST_TMPDIR/log"
    ARGV="$BATS_FILE_TMPDIR/argv.log"
    mkdir -p "$ROOT" "$BIN" "$LOG"
    : >"$ARGV"
    ENVLOG="$BATS_FILE_TMPDIR/env.log"
    : >"$ENVLOG"

    if [ "$(id -u)" -ne 0 ]; then
        OKAT_USER=$(id -un)
    elif id openkat >/dev/null 2>&1; then
        OKAT_USER=openkat
    else
        OKAT_USER=nobody
    fi
    export OKAT_USER
    if [ "$(id -u)" -eq 0 ]; then
        # The other user has to reach the stub and write its logs.
        chmod 755 "$BATS_RUN_TMPDIR" "${BATS_SUITE_TMPDIR:-$BATS_RUN_TMPDIR}" \
            "$BATS_FILE_TMPDIR" "$BATS_TEST_TMPDIR" "${BATS_TEST_TMPDIR%/*}"
        chmod 666 "$ARGV" "$ENVLOG"
        chmod 777 "$LOG"
        chown "$OKAT_USER" "$ROOT"
    fi

    PW='Fake+pw/not_a_real-one=0123456789'
    EMAIL='owner@example.invalid'
    NAME='Test Owner'
    stub_docker
}

# docker: records its arguments, environment, user and the arguments of every
# process above it; prints log/output and exits with log/rc.
stub_docker() {
    printf '%s\n' \
        '#!/bin/sh' \
        'log=${0%/bin/docker}/log' \
        'tr '\''\0'\'' '\''\n'\'' <"/proc/$$/environ" >"$log/env"' \
        'printf '\''%s\n'\'' "$@" >"$log/argv"' \
        'printf '\''%s:%s\n'\'' "$(id -un)" "$(id -Gn)" >"$log/id"' \
        'pwd >"$log/pwd"' \
        'p=$$' \
        'while [ "$p" -gt 1 ]; do' \
        '    tr '\''\0'\'' '\'' '\'' <"/proc/$p/cmdline"' \
        '    echo' \
        '    p=$(sed -n '\''s/^PPid:[[:space:]]*//p'\'' "/proc/$p/status")' \
        'done >"$log/cmdlines"' \
        'if [ -f "$log/output" ]; then cat "$log/output"; fi' \
        'if [ -f "$log/rc" ]; then exit "$(cat "$log/rc")"; fi' >"$BIN/docker"
    chmod 755 "$BIN/docker"
}

vm() { # vm <script>
    PATH="$BIN:$WRAP:$PATH" sh "$VM/$1"
}

last_line() { printf '%s\n' "$output" | tail -n 1; }

no_done() { ! printf '%s\n' "$output" | grep -qx DONE; }

keys() { sed -n 's/^\([A-Z_]*\)=.*/\1/p' "$DIR/.env.example"; }

value() { sed -n "s/^$1=//p" "$ROOT/.env"; }

mode_owner() { stat -c '%a %U' "$1"; }

no_leftovers() { [ -z "$(find "$ROOT" -name '.env.tmp.*' -o -name 'hold.tmp.*')" ]; }

# The directory gets an owner that stat reports, and chown only records, so the
# change of owner is seen also without root.
stub_owner() {
    printf '%s\n' \
        '#!/bin/sh' \
        'if [ "$1 $2" = "-c %u:%g" ]; then echo 4242:4343; else exec /usr/bin/stat "$@"; fi' >"$BIN/stat"
    printf '%s\n' \
        '#!/bin/sh' \
        'printf '\''%s\n'\'' "$*" >>"${0%/bin/chown}/log/chown"' >"$BIN/chown"
    chmod 755 "$BIN/stat" "$BIN/chown"
}

# --- secrets.sh

@test "secrets.sh writes every key of .env.example, 0600, and ends with DONE" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    [ "$(last_line)" = DONE ]
    [ "$(mode_owner "$ROOT/.env")" = "600 $OKAT_USER" ]
    [ "$(keys | wc -l)" -eq 15 ]
    [ "$(sed -n 's/^\([A-Z_]*\)=.*/\1/p' "$ROOT/.env" | sort)" = "$(keys | sort)" ]
    local key
    for key in $(keys); do
        [ -n "$(value "$key")" ] || { echo "$key is empty"; return 1; }
    done
    no_leftovers
}

@test "secrets.sh makes each secret its own 50 hex characters" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    local key all=""
    for key in POSTGRES_PASSWORD RABBITMQ_DEFAULT_PASS BYTES_PASSWORD BYTES_SECRET SECRET_KEY \
        ROCKY_DB_PASSWORD KATALOGUS_DB_PASSWORD BYTES_DB_PASSWORD SCHEDULER_DB_PASSWORD; do
        [[ "$(value "$key")" =~ ^[0-9a-f]{50}$ ]] || { echo "$key"; return 1; }
        all="$all$(value "$key")
"
    done
    [ "$(printf '%s' "$all" | sort -u | wc -l)" -eq 9 ]
    grep -qx 'openssl rand -hex 25' "$ARGV"
}

# The reconciler and the back-up replace every .env value in what they publish.
@test "no value in .env is a word that the status or the release also uses" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    local key
    for key in $(keys); do
        run grep -rqF "$(value "$key")" "$DIR/compose.yml" "$DIR/reconciler/reconcile.sh" "$DIR/backup/backup.sh"
        [ "$status" -eq 1 ] || { echo "the value of $key appears in the release or the scripts"; return 1; }
    done
}

@test "the generated .env works with compose.yml, and every URI matches its login" {
    docker compose version >/dev/null 2>&1 || skip "needs docker compose"
    run vm secrets.sh
    [ "$status" -eq 0 ]
    local key
    for key in $(keys); do unset "$key"; done
    docker compose -p openkat -f "$DIR/compose.yml" --env-file "$ROOT/.env" config --format json \
        >"$BATS_TEST_TMPDIR/config.json"
    jq -e '
        .services.rabbitmq.environment as $q
        | .services.postgres.environment as $pg
        | .services.rocky.environment as $e
        | $e.QUEUE_URI == "amqp://\($q.RABBITMQ_DEFAULT_USER):\($q.RABBITMQ_DEFAULT_PASS)@rabbitmq:5672/\($q.RABBITMQ_DEFAULT_VHOST)"
          and ([("KATALOGUS", "BYTES", "SCHEDULER") as $a
                | $e["\($a)_DB_URI"] == "postgresql://\($pg["\($a)_DB_USER"]):\($pg["\($a)_DB_PASSWORD"])@postgres:5432/\($pg["\($a)_DB"])"
                  and $e["\($a)_DB_PASSWORD"] == $pg["\($a)_DB_PASSWORD"]] | all)
          and $e.ROCKY_DB_PASSWORD == $pg.ROCKY_DB_PASSWORD
          and $e.ROCKY_DB_USER == $pg.ROCKY_DB_USER and $e.ROCKY_DB_HOST == "postgres" and $e.ROCKY_DB_PORT == "5432"
          and .services.bytes.environment.BYTES_PASSWORD == $e.BYTES_PASSWORD' "$BATS_TEST_TMPDIR/config.json"
    # Nothing was changed on the way: what compose passes on is what the file says.
    [ "$(jq -r .services.rocky.environment.SECRET_KEY "$BATS_TEST_TMPDIR/config.json")" = "$(value SECRET_KEY)" ]
}

@test "no value of .env appears in secrets.sh's output or in an argument" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    local key
    for key in $(keys); do
        [[ "$output" != *"$(value "$key")"* ]] || { echo "$key is in the output"; return 1; }
        if grep -qF "$(value "$key")" "$ARGV"; then echo "$key is in an argument"; return 1; fi
    done
}

@test "secrets.sh says that the hold file stays, and leaves it" {
    echo 'waiting for secrets' >"$ROOT/hold"
    run vm secrets.sh
    [ "$status" -eq 0 ]
    [[ "$output" == *"HOLD_ACTION=release"* ]]
    [ "$(cat "$ROOT/hold")" = 'waiting for secrets' ]
}

@test "secrets.sh leaves an existing .env alone" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    cp -p "$ROOT/.env" "$BATS_TEST_TMPDIR/first"
    local before
    before=$(stat -c '%a %U %Y %i' "$ROOT/.env")
    run vm secrets.sh
    [ "$status" -eq 0 ]
    [[ "$output" == *"exists"*"nothing changed"* ]]
    [ "$(last_line)" = DONE ]
    cmp "$ROOT/.env" "$BATS_TEST_TMPDIR/first"
    [ "$(stat -c '%a %U %Y %i' "$ROOT/.env")" = "$before" ]
}

@test "secrets.sh names the missing and empty keys of an incomplete .env, without values" {
    printf 'POSTGRES_PASSWORD=fake-kept-value\nSECRET_KEY=\nBYTES_SECRET=""\n' >"$ROOT/.env"
    chown "$OKAT_USER" "$ROOT/.env"
    cp "$ROOT/.env" "$BATS_TEST_TMPDIR/first"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    no_done
    [[ "$output" == *SECRET_KEY* && "$output" == *BYTES_SECRET* && "$output" == *QUEUE_URI* ]]
    [[ "$output" != *POSTGRES_PASSWORD* && "$output" != *fake-kept-value* ]]
    cmp "$ROOT/.env" "$BATS_TEST_TMPDIR/first"
    no_leftovers
}

@test "secrets.sh leaves an empty .env alone and fails" {
    : >"$ROOT/.env"
    chown "$OKAT_USER" "$ROOT/.env"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    no_done
    [[ "$output" == *POSTGRES_PASSWORD* ]]
    [ ! -s "$ROOT/.env" ]
}

@test "secrets.sh refuses a .env that is a symlink" {
    ln -s "$BATS_TEST_TMPDIR/elsewhere" "$ROOT/.env"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    no_done
    [[ "$output" == *symlink* ]]
    [ ! -e "$BATS_TEST_TMPDIR/elsewhere" ]
    [ -L "$ROOT/.env" ]
}

@test "secrets.sh leaves no .env and no temporary file when it fails halfway" {
    # openssl works a few times, then does not.
    printf '%s\n' \
        '#!/bin/sh' \
        'log=${0%/bin/openssl}/log' \
        'echo x >>"$log/openssl"' \
        '[ "$(wc -l <"$log/openssl")" -lt 5 ] || exit 1' \
        'printf '\''%050d\n'\'' 1' >"$BIN/openssl"
    chmod 755 "$BIN/openssl"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    no_done
    [ ! -e "$ROOT/.env" ]
    no_leftovers
}

@test "secrets.sh refuses an openssl answer that is not 50 hex characters" {
    printf '#!/bin/sh\necho\n' >"$BIN/openssl"
    chmod 755 "$BIN/openssl"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    [ ! -e "$ROOT/.env" ]
}

@test "secrets.sh removes a temporary file that a killed run left" {
    echo 'POSTGRES_PASSWORD=fake' >"$ROOT/.env.tmp.abc123"
    run vm secrets.sh
    [ "$status" -eq 0 ]
    no_leftovers
}

@test "secrets.sh gives .env the owner of /opt/openkat before it has its name" {
    stub_owner
    run vm secrets.sh
    [ "$status" -eq 0 ]
    grep -qx "4242:4343 $ROOT/\.env\.tmp\.[A-Za-z0-9]*" "$LOG/chown"
}

# openssl makes an .env under the script's feet, as another writer would.
@test "secrets.sh does not overwrite a .env that appears while it runs" {
    printf '%s\n' \
        '#!/bin/sh' \
        'echo "POSTGRES_PASSWORD=fake-written-meanwhile" >"${0%/bin/openssl}/prefix/opt/openkat/.env"' \
        'printf '\''%050d\n'\'' 1' >"$BIN/openssl"
    chmod 755 "$BIN/openssl"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    no_done
    [ "$(cat "$ROOT/.env")" = POSTGRES_PASSWORD=fake-written-meanwhile ]
    no_leftovers
}

@test "secrets.sh refuses an existing .env that others can read" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    chmod 0640 "$ROOT/.env"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    no_done
    [[ "$output" == *0640*install.sh* || "$output" == *640*install.sh* ]]
    [ "$(stat -c %a "$ROOT/.env")" = 640 ]
}

@test "secrets.sh counts a value of only whitespace as empty" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    sed -i -e 's/^SECRET_KEY=.*/SECRET_KEY=   /' -e 's/^BYTES_SECRET=.*/BYTES_SECRET="  "/' \
        -e "s/^QUEUE_URI=.*/QUEUE_URI=' \t'/" "$ROOT/.env"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    no_done
    [[ "$output" == *SECRET_KEY* && "$output" == *BYTES_SECRET* && "$output" == *QUEUE_URI* ]]
    [[ "$output" != *POSTGRES_PASSWORD* ]]
}

@test "secrets.sh removes leftovers also when .env exists" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    cp "$ROOT/.env" "$ROOT/.env.tmp.abc123"
    run vm secrets.sh
    [ "$status" -eq 0 ]
    no_leftovers
}

@test "secrets.sh leaves the files of a run that is in progress" {
    echo 'POSTGRES_PASSWORD=fake' >"$ROOT/.env.tmp.abc123"
    (flock 8 && exec sleep 20) 8<"$ROOT" 3>&- &
    local holder=$!
    sleep 0.5
    run vm secrets.sh
    kill "$holder"
    [ "$status" -ne 0 ]
    no_done
    [[ "$output" == *busy* ]]
    [ -e "$ROOT/.env.tmp.abc123" ]
    [ ! -e "$ROOT/.env" ]
}

@test "secrets.sh makes no passwords for a PostgreSQL that has its own already" {
    printf '%s\n' openkat_bytes-data openkat_postgres-data >"$LOG/output"
    run vm secrets.sh
    [ "$status" -eq 1 ]
    no_done
    [ ! -e "$ROOT/.env" ]
    no_leftovers
    [[ "$output" == *'openkat_postgres-data'*'Nothing written'*'"The old disk on a new VM"'* ]]
    [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
    # Nothing was made, not even in memory.
    if grep -q '^openssl' "$ARGV"; then false; fi
}

@test "secrets.sh takes no other volume for that of PostgreSQL" {
    printf '%s\n' okt_openkat_postgres-data openkat_postgres-data-old openkat_postgresXdata >"$LOG/output"
    run vm secrets.sh
    [ "$status" -eq 0 ]
    [ "$(last_line)" = DONE ]
    [ -s "$ROOT/.env" ]
    # Only a question, and one that ends.
    grep -qx 'timeout -k 10 60 docker volume ls -q' "$ARGV"
}

@test "secrets.sh writes nothing when docker does not answer, or is not there" {
    echo 1 >"$LOG/rc"
    echo 'Cannot connect to the Docker daemon' >"$LOG/output"
    run vm secrets.sh
    [ "$status" -eq 1 ]
    no_done
    [ ! -e "$ROOT/.env" ]
    [[ "$output" == *'docker does not answer'*'Nothing written'* ]]
    [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
    # A list that breaks off is no answer either.
    echo openkat_bytes-data >"$LOG/output"
    run vm secrets.sh
    [ "$status" -eq 1 ]
    [ ! -e "$ROOT/.env" ]
    rm "$BIN/docker"
    # Without the PATH of this computer, which can have a docker.
    PATH="$BIN:$WRAP" run sh "$VM/secrets.sh"
    [ "$status" -eq 1 ]
    no_done
    [ ! -e "$ROOT/.env" ]
    [[ "$output" == *'docker does not answer'* ]]
}

@test "secrets.sh asks docker nothing when .env exists" {
    run vm secrets.sh
    [ "$status" -eq 0 ]
    echo 1 >"$LOG/rc"
    : >"$ARGV"
    run vm secrets.sh
    [ "$status" -eq 0 ]
    [ "$(last_line)" = DONE ]
    if grep -q docker "$ARGV"; then false; fi
}

@test "secrets.sh refuses without /opt/openkat" {
    rmdir "$ROOT"
    run vm secrets.sh
    [ "$status" -ne 0 ]
    [[ "$output" == *install.sh* ]]
}

@test "secrets.sh refuses when /opt/openkat does not belong to openkat" {
    export OKAT_USER=someone-else
    run vm secrets.sh
    [ "$status" -ne 0 ]
    [[ "$output" == *install.sh* ]]
    [ ! -e "$ROOT/.env" ]
}

@test "the scripts refuse to run without root when there is no prefix" {
    [ "$(id -u)" -ne 0 ] || skip "as root they would run"
    unset OKAT_PREFIX
    local script
    for script in secrets.sh superuser.sh hold.sh; do
        run sh "$VM/$script"
        [ "$status" -ne 0 ]
        [[ "$output" == *"run as root"* ]] || { echo "$script: $output"; return 1; }
    done
}

# --- superuser.sh

running() { # a VM on which a release runs
    printf '{"state":"%s"}\n' "${1:-running}" >"$ROOT/state.json"
    : >"$ROOT/reconcile.lock"
}

superuser() {
    SUPERUSER_EMAIL=$EMAIL SUPERUSER_NAME=$NAME SUPERUSER_PASSWORD=$PW vm superuser.sh
}

refused() { # refused: superuser.sh failed and never called docker
    [ "$status" -ne 0 ] && no_done && [ ! -e "$LOG/argv" ]
}

@test "superuser.sh runs createsuperuser in rocky and ends with DONE" {
    running
    echo 'Superuser created successfully.' >"$LOG/output"
    run superuser
    [ "$status" -eq 0 ]
    [ "$(last_line)" = DONE ]
    [ "${#lines[@]}" -eq 2 ]
    [ "${lines[0]}" = "superuser: the account was created" ]
    printf '%s\n' compose -p openkat -f "$ROOT/current/compose.yml" --env-file "$ROOT/.env" \
        exec -T -e DJANGO_SUPERUSER_PASSWORD rocky python3 manage.py createsuperuser --noinput \
        --email "$EMAIL" --full_name "$NAME" >"$BATS_TEST_TMPDIR/expected"
    diff "$BATS_TEST_TMPDIR/expected" "$LOG/argv"
    [ "$(cat "$LOG/pwd")" = / ]
}

@test "superuser.sh never puts the password in an argument" {
    running
    run superuser
    [ "$status" -eq 0 ]
    grep -qx "DJANGO_SUPERUSER_PASSWORD=$PW" "$LOG/env"
    grep -q createsuperuser "$ARGV"
    run grep -F "$PW" "$ARGV" "$LOG/argv" "$LOG/cmdlines"
    [ "$status" -eq 1 ]
    run grep -rF "$PW" "$ROOT"
    [ "$status" -eq 1 ]
}

@test "superuser.sh gives docker openkat's user and no other variable than it needs" {
    running
    export POSTGRES_PASSWORD=fake-from-the-shell UNRELATED_SECRET=fake DJANGO_SUPERUSER_EMAIL=fake
    run superuser
    [ "$status" -eq 0 ]
    [ "$(sed -n 's/=.*//p' "$LOG/env" | grep -vx PWD | sort | tr '\n' ' ')" = \
        "DJANGO_SUPERUSER_PASSWORD HOME PATH " ]
    grep -qx "HOME=$(getent passwd "$OKAT_USER" | cut -d: -f6)" "$LOG/env"
    [[ "$(cat "$LOG/id")" == "$OKAT_USER:"* ]]
    [ "$(id -u)" -ne 0 ] || [ "$(cat "$LOG/id")" = "$OKAT_USER:$(id -Gn "$OKAT_USER")" ]
}

@test "superuser.sh never prints the password, also when the command does" {
    running
    printf 'Traceback\n  password=%s\nboom %s %s\n' "$PW" "$PW" "$PW" >"$LOG/output"
    echo 1 >"$LOG/rc"
    run superuser
    [ "$status" -ne 0 ]
    no_done
    [[ "$output" != *"$PW"* ]]
    [[ "$output" == *"[redacted]"* ]]
}

@test "superuser.sh keeps its output short" {
    running
    local i
    for i in $(seq 500); do echo "a long line of log number $i ............................"; done >"$LOG/output"
    echo 1 >"$LOG/rc"
    run superuser
    [ "$status" -ne 0 ]
    [ "${#output}" -lt 3000 ]
    [[ "$output" == *"number 500"* ]]
}

@test "superuser.sh shows nothing of the command's output when it works" {
    running
    EMAIL=Product.Owner@Example.invalid
    echo 'KATUser product.owner@example.invalid created object=product.owner@example.invalid' >"$LOG/output"
    run superuser
    [ "$status" -eq 0 ]
    [ "$output" = "superuser: the account was created
DONE" ]
}

@test "superuser.sh redacts the address and the name in any case when the command fails" {
    running
    EMAIL=Product.Owner@Example.invalid
    NAME='Test Owner'
    printf '%s\n' 'KATUser product.owner@example.invalid created' 'Key (email)=(PRODUCT.OWNER@EXAMPLE.INVALID)' \
        "for $EMAIL, name TEST owner, $NAME, password $PW" >"$LOG/output"
    echo 1 >"$LOG/rc"
    run superuser
    [ "$status" -ne 0 ]
    no_done
    [[ "${output,,}" != *product.owner* && "${output,,}" != *"test owner"* && "$output" != *"$PW"* ]]
    [[ "$output" == *"KATUser [redacted] created"* ]]
    [[ "$output" == *"name [redacted], [redacted], password [redacted]"* ]]
}

@test "superuser.sh leaves no part of a name that holds the address, or the other way round" {
    running
    EMAIL=owner@example.invalid
    NAME='Secretive owner@example.invalid Person'
    printf '%s\n' "made $NAME" "for $EMAIL" >"$LOG/output"
    echo 1 >"$LOG/rc"
    run superuser
    [ "$status" -ne 0 ]
    [ "${lines[0]}" = 'made [redacted]' ] || { echo "$output"; return 1; }
    [ "${lines[1]}" = 'for [redacted]' ]
    NAME=Owner
    run superuser
    [ "${lines[1]}" = 'for [redacted]' ] || { echo "$output"; return 1; }
}

# A name that is part of the word "redacted" must not loop.
@test "superuser.sh redacts a name that is part of the replacement" {
    running
    NAME=act
    echo 'an act, then ACT' >"$LOG/output"
    echo 1 >"$LOG/rc"
    run superuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"an [redacted], then [redacted]"* ]]
}

@test "superuser.sh says after a time-out that the account may exist" {
    running
    local code
    # Cut off in the middle of the password: half a value is not recognised.
    printf 'started\npassword %s' "${PW:0:12}" >"$LOG/output"
    for code in 124 137; do
        echo "$code" >"$LOG/rc"
        run superuser
        [ "$status" -ne 0 ]
        no_done
        [ "${#lines[@]}" -eq 1 ] || { echo "$output"; return 1; }
        [[ "$output" != *"${PW:0:12}"* && "$output" != *started* ]]
        [[ "$output" == *"may exist"* ]] || { echo "$output"; return 1; }
    done
}

@test "superuser.sh gives the password to no other program's environment" {
    running
    run superuser
    [ "$status" -eq 0 ]
    local name
    for name in jq stat flock; do grep -q "^$name " "$ARGV" || { echo "$name did not run"; return 1; }; done
    grep -q '^PATH=' "$ENVLOG"
    run grep -F "$PW" "$ENVLOG"
    [ "$status" -eq 1 ]
}

# A shell keeps a variable it got from the environment exported.
@test "superuser.sh does not export the command's output, also when the caller exports out" {
    running
    export out=x
    echo "password $PW" >"$LOG/output"
    echo 1 >"$LOG/rc"
    run superuser
    unset out
    [ "$status" -ne 0 ]
    grep -q '^tail ' "$ARGV"
    run grep -F "$PW" "$ENVLOG"
    [ "$status" -eq 1 ]
}

@test "superuser.sh works when the caller exports the names of its own variables" {
    running
    export root=x user=x home=x email=x name=x password=x lock=x state=x out=x rc=x p=x v=x
    run superuser
    unset root user home email name password lock state out rc p v
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qx "$EMAIL" "$LOG/argv"
    grep -qx "$ROOT/.env" "$LOG/argv"
    grep -qx "DJANGO_SUPERUSER_PASSWORD=$PW" "$LOG/env"
    [ "$(sed -n 's/=.*//p' "$LOG/env" | grep -vx PWD | sort | tr '\n' ' ')" = \
        "DJANGO_SUPERUSER_PASSWORD HOME PATH " ]
}

@test "superuser.sh says when the user already exists" {
    running
    echo 'CommandError: Error: That email is already taken.' >"$LOG/output"
    echo 1 >"$LOG/rc"
    run superuser
    [ "$status" -ne 0 ]
    no_done
    [[ "$output" == *"already exists"* ]]
}

@test "superuser.sh refuses a short password" {
    running
    PW=fake-password-of-23-cha
    [ "${#PW}" -eq 23 ]
    run superuser
    refused
    [[ "$output" == *"24 characters"* ]]
    [[ "$output" != *"$PW"* ]]
    PW=fake-password-of-24-char
    [ "${#PW}" -eq 24 ]
    run superuser
    [ "$status" -eq 0 ]
}

@test "superuser.sh refuses a password with a control character" {
    running
    PW=$(printf 'fake-password-with-a-line\nbreak-in-it')
    run superuser
    refused
    [[ "$output" == *SUPERUSER_PASSWORD* ]]
}

@test "superuser.sh refuses a password that is not printable ASCII" {
    running
    PW='fake-pässwörd-fake-pässwörd'
    run superuser
    refused
    [[ "$output" == *"printable ASCII"* ]]
    [[ "$output" != *"$PW"* ]]
}

@test "superuser.sh takes every printable ASCII character in the password" {
    running
    PW=' !"#$%&'\''()*+,-./:;<=>?@[\]^_`{|}~aZ09 '
    run superuser
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -qxF "DJANGO_SUPERUSER_PASSWORD=$PW" "$LOG/env"
}

@test "superuser.sh refuses a bad e-mail address or name" {
    running
    local bad
    for bad in '' '-x@example.invalid' "$(printf 'a@example.invalid\nb')" "$(printf 'a\tb')"; do
        EMAIL=$bad
        run superuser
        refused || { echo "e-mail '$bad' was accepted"; return 1; }
        [[ "$output" == *SUPERUSER_EMAIL* ]]
    done
    EMAIL=owner@example.invalid
    for bad in '' '--database=x' "$(printf 'Test\nOwner')" "$(printf 'Test\033Owner')"; do
        NAME=$bad
        run superuser
        refused || { echo "name '$bad' was accepted"; return 1; }
        [[ "$output" == *SUPERUSER_NAME* ]]
    done
}

@test "superuser.sh refuses when the state is not running" {
    local state
    for state in held failed waiting broken; do
        running "$state"
        run superuser
        refused || { echo "$state was accepted"; return 1; }
        [[ "$output" == *"$state"* ]]
    done
    running
    echo '{"state":"running","nightly_busy":{"services":["rocky"]}}' >"$ROOT/state.json"
    run superuser
    refused
    rm "$ROOT/state.json"
    run superuser
    refused
}

@test "superuser.sh waits for the reconciler's lock, and gives up" {
    running
    (flock 9 && exec sleep 20) 9<"$ROOT/reconcile.lock" 3>&- &
    local holder=$!
    sleep 0.5
    OKAT_LOCK_WAIT=1 run superuser
    kill "$holder"
    refused
    [[ "$output" == *busy* ]]
}

@test "superuser.sh goes on when the lock is freed within the wait" {
    running
    (flock 9 && exec sleep 2) 9<"$ROOT/reconcile.lock" 3>&- &
    sleep 0.5
    OKAT_LOCK_WAIT=15 run superuser
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(last_line)" = DONE ]
}

@test "superuser.sh does not create the reconciler's lock file" {
    echo '{"state":"running"}' >"$ROOT/state.json"
    run superuser
    refused
    [ ! -e "$ROOT/reconcile.lock" ]
}

# --- hold.sh

hold() { HOLD_ACTION=hold HOLD_REASON=$1 vm hold.sh; }

release() { HOLD_ACTION=release vm hold.sh; }

@test "hold.sh writes and removes the hold file" {
    run hold 'upgrading OpenKAT'
    [ "$status" -eq 0 ]
    [ "$(last_line)" = DONE ]
    [ "$(cat "$ROOT/hold")" = 'upgrading OpenKAT' ]
    [ "$(mode_owner "$ROOT/hold")" = "644 $OKAT_USER" ]
    no_leftovers
    run release
    [ "$status" -eq 0 ]
    [ "$(last_line)" = DONE ]
    [[ "$output" == *"upgrading OpenKAT"* ]]
    [ ! -e "$ROOT/hold" ]
}

@test "hold.sh gives the hold file the owner of /opt/openkat before it has its name" {
    stub_owner
    run hold 'a reason'
    [ "$status" -eq 0 ]
    grep -qx "4242:4343 $ROOT/hold\.tmp\.[A-Za-z0-9]*" "$LOG/chown"
}

# run-command sets no variable for an empty parameter: nothing may follow from
# what is missing.
@test "hold.sh refuses without a known action, a hold without a reason and a release with one" {
    echo 'waiting for secrets' >"$ROOT/hold"
    local action
    for action in '' remove HOLD 'release now'; do
        HOLD_ACTION=$action run vm hold.sh
        [ "$status" -ne 0 ] || { echo "action '$action' was accepted"; return 1; }
        no_done
        [[ "$output" == *HOLD_ACTION* ]]
    done
    run vm hold.sh
    [ "$status" -ne 0 ]
    run hold ''
    [ "$status" -ne 0 ]
    [[ "$output" == *HOLD_REASON* ]]
    HOLD_ACTION=hold run vm hold.sh
    [ "$status" -ne 0 ]
    HOLD_REASON='a reason' run release
    [ "$status" -ne 0 ]
    [[ "$output" == *HOLD_REASON* ]]
    no_done
    [ "$(cat "$ROOT/hold")" = 'waiting for secrets' ]
}

@test "hold.sh says so when there is nothing to remove" {
    run release
    [ "$status" -eq 0 ]
    [[ "$output" == *"no hold file"* ]]
    [ "$(last_line)" = DONE ]
}

@test "hold.sh prints the reason it replaces, every line marked" {
    printf 'deploy of release abc failed\nsnapshot: pre-abc\n' >"$ROOT/hold"
    run hold 'looking into it'
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qx '| deploy of release abc failed'
    printf '%s\n' "$output" | grep -qx '| snapshot: pre-abc'
    [ "$(cat "$ROOT/hold")" = 'looking into it' ]
}

@test "an old reason of DONE is never a line of its own" {
    echo DONE >"$ROOT/hold"
    echo 'not json' >"$ROOT/state.json"
    run release
    [ "$status" -ne 0 ]
    no_done
    printf '%s\n' "$output" | grep -qx '| DONE'
}

@test "hold.sh refuses a reason of two lines, with control characters, of spaces or too long" {
    local bad
    for bad in "$(printf 'one\ntwo')" "$(printf 'bell\a')" "$(printf '%0201d' 0)" '   ' ' '; do
        run hold "$bad"
        [ "$status" -ne 0 ] || { echo "'$bad' was accepted"; return 1; }
        no_done
        [ ! -e "$ROOT/hold" ]
    done
    run hold "$(printf '%0200d' 0)"
    [ "$status" -eq 0 ]
}

@test "hold.sh refuses a symlink" {
    ln -s "$BATS_TEST_TMPDIR/elsewhere" "$ROOT/hold"
    local action
    for action in hold release; do
        if [ "$action" = hold ]; then run hold 'a reason'; else run release; fi
        [ "$status" -ne 0 ]
        no_done
        [[ "$output" == *symlink* ]]
        [ -L "$ROOT/hold" ]
        [ ! -e "$BATS_TEST_TMPDIR/elsewhere" ]
    done
}

@test "hold.sh keeps the hold after a failed upgrade or an open site, without HOLD_FORCE=yes" {
    local key risk
    for key in migration_risk site_open; do
        risk='"abc123def456"'
        [ "$key" = site_open ] || risk='{"release":"abc123def456"}'
        echo 'held by the reconciler' >"$ROOT/hold"
        printf '{"state":"failed","%s":%s}\n' "$key" "$risk" >"$ROOT/state.json"
        run release
        [ "$status" -ne 0 ]
        no_done
        [[ "$output" == *"$key"*HOLD_FORCE* ]]
        [[ "$output" == *"held by the reconciler"* ]]
        [ -e "$ROOT/hold" ]
        HOLD_FORCE=no run release
        [ "$status" -ne 0 ]
        HOLD_FORCE=yes run release
        [ "$status" -eq 0 ]
        printf '%s\n' "$output" | grep -qx "HOLD_FORCE=yes overrides: $key of release abc123def456"
        [ "$(last_line)" = DONE ]
        [ ! -e "$ROOT/hold" ]
    done
}

@test "hold.sh says nothing of an override when there is no risk" {
    echo x >"$ROOT/hold"
    echo '{"state":"held"}' >"$ROOT/state.json"
    HOLD_FORCE=yes run release
    [ "$status" -eq 0 ]
    [[ "$output" != *overrides* ]]
}

@test "hold.sh writes a hold also after a failed upgrade" {
    echo '{"migration_risk":{"release":"abc"}}' >"$ROOT/state.json"
    run hold 'looking'
    [ "$status" -eq 0 ]
}

@test "hold.sh keeps the hold when state.json is empty or cannot be read" {
    echo 'x' >"$ROOT/hold"
    local content
    for content in 'not json' '' '  ' null '[]'; do
        printf '%s' "$content" >"$ROOT/state.json"
        run release
        [ "$status" -ne 0 ] || { echo "'$content' was taken as no risk"; return 1; }
        no_done
        [ -e "$ROOT/hold" ]
    done
    HOLD_FORCE=yes run release
    [ "$status" -eq 0 ]
    [[ "$output" == *"overrides"*"state.json"* ]]
}

@test "hold.sh says that a busy run finishes first" {
    : >"$ROOT/reconcile.lock"
    run hold 'a reason'
    [[ "$output" != *busy* ]]
    (flock 9 && exec sleep 20) 9<"$ROOT/reconcile.lock" 3>&- &
    local holder=$!
    sleep 0.5
    run hold 'another reason'
    kill "$holder"
    [ "$status" -eq 0 ]
    [[ "$output" == *"a run is busy and will finish first"* ]]
    [ "$(last_line)" = DONE ]
}

@test "hold.sh does not create the reconciler's lock file" {
    run hold 'a reason'
    [ "$status" -eq 0 ]
    [ ! -e "$ROOT/reconcile.lock" ]
}
