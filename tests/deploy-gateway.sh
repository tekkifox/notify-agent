#!/bin/sh
# Contract tests for the deploy job's gateway hop in
# .github/workflows/publish-image.yml.
#
# The hop is one non-interactive `ssh` whose remote half is a forced command:
# the gateway's authorized_keys line is `restrict,command="/usr/local/sbin/
# deploy-hop"`, so the client cannot ask for a pty, a shell or a second
# connection. The workflow's argv therefore has to stay exactly the shape the
# other gateway callers use -- the CMS workflow in `rossmoney_me` is the
# reference -- or the request lands differently on the far side.
#
# These tests run the workflow's own `run:` blocks against stub `ssh`,
# `timeout`, `tailscale` and `sleep` binaries. No key, host or tailnet is
# touched, and nothing is deployed.
set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
workflow="$repo_dir/.github/workflows/publish-image.yml"

for bin in bash awk sed diff stat mktemp; do
    command -v "$bin" >/dev/null 2>&1 || {
        printf 'test: %s is required\n' "$bin" >&2
        exit 1
    }
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/deploy-gateway.XXXXXX")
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

# A canonical argv, taken from the working CMS caller: the same options, in the
# same shape, differing only in the destination host and the requested stack.
# Keep this list literal so a change to the workflow has to be made here too.
canonical_argv() {
    home=$1
    cat <<EOF
-T
-i
$home/.ssh/gateway
-o
IdentitiesOnly=yes
-o
BatchMode=yes
-o
StrictHostKeyChecking=yes
-o
UserKnownHostsFile=$home/.ssh/gateway_known_hosts
-o
ConnectTimeout=30
deploy-hop@deploy-gateway.tail81cbd2.ts.net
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

# The preflight probes TCP 22 with `timeout`. Answer with the matching code in
# $STUB_PROBE_RCS, so a test can make the first probes fail and a later one
# succeed, or fail them all.
cat > "$stub/timeout" <<'STUB'
#!/bin/sh
calls_file=${STUB_PROBE_CALLS:?}
n=$(cat "$calls_file" 2>/dev/null || printf '0')
n=$((n + 1))
printf '%s\n' "$n" > "$calls_file"
rc=$(printf '%s\n' ${STUB_PROBE_RCS:-0} | sed -n "${n}p")
[ -n "$rc" ] || rc=0
exit "$rc"
STUB

cat > "$stub/sleep" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "${STUB_SLEEPS:?}"
STUB

cat > "$stub/tailscale" <<'STUB'
#!/bin/sh
exit 0
STUB

chmod +x "$stub"/*

# --- the key install the ssh step depends on --------------------------------

step_run 'Install the gateway key and its pinned host key' > "$tmp/install.sh"
if [ ! -s "$tmp/install.sh" ]; then
    fail 'the key-install step was not found in the workflow'
else
    home="$tmp/home"
    mkdir -p "$home"
    if HOME="$home" \
        GATEWAY_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPLACEHOLDERtestkey deploy' \
        GATEWAY_HOST_KEY='deploy-gateway.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPLACEHOLDERhostkey' \
        bash "$tmp/install.sh" >"$tmp/install.log" 2>&1; then
        for file in gateway gateway_known_hosts; do
            path="$home/.ssh/$file"
            if [ -f "$path" ]; then
                mode=$(stat -c %a "$path")
                [ "$mode" = 600 ] || fail "$file is mode $mode, expected 600"
            else
                fail "$file was not written"
            fi
        done
        [ "$(cat "$home/.ssh/gateway")" = \
            'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPLACEHOLDERtestkey deploy' ] ||
            fail 'the gateway key was not written verbatim'
        pass 'the gateway key and pinned known_hosts are installed 0600'
    else
        fail "the key-install step failed: $(cat "$tmp/install.log")"
    fi
fi

# --- the request -------------------------------------------------------------

step_run 'Ask the deploy gateway to deploy' > "$tmp/request.sh"
if [ ! -s "$tmp/request.sh" ]; then
    fail 'the deploy request step was not found in the workflow'
else
    # A reachable gateway: the probe passes and exactly one ssh is made.
    run_request() {
        home=$1
        STUB_CALLS="$tmp/calls" \
        STUB_ARGV="$tmp/argv" \
        STUB_PROBE_CALLS="$tmp/probes" \
        STUB_SLEEPS="$tmp/sleeps" \
        STUB_SSH_RCS="${STUB_SSH_RCS:-0}" \
        STUB_PROBE_RCS="${STUB_PROBE_RCS:-0}" \
        HOME="$home" \
        PATH="$stub:$PATH" \
            bash "$tmp/request.sh" >"$tmp/request.out" 2>"$tmp/request.err"
    }

    rm -f "$tmp/calls" "$tmp/argv" "$tmp/probes" "$tmp/sleeps"
    if run_request "$tmp/home"; then
        if [ "$(cat "$tmp/calls" 2>/dev/null || printf 0)" = 1 ]; then
            pass 'the reachable gateway gets exactly one ssh request'
        else
            fail 'the deploy request did not make exactly one ssh call'
        fi

        # The argv the workflow actually sends, and the canonical one, are
        # compared line by line: flags, option values, destination and the
        # remote command as a single argument.
        sed -n '/^== call 1$/,$p' "$tmp/argv" | sed '1d' > "$tmp/argv.1"
        canonical_argv "$tmp/home" > "$tmp/argv.expected"
        if diff -u "$tmp/argv.expected" "$tmp/argv.1" > "$tmp/argv.diff"; then
            pass 'the ssh argv matches the CMS caller: -T, IdentitiesOnly, BatchMode, StrictHostKeyChecking, pinned known_hosts, ConnectTimeout, one remote command'
        else
            fail "the ssh argv differs from the CMS caller"
            sed 's/^/    /' "$tmp/argv.diff" >&2
        fi

        # The remote command must be one argument, not three: the wrapper reads
        # argv, and a split command would change what it parses.
        [ "$(grep -c '^deploy photos photos-notify-agent$' "$tmp/argv.1")" = 1 ] ||
            fail 'the remote command is not a single ssh argument'
    else
        fail "the deploy request failed with a reachable gateway: $(cat "$tmp/request.err")"
    fi

    # The gateway's own refusal (exit 64) is final: no probe retry loop may
    # turn one refusal into several requests.
    rm -f "$tmp/calls" "$tmp/argv" "$tmp/probes" "$tmp/sleeps"
    STUB_SSH_RCS=64
    rc=0
    run_request "$tmp/home" || rc=$?
    if [ "$rc" -eq 0 ]; then
        fail 'a gateway refusal (exit 64) was not propagated'
    else
        [ "$rc" = 64 ] || fail "a gateway refusal exited $rc, expected 64"
        [ "$(cat "$tmp/calls" 2>/dev/null || printf 0)" = 1 ] ||
            fail 'a gateway refusal was retried; the request must be sent once'
        pass 'a gateway refusal (exit 64) is final and sent once'
    fi
    unset STUB_SSH_RCS

    # A gateway that is not reachable on the tailnet is reported as such and no
    # request is sent, rather than a bare ssh exit 255.
    rm -f "$tmp/calls" "$tmp/argv" "$tmp/probes" "$tmp/sleeps"
    STUB_PROBE_RCS='1 1 1'
    if run_request "$tmp/home"; then
        fail 'an unreachable gateway did not fail the step'
    else
        [ "$(cat "$tmp/calls" 2>/dev/null || printf 0)" = 0 ] ||
            fail 'an unreachable gateway still sent the request'
        grep -q 'not reachable on port 22' "$tmp/request.err" ||
            fail 'an unreachable gateway did not explain itself'
        pass 'an unreachable gateway is reported and nothing is requested'
    fi

    # One dropped probe is not a failed deploy: the retry is the probe, and
    # the request itself is still sent once.
    rm -f "$tmp/calls" "$tmp/argv" "$tmp/probes" "$tmp/sleeps"
    STUB_PROBE_RCS='1 1 0'
    if run_request "$tmp/home"; then
        [ "$(cat "$tmp/calls" 2>/dev/null || printf 0)" = 1 ] ||
            fail 'the request was not sent after the probe recovered'
        [ "$(wc -l < "$tmp/sleeps")" = 2 ] ||
            fail 'the probe retry did not back off twice'
        pass 'a dropped probe retries the probe, then sends the request once'
    else
        fail "the probe retry path failed: $(cat "$tmp/request.err")"
    fi
    unset STUB_PROBE_RCS
fi

# --- the two callers, side by side -------------------------------------------

# The notify workflow and the CMS workflow must agree on the options; the only
# differences allowed are the destination and the requested stack.
before=$fails
for needle in '-T' 'IdentitiesOnly=yes' 'BatchMode=yes' 'StrictHostKeyChecking=yes' 'UserKnownHostsFile=' 'ConnectTimeout=30'; do
    grep -q -- "$needle" "$tmp/request.sh" ||
        fail "the deploy request no longer carries $needle"
done
if [ "$fails" -eq "$before" ]; then
    pass 'the deploy request carries every hardening option the CMS caller uses'
fi

if [ "$fails" -ne 0 ]; then
    printf '%s\n' "deploy-gateway: $fails check(s) failed" >&2
    exit 1
fi
printf '%s\n' 'deploy-gateway: all checks passed'
