#!/bin/sh
# Contract tests for the deploy job's seat hop in
# .github/workflows/publish-image.yml.
#
# The hop is one non-interactive `ssh` whose remote half is a forced command:
# the seat's authorized_keys line for deploy-hop runs the fleet's `fleet-deploy`
# wrapper, so the client cannot ask for a pty, a shell or a second connection.
# The workflow's argv therefore has to stay exactly the shape the seat expects,
# or the request lands differently on the far side.
#
# These tests run the workflow's own `run:` blocks against a stub `ssh`
# binary. No key, host or tailnet is touched, and nothing is deployed.
set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
workflow="$repo_dir/.github/workflows/publish-image.yml"

for bin in bash awk sed diff stat mktemp; do
    command -v "$bin" >/dev/null 2>&1 || {
        printf 'test: %s is required\n' "$bin" >&2
        exit 1
    }
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/deploy-seat.XXXXXX")
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT INT TERM

fails=0
fail() {
    printf 'FAIL: %s\n' "$*" >&2
    fails=$((fails + 1))
}
pass() {
    printf 'ok: %s\n' "$*"
}

# Print the lines of a step's `run: |` block, dedented, without the YAML
# indentation. `$1` is the step name as it appears after `- name: `.
step_run() {
    awk -v name="$1" '
        $0 == "      - name: " name { found = 1; next }
        found && /^        run: \|$/ { inrun = 1; next }
        inrun {
            if ($0 ~ /^[[:space:]]*$/) { print ""; next }
            if ($0 ~ /^          /) { sub(/^          /, ""); print; next }
            exit
        }
    ' "$workflow"
}

# The canonical argv for the seat hop: every option, its value, the port, the
# destination and the remote command as one argument. Keep this list literal so
# a change to the workflow has to be made here too.
canonical_argv() {
    home=$1
    cat <<EOF
-T
-i
$home/.ssh/seat
-o
IdentitiesOnly=yes
-o
BatchMode=yes
-o
StrictHostKeyChecking=yes
-o
UserKnownHostsFile=$home/.ssh/seat_known_hosts
-o
ConnectTimeout=30
-p
32
deploy-hop@deploy-seat.tail81cbd2.ts.net
deploy photos photos-notify-agent
EOF
}

# --- stubs -------------------------------------------------------------------

stub="$tmp/bin"
mkdir -p "$stub"

# Record argv, one argument per line, grouped per call, and answer with the
# next exit code in $STUB_SSH_RCS (last one repeats).
cat > "$stub/ssh" <<'STUB'
#!/bin/sh
calls_file=${STUB_CALLS:?}
n=$(cat "$calls_file" 2>/dev/null || printf '0')
n=$((n + 1))
printf '%s\n' "$n" > "$calls_file"
{
    printf '== call %s\n' "$n"
    for arg in "$@"; do
        printf '%s\n' "$arg"
    done
} >> "${STUB_ARGV:?}"
rc=0
for candidate in ${STUB_SSH_RCS:-0}; do
    rc=$candidate
    break
done
exit "$rc"
STUB

chmod +x "$stub"/*

# --- the key install the ssh step depends on --------------------------------

step_run 'Install the deploy-seat key and its pinned host key' > "$tmp/install.sh"
if [ ! -s "$tmp/install.sh" ]; then
    fail 'the key-install step was not found in the workflow'
else
    home="$tmp/home"
    mkdir -p "$home"
    if HOME="$home" \
        SEAT_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPLACEHOLDERtestkey deploy' \
        SEAT_HOST_KEY='deploy-seat.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPLACEHOLDERhostkey' \
        bash "$tmp/install.sh" >"$tmp/install.log" 2>&1; then
        for file in seat seat_known_hosts; do
            path="$home/.ssh/$file"
            if [ -f "$path" ]; then
                mode=$(stat -c %a "$path")
                [ "$mode" = 600 ] || fail "$file is mode $mode, expected 600"
            else
                fail "$file was not written"
            fi
        done
        [ "$(cat "$home/.ssh/seat")" = \
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPLACEHOLDERtestkey deploy' ] ||
            fail 'the deploy-seat key was not written verbatim'
        pass 'the deploy-seat key and pinned known_hosts are installed 0600'
    else
        fail "the key-install step failed: $(cat "$tmp/install.log")"
    fi
fi

# --- the request -------------------------------------------------------------

step_run 'Ask the deploy seat to deploy' > "$tmp/request.sh"
if [ ! -s "$tmp/request.sh" ]; then
    fail 'the deploy request step was not found in the workflow'
else
    # A reachable seat: exactly one ssh is made.
    run_request() {
        home=$1
        STUB_CALLS="$tmp/calls" \
        STUB_ARGV="$tmp/argv" \
        STUB_SSH_RCS="${STUB_SSH_RCS:-0}" \
        HOME="$home" \
        PATH="$stub:$PATH" \
            bash "$tmp/request.sh" >"$tmp/request.out" 2>"$tmp/request.err"
    }

    rm -f "$tmp/calls" "$tmp/argv"
    if run_request "$tmp/home"; then
        if [ "$(cat "$tmp/calls" 2>/dev/null || printf 0)" = 1 ]; then
            pass 'the reachable seat gets exactly one ssh request'
        else
            fail 'the deploy request did not make exactly one ssh call'
        fi

        # The argv the workflow actually sends, and the canonical one, are
        # compared line by line: flags, option values, port, destination and
        # the remote command as a single argument.
        sed -n '/^== call 1$/,$p' "$tmp/argv" | sed '1d' > "$tmp/argv.1"
        canonical_argv "$tmp/home" > "$tmp/argv.expected"
        if diff -u "$tmp/argv.expected" "$tmp/argv.1" > "$tmp/argv.diff"; then
            pass 'the ssh argv matches the seat hop: -T, IdentitiesOnly, BatchMode, StrictHostKeyChecking, pinned known_hosts, ConnectTimeout, port 32, one remote command'
        else
            fail 'the ssh argv differs from the seat hop contract'
            sed 's/^/    /' "$tmp/argv.diff" >&2
        fi

        # The remote command must be one argument, not three: the wrapper reads
        # argv, and a split command would change what it parses.
        [ "$(grep -c '^deploy photos photos-notify-agent$' "$tmp/argv.1")" = 1 ] ||
            fail 'the remote command is not a single ssh argument'
    else
        fail "the deploy request failed with a reachable seat: $(cat "$tmp/request.err")"
    fi

    # The seat's own refusal (exit 64) is final: it must be propagated and the
    # request must not be sent twice.
    rm -f "$tmp/calls" "$tmp/argv"
    STUB_SSH_RCS=64
    rc=0
    run_request "$tmp/home" || rc=$?
    if [ "$rc" -eq 0 ]; then
        fail 'a seat refusal (exit 64) was not propagated'
    else
        [ "$rc" = 64 ] || fail "a seat refusal exited $rc, expected 64"
        [ "$(cat "$tmp/calls" 2>/dev/null || printf 0)" = 1 ] ||
            fail 'a seat refusal was retried; the request must be sent once'
        pass 'a seat refusal (exit 64) is final and sent once'
    fi
    unset STUB_SSH_RCS
fi

# --- the seat-direct contract ------------------------------------------------

if grep -q 'deploy-gateway' "$workflow"; then
    fail 'the workflow still references deploy-gateway'
else
    pass 'the workflow no longer references deploy-gateway'
fi

if grep -q 'deploy-seat\.tail81cbd2\.ts\.net' "$workflow"; then
    pass 'the workflow targets the deploy seat over the tailnet'
else
    fail 'the workflow does not target deploy-seat.tail81cbd2.ts.net'
fi

before=$fails
for needle in '-T' 'IdentitiesOnly=yes' 'BatchMode=yes' 'StrictHostKeyChecking=yes' 'UserKnownHostsFile=' 'ConnectTimeout=30' '-p 32' 'DEPLOY_SEAT_SSH_KEY' 'DEPLOY_SEAT_KNOWN_HOSTS'; do
    grep -q -- "$needle" "$workflow" ||
        fail "the deploy job no longer carries $needle"
done
if [ "$fails" -eq "$before" ]; then
    pass 'the deploy job carries every hardening option and the seat secrets'
fi

if [ "$fails" -ne 0 ]; then
    printf '%s\n' "deploy-seat: $fails check(s) failed" >&2
    exit 1
fi
printf '%s\n' 'deploy-seat: all checks passed'
