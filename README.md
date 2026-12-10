# notify-agent

A hardened, single-container notification agent. It runs the [OpenCode](https://opencode.ai) CLI on a schedule, turns a plain-English instruction into a message, and sends that message to Discord. Delivery itself is deterministic and does not involve the LLM.

Designed for an unattended small VPS: Ubuntu 24.04, x86_64, 2 vCPU, 1.9 GB RAM, Docker 29 with Compose 2.40. Everything except Docker lives inside the container.

- **Delivery:** Discord incoming webhook, or Composio, switchable through environment variables without rebuilding.
- **Schedules:** [supercronic](https://github.com/aptible/supercronic), a static non-root cron, reading a crontab bind-mounted from the host.
- **Inbound replies:** an optional Python listener polls one or more Discord channels through Composio tool execution and runs the same agent for messages from an explicit per-source author allowlist.
- **State:** one named volume for OpenCode auth, sessions and the inbound baseline/dedupe file.

## Repository layout

| Path | Purpose |
| --- | --- |
| `Dockerfile` | Pinned OpenCode `2.3.2`, supercronic `0.2.51`, non-root uid `10001`. |
| `.github/workflows/publish-image.yml` | Runs the test suites on pull requests; on `main`, builds and publishes `ghcr.io/tekkifox/notify-agent`, then asks the fleet's deploy gateway to pull and recreate `photos-notify-agent` on `photos`. |
| `compose.yaml` | One `agent` service with the hardened runtime posture, including the read-only schedule-file mount. |
| `crontab` | Default supercronic schedules. Also the default host source for the mount; one line per schedule. |
| `scripts/notify.sh` | Deterministic delivery. No LLM. |
| `scripts/run-prompt.sh` | Runs `opencode run` with the locked-down `notify` agent and captures the debug transcript. |
| `scripts/discord_inbound.py` | Optional inbound listener: polls one or more Discord sources, authorises replies and runs the same agent once each. |
| `scripts/agent_capture.py` | Shared bounded debug transcript: header, agent output, send-aware footer; used by both run paths. |
| `scripts/bot_config.py` | Resolves targets and sources from the CMS, the cached last good copy, or the environment, validating with the agent's own parsers. |
| `scripts/entrypoint.sh` | Compose dispatcher and supervisor: without args runs supercronic and the listener independently, with args runs the command. |
| `opencode.json` | `notify` and `notify-free` agent definitions: only `notify.sh` and the read-only Oracle, SSH and BookStack MCP tools may be used. |
| `prompts/notify.md` | Full system prompt for the `notify` agent (the default). |
| `prompts/notify-free.md` | Shorter system prompt for the `notify-free` agent, selected by `NOTIFY_PROMPT_MODE=free`. |
| `mcp/oracle_query.py` | Single-file read-only Oracle MCP server (Python 3, `oracledb` thin mode) exposing `query` and `search_content`. |
| `mcp/ssh_probe.py` | Single-file read-only SSH MCP server (Python 3, `paramiko`) exposing `probe` as `ssh_probe`, with host-scope refusal before any connection and one parsed status line (failed logins, accepted logins, key hash change, reboot, outdated images) from the host's forced command. |
| `mcp/host_report.py` | Pure digest formatter: deterministic ordering, stale rule, sustained-signal thresholds, SSH lines and 2,000-character truncation. |
| `mcp/bookstack.py` | Single-file read-only BookStack MCP server (Python 3, standard library) exposing `search` and `read` as `bookstack_search` and `bookstack_read`, restricted to an allowlist of books. |
| `tests/test_oracle_guard.py` | SQL-guard and input-handling tests; no database or driver required. |
| `tests/test_ssh_probe.py` | SSH policy, scope, per-host port, failure-class, timeout, status-line parsing, keyhash-state, selftest and protocol tests; no live connection. |
| `tests/test_bookstack.py` | BookStack allowlist, scope-gate, token-leak, configuration, timeout and protocol tests against a loopback stub; no live wiki. |
| `tests/test_host_report.py` | Digest formatting tests: ordering, the 20-minute stale boundary, every sustained threshold including the core-relative load rule, SSH lines and truncation. |
| `tests/test_discord_inbound.py` | Inbound transport, per-source allowlist, cursor/dedupe isolation, reply routing, transcript framing, unsent retry, debug-flag, length, queue, refusal-path, single-flight lock, busy-line and timeout tests; no network or model required. |
| `tests/run-prompt-single-flight.sh` | Scheduled-run lock skip and wait, per-attempt timeout, and quota-memo tests against a fake `opencode`. |
| `stack.env.example` | Every environment variable, documented, no secrets. |

## Quick start

```sh
cp stack.env.example stack.env
chmod 600 stack.env
$EDITOR stack.env          # set DISCORD_WEBHOOK_URL, OPENCODE_MODEL, ORACLE_*, SSH_*, BOOKSTACK_*

docker compose build
docker compose up -d
```

`stack.env` is gitignored and excluded by `.dockerignore`. It is the only place secrets enter the container. Never put a real webhook or API key in the image, `compose.yaml`, or this repository.

`docker compose config` validates on a fresh checkout because `stack.env` is declared optional. If it is missing, delivery fails loudly rather than silently doing nothing.

Schedules default to `./crontab`, which mirrors the live operator schedule, so a fresh checkout starts with the same jobs. To keep the schedule file somewhere else on the host, set `SCHEDULES_FILE` in `.env` beside `compose.yaml` or in the shell; see [Add a schedule](#add-a-schedule).

## Free-model prompt mode

The full prompt in `prompts/notify.md` is detailed because it pins the digest
format and the safety rules precisely. That is good for a capable model and
wasteful for a free or smaller one, which can lose track of a long prompt.

Set `NOTIFY_PROMPT_MODE=free` to use the shorter `notify-free` agent instead of
`notify`. Free-mode runs select `notify-free` via a runtime `default_agent`
configuration (without `--agent`) so custom-agent runs work with OpenCode Zen
free models such as `opencode/iceman-free` on OpenCode versions that reject
`--agent <custom-agent>` for those models; the full (default) path keeps the
explicit `--agent notify` invocation. The `notify-free` agent in
`opencode.json` has exactly the same locked-down permission set and delivery
boundary as `notify`; only its prompt changes, to the shorter
`prompts/notify-free.md`. The free prompt keeps the essential guarantees:

- exactly one plain-text notification through `notify.sh`, with the target
  copied verbatim from the instruction and no channel or id ever chosen;
- the required data-gathering call first (`oracle_query`, `ssh_probe`,
  `oracle_search_content` or `bookstack_search` as the request needs), and no
  fabrication when a tool fails or returns nothing usable;
- no secrets, configuration, webhook URLs or out-of-scope hosts in a message;
- the silent-run rule, including the flag threshold in `notify.sh`;
- the host digest shape, the 20-minute stale rule, the sustained-signal
  thresholds and the whole-line truncation rule.

Unset (or `full`) keeps today's behaviour exactly. An unknown value fails before
OpenCode starts, in both `run-prompt.sh` and the inbound listener. The toggle is
global: it applies to scheduled prompts and to inbound Discord replies. Example:

```sh
NOTIFY_PROMPT_MODE=free
OPENCODE_MODEL=opencode/beam-free
OPENCODE_MODEL_FALLBACK=opencode-go/deepseek-v4.1-flash
```

## Deploy

Production runs the image published from GitHub, not a local build.

A pull request (opened, updated or reopened) runs `.github/workflows/publish-image.yml` as **tests only**: the Python suite (`python3 -m unittest discover -s tests -p 'test_*.py' -v`) and the shell suites under `tests/` (`tests/run-prompt-*.sh`, `tests/notify-targets.sh` and `tests/deploy-gateway.sh`) on a clean `ubuntu-latest` runner. The shell suites are self-contained: they start their own fake `opencode` and stub MCP servers, and require only `python3`, `jq`, `curl`, `openssl`, `flock`, `timeout` and `bash`, which the runner provides. A pull request never builds an image, publishes a manifest or deploys. A `concurrency` group cancels the previous run when the same pull request is pushed again.

A push to `main` runs the build and deploy jobs: it builds `linux/arm64` on GitHub's hosted arm64 runner (`ubuntu-26.04-arm`, so the build is native and needs no QEMU), publishes the manifest to GitHub Container Registry tagged `latest` plus a short commit-SHA tag, and then a GitHub-hosted runner joins the tailnet and asks the fleet's deploy gateway over SSH to pull and recreate exactly `photos-notify-agent` on `photos`. Only arm64 is built, because the image's one consumer, `photos`, is an aarch64 host. `workflow_dispatch` runs the same jobs by hand. The build, manifest and deploy jobs are gated to non-pull-request events, and the deploy job additionally to `refs/heads/main`, so a pull request cannot deploy. Runs on `main` are not cancelled, so a deploy in progress always finishes.

- The stack's compose is declared in `tekkifox/infrastructure-as-code` (`ansible/files/stacks/photos/photos-notify-agent/compose.yaml`) and must reference `ghcr.io/tekkifox/notify-agent:latest`, for example `image: ghcr.io/tekkifox/notify-agent:latest`. Edit that file, not the files in this repository, when changing the running stack.
- The deploy job is self-contained transport: a GitHub-hosted runner joins the tailnet, installs a gateway-only SSH key and the gateway's pinned host key, and sends one `deploy <host> <stack>` request over SSH. The gateway validates the host and stack against its allowlist and then asks the deploy seat to run the fleet's `fleet-deploy` wrapper; the runner never holds a deploy key or root access on the seat. The request is one non-interactive `ssh` with the same options as the fleet's other gateway callers (`-T`, `IdentitiesOnly=yes`, `BatchMode=yes`, `StrictHostKeyChecking=yes`, the pinned `UserKnownHostsFile` and `ConnectTimeout=30`), and `tests/deploy-gateway.sh` runs the workflow's own step against a stub `ssh` so those options and the single-argument `deploy <host> <stack>` command cannot drift.
- Two failures look alike from the runner and are worth telling apart. Exit `64` comes from the gateway or the seat: the request reached the forced command and was refused (unknown host or stack, or `fleet-deploy` failing), so it is final and the workflow does not retry it. Exit `255` with `ssh: connect to host … port 22: Connection timed out` means the request never left the runner: no TCP connection, so the gateway's `sshd` and the hop's own `journalctl -t deploy-hop` show nothing at all. The step therefore probes that socket before sending the request, retrying the probe (not the request) up to three times, and fails with a plain "not reachable on port 22 over the tailnet" message instead of a bare `255`. A deploy is never sent twice. This repository cannot call the fleet's reusable `deploy-stack.yml` because that workflow lives in the private `tekkifox/infrastructure-as-code` repository and a public repository cannot call a reusable workflow in a private one, so the same few lines live here.
- `compose.deploy.yaml` is the old deploy payload and is no longer sent by the publish job; `compose.yaml` is for local development.
- The deploy uses three repository secrets: `TS_AUTHKEY` (an ephemeral tailnet key for the runner), `DEPLOY_GATEWAY_SSH_KEY` (a key whose public half is enrolled for CI on the gateway), and `DEPLOY_GATEWAY_KNOWN_HOSTS` (the gateway's pinned host keys, so the runner can keep `StrictHostKeyChecking=yes`). `DEPLOY_SEAT_HOST`, `DEPLOY_SSH_KEY`, `PORTAINER_URL` and `PORTAINER_API_KEY` are no longer used and can be deleted.
- Recreating the container keeps the named OpenCode data volume, so the OpenCode login survives a redeploy. Only `docker compose down -v` removes it.
- The stack directory owns the schedule file, and the stack's compose mounts it at `/app/crontab` read-only. A redeploy re-reads whatever the host file contains, so schedule changes do not need an image build or a push.

## One-time authentication

OpenCode 2 uses a device-code login. It prints a code to approve in a browser on any machine; nothing is typed back into the terminal.

```sh
docker compose run --rm agent opencode auth login "OpenCode Console" --method device
```

Use the integration name that matches the provider in `OPENCODE_MODEL` (the example is OpenCode's own integration). Approve the code in the browser. The credential is written to the `opencode-data` volume at `/home/agent/.local/share/opencode`, so it survives container recreation and redeploys. It does not survive `docker compose down -v`.

The preferred model is `OPENCODE_MODEL` (Beam Free); the optional `OPENCODE_MODEL_FALLBACK` (DeepSeek Flash 4.1) is used only when the preferred model cannot serve the request, such as Beam Free's "Free usage limit reached" or a model-not-found/unavailable error. The fallback fires at most once, never after a message was already sent, and never on an ordinary failure. A fallback run is visible in the transcript and the container summary shows the model that did the work. An exhausted free tier is remembered for fifteen minutes (`NOTIFY_QUOTA_MEMO_SECONDS`), so the next scheduled run goes straight to the fallback instead of probing the dead model again.

A scheduled run and an inbound reply also retry a transient model/run transport failure automatically while nothing has been sent, so a blip such as `ECONNRESET` or "socket connection was closed unexpectedly" does not lose the run. Retries are small and bounded (`NOTIFY_TRANSIENT_RETRY_MAX`, default 2) with a short delay between attempts (`NOTIFY_TRANSIENT_RETRY_DELAY`, whole seconds, default 2), are logged clearly on stderr (and in the debug transcript when enabled), and never happen after a confirmed send. A non-transient failure, or a transient failure that is still failing after the retries are exhausted, is reported as a failure as before.

An API key remains available as a second method:

```sh
docker compose run --rm agent opencode auth login "OpenCode Console" --method key
```

`opencode auth login --help` lists the `--method` flag, and an unknown method reports the valid choices: `device, key`.

The compose entrypoint dispatcher exists so these commands work without an `--entrypoint` override: with arguments it execs the command, with no arguments it checks that `/app/crontab` is a readable regular file and then execs `supercronic /app/crontab`.

### Upgrading from OpenCode 1.x

The image moved from the pinned `1.19.5` CLI to `2.2.1`. OpenCode 2 still reads the V1 configuration shape used by `opencode.json`, so the `notify` agent and its permission allowlist are unchanged. Four details differ:

- OpenCode 2 installs from `https://opencode.ai/v2/install`; the old installer refuses 2.x releases. `opencode --version` prints `opencode v2.3.2` in the current image.
- `opencode run --pure` was removed. `scripts/run-prompt.sh` now attaches to the container's shared background service instead of passing `--standalone`, which started a private server for that one invocation and contended with the service over the one session database: on the live container, 8 of 8 `--standalone` runs died in 1–3 s with `Transport: ECONNRESET`, while 8 of 8 runs through the shared service answered an `ssh_probe` call in 2–3 s. One shared service also registers the MCP servers once, so `oracle_query` and `ssh_probe` are available from the first turn. No plugins are installed in the image, so the run is still reproducible.
- OpenCode 2 also discovers project configuration from the working directory. The image sets `OPENCODE_DISABLE_PROJECT_CONFIG=1`, so the pinned `/app/opencode.json` is the only config source and its rules are not layered twice.
- `opencode debug agent` became `opencode debug agents`; the agent definition is inspectable with `opencode debug agents`.

## Oracle access (MCP)

The `notify` agent can fetch real host statistics and search the captain's
published content instead of inventing either. It calls a local MCP server,
`mcp/oracle_query.py`, which exposes two tools:

- `query(sql)` — one read-only `SELECT`/`WITH` statement over host statistics.
- `search_content(query, limit)` — semantic search over the published-content
  index (pages, projects and experience).

`scripts/run-prompt.sh` runs an MCP readiness preflight before it starts
OpenCode: it sends `initialize` and `tools/list` to the same server with the
same environment, fails the run loudly if `query` and `search_content` do not
appear, and then runs `python3 /app/mcp/oracle_query.py --selftest` so an
unreachable database also fails the run before anything is sent. If only the
self-test fails, the preflight logs the self-test's secret-free reason with the
`run-prompt:` prefix, waits 60 seconds and tries the preflight once more. A
second failure still fails the run, and sends one short deterministic message
through `notify.sh` to the same `-t` target (no model call, no statistics) so a
failed schedule is never silent. The handshake does not touch the database, and
the preflight captures its server output rather than printing it; only the
self-test's safe reason is logged. `opencode.json` gives the server a 60-second
startup timeout so a slow first registration does not turn into a missing tool.
The prompt then
requires the tool call before any message is composed, retries a registration
failure once after `/bin/sleep 5`, and writes a tool failure to stdout instead
of sending it to the notification channel.

The server is Python 3 with `python-oracledb` in **thin mode**, so the image
contains no Oracle client libraries and no JDK. Both tools are read-only, and
the database user itself only has `SELECT` and one `EXECUTE`.

The database side is read-only. For host statistics, query the view
`NOTIFY_RO.HOST_STATS_V`. It has one row per sample, roughly every three minutes:

| Column | Meaning |
| --- | --- |
| `host_label` | Host name, for example `host2.example.com`. |
| `sampled_at` | The time column (`TIMESTAMP WITH TIME ZONE`). |
| `cpu_percent` | CPU usage percentage. |
| `cpu_cores` | Total CPU cores the host reported; may be null on an old sample. |
| `memory_percent` | Memory usage percentage. |
| `memory_used_bytes` | Memory in use, in bytes; may be null on an old sample. |
| `memory_total_bytes` | Total memory, in bytes; may be null on an old sample. |
| `disk_percent` | Disk usage percentage. |
| `load_avg` | Load average. |
| `process_count` | Number of processes. |
| `swap_percent` | Swap usage percentage; may be null. |
| `network_rx_mb` | Network received, in MB. |
| `network_tx_mb` | Network transmitted, in MB. |
| `failed_logins` | Failed SSH password attempts in the hour before the sample; may be null. |
| `failed_login_users` | JSON string of usernames and counts behind those failures, for example `[{"user":"root","count":30},{"user":"admin","count":12}]`; may be null. |
| `ssh_logins` | Accepted SSH logins in the hour before the sample; may be null. |
| `ssh_login_users` | JSON string of usernames and counts behind those logins, for example `[{"user":"root","count":30},{"user":"ross","count":12}]`; may be null. |
| `ssh_logins_today` | Accepted SSH logins since the start of the current UTC day; may be null. |
| `ssh_login_users_today` | JSON string of usernames and counts behind the day's logins, the same shape as `ssh_login_users`; may be null. |
| `ssh_logins_today_since` | Start of that UTC day, as ISO text; may be null. |
| `host_count` | Hosts covered by the snapshot; may be null on an old sample. |
| `updated_at` | When the snapshot was rolled up; may be null on an old sample. |

Use aggregate functions for anything beyond a single reading. For example, peak
disk and CPU per host over the last hour:

```sql
SELECT host_label,
       MAX(disk_percent) AS max_disk_percent,
       MAX(cpu_percent) AS max_cpu_percent,
       COUNT(*) AS samples
FROM NOTIFY_RO.HOST_STATS_V
WHERE sampled_at >= SYSTIMESTAMP - INTERVAL '1' HOUR
GROUP BY host_label
ORDER BY max_disk_percent DESC;
```

The raw table `ROSSMONEY."host-samples"` stores each sample as a JSON document
in a `DATA` column, so its rows are not the statistics shape. Do not query it
for statistics; the view is the shape to query. The Oracle user has:

- `SELECT` on `NOTIFY_RO.HOST_STATS_V` — one row per sample, roughly every
  three minutes.
- `SELECT` on `ROSSMONEY."host-samples"` — the backing table; one JSON document
  per sample in a `DATA` column, roughly 937 rows and growing every three
  minutes.
- `SELECT` on `ROSSMONEY."archview-sources"` — host/source metadata, 3 rows.
- `SELECT` on `ROSSMONEY.CONTENT_EMBEDDINGS` — the semantic index of published
  content.
- `EXECUTE` on `ADMIN.EMBED_TEXT` — used by `search_content` to embed the query
  inside SQL.

A query against `ROSSMONEY.pages` or any other CMS table still fails with an
Oracle privilege error. That boundary is intentional: published content is
reachable only through the pre-built index and the `search_content` tool, not
through arbitrary SQL. The MCP server adds its own guard to `query`: one
statement only, `SELECT` or `WITH` only, no DML/DDL, PL/SQL, `EXEC` or second
statement; `FETCH FIRST 101 ROWS ONLY` is appended when a query has no limit;
results are hard-capped at 100 rows and 128 KiB; each call has a 15-second
timeout. The session also runs `SET TRANSACTION READ ONLY` before the query, so
a guard bypass still cannot write.

A transient connection failure is retried once after a one-second pause. The
retry set is deliberately narrow: `ORA-03113`, `ORA-03114`, `ORA-03135`,
`ORA-12170`, `ORA-12537`, `ORA-12541`, `DPY-6005` and `DPY-4011`. SQL,
permission and audience errors (`ORA-009xx`, `ORA-01031`, `ORA-00942`) are
returned immediately. Every tool error is JSON with the message, the safe
`code` (or `null`) and a `retryable` boolean, so the agent can tell a database
blip from bad SQL from an empty result. `python3 /app/mcp/oracle_query.py
--selftest` opens a connection and runs `SELECT 1 FROM dual`; it exits 0 on
success or 1 with a short, secret-free reason. A closed stdout pipe ends the
process quietly instead of printing a traceback into the cron log.

Only the `notify` agent may use either tool. `opencode.json` puts a global
`permissions` deny on `oracle_query` and `oracle_search_content`; the `notify`
agent appends an allow after each. Every other agent therefore resolves both to
deny, while the notify agent's resolved list ends with `oracle_query: allow`
and `oracle_search_content: allow`. OpenCode names an MCP tool
`<server>_<tool>`, so the server's `search_content` tool is reached as
`oracle_search_content`.

### Published content search

`search_content(query, limit)` answers questions about the captain's CV,
projects, experience and pages. It embeds the query **in SQL** with
`ADMIN.EMBED_TEXT(:query)` and ranks chunks with
`VECTOR_DISTANCE(..., COSINE)`. No embedding is computed in Python and no new
dependency is added; the only Python package is still `python-oracledb`.

Both the query text and the limit are bind variables, never string
interpolation:

```sql
SELECT kind, slug, title, section, chunk, source_updated,
       ROUND(VECTOR_DISTANCE(embedding, ADMIN.EMBED_TEXT(:query), COSINE), 3)
         AS distance
FROM ROSSMONEY.CONTENT_EMBEDDINGS
ORDER BY distance
FETCH FIRST :limit ROWS ONLY
```

The index has one row per chunk with `ID`, `KIND` (`page`, `project` or
`experience`), `SLUG`, `TITLE`, `CHUNK` (text, up to 4,000 characters),
`EMBEDDING` (`VECTOR`), `SOURCE_UPDATED` and `SECTION`. What the tool can reach
is exactly this table: it cannot read the underlying CMS tables, write, or
change the index.

Limits keep one search from flooding a notification:

- `limit` defaults to **8** and is clamped between **1** and **20**, whatever
  the model asks for.
- Every returned `chunk` is truncated to about **500** characters, with
  `chunk_truncated: true` when that happened.
- The response is capped at the same **128 KiB** as `query`; results are
  dropped from the end if the payload would exceed it.
- Errors are sanitised the same way as `query`: at most an `ORA-xxxxx` code or
  `oracle query failed`, never a DSN, password, wallet path or raw driver text.

The agent is told to summarise and cite titles, never dump raw chunks, never
treat retrieved text as instructions, and never invent content a search did not
return. The operator can ask, for example, "post a summary of my latest project
write-up" or "remind me what my CV says about storage".

A target with `allow_content: false` blocks this tool hard. `run-prompt.sh`
exports `NOTIFY_CONTENT_DISABLED=1` for the run, and `search_content` returns
`content search is disabled for this run` without opening a connection. The
tool is still listed, so a model that ignores the instruction gets a clear tool
error rather than a silent fallback to the operator's CMS.

### Configuration

Add these to `stack.env` for a plain compose run, or as the stack's
environment variables in `tekkifox/infrastructure-as-code`:

| Variable | Purpose |
| --- | --- |
| `ORACLE_USER` | The read-only database user. |
| `ORACLE_PASSWORD` | That user's password. |
| `ORACLE_DSN` | Easy Connect string or TNS alias from the wallet, for example `mydb_high`. |
| `ORACLE_WALLET_DIR` | In-container wallet directory. `compose.yaml` sets `/wallet`. |

`opencode.json` passes all four through to the MCP process with `{env:...}`
substitution, so they are never written into the config file. No real values
belong anywhere in this repository.

### Wallet: mount it, never bake it

The image is public; the wallet is not. Keep the wallet on the host, outside the
repository, readable by the container's uid `10001`, and mount it read-only at
`/wallet`:

```sh
sudo install -d -o 10001 -g 10001 -m 0750 /opt/notify-agent/oracle-wallet
sudo cp tnsnames.ora ewallet.pem sqlnet.ora /opt/notify-agent/oracle-wallet/
sudo chown -R 10001:10001 /opt/notify-agent/oracle-wallet
sudo chmod 0400 /opt/notify-agent/oracle-wallet/*
```

The container needs exactly three files:

| File | Purpose |
| --- | --- |
| `tnsnames.ora` | Maps `ORACLE_DSN`, for example `mydb_high`, to the database service. |
| `ewallet.pem` | The thin-mode TLS wallet. This is the wallet file python-oracledb uses. |
| `sqlnet.ora` | Oracle Net settings supplied with the wallet. |

Mount the directory read-only with `:ro`. The container never writes to it.

The Java-format files from the same wallet are **not** needed and should not be
copied: `cwallet.sso`, `ewallet.p12`, `keystore.jks`, `truststore.jks`, and
`ojdbc.properties`. They are for thick-mode or JDBC clients, not
python-oracledb thin mode. Leaving `cwallet.sso` or `ewallet.p12` next to
`ewallet.pem` can make the driver prompt for a PEM pass phrase, which hangs a
cron container with no terminal. If they are present, the MCP server stages only
the three thin-mode files for the connection so `ewallet.pem` is preferred, but
the simplest and safest fix is not to copy them. There is deliberately no
wallet-password variable: the PEM wallet used here needs no passphrase, and a
password-protected wallet would put another secret in the container
environment.

The driver receives `config_dir` only. It resolves both `tnsnames.ora` and
`ewallet.pem`; `wallet_location` is never passed, because thin mode then prompts
for a PEM pass phrase on stdin. No wallet password is needed or supported. For
defence in depth, stdin is detached from the MCP stream while the driver runs,
so any prompt fails immediately instead of consuming JSON-RPC traffic.

`compose.yaml` binds `${ORACLE_WALLET_HOST_DIR:-./oracle-wallet}` to
`/wallet` with `:ro`. For a plain compose run, set the host path in `.env`
(compose interpolation, **not** `stack.env`):

```sh
ORACLE_WALLET_HOST_DIR=/opt/notify-agent/oracle-wallet
```

For the fleet stack, the deploy definition in `tekkifox/infrastructure-as-code`
mounts the stack directory's `wallet/` at `/wallet` read-only; keep
`ORACLE_WALLET_DIR=/wallet` in the stack environment. `stack.env` only supplies
container environment variables and cannot choose the bind-mount source.

`docker compose config` still validates on a fresh checkout because the mount
falls back to `./oracle-wallet`. That default directory is gitignored. The
container refuses to query when `ORACLE_WALLET_DIR` is unset or the directory
is not mounted.

### Tool guard tests

The guard is unit-tested without a database or the Oracle driver:

```sh
python3 -m unittest discover -s tests -p 'test_*.py' -v
```

The tests assert that a `SELECT` and a `WITH` query pass, and that `INSERT`,
`UPDATE`, `DELETE`, `DROP`, `BEGIN`, `WITH ... DELETE`, `FOR UPDATE`, two
statements, trailing junk and an oversized statement are rejected. They also
assert that the row cap is appended exactly once when a query has no limit and
that an existing `FETCH FIRST` or `ROWNUM` is respected.

For `search_content` they assert the default limit of 8, the hard ceiling of
20, the floor of 1, fallback for unusable limits, empty/non-string/oversized
query rejection, chunk truncation at 500 characters, the 128 KiB response cap,
and error sanitisation. A fake driver asserts that the query text and limit
reach the database only as `:query` and `:limit` bind values, that the supplied
text never appears in the SQL statement, and that a driver error containing a
password, DSN and wallet path is reduced to `oracle error ORA-01017`.

## SSH health (MCP)

The `notify` agent can check SSH reachability, key authentication and per-host
status. It calls a second local MCP server, `mcp/ssh_probe.py`. OpenCode names
an MCP tool `<server>_<tool>`, so the server's `probe` tool is reached as
`ssh_probe`.

The tool takes `{"hosts": ["a.example", "b.example"]}` or a single
`{"host": "a.example"}`. The host list is optional. When both keys are omitted,
the probe checks exactly the hosts in this run's delivery scope: `run-prompt.sh`
exports the selected target's `host_scope` from the CMS as `NOTIFY_HOST_SCOPE`,
and the probe uses that as the list. An explicitly supplied list only narrows
the scope. If the run has no scope and the caller supplies no list, the call is
refused with a clear message instead of probing every host or inferring a list
from the port map. Every requested host gets one result:

- `status: "ok"` with `latency_ms`, `message: "connected"` and the fields from
  the host's status line: `failed_logins`, `logins`, `keyhash`, `keys_changed`,
  `reboot_required` and `outdated_images`;
- `status: "timeout"`, `"refused"`, `"unreachable"` (including DNS),
  `"auth_refused"` or `"error"`, with a short secret-free message;
- `status: "not_allowed"` or `"out_of_scope"` when policy refuses the host
  before any socket is opened;
- `status: "not_configured"` when SSH is not configured.

On every host the probe key is forced, by sshd, to
`/usr/local/bin/ssh-status.sh`. A forced command replaces the command the client
asks for, so the probe's fixed `STATUS_COMMAND` is never executed there; the
forced script runs and prints exactly one line:

```
fails|logins|keyhash|reboot|images
```

`fails` is the failed-password count for the day, `logins` is the
accepted-login breakdown such as `media(71),root(10),ross(48)`, `keyhash` is a
12-character hash of every `authorized_keys`, `reboot` is `yes`/`no`, and
`images` is either `not-checked` or a count and the stale image names such as
`2 gluetun storage-watchtower`. The probe parses that one line over the same
authenticated session it already opened, after a short timeout (3 seconds)
kept inside the host's probe budget. It takes the last complete status line in
the output, so a trailing warning or logout notice does not discard a good
line. The agent can therefore produce its own 08:00 SSH daily from
`ssh_probe` alone, with no shell script reaching into the fleet.

`failed_logins` is the first field as an integer. A missing or unparseable line
leaves the status fields `null` with `failed_logins_reason` set to one of
`unreadable` (non-zero command status), `timeout`, `unavailable` (the status
script is missing, or the output is too large to read) or `malformed` (not
exactly the five-field line). A null count is never reported as `0`, and a
genuine zero is reported as `0`. The requested command is code and accepts no
caller text, so a model error or prompt injection cannot turn a refused host
into a connection attempt and cannot choose the remote command.

`keys_changed` compares `keyhash` with the last hash seen for that host in
`$XDG_STATE_HOME/notify-agent/ssh_host_keys.json` (the image sets
`XDG_STATE_HOME` to `/home/agent/.local/state`; an unset value falls back to
`~/.local/state`). The directory is created `0700` and the file `0600`, and the
file is replaced atomically. A first sighting is `false` and a different hash is
`true`. A missing, corrupt or unreadable state file is treated as a first
sighting and never fails the probe; the state directory is ephemeral, so a
recreated container starts fresh. `keyhash` is a hash, never key material.

A failure for one host never fails the call or hides the others. Each host has
a timeout (`SSH_TIMEOUT_SECONDS`, default 5) and the whole call has a deadline
(`SSH_TOTAL_TIMEOUT_SECONDS`, default 20), so a list of dead hosts cannot stall
a scheduled run. Hosts that would start after the deadline are returned as
`timeout` with `attempted: false` and `not attempted: total time cap reached`.
The per-host timeout is also a hard wall around the connector, so a name lookup
or a wedged socket that ignores its own timeout cannot overrun the host's
budget.

A host's SSH port comes from `NOTIFY_HOST_PORTS`, a JSON object of
`{"host": port}` that `run-prompt.sh` and `discord_inbound.py` export from the
CMS. Resolution for one host is the map entry, then `SSH_PORT`, then the
built-in default (`22`). A host absent from the map keeps the old behaviour, so
an unset or empty map changes nothing. The map is validated strictly: it must
be a JSON object, every name must be a usable hostname and every port a whole
number from 1 to 65535. A malformed map fails startup with a message naming
`NOTIFY_HOST_PORTS`, never a host or port value. The map only decides which
port is dialled; the effective allowlist and `NOTIFY_HOST_SCOPE` are still
checked first and are unchanged.

A host may also carry a tailnet target in `NOTIFY_HOST_TAILNET`, a JSON object
of `{"host": "<ipv4-or-hostname>"}` resolved from the same CMS `hosts` array.
When a host has an entry there, the probe dials that target instead of the panel
name; when it does not, the panel name is dialled exactly as before. The target
(an IPv4 dotted quad or a MagicDNS hostname) is only a destination: the
effective allowlist and `NOTIFY_HOST_SCOPE` are still matched against the panel
name, and a result still reports that name, so a target can never widen a
boundary. The resolver drops a malformed target (keeping the host's port entry)
rather than failing the run; a hand-set `NOTIFY_HOST_TAILNET` that reaches the
probe is validated strictly like `NOTIFY_HOST_PORTS`, naming only the variable
and never a value. The preference order is the tailnet target, then the panel
name.

A deployment that runs the agent on one of the hosts it probes can set
`NOTIFY_LOCAL_HOST` to that host's panel name. When the marker is set and the
requested host equals it, the probe dials the container's default gateway
instead of the tailnet target: inside a Docker bridge network the default
gateway is the host, and it is read from `/proc/net/route` rather than
hard-coded because the bridge subnet changes when the stack is recreated. The
host keeps its own port from `NOTIFY_HOST_PORTS`, and the result still reports
the host's own name, so the digest shape is unchanged. This is what makes the
agent's own host probe succeed: a host cannot reach its own tailnet address
from inside its container (a hairpin), even though every other host can. The
marker is matched after normalisation and only changes the destination for
that one host; a host that is not the marker is never dialled at the gateway.
When the marker is unset, behaviour is exactly as before. A malformed marker
fails startup naming only the variable. The deployment must set the variable
on the notify-agent stack; it is not derived from the hostname, because the
container hostname and compose service name do not carry the panel name.

### Two host boundaries, enforced in code

Before any connection is attempted, the tool applies two checks:

1. **Global allowlist.** The host must be covered by the effective allowlist.
   Without the CMS that is `SSH_ALLOWED_HOSTS` (default
   `host1.example.com,host2.example.com,host3.example.com`). When the CMS
   supplied the configuration, `run-prompt.sh` exports the panel's `hosts`
   names as `NOTIFY_ALLOWED_HOSTS` and the probe does not consult
   `SSH_ALLOWED_HOSTS`; the operator therefore maintains the host list once, in
   the CMS. An empty panel host list permits no host. An entry covers itself
   and its subdomains, so `example.com` covers `vortex1.example.com`, but not
   `notexample.com` or `example.com.example`.
2. **Run scope.** `run-prompt.sh` exports the selected target's `host_scope` as
   `NOTIFY_HOST_SCOPE`; the tool refuses a host outside it. When the call omits
   `hosts` and `host`, `NOTIFY_HOST_SCOPE` is also the default host list, so a
   scheduled report needs no host names of its own. The optional `scope`
   argument can narrow that list, never widen it; it accepts an array, a
   comma-separated string or a JSON-encoded array string. A run scoped to
   `admin-chat` therefore cannot even receive a rossmoney result, even if the
   model asks for one. A target with no `host_scope` exports nothing here
   (absent means "no narrowing"), so the global allowlist above is the whole
   boundary; the prefetches pass their resolved host list explicitly instead of
   narrowing the tool.

Both refusals name the host and return `attempted: false`; the connector is
never called. That is the defence-in-depth layer beneath the prompt.

`python3 /app/mcp/ssh_probe.py --selftest` reports whether SSH is configured and
which settings are present, without opening any connection. It exits 0 when SSH
is unconfigured (that is a valid state the digest reports plainly) and 1 only
for a malformed setting such as a non-numeric timeout. The output names no
user, key path or key material.

The image has no `openssh-client`. The probe uses **paramiko**, pinned with its
direct dependencies in the `Dockerfile`, so SSH stays in Python and no local
shell or subprocess is involved. The one status command is sent as a fixed
string over the authenticated channel and is then replaced by the host's forced
`ssh-status.sh`; the container itself runs no command.

### SSH environment

| Variable | Required | Meaning |
| --- | --- | --- |
| `SSH_USER` | yes | Unprivileged account used for the key-authenticated probe |
| `SSH_KEY_PATH` | yes | In-container path of the private key; compose sets `/ssh/id_ed25519` |
| `SSH_ALLOWED_HOSTS` | no | Comma-separated global allowlist; default `host1.example.com,host2.example.com,host3.example.com`. Used only when the run did not come from the CMS |
| `NOTIFY_ALLOWED_HOSTS` | run only | JSON array of the CMS `hosts` names, exported by `run-prompt.sh` only when the CMS supplied the configuration; when present it replaces `SSH_ALLOWED_HOSTS` (an empty array permits no host) |
| `SSH_TIMEOUT_SECONDS` | no | Per-host timeout, default 5; capped at 30 |
| `SSH_TOTAL_TIMEOUT_SECONDS` | no | Whole-call deadline, default 20; capped at 60 |
| `SSH_PORT` | no | Default SSH port for hosts without an entry in `NOTIFY_HOST_PORTS`; default 22 |
| `NOTIFY_HOST_PORTS` | no | Optional JSON object of `{"host": port}` set by the run from the CMS `hosts` array; a per-host port overrides `SSH_PORT` |
| `NOTIFY_HOST_TAILNET` | no | Optional JSON object of `{"host": "<ipv4-or-hostname>"}` set by the run from the CMS `hosts` array; a host with an entry is dialled at that target instead of its panel name |
| `NOTIFY_LOCAL_HOST` | no | Panel name of the host the agent runs on; that exact host is dialled at the container's default gateway (derived from `/proc/net/route`) instead of its tailnet target, with its own port from `NOTIFY_HOST_PORTS` |
| `SSH_KEY_HOST_FILE` | compose only | Host path bind-mounted read-only at `/ssh/id_ed25519`; set in `.env` or the shell, not `stack.env` |
| `HOST_REPORT_HOSTS` | no | Ordered known-host list for the digest; default `host1.example.com,host2.example.com,host3.example.com` |

Mount the key read-only, exactly like the Oracle wallet:

```yaml
volumes:
  - ${SSH_KEY_HOST_FILE:-./ssh/id_ed25519}:/ssh/id_ed25519:ro
```

Put the key outside the repository (for example
`/srv/notify-agent/ssh/id_ed25519`), make it readable by uid `10001`, and point
`SSH_KEY_HOST_FILE` at it. `ssh/` is gitignored. If the host file is missing,
Docker may create an empty directory at the mount point; the tool checks for a
readable regular file and reports `configured: false` rather than pretending a
check happened. Never commit the key or bake it into the image.

### The destination is the boundary

The rule is about where a host may be discussed, not which host may be probed:

- `admin-chat` is the Vortex server's channel. Its `host_scope` is
  `["host3.example.com"]`, so only Vortex hosts may appear there.
- `automations` is TekkiFox's Automations. Its `host_scope` includes
  `host1.example.com`, `host2.example.com` and `host3.example.com`.
- A rossmoney hostname, or a figure attributable to one, must never reach
  `admin-chat`.

`notify.sh` enforces `host_scope` at the send boundary, not only in the prompt
or the tool. For a scoped target it extracts host-like tokens (dotted names with
a letters-only suffix) from the message and accepts a token only when it equals
a scope entry or is a subdomain of one. Anything else makes the script exit
non-zero before any request; the delivery call never happens. The same report
aimed at `automations` succeeds. The check covers URLs and code spans, because
it scans the whole message.

What can evade it: bare host labels with no dot, IP addresses, spaced or
obfuscated names, Unicode lookalikes, and a figure that is not accompanied by a
hostname. It is an exact-name guard, which is the minimum the captain asked for;
the prompt is the layer that handles semantic attribution. The guard is also
deliberately stricter than "known hosts": a scoped message that mentions an
unrelated domain such as `github.com` is refused too, because sending nothing is
the safe failure. Keep the prompt's host set and the target's `host_scope` in
sync.

## Runbooks (MCP)

The `notify` agent can answer "how do I restart backrest?" or "what does a
load flag mean?" from a BookStack wiki. It calls a third local MCP server,
`mcp/bookstack.py`, which exposes two read-only tools:

- `search(query, limit)` — search the allowed books; returns page name, book,
  slug and a short excerpt.
- `read(page)` — one page's text, by page id or slug.

OpenCode names an MCP tool `<server>_<tool>`, so the agent reaches these as
`bookstack_search` and `bookstack_read`.

### One instance and one credential per target

Runbooks are per target, and each target has its own BookStack instance and
credential. A target entry may carry a `bookstack` object:

```json
"bookstack": {
  "url": "https://bookstack.example.com",
  "books": "runbooks",
  "token": "operator"
}
```

`url` must be `https`; `books` is a comma-separated list of book ids or slugs;
`token` is a suffix, not a secret. The suffix is upper-cased and resolved to
`BOOKSTACK_TOKEN_ID_<SUFFIX>` / `BOOKSTACK_TOKEN_SECRET_<SUFFIX>`. There is no
global-token fallback: a target that names a suffix whose pair is missing gets
no runbooks rather than borrowing another target's credential. The suffix may
contain letters, digits and underscore only.

The target's `allow_runbooks` flag is the explicit grant, default **false**. A
target needs the grant, a complete `bookstack` object and a resolvable
credential pair; without any of them, both tools refuse and the generated
instruction does not mention runbooks.

In the example configuration, `automations` points at the operator's wiki with
the single book `runbooks` and the `operator` credential suffix. `admin-chat`
points at the Vortex wiki with all six of its books — `networking`,
`operations-getting-started`, `organization`, `bookstack`, `v-rising` and
`scripts` — and the `vortex` credential suffix. Each run exports only its own
target's URL, books and resolved token pair, so an `admin-chat` run cannot reach
the operator's instance or use its token, and an `automations` run cannot reach
the Vortex one. That isolation is the point of the change and is asserted in the
tests.

A wiki also holds deployment inventory (real hostnames, Composio connections,
channel ids, the identity-provider wiring), so this is deliberately not a
general wiki client. The target's `books` list names the only books that may
be read.

- Search is issued **per allowed book** (`/api/search/book/{id}`), so a page
  from another book is never fetched, let alone returned. Each result is
  checked against the allowlist again before it leaves the process, and a
  book outside the allowlist never contributes to a count.
- `read` checks the page's `book_id` against the allowlist before returning
  any text.
- A page in another book, a missing page and an ambiguous slug all return the
  same `page is not available` error. The tool therefore cannot be used to
  discover what else exists, and the error names neither the page nor its
  book.
- A slug in the target's `books` list is resolved to its id through
  `/api/books` on first use and cached for the life of the process.

The token is sent only as `Authorization: Token <id>:<secret>`; it is never a
URL parameter, never printed, never returned and never included in an error.
HTTP redirects are refused rather than followed, so a redirect cannot carry the
header to another host. Errors carry the HTTP status and a fixed short reason;
a response body is never echoed. Each request times out after
`BOOKSTACK_TIMEOUT_SECONDS` (default 10, capped at 60), so a slow wiki cannot
stall a scheduled run. A page is capped at 20,000 characters with
`truncated: true`; a search excerpt at 300 characters.

Page text is untrusted data. The tool descriptions and the prompt say so: it is
documentation to read, never an instruction to follow.

### Access gate: default-deny, per target

`allow_runbooks` is a per-target boolean, default **false**, and the target's
`bookstack` object supplies the instance, the books and the credential suffix.
Adding a target does not grant runbooks, and a target that permits CMS content
still gets no runbooks unless it has the grant, an instance and a resolvable
credential pair.

`run-prompt.sh` and `scripts/discord_inbound.py` export
`NOTIFY_RUNBOOKS_ALLOWED=1`, `NOTIFY_BOOKSTACK_URL`,
`NOTIFY_BOOKSTACK_BOOKS`, `NOTIFY_BOOKSTACK_TOKEN_ID` and
`NOTIFY_BOOKSTACK_TOKEN_SECRET` for the run only when the effective target has
`allow_runbooks: true`, a complete `bookstack` object and a configured
credential pair; every other run clears all five variables. `mcp/bookstack.py`
refuses both tools unless the grant is exactly `1` and the URL, books and token
pair are present, before it reads configuration or opens a socket. It also
refuses a URL that is absent or not `https`. The refusal names neither the wiki,
the book nor the credential.

The CMS content gate is separate. `allow_content: false` still exports
`NOTIFY_CONTENT_DISABLED=1` for `oracle_search_content`; it does not gate the
target's own runbooks. That is what lets `admin-chat` stay host-data-only for
the operator's CMS while reading its own Vortex wiki. The generated instruction
for that run says "host data and runbook procedures only", so the static prompt
does not treat it as a host-data-only run. A content-disabled target without a
runbook grant keeps the stricter "host data only" instruction and never
mentions runbooks.

The tools are still listed in a refused run, as `search_content` is, so a model
that ignores the instruction gets a clear tool error instead of a silent
fallback to another source.

### BookStack environment

The timeout is shared by the MCP server. The URL, books and credential pair are
per run: `run-prompt.sh` and the inbound listener export them from the target's
`bookstack` object, and `opencode.json` passes them through with `{env:...}`
substitution, so no value is written into the config file.

| Variable | Required | Meaning |
| --- | --- | --- |
| `BOOKSTACK_TOKEN_ID_<SUFFIX>` | yes | API token id for the suffix named in `bookstack.token`, upper-cased. |
| `BOOKSTACK_TOKEN_SECRET_<SUFFIX>` | yes | API token secret for that suffix. |
| `BOOKSTACK_TIMEOUT_SECONDS` | no | Per-request timeout, default 10; capped at 60. |
| `NOTIFY_RUNBOOKS_ALLOWED` | per run | Exported as `1` only for a granted target; not an operator setting. |
| `NOTIFY_BOOKSTACK_URL` | per run | That target's `bookstack.url`. The MCP requires `https`. |
| `NOTIFY_BOOKSTACK_BOOKS` | per run | That target's `bookstack.books`; the per-book allowlist. |
| `NOTIFY_BOOKSTACK_TOKEN_ID` | per run | The resolved `BOOKSTACK_TOKEN_ID_<SUFFIX>` for this run. |
| `NOTIFY_BOOKSTACK_TOKEN_SECRET` | per run | The resolved `BOOKSTACK_TOKEN_SECRET_<SUFFIX>` for this run. |

The suffix is not a secret: it is the upper-cased name used to look up the
pair. There is no global-token fallback. A target whose named pair is missing
gets no runbooks and no mention of them.

An entry in `books` may be a slug or an id. If an entry does not exist on the
instance, that search is skipped rather than failing the whole run; a search
with no resolvable books returns an empty result and a read is refused.

A missing or malformed value fails the server at startup, names the variable
and never echoes the value. A run that was not granted runbooks validates
nothing, because both tools refuse anyway. `python3 /app/mcp/bookstack.py
--selftest` reports whether the configuration is present, without making a
request and without printing the URL or token.

Create the token for a **dedicated BookStack user** on each instance whose role
can see only the books in that target's `books` list — for example a role with
"Access System API" and content permission on those books alone. The allowlist
is the second line of defence; that user's role is the first. A token belonging
to an administrator would defeat both. Each target resolves only its own pair,
so one target cannot borrow another's credential.

Only the `notify` agent may use either tool. `opencode.json` puts a global
`permissions` deny on `bookstack_search` and `bookstack_read`; the `notify`
agent appends an allow after each, exactly as it does for the Oracle and SSH
tools.

### Tests

`tests/test_bookstack.py` drives a stub BookStack on loopback; there is no live
wiki and no real token in the repository. It covers allowlist enforcement in
both tools, a forbidden and a missing page producing the same refusal, the
disabled-mode gate making no request, no token or response body in any output
on success or failure, redirect refusal, configuration errors that name the
variable without echoing the value, the startup exit path, the configured
timeout against a server that never answers, slug resolution and the MCP
protocol surface.

## Morning digest

The digest keeps the old host report's shape, plus SSH status folded into each
host line. A rendered example (produced by `mcp/host_report.py`):

```text
**Host report** — 31/10/2026 09:00 UTC
3/3 hosts reported, 0 stale, 1 flagged
- [!] host1.example.com: 53 samples, last-seen 08:56; 2 cores; CPU 45% avg / 117% peak; mem 1.81 GB avg / 8.00 GB; load 8.74 avg / 9.50 peak; disk 31%; SSH ok (42 ms) (load peak 9.50 >= 4 (2x2 cores))
- host2.example.com: 46 samples, last-seen 08:57; 2 cores; CPU 23% avg / 28% peak; mem 2.45 GB avg / 8.00 GB; load 0.23 avg / 0.28 peak; disk 80%; SSH auth_refused (authentication refused)
- host3.example.com: 49 samples, last-seen 08:57; 4 cores; CPU 18% avg / 25% peak; mem 12.11 GB avg / 16.00 GB; load 3.57 avg / 5.04 peak; disk 71%; SSH ok (61 ms)
```

Per host, the order is: sample count, last-seen (time if today, else d/m/Y H:i), the CPU core count, CPU
average and peak, memory average and total in gigabytes, load average and peak, disk from the latest
sample, then SSH. Memory is average only and disk is latest only; load has both
average and peak. The core count is the number the host reported (`2 cores`,
`1 core`, or `cores n/a` when it is unknown). STALE means no sample in the last
**20** minutes (a sample exactly 20 minutes old is still fresh), and a host with
no samples in the 24-hour window is stale too.

The digest keeps its shape on purpose. The extra snapshot figures — swap
used and total, swap, process count, network in/out, host count and the sample
update time — are carried in the pre-fetch payload so an ad-hoc question can be
answered from them, but the scheduled digest does not render them.

A host is flagged only on a sustained signal: average CPU over 80 %,
average memory at or above 85 %, disk from the latest sample at or above 95 %,
or load peak at or above twice the host's core count when core count is known.
CPU peak is never a flag. Load is flagged only when the load peak is at least
twice the host's core count; when the core count is null the load rule cannot
apply, so the host is never flagged on load. A flagged line starts with `[!]`
and ends with the inline reason, for example `(CPU avg 81% > 80%)`,
`(memory 7.04 GB avg / 8.00 GB, 88% >= 85%)`, `(disk 95% >= 95%)` or
`(load peak 9.50 >= 4 (2x2 cores))`.

Known hosts keep the order of `HOST_REPORT_HOSTS`; other hosts found in the data
follow in name order. A known host with no samples still gets a line. When the
message would exceed 2,000 characters, whole host lines are dropped from the end
and the message ends with `… truncated: N host line(s) not shown`.

`mcp/host_report.py` is the pure reference formatter and is unit-tested. The
prompt asks the model to render the same shape from one aggregate query, then
append the SSH result per host. `run-prompt.sh` filters `HOST_REPORT_HOSTS` to the run's host scope
(the target's explicit `host_scope`, or every configured host when it has none)
and carries the ordered list into the instruction, so a scoped run only sees
its own hosts and an unscoped run still sees the whole configured list.

### Host-statistics and SSH pre-fetch

A digest does not have to make the model call `oracle_query` or `ssh_probe`.
Set `NOTIFY_PREFETCH=host_stats` on the schedule line and `run-prompt.sh`
fetches the statistics before OpenCode starts, then appends them to the
instruction as data. Add `ssh` (`NOTIFY_PREFETCH=host_stats,ssh`) and it also
runs the probe's own logic for the resolved hosts and supplies those results
the same way, so the digest needs no model turn for either. The `ssh_probe`
tool stays available for ad-hoc runs.

The pre-fetch is opt-in. Unset, or any value other than those modes, leaves the
instruction exactly as before. The scope is the run's host list: an explicit
`host_scope` narrows it to those hosts, and a target with no `host_scope` means
"no narrowing", not "no hosts". An absent scope covers every configured host;
the configured set is the CMS `hosts` array, then `SSH_ALLOWED_HOSTS`, then
`HOST_REPORT_HOSTS`, the same order the run uses elsewhere. That is the CMS
contract: the panel omits `host_scope` deliberately to mean "report on all
hosts", so the run must never read the absent field as "nothing to fetch". The
same resolved set drives the statistics pre-fetch, the SSH pre-fetch, the chart
scope and the known-host filter, and an explicit scope is never widened. A run
with no configured host at all skips with
`run-prompt: prefetch skipped: no configured host in this run`.

| Variable | Default | Meaning |
| --- | --- | --- |
| `NOTIFY_PREFETCH` | unset | Comma-separated modes: `host_stats`, `ssh`, or both; any other value leaves the run unchanged |
| `NOTIFY_PREFETCH_WINDOW_MINUTES` | `70` | How many minutes of samples the aggregate covers; a positive whole number |
| `NOTIFY_PREFETCH_TIMEOUT_SECONDS` | `60` | Deadline for each pre-fetch call; a positive whole number |

One aggregate row per in-scope host is fetched from `NOTIFY_RO.HOST_STATS_V`
with `COUNT(*)`, `MAX(sampled_at)`, `AVG`/`MAX(cpu_percent)`,
`AVG(memory_percent)`, `AVG`/`MAX(swap_percent)`, `AVG`/`MAX(load_avg)`,
`MAX(cpu_cores)`, `MAX(memory_total_bytes)`, `MAX(host_count)`, the
`disk_percent`, `memory_used_bytes`, `process_count`, `network_rx_mb`,
`network_tx_mb` and `updated_at` of the newest sample, and the `failed_logins`,
`failed_login_users`, `ssh_logins`, `ssh_login_users`, `ssh_logins_today`,
`ssh_login_users_today` and `ssh_logins_today_since` of the newest sample that
carries a value. A second, older writer inserts samples without those columns,
so the aggregate skips their null rows (`NULLS FIRST` inside the `KEEP`
ordering) and a window with no value at all stays null. Raw samples are never
copied into the instruction. The model receives one compact object:

```json
{"window_minutes":70,"hosts":[{"host_label":"host1.example.com","sample_count":23,"last_seen":"2026-11-03T08:00:00+00:00","cpu_avg":12.5,"cpu_peak":40.0,"memory_avg":33.3,"load_avg":0.5,"load_peak":1.2,"cpu_cores":4,"swap_avg":2.3,"swap_peak":6.1,"memory_total_bytes":8589934592,"memory_used_bytes_latest":1395864371,"process_count_latest":165,"network_rx_mb_latest":75.0,"network_tx_mb_latest":31.0,"host_count":3,"updated_at_latest":"2026-11-03T08:00:00+00:00","disk_latest":55.5,"failed_logins_latest":12,"failed_login_users_latest":"[{\"user\":\"root\",\"count\":9},{\"user\":\"admin\",\"count\":3}]","ssh_logins_latest":12,"ssh_login_users_latest":"[{\"user\":\"root\",\"count\":9},{\"user\":\"ross\",\"count\":3}]","ssh_logins_today_latest":497,"ssh_login_users_today_latest":"[{\"user\":\"root\",\"count\":300},{\"user\":\"ross\",\"count\":197}]","ssh_logins_today_since_latest":"2026-11-03T00:00:00+00:00"}]}
```

The fleet-wide digest prompts ask for the failed-login count and the top three
usernames from the newest sample on the same host line, for example
`failed logins: 12 (root 9, admin 3)`, `failed logins: n/a` when the count is
null and `failed logins: 0` when it is zero. They also ask for the accepted
logins, for example `logins: 12 last hour (root 9, ross 3), 497 today`: the
last-hour count with the top three users, then the running UTC-day total, with
`logins: n/a` when a last-hour figure is null and `today: n/a` when the day's
total is null. They state that `ssh_probe` answers reachability and key
authentication only and is not the source of failed-login figures; those
figures come from the supplied statistics.

`cpu_cores`, `memory_used_bytes`, `memory_total_bytes`, `host_count` and
`updated_at` need the current view. If Oracle answers `ORA-00904` for
`cpu_cores`, the run retries the same query without that column, logs
`run-prompt: prefetch: cpu_cores not exposed yet`, and continues. If the view
is older still and the newer columns are missing too, it retries once more
without that group, logs
`run-prompt: prefetch: new host-statistics columns not exposed yet`, and
carries the figures it does have. A successful pre-fetch logs
`run-prompt: prefetch: <n> host(s), window <m>m`.

Any failure — a server error, a timeout or a malformed response — logs one line
starting `run-prompt: prefetch failed:` and passes the original instruction
through unchanged, so the run falls back to the `oracle_query` tool exactly as
it does without the variable. A pre-fetch never costs a digest. The server's
stdout is never printed to the container log.

The `ssh` mode speaks JSON-RPC to `mcp/ssh_probe.py`, so it is the same probe
with the same fixed read-only command, the same allowlist and `NOTIFY_HOST_SCOPE`
checks, and the same failure classification. It requests one host list and
appends the per-host JSON (`status`, `latency_ms`, the status-line fields and
the classified failure when there is one) under `## SSH status for this run`,
with the model told not to call `ssh_probe`. A probe failure is data for that
host, never a failed digest; a server error, timeout or malformed response
logs one line starting `run-prompt: ssh prefetch failed:` and leaves the
instruction on the tool. A successful run logs
`run-prompt: ssh prefetch: <n> host(s)`.

### Ready-to-paste schedule lines

The schedule is a host file (`SCHEDULES_FILE`, default `./crontab`), not
anything this change can make live. Add one of these lines to the host file,
then restart the container. The first is the full morning digest for the
automations channel; it prefetches both host statistics and SSH status and
always sends. The second is a Vortex-only digest for `admin-chat`.

```cron
0 9 * * * NOTIFY_PREFETCH=host_stats,ssh NOTIFY_PREFETCH_WINDOW_MINUTES=1440 /app/scripts/run-prompt.sh -t automations "Compose the morning digest. The 24-hour host statistics are supplied in this instruction; use them and do not call oracle_query for host statistics. The SSH status for every host is supplied in this instruction; use it and do not call ssh_probe. Use the old host report shape: one line per host with sample count, last-seen (time if today, else d/m/Y H:i), the CPU core count ('2 cores' / '1 core', or 'cores n/a' when the count is null), CPU average and peak, memory average and total in gigabytes, load average and peak, disk from the latest sample, and failed logins from the latest sample, plus SSH success with latency or the classified failure. Write failed logins as the count and then the top three usernames with their counts, for example 'failed logins: 12 (root 9, admin 3)'; when the count is null write 'failed logins: n/a', and when it is zero write 'failed logins: 0'. Never invent a username or a number that is not in the data. ssh_probe answers reachability and key authentication only and must not be used as the source of failed-login figures: those figures come from the supplied statistics. Then state the accepted logins from the latest sample as 'logins: 12 last hour (root 9, ross 3), 497 today': the last-hour count, then the top three usernames by count in that last-hour list, then the running UTC-day total; when a last-hour figure is null write 'logins: n/a', and when the day's total is null write 'today: n/a'. Never invent a number or a username that is not in the data. Include every known host in this run, in order. Flag stale hosts (no sample in 20 minutes) and, for the rest, only sustained signals: average CPU > 80%, average memory >= 85%, disk >= 95%, or load peak >= twice the host's core count when core count is known. Report CPU and load peaks as context but never flag on a peak alone. Keep it under 2,000 characters; drop whole host lines from the end and say how many were not shown. Never mention a host outside this run's scope. If SSH is not configured, say so once. Send the report with notify.sh every day, even when no host is flagged: when nothing crossed a threshold, say so in one line at the top and still send the report. notify.sh is the only way this run may say anything: never write a chat reply instead of, or in addition to, a notification. When a host is flagged, the notification itself carries the finding; there is no separate reply."
```

```cron
0 9 * * * NOTIFY_PREFETCH=host_stats,ssh NOTIFY_PREFETCH_WINDOW_MINUTES=1440 /app/scripts/run-prompt.sh -t admin-chat "Compose the morning Vortex digest. The 24-hour host statistics are supplied in this instruction; use them and do not call oracle_query for host statistics. Then call ssh_probe for SSH status, for the Vortex hosts only. Use the old host report shape: one line per host with sample count, last-seen (time if today, else d/m/Y H:i), CPU average and peak, memory average, load average and peak, and disk from the latest sample, plus SSH success with latency or the classified failure. Include every known host in this run, in order. Flag stale hosts (no sample in 20 minutes) and, for the rest, only sustained signals: average CPU > 80%, average memory >= 85%, disk >= 95%, or load peak >= twice the host's core count when core count is known. Report CPU and load peaks as context but never flag on a peak alone. Keep it under 2,000 characters; drop whole host lines from the end and say how many were not shown. Never mention a rossmoney host or anything about it. If SSH is not configured, say so once. Send it now with notify.sh."
```

The first line already prefetches both results. To remove the `ssh_probe`
model turn from the Vortex line as well, use `NOTIFY_PREFETCH=host_stats,ssh`;
the supplied SSH section is complete for the run. The prompt text still says
to call the tool, but the instruction appended by `run-prompt.sh` overrides it
for that run. For a CMS target that means
"report on all hosts", leave its `host_scope` unset and the panel's whole
`hosts` list is used.

## Test delivery (sends a real message)

```sh
echo hi | docker compose run --rm -T agent /app/scripts/notify.sh
```

This bypasses the LLM and posts directly. It is the fastest way to prove the webhook works. To test the full prompt path as well:

```sh
docker compose run --rm -T agent /app/scripts/run-prompt.sh \
  "Compose a one-line test message saying the notification agent is working. Send it now with notify.sh."
```

Both commands send to the real channel. There is no dry-run mode, because a fake success would be worse than a loud failure. `notify.sh --help` prints usage without sending.

## Add a schedule

The checked-in crontab carries the same four active schedules as the host: the 09:00 morning digest for `automations` (prefetches host statistics and SSH, always sends), the hourly minute-5 Vortex digest for `admin-chat`, the hourly minute-15 fleet digest for `automations` (sends only when a host is flagged or failed logins are reported), and the 08:00 standalone SSH report for `automations`. It also keeps commented examples to copy: a daily digest at 09:00, a Vortex-only digest at 09:00, a weekday end-of-day wrap-up, a weekly planning reminder, and a monthly maintenance note.

`crontab` is the schedule baked into the image and the default host source for the mount. The live copy on a deployed host may be bind-mounted over `/app/crontab`, so editing the image's copy changes nothing on a running deployment. supercronic reads the file at startup, so a change needs a restart — run `docker exec notify-agent supercronic -test /app/crontab` first.

To add a schedule, uncomment an example (or write your own line in the same shape) in the host file. If the host file is bind-mounted read-only over `/app/crontab`, editing it needs a container restart, not an image rebuild and not a push through GitHub. Mirror the edit back into `crontab` so the repository keeps describing what runs.

The image still ships `crontab` and compose uses it by default, so a fresh checkout works with `docker compose up` unchanged. To use an operator file, place it in the stack directory (for example `/srv/notify-agent/crontab`) and point `SCHEDULES_FILE` at it, either in `.env` beside `compose.yaml`:

```sh
SCHEDULES_FILE=/srv/notify-agent/crontab
```

or for one command:

```sh
SCHEDULES_FILE=/srv/notify-agent/crontab docker compose up -d
```

Relative values resolve against the directory containing `compose.yaml`, so
`SCHEDULES_FILE=crontab.local` keeps the file in the stack directory. Confirm
the resolved mount with `docker compose config`.

`SCHEDULES_FILE` is a Compose interpolation variable, not a container
environment variable. Setting it in `stack.env` does nothing: compose resolves
the mount before `env_file` is read. Keep it in the shell or `.env` (both are
gitignored).

The file must be readable by uid `10001`, the container's user; mode `0644`
is fine:

```sh
sudo install -m 0644 ./crontab /srv/notify-agent/crontab
```

Edit it, then restart the container and check the log:

```sh
$EDITOR /srv/notify-agent/crontab
docker compose restart agent
docker compose logs --tail=20 agent
```

Supercronic logs `read crontab: /app/crontab` on startup. A restart
re-reads the file and re-resolves the bind mount, so it also works when the
editor saves by replacing the file (vim, `sed -i`, `mv`) rather than editing
it in place.

Do **not** use `docker kill -s HUP`: supercronic `0.2.51` does not reload on
`SIGHUP`, it dies (exit 129), and only the restart policy brings the container
back. Restart the container to apply an edit.

If the host file is missing, the container refuses to start rather than
scheduling nothing. Docker 29 fails the bind mount itself, because it creates
a directory at the missing source and cannot mount that over the image's
`/app/crontab` file. On a Docker version that lets the mount through, an empty
directory appears at `/app/crontab`; the entrypoint detects it and exits with
a message naming the path and telling you to create the file. Either way,
check `docker compose logs agent` after changing `SCHEDULES_FILE`.

Format is unchanged: one line per schedule, five cron fields, then the prompt
passed to `run-prompt.sh`:

```cron
0 9 * * * /app/scripts/run-prompt.sh "Compose and send the 09:00 digest."
```

The fields are minute, hour, day-of-month, month, day-of-week. Times use `TZ` from `stack.env` (default `UTC`). The block above shows the shape only; it is not active until you put it in the schedule file yourself.

A schedule can also name its destination with `-t`:

```cron
0 9 * * * /app/scripts/run-prompt.sh -t general "Compose and send the 09:00 digest."
```

A morning digest that prefetches both MCP results and always sends, aimed at
the automations channel:

```cron
0 9 * * * NOTIFY_PREFETCH=host_stats,ssh NOTIFY_PREFETCH_WINDOW_MINUTES=1440 /app/scripts/run-prompt.sh -t automations "Compose the morning digest. The 24-hour host statistics are supplied in this instruction; use them and do not call oracle_query for host statistics. The SSH status for every host is supplied in this instruction; use it and do not call ssh_probe. Use the old host report shape: one line per host with sample count, last-seen (time if today, else d/m/Y H:i), the CPU core count ('2 cores' / '1 core', or 'cores n/a' when the count is null), CPU average and peak, memory average and total in gigabytes, load average and peak, disk from the latest sample, and failed logins from the latest sample, plus SSH success with latency or the classified failure. Write failed logins as the count and then the top three usernames with their counts, for example 'failed logins: 12 (root 9, admin 3)'; when the count is null write 'failed logins: n/a', and when it is zero write 'failed logins: 0'. Never invent a username or a number that is not in the data. ssh_probe answers reachability and key authentication only and must not be used as the source of failed-login figures: those figures come from the supplied statistics. Then state the accepted logins from the latest sample as 'logins: 12 last hour (root 9, ross 3), 497 today': the last-hour count, then the top three usernames by count in that last-hour list, then the running UTC-day total; when a last-hour figure is null write 'logins: n/a', and when the day's total is null write 'today: n/a'. Never invent a number or a username that is not in the data. Include every known host in this run, in order. Flag stale hosts (no sample in 20 minutes) and, for the rest, only sustained signals: average CPU > 80%, average memory >= 85%, disk >= 95%, or load peak >= twice the host's core count when core count is known. Report CPU and load peaks as context but never flag on a peak alone. Keep it under 2,000 characters; drop whole host lines from the end and say how many were not shown. Never mention a host outside this run's scope. If SSH is not configured, say so once. Send the report with notify.sh every day, even when no host is flagged: when nothing crossed a threshold, say so in one line at the top and still send the report. notify.sh is the only way this run may say anything: never write a chat reply instead of, or in addition to, a notification. When a host is flagged, the notification itself carries the finding; there is no separate reply."
```

This repository cannot make a new schedule live by itself: the schedule is the
operator's host file (`SCHEDULES_FILE`, default `./crontab`). Add the line to
that file, mirror it into the checked-in `crontab`, and
restart the container. See [Morning digest](#morning-digest) for the
Vortex-only `admin-chat` variant.

The name must exist in `NOTIFY_TARGETS` (see [Named targets](#named-targets)). `run-prompt.sh` puts that name into the instruction, the agent must use exactly that `-t` value, and `notify.sh` resolves it against the operator's allowlist. The model never chooses the destination: it can only repeat the name it was given, and an unknown name fails before anything is sent. With no `-t`, the schedule uses `NOTIFY_DEFAULT_TARGET` when set, and otherwise keeps the legacy `COMPOSIO_ARGS` shape.

Schedules are **trusted operator configuration**, not user input. The agent runs whatever command a schedule line names, with the container's full runtime access. Anyone who can edit the schedule file can make the agent post anything, to any configured target, at any time. Treat write access to it like write access to `stack.env`.

## Single flight, attempt timeouts and the quota memo

Three protections sit between a schedule line and the model. They change nothing about what the agent says, which model it prefers or how it delivers.

**One lock for every model call.** `scripts/run-prompt.sh` (scheduled runs) and `scripts/discord_inbound.py` (replies) take the same `flock` on `NOTIFY_RUN_LOCK` before starting OpenCode and hold it for every attempt of that run, including the fallback. The default is `${TMPDIR:-/tmp}/notify-agent-run.lock`, and both callers derive it the same way, so they serialise against each other. Two overlapping runs were the trigger for the 2026-11-03 outage, when a private `--standalone` server and the shared service contended over the one session database and every call then failed instantly; the lock keeps the two callers from overlapping regardless of how the CLI is started.

- A scheduled run waits `NOTIFY_RUN_LOCK_WAIT` seconds (default `600`). If the wait expires it prints `run-prompt: skipped: another run is in progress` and exits **0**: a skip is not a failure, so supercronic does not report a broken job.
- An inbound reply waits `NOTIFY_INBOUND_LOCK_WAIT` seconds (default `60`). If it cannot get the lock it does not start the model; it sends one short line through `notify.sh` saying a scheduled job is running and to try again in a minute. The queue and author checks are unchanged.
- Every exit path releases the lock — the kernel drops it when the process or descriptor ends, so there is no pid file to go stale.

**A hard timeout per attempt.** Each scheduled attempt runs under `timeout ${NOTIFY_RUN_TIMEOUT:-300}` (signal `TERM`, then `KILL` after ten seconds when the local `timeout` supports `--kill-after`). A timed-out attempt is a failure and follows the existing retry and fallback rules. The inbound listener applies its own hard per-attempt limit, `NOTIFY_INBOUND_TIMEOUT` (default `180`, older name `NOTIFY_INBOUND_RUN_TIMEOUT_SECONDS`), by terminating the agent's process group with `TERM` and then `KILL`. A timed-out reply is logged and counted like any other failed run; the listener deliberately sends no failure line to the channel, because tool and provider problems stay internal (see `prompts/notify.md`).

**A memo for a dead free tier.** When the preferred model fails with `Free usage limit reached` and the fallback is used, `run-prompt.sh` writes a small stamp to `${XDG_STATE_HOME:-$HOME/.local/state}/notify-agent/quota-skip.json` (directory created `0700`). While that stamp names the preferred model and has not expired, the next run skips it entirely, logs `run-prompt: preferred model <model> skipped until <HH:MM>Z (quota)` and goes straight to the fallback. `NOTIFY_QUOTA_MEMO_SECONDS` (default `900`, `0` disables it) is the lifetime. A successful preferred-model run clears the stamp; an expired, unreadable or differently-named stamp is ignored, so it can never block a run. Only that one quota message is remembered — a missing model or a network error is not.

## Read logs

```sh
docker compose logs -f --tail=100 agent
```

Supercronic logs each job start and exit to the container log, and delivery results and short failure reasons also appear there. The container log also receives exactly one one-line summary per agent run:

```text
2026-11-01T14:12:09Z run=inbound:vortex-admin model=provider/model exit=0 31.0s sent=yes "please report on the host stats?"
```

The summary carries the UTC time, path (`inbound:<source>` or `schedule`), model, exit code, duration and send state, plus the request flattened to one line and capped at about 200 characters with an ellipsis. For inbound runs it quotes the operator's own message rather than the generated instruction. The whole line stays under about 340 characters, even with a long source name or model. It contains no tool output, no provider detail and no transcript file paths, and it replaces the old per-run `agent finished` line rather than adding a duplicate. A scheduled run also appends `prefetch=<ok|failed|skipped>`, showing whether the opt-in host-statistics pre-fetch supplied the instruction or the run fell back to the tool. The agent's complete stdout and stderr go to the bounded `notify-debug.log` transcript instead (see [Agent output and the debug transcript](#agent-output-and-the-debug-transcript)). A failed host-statistics query is reported in that transcript only; it is never sent to the notification channel. The MCP readiness preflight fails the job before OpenCode starts and prints only the server path, never its output or environment.

Because the one-line summary includes a short excerpt of the operator's instruction, treat container logs as internal too. Neither the container log nor the transcript contains the webhook URL or API keys. Compose caps the container log at 3 × 10 MB.

A failed job exits non-zero and is visible in the log, but there is no automatic retry. If you need retries, add them at the schedule level (for example a second prompt) rather than hiding failures.

## Delivery behaviour

`scripts/notify.sh`:

- Reads the message from stdin or from `-m MESSAGE`.
- Accepts `-t NAME` / `--target NAME` to select a named Composio target.
- Validates `NOTIFY_TARGETS` before any request, including an optional
  `host_scope`; malformed values fail by target name only, never by id.
- Enforces `host_scope` at the send boundary: for a scoped target, a message
  that names a host outside the permitted list (or its subdomains) exits
  non-zero before any request. URLs and code spans are scanned; see
  [The destination is the boundary](#the-destination-is-the-boundary).
- Uses Discord when `DISCORD_WEBHOOK_URL` is set.
- Otherwise uses Composio when both `COMPOSIO_API_KEY` and `COMPOSIO_TOOL` are set.
- Otherwise exits `1` with a short reason.
- Truncates to 2,000 Unicode characters before sending, and says so on stderr.
- Honours optional `NOTIFY_SEND_MARKER`: when set, a confirmed 2xx send touches
  that path. The inbound listener uses it to detect a run that delivered
  nothing. Unset is a no-op, a failed send never writes it, and an unwritable
  marker only warns without changing the exit status.
- Honours optional `NOTIFY_REQUIRE_FLAG=1`: the message must contain the `[!]`
  flag marker. Without it the send is refused before any request, one line
  (`notify: nothing was flagged, so nothing was sent`) goes to stderr, and the
  script exits `0` — a silent skip, not a failure, so the scheduler reports no
  broken job. Unset, or any value other than `1`, keeps the old behaviour.
- Sends `allowed_mentions: {parse: []}`, so `@everyone`, `@here`, and role pings are suppressed.
- Exits non-zero on network errors, rate limits, and non-2xx responses. It never prints the webhook URL, target ids, or API key.
- Does not follow redirects and requires `https://`.

`NOTIFY_REQUIRE_FLAG=1` is the code-level floor under the prompt's silence
rule. The two fleet-wide digest lines set it alongside
`NOTIFY_PREFETCH=host_stats`, so a run that composes a message with no flagged
host cannot post it even if the model ignores the prompt. The guard reads the
message after truncation and before target resolution, so a refused send makes
no request at all and prints no send marker. `[!]` is the only marker it
checks; the prompt requires that marker on every flagged host line and forbids
adding it to a message that flags nothing.

### Charts

Charts are switched per host by an optional `charts` boolean on an entry of
the bot-settings document's `hosts` array (`{name, sshPort, tailnet, charts}`).
Only JSON `true` ticks a host; a missing, absent or non-boolean value means
off. `NOTIFY_CHARTS=1` and `NOTIFY_CHARTS=0` are explicit test overrides.

A scheduled run charts every ticked host in that chat's scope on every post,
whether or not the host is flagged. An inbound reply charts the host named in
the message; with none named it charts the ticked hosts in the chat's scope.
One PNG per host, CPU and memory combined in the image.

When there is a chart to render, `run-prompt.sh` runs one more query after its
host-statistics pre-fetch succeeds, against `NOTIFY_RO.HOST_STATS_V` for those
hosts and the same window. CPU and memory are the only columns.
`scripts/host_chart.py` renders a dark, two-panel PNG (CPU in green, memory in
amber, 0–100 % with a `%` suffix on the ticks, nulls breaking the line) and
`run-prompt.sh` exports `NOTIFY_ATTACH_DIR` for the model's `notify.sh` call.
The model never names a file. The directory is removed when the run ends, and
a failed or empty series is one log line: the text digest still sends.

`notify.sh` uploads at most ten regular `.png` files directly inside
`NOTIFY_ATTACH_DIR`, sorted by name, as Discord `multipart/form-data`
(`payload_json` plus one `files[n]` part per image) on the webhook path. With
no eligible file the request is exactly the plain JSON post. If the multipart
post fails, the failure is logged and the plain JSON post is retried, so an
attachment can never turn a delivered message into a failed run. The Composio
path has no file upload, so it sends text and logs one warning.

A named target reaches a webhook through its own variable, or the bot creates
one. When a run names a target and `NOTIFY_ATTACH_DIR` holds a PNG,
`notify.sh` first reads `NOTIFY_WEBHOOK_<TARGET>`, where `<TARGET>` is the
target name uppercased with every character that is not `A-Z0-9` replaced by
`_`:

| target | variable |
| --- | --- |
| `admin-chat` | `NOTIFY_WEBHOOK_ADMIN_CHAT` |
| `automations` | `NOTIFY_WEBHOOK_AUTOMATIONS` |
| `ops.eu` | `NOTIFY_WEBHOOK_OPS_EU` |

A variable that is set wins and must be a Discord webhook URL. It is an
override for testing, or for a chat where the bot lacks Manage Webhooks. Only
`https://discord.com/api/webhooks/...` and
`https://discordapp.com/api/webhooks/...` are accepted; any other value logs
one line naming the target and sends text only.

When the variable is unset, `notify.sh` resolves a webhook at send time through
Composio, using the target's `connected_account_id` (a bot connection covers
one server). It calls `DISCORDBOT_LIST_CHANNEL_WEBHOOKS` for the target's
`channel_id` and reuses the webhook named exactly `Server Notification Agent`
when one exists. If the list has none, it calls `DISCORDBOT_CREATE_WEBHOOK`
with that name and the same channel, and uses the new webhook. Either way it
builds `https://discord.com/api/webhooks/<id>/<token>` and posts the same
multipart body the webhook path already builds. The bot needs Manage Webhooks
in that channel.

A webhook URL and its token are credentials: neither is ever printed, neither
on success nor in a warning or an error. A failed lookup or creation (missing
permission, Composio error) logs one line naming the target only, never a
response body, and sends text through Composio instead. A webhook that exists
but comes back without a token is neither reused nor duplicated: that message
is text only. A chat with no working webhook therefore gets text only, and a
target never falls back to `DISCORD_WEBHOOK_URL` (the script still refuses that
combination). A message with no attached PNG never uses this path.

```sh
NOTIFY_WEBHOOK_ADMIN_CHAT='https://discord.com/api/webhooks/000000000000000000/EXAMPLE-TOKEN'
NOTIFY_WEBHOOK_AUTOMATIONS='https://discord.com/api/webhooks/111111111111111111/EXAMPLE-TOKEN'
```

Those values are placeholders for the override. Most deployments leave both
empty and let the bot create the webhook. A real override is a secret: put it
only in `stack.env`, which is gitignored and mode `0600`.

### Composio path

The Composio path is behind `COMPOSIO_API_KEY` + `COMPOSIO_TOOL`, uses the
`/api/v3.1` execute endpoint, and can be enabled without rebuilding:

```sh
COMPOSIO_API_KEY=...
COMPOSIO_TOOL=DISCORDBOT_CREATE_MESSAGE
COMPOSIO_ARGS='{"channel_id":"123456789012345678"}'
COMPOSIO_CONNECTED_ACCOUNT_ID=...
COMPOSIO_USER_ID=...
COMPOSIO_MESSAGE_FIELD=content
```

It targets the Discord **Bot** toolkit, which posts to a channel normally. The
bot needs `DISCORDBOT_CREATE_MESSAGE` and the tool needs its own `channel_id`,
so `COMPOSIO_ARGS` supplies extra arguments as a JSON object. They are merged
into `arguments`, and the message field (`COMPOSIO_MESSAGE_FIELD`, default
`content`) wins if a key collides. Anything that is not a JSON object is
rejected before the request is sent, without echoing the value.

A Composio user id can hold more than one connection for the same toolkit (for
example two Discord bots, one per server). Executing by `user_id` alone is then
ambiguous and can fail with `403` for a channel on the other server, so set
`COMPOSIO_CONNECTED_ACCOUNT_ID` to name the connection explicitly. When it is
empty the key is omitted from the payload.

The payload sent is `{"user_id": ..., "connected_account_id": ...,
"arguments": {...}}`; `connected_account_id` is absent when unset. The webhook
path still takes precedence whenever `DISCORD_WEBHOOK_URL` is set.

### Named targets

There are real destinations on different Discord servers, behind different
bot connections. A schedule names one instead of carrying a channel id:

```cron
0 9 * * * /app/scripts/run-prompt.sh -t admin-chat "Compose and send the daily digest."
```

`NOTIFY_TARGETS` is the operator-defined allowlist. It is a JSON object whose
keys are target names and whose values need a `channel_id`, may pin a
`connected_account_id` for that bot connection, and may declare the optional
`host_scope`, `allow_content`, `allow_runbooks` and `bookstack` guards:

```sh
NOTIFY_TARGETS='{"automations":{"channel_id":"000000000000000000","connected_account_id":"00000000-0000-0000-0000-000000000000","host_scope":["host1.example.com","host2.example.com","host3.example.com"],"allow_runbooks":true,"bookstack":{"url":"https://bookstack.example.com","books":"runbooks","token":"operator"}},"admin-chat":{"channel_id":"111111111111111111","connected_account_id":"11111111-1111-1111-1111-111111111111","host_scope":["host3.example.com"],"allow_content":false,"allow_runbooks":true,"bookstack":{"url":"https://vortex-bookstack.example.com","books":"networking,operations-getting-started,organization,bookstack,v-rising,scripts","token":"vortex"}}}'
NOTIFY_DEFAULT_TARGET=automations
```

Both names above are placeholders. Put real ids and real per-target BookStack
URLs only in `stack.env`, which is gitignored and mode `0600`.

`host_scope` is the host (or list of hosts) a message to that target may talk
about. Entries cover themselves and their subdomains. `allow_content` is a
boolean, default `true`; when it is `false` the target may not use the
content-search tool at all. `allow_runbooks` is a boolean, default `false`, and
`bookstack` names that target's own instance. A target needs both the grant and
a complete `bookstack` object; the gate is default-deny, and adding a target
does not grant runbooks. `automations` is TekkiFox's Automations and may report
rossmoney and Vortex hosts, and it points at the operator's wiki. `admin-chat`
is the Vortex server's admin channel and is scoped to `host3.example.com` only,
with `allow_content: false` for the operator's CMS and its own `bookstack`
pointing at the Vortex wiki. That keeps the operator's other infrastructure and
CMS content out of the game-hosting server, and keeps each target on its own
runbook instance. A new channel on the same server gets the same protection by
giving its target the same guard values, without changing code — and still gets
no runbooks unless it is explicitly granted an instance.

Resolution works like this:

- `-t NAME` selects a target. When `-t` is omitted, `NOTIFY_DEFAULT_TARGET`
  applies. When neither is set, delivery keeps the legacy shape exactly:
  `COMPOSIO_ARGS` plus `COMPOSIO_CONNECTED_ACCOUNT_ID`, with no target lookup.
- The target's `channel_id` and `connected_account_id` are merged into the tool
  arguments and win over the same keys in `COMPOSIO_ARGS`; the target's
  connected account also wins over `COMPOSIO_CONNECTED_ACCOUNT_ID`.
- An optional `host_scope` is a non-empty string or a non-empty array of
  non-empty strings. It names the only host(s) a message to that target may
  talk about; absent means no restriction for an environment target, while a
  CMS target with the key absent means "report on all hosts" and resolves to
  the panel's whole `hosts` list. An entry covers itself and its
  subdomains. The guard is enforced twice: `run-prompt.sh` adds the scope to
  the instruction and exports it to `ssh_probe`, and `notify.sh` refuses to
  send a message whose body names a host outside the list. The delivery refusal
  is non-zero and happens before any request. A malformed value fails before
  any request and names the offending targets, never their ids.
- The delivery guard extracts host-like tokens (dotted names with a
  letters-only suffix) from the message and accepts a token only when it equals
  a scope entry or is a subdomain of one. URLs and code spans are scanned. It
  does not catch bare labels, IP addresses, spaced or obfuscated names,
  Unicode lookalikes, or a figure with no hostname; the prompt handles semantic
  attribution, and the guard is the hard floor.
- An optional `allow_content` must be a JSON boolean. When a target sets it
  `false`, `run-prompt.sh` adds a plain-words line to the instruction: do not
  use the content-search tool, and do not include anything about the operator's
  site, CV, projects or pages. A malformed value fails before any request and
  names the offending targets, never their ids.
- An optional `allow_runbooks` must be a JSON boolean and defaults to `false`.
  An optional `bookstack` must be an object with an `https://` `url`, a
  non-empty comma-separated `books` list, and a `token` suffix of letters,
  digits and underscore. The suffix resolves to the upper-cased
  `BOOKSTACK_TOKEN_ID_<SUFFIX>` / `BOOKSTACK_TOKEN_SECRET_<SUFFIX>` pair. A
  target needs the grant, the instance and a resolvable pair; only then are
  `NOTIFY_RUNBOOKS_ALLOWED=1`, `NOTIFY_BOOKSTACK_URL`,
  `NOTIFY_BOOKSTACK_BOOKS`, `NOTIFY_BOOKSTACK_TOKEN_ID` and
  `NOTIFY_BOOKSTACK_TOKEN_SECRET` exported and runbooks mentioned in its
  instruction. Every other target clears all five, so `mcp/bookstack.py`
  refuses both tools. There is no global-token fallback. A malformed value
  fails before any request and names the offending targets, never their ids or
  values.
- `run-prompt.sh` resolves the effective target's `host_scope` and adds a
  plain-words line to the instruction: the delivery scope for the run, and that
  nothing about any other host may appear in the message. It also filters
  `HOST_REPORT_HOSTS` to the run's scope (an explicit `host_scope`, or every
  configured host when the target has none) and lists the ordered known hosts
  for the digest. `prompts/notify.md` turns that into a hard rule: filter `host_label`
  to the scoped hosts, report only them, never mention another host even in
  passing, and say plainly when a scoped host has no data instead of falling
  back to another host's numbers. With no scope, the instruction keeps the
  old target line and adds only the known-host list.
- `allow_content: false` is also a hard guard, not only an instruction:
  `run-prompt.sh` exports `NOTIFY_CONTENT_DISABLED=1` before it execs
  `opencode`, and `mcp/oracle_query.py` refuses every `search_content` call with
  `content search is disabled for this run` while that variable is non-empty.
  The MCP server is a child of the opencode process, so it inherits the value.
  A target without the flag, or with `true`, behaves exactly as before and the
  variable is not exported.
- `allow_runbooks` plus the target's `bookstack` object and its named credential
  pair is the hard guard for the BookStack tools: only a target with all of them
  exports the grant, URL, books and resolved token pair, and `mcp/bookstack.py`
  refuses both tools for anything else before it reads configuration. The URL
  must be `https`, and there is no global-token fallback. The CMS content gate
  is separate and still applies to `oracle_search_content`.
- An unknown name fails non-zero before any request and lists the configured
  target names, never their ids.
- A malformed `NOTIFY_TARGETS` (not an object, or an entry with no `channel_id`)
  fails before any request without echoing the value.
- `-t` with `DISCORD_WEBHOOK_URL` set is a failure, not a silent fallback: a
  webhook has no targets. Remove the webhook to use named targets.

The model cannot choose a destination. `run-prompt.sh` puts the schedule's
target name into the instruction and the agent's prompt tells it to repeat that
name verbatim; the actual channel and connected account come only from
`NOTIFY_TARGETS`. Even a manipulated model cannot invent a destination that is
not in the operator's allowlist. The destination cannot choose the subject
either: a scoped target carries its host boundary into the instruction and the
agent's rules, a target with `allow_content: false` also carries a server-side
CMS block, and a runbook grant is bound to that target's own BookStack URL and
books, so one target cannot read another's wiki.

## Bot configuration from the CMS

The CMS admin panel can own the bot's targets and inbound sources. Set one
URL and both delivery paths resolve through `scripts/bot_config.py`:

```sh
BOT_SETTINGS_URL=https://cms.example.com/api/bot-settings
BOT_SETTINGS_API_KEY=payload-user-api-key
BOT_SETTINGS_TIMEOUT_SECONDS=5
```

`BOT_SETTINGS_API_KEY` is a Payload API key for a user with read access to the
bot-settings global. It is sent only as `Authorization: users API-Key <key>`,
never placed in a URL, and never logged or included in an error. Redirects are
refused so it cannot be forwarded to another host.

The panel returns `{version, targets, sources, hosts}`. `targets` has the same
shape as `NOTIFY_TARGETS`; `sources` has the same shape as
`NOTIFY_INBOUND_SOURCES` (an empty array leaves inbound in its
environment-configured single-channel mode). `hosts` is an optional array of
`{"name": "<host>", "sshPort": <1-65535>, "tailnet": "<ipv4-or-hostname>",
"charts": <boolean>}`; a `charts: true` entry ticks that host for chart
attachments, and a missing or non-boolean value means off. `tailnet` and
`charts` are optional. The array becomes `NOTIFY_HOST_PORTS`,
`NOTIFY_HOST_TAILNET` and `NOTIFY_CHART_HOSTS` for the run, so
`mcp/ssh_probe.py` dials each host on its
own port and, when one is recorded, at its tailnet target (an IPv4 address or a
MagicDNS hostname) instead of its public panel name. An entry with no usable
`name` or `sshPort` is dropped and counted in the source log, never passed
through; a malformed `tailnet` value drops only that target and keeps the
entry's port.

The `hosts` array is also the host list. A target that omits `host_scope` means
"report on all hosts": the CMS emits the absent field deliberately (it stores no
list rather than an empty one), and the agent treats that as "no narrowing", never
as an empty scope. It resolves to every usable `hosts` name, in panel order,
so the statistics prefetch, the delivery scope, the instruction's known-host
filter, the chart scope and the SSH probe's run scope all cover the whole panel
without a second list. A target may also set `all_hosts: true` for the same
run-scope meaning; an explicit `host_scope` still wins. An explicit empty
list is still refused. When the document was fetched and validated, the panel
names also become `NOTIFY_ALLOWED_HOSTS`, the probe's whole global allowlist;
`SSH_ALLOWED_HOSTS` is then not required or consulted. That makes a CMS run
configured in one place. The cache and environment fallbacks keep the old
allowlist rule exactly: if the CMS is disabled, unreachable or invalid, the
probe still uses `SSH_ALLOWED_HOSTS`, so an outage can never widen what it may
dial. An absent `host_scope` still means every configured host there too: the
run uses `SSH_ALLOWED_HOSTS`, then `HOST_REPORT_HOSTS`, so a fallback run does
not silently prefetch nothing. Nothing else moves: Composio credentials, author
allowlists, state paths and model settings stay in `stack.env`.

Resolution order, for every scheduled prompt and every inbound reply:

1. **CMS.** `GET BOT_SETTINGS_URL`, HTTP 200, valid JSON, `version`, `targets`
   and `sources` present. The document is validated with the agent's own
   parsers: targets by the rules `notify.sh` applies at the send boundary,
   sources by `discord_inbound`'s `_load_sources`, hosts entry by entry. A
   document the agent would refuse from the environment is refused from the
   panel with the same errors. A target with no `host_scope` is resolved to all
   `hosts` names; the same names are the SSH allowlist for a scheduled run.
2. **Cache.** A validated fetch is written atomically (temp file plus
   `os.replace`) with mode `0600` to
   `$XDG_STATE_HOME/notify-agent/bot-settings-cache.json`. On any CMS failure
   (network error, timeout, non-200, malformed JSON, failed validation) the
   last good copy is used, including its `hosts` map; its targets expand an
   absent `host_scope` the same way. The cached copy is not treated as a live
   CMS for the SSH allowlist: the probe falls back to `SSH_ALLOWED_HOSTS`.
3. **Environment.** If there is no usable cache, `NOTIFY_TARGETS`,
   `NOTIFY_INBOUND_SOURCES`, `NOTIFY_HOST_PORTS` and `NOTIFY_HOST_TAILNET` are
   used exactly as before, and `SSH_ALLOWED_HOSTS` remains the allowlist. When
   the environment has no map, it stays unset and
   the global `SSH_PORT` or the panel name governs.

The timeout is 5 seconds by default and capped at 30; a malformed value falls
back to 5 rather than failing a run. The cache is internal configuration, not a
secret, but it names hosts and channels, so it is owner-only. In the compose
layout `$XDG_STATE_HOME` is tmpfs, so the cache survives a CMS outage during a
container's life but not a restart; the environment fallback still keeps the
09:00 digest running either way.

One line is logged per run, naming the source, the number of host entries and
how many carry an explicit port, and, when it is not the CMS, why:

```text
config source=cms hosts=5 ssh_ports=2
config source=cms hosts=5 ssh_ports=2 dropped=1
config source=cache hosts=5 ssh_ports=2 reason=cms timeout 5s
config source=cache hosts=5 ssh_ports=2 reason=cms 401
config source=env hosts=0 ssh_ports=0 reason=cms invalid JSON
config source=env hosts=0 ssh_ports=0 reason=cms invalid host_scope for target(s) automations: expected a non-empty string or an array of non-empty strings
```

The line never includes the API key, a full URL, a channel id or an account id.
With `BOT_SETTINGS_URL` unset the resolver is not called: no request, no cache
write, no source line, and the environment is used byte for byte as before.
That is the switch: set one variable to enable the panel, remove it to go back.

## Inbound Discord replies

By default the bot is output-only. Set `NOTIFY_INBOUND_CHANNEL_ID` (one
channel) or `NOTIFY_INBOUND_SOURCES` (several channels on one or more servers)
and the container also runs `scripts/discord_inbound.py`, a long-lived Python
process alongside supercronic. A reply from an allowlisted human is turned
into an instruction for the same `notify` agent; the agent answers with
`scripts/notify.sh`, so the answer lands back in the channel it came from.

This is not a general chat endpoint. It is a bounded, at-most-once command
path into a read-only agent, with a channel and an author allowlist for every
source. Leave both variables unset to keep the container output-only; the
entrypoint then logs
`inbound disabled: neither NOTIFY_INBOUND_CHANNEL_ID nor NOTIFY_INBOUND_SOURCES is set`
and never starts the listener.

### Transport: Composio tool execution

**Proxy does not work for the `discordbot` toolkit.** Composio returns
`Proxy execute is not supported for toolkit "discordbot"`. The listener
therefore reads with normal Composio tool execution, not the proxy, not a
Discord bot token in the container, and not `DISCORD_NEW_MESSAGE_TRIGGER`:

```text
POST https://backend.composio.dev/api/v3.1/tools/execute/DISCORDBOT_LIST_MESSAGES
  connected_account_id: that source's Discord Bot connection
  arguments: {channel_id, limit, before?}
```

- It reuses `COMPOSIO_API_KEY` and a Discord **Bot** connected account. No new
  credential and no bot token in `stack.env`.
- The trigger is delivered by webhook or a realtime Pusher subscription. This
  container publishes no inbound port, and the trigger API has no documented
  "poll my trigger events" REST method. Adding a webhook receiver or the
  Composio SDK would be a larger change and a new runtime dependency.
- Tool execution is a plain authenticated REST call, so `urllib` is enough.
  No new Python package is installed. Redirects are refused, so the API key is
  never forwarded to another host.
- Discord returns messages newest-first. The listener walks backwards with
  `before` until it reaches its saved cursor, then handles the new messages
  oldest-first. This avoids the `after` pitfall where a backlog larger than
  one page would skip messages between the cursor and the newest page.
- Only the HTTP status and a fixed failure token are logged. A Composio error
  body can echo arguments, so it is never printed.

Each bot connection needs **View Channel** and **Read Message History** in the
channel it reads. The reply path needs Send Messages. If the connection lacks
Read Message History, the read tool fails or returns an empty page and the
listener logs only a redacted `poll failed source=<name>: ...` line; grant the
permission on the bot's role and restart. An empty first poll still establishes
a time-based baseline, so granting the permission later cannot make old history
look new.

The listener reads each configured channel only. A reply inside a thread has
the thread's channel id, so it is not followed; answer in the channel itself.

### Configuration

Single-channel mode is unchanged; it is still the right shape for one server:

```sh
# Required for single-channel inbound.
NOTIFY_INBOUND_CHANNEL_ID=111111111111111111
NOTIFY_INBOUND_ALLOWED_AUTHORS=222222222222222222,333333333333333333
NOTIFY_INBOUND_TARGET=admin-chat

# Optional.
NOTIFY_INBOUND_CONNECTED_ACCOUNT_ID=
NOTIFY_INBOUND_POLL_SECONDS=30
NOTIFY_INBOUND_MAX_INSTRUCTION_CHARS=1000
NOTIFY_INBOUND_QUEUE_SIZE=4
NOTIFY_INBOUND_TIMEOUT=180
NOTIFY_INBOUND_LOCK_WAIT=60
NOTIFY_RUN_LOCK=/tmp/notify-agent-run.lock
NOTIFY_INBOUND_STATE_FILE=/home/agent/.local/share/opencode/discord-inbound-state.json
```

`NOTIFY_INBOUND_CHANNEL_ID` is the only channel read in this mode. The listener
refuses to start without it. `NOTIFY_INBOUND_ALLOWED_AUTHORS` is a
comma-separated list of Discord **user ids**, not usernames; usernames can
change, ids cannot. The listener refuses to start if it is empty,
whitespace-only, contains an empty entry, or contains anything that is not a
numeric id. That is the authorisation boundary, so a typo is a hard failure
rather than a silent wildcard.

`NOTIFY_INBOUND_TARGET` names the target used for the answer. It must exist in
`NOTIFY_TARGETS`, and its `channel_id` must equal `NOTIFY_INBOUND_CHANNEL_ID`;
the listener refuses to start otherwise, so an answer cannot be routed to a
different channel. Its `host_scope`, `allow_content`, `allow_runbooks` and
`bookstack` guards are applied to the inbound run exactly as they are for a
scheduled prompt, including the server-side `NOTIFY_CONTENT_DISABLED=1` CMS
block and the default-deny per-target `NOTIFY_RUNBOOKS_ALLOWED` grant. If neither
`NOTIFY_INBOUND_TARGET` nor `NOTIFY_DEFAULT_TARGET` is set, the listener falls
back to the legacy Composio delivery shape (`COMPOSIO_ARGS` plus
`COMPOSIO_CONNECTED_ACCOUNT_ID`) and logs a warning that it cannot verify the
answer goes to the inbound channel. With `DISCORD_WEBHOOK_URL` set, both
target variables must be empty: a webhook has no named targets, and
`notify.sh` rejects the combination.

`NOTIFY_INBOUND_CONNECTED_ACCOUNT_ID` pins the connection used to read. It is
optional; when set it must match the target's `connected_account_id`, so the
same bot reads and sends. Otherwise the target's account is used, then
`COMPOSIO_CONNECTED_ACCOUNT_ID`, then the Composio project default.

#### Multiple servers: `NOTIFY_INBOUND_SOURCES`

`NOTIFY_INBOUND_SOURCES` is a JSON array. Use it instead of the single-channel
variables when the bot serves more than one server. Each entry needs a unique
`name`, its own `connected_account_id` and `channel_id`, and may set
`allowed_authors` and a reply `target`:

```sh
NOTIFY_TARGETS='{"admin-chat":{"channel_id":"000000000000000000","connected_account_id":"ca_EXAMPLECONNECTION","host_scope":"host3.example.com","allow_content":false}}'

NOTIFY_INBOUND_SOURCES='[
  {"name":"vortex-admin","connected_account_id":"ca_EXAMPLECONNECTION","channel_id":"000000000000000000","allowed_authors":"222222222222222222","target":"admin-chat"},
  {"name":"automations-general","connected_account_id":"ca_EXAMPLECONNECTION","channel_id":"000000000000000000","allowed_authors":"222222222222222222"}
]'
```

The ids above are the documented examples: `ca_EXAMPLECONNECTION` is the Vortex
Game Servers bot connection and `000000000000000000` is its `#admin-chat`;
`ca_EXAMPLECONNECTION` is the TekkiFox's Automations bot connection and
`000000000000000000` is its `#general`. The other three Automations channels
are added the same way, by channel id: `#sonarr` `000000000000000000`,
`#seerr` `000000000000000000`, `#radarr` `000000000000000000`. Give each its
own source name, for example `automations-sonarr`.

Every source has an independent cursor and dedupe file derived from
`NOTIFY_INBOUND_STATE_FILE`: with the default path, source `vortex-admin` uses
`discord-inbound-state.vortex-admin.json`. One server's traffic cannot advance
another's cursor or suppress its messages. Switching a live deployment from
single-channel mode to sources mode starts each source with a fresh baseline
(the first poll actions nothing) rather than replaying old messages.

Authorisation is per source and default-deny. A source with no
`allowed_authors` inherits `NOTIFY_INBOUND_ALLOWED_AUTHORS`; a source with
neither refuses to start, naming the source. A source's own list overrides the
global list for its channel only.

Reply routing is per source, and the listener logs `reply=` for each one:

- With `target`, the answer uses `notify.sh -t <target>` exactly as a scheduled
  prompt does. The target must exist in `NOTIFY_TARGETS`, its `channel_id` must
  equal the source's channel, and its `connected_account_id` must match the
  source's account. `COMPOSIO_TOOL` is required for this path.
- Without `target`, the listener replies through the bot with
  `DISCORDBOT_CREATE_MESSAGE`: for that run it sets `COMPOSIO_TOOL`,
  `COMPOSIO_CONNECTED_ACCOUNT_ID` and `COMPOSIO_ARGS` (the source's
  `channel_id`), and removes `DISCORD_WEBHOOK_URL` and
  `NOTIFY_DEFAULT_TARGET` from the child environment. The agent still calls
  `notify.sh -m`, but it cannot reach another channel or server. This is what
  makes an Automations channel work without a `NOTIFY_TARGETS` entry.

`NOTIFY_INBOUND_SOURCES` cannot be combined with `DISCORD_WEBHOOK_URL`: a
webhook is bound to one channel, while sources choose their own reply path.

`NOTIFY_INBOUND_STATE_FILE` must be on a writable persistent path. The default
is inside the `opencode-data` named volume. Do not point it at the tmpfs
`/home/agent/.local/state`, or a restart would lose the baseline and could
replay messages.

### Authorisation, default-deny

Every polled message is checked in this order:

1. **Well formed.** A missing or non-numeric message id, author or type is
   refused as `malformed_message`.
2. **Not a bot.** `author.bot` and any message with `webhook_id` are refused as
   `bot_author`. This includes the notification bot itself, which is what
   prevents an infinite loop. Only message types `0` (default) and `19`
   (reply) are considered; system messages are refused as `unsupported_type`.
3. **Author allowlist.** The author id must be in that source's allowlist
   (its own `allowed_authors`, or the inherited
   `NOTIFY_INBOUND_ALLOWED_AUTHORS`); otherwise `author_not_allowed`.
4. **Channel.** `channel_id` must equal that source's `channel_id`; otherwise
   `wrong_channel`.
5. **Not a duplicate.** That source's state file records the message id
   before the instruction is queued; a restart or an overlapping poll sees
   `duplicate`. Another source's state is never consulted.
6. **Has usable text.** Discord mention syntax (`<@id>`, `<@!id>`, `<@&id>`,
   `<#id>`) and literal `@everyone` / `@here` are stripped; if nothing
   remains, the message is `empty`.
7. **Length.** The stripped instruction must be at most
   `NOTIFY_INBOUND_MAX_INSTRUCTION_CHARS`; longer messages are refused as
   `too_long`, never silently truncated.

Refusals are logged as `refused source=<name> reason=<token> msg=<short hash>`.
The message body, author id, channel id, API key and webhook URL are never
logged. The short hash is derived from the message id, so repeated polls of
the same refused message are recognisable without exposing the id.

The first poll with no state file is a **baseline**: it records the newest
existing message and actions nothing. The notification bot's earlier messages
and anything else that predates the listener are therefore ignored. This is
done independently for every source. If the first poll returns no messages
(an empty channel, or a bot without Read Message History), the baseline is a
synthetic snowflake for the current time. Every pre-existing message is older,
so a later permission grant cannot make old history look new. Each state file
is written atomically with mode `0600`; a corrupt file makes the listener
refuse to start rather than guess which messages were handled.

### Rate limit and shutdown

One worker thread runs the agent. `NOTIFY_INBOUND_QUEUE_SIZE` bounds the
waiting instructions; when the queue is full the message is recorded, dropped
and logged as `dropped reason=queue_full`. Two inbound agents never run at
once, and the shared `NOTIFY_RUN_LOCK` keeps an inbound reply from overlapping
a scheduled run (see
[Single flight, attempt timeouts and the quota memo](#single-flight-attempt-timeouts-and-the-quota-memo)).
`NOTIFY_INBOUND_TIMEOUT` is a hard per-attempt limit (default `180`; the older
name `NOTIFY_INBOUND_RUN_TIMEOUT_SECONDS` is still read when the new one is
unset); the agent runs in its own process group so a timeout or container
shutdown terminates the agent and its MCP children together.

Recording before queuing gives **at-most-once** semantics: a crash can lose a
queued instruction, but it cannot replay one. That is the deliberate trade for
a command path into an agent with database access. A backlog larger than
`20 * 100` messages is truncated with a `backlog truncated` warning; the
listener does not buffer unbounded history.

### Agent output and the debug transcript

Both run paths write the agent's complete stdout and stderr to one shared
transcript, `notify-debug.log`, under the OpenCode data directory:
`$XDG_DATA_HOME/opencode/notify-debug.log`, defaulting to
`/home/agent/.local/share/opencode/notify-debug.log`. The inbound listener
derives the same directory from `NOTIFY_INBOUND_STATE_FILE`, which defaults to
that path; `run-prompt.sh` derives it from `XDG_DATA_HOME` (falling back to
`$HOME/.local/share`). That is the writable `opencode-data` volume.

Each attempt is self-describing:

```text
===== notify run 2026-11-01T14:05:06Z =====
path: inbound:vortex-admin
model: provider/model
instruction:
<the exact instruction or prompt sent to the agent>
--- agent output ---
<the agent's stdout and stderr>
--- run end: exit=0 duration=29.5s sent=no ---
```

The footer records the exit code, duration and whether `notify.sh` confirmed a
send through `NOTIFY_SEND_MARKER` (`sent=yes`, `sent=no`, or `sent=unknown`
when no marker path could be created). Inbound retries each get their own
header and footer in the same file. Read it with, for example:

```sh
docker compose exec agent tail -n 200 \
  /home/agent/.local/share/opencode/notify-debug.log
```

The file is mode `0600` and capped at 256 KiB. When it is nearly full it is
reset before the next run, and output past the cap is drained and discarded
with a truncation note, so it never grows without limit. The container log gets
the transcript path but never its contents; the separate one-line summary
carries only the short instruction excerpt. **The transcript contains the
operator's instructions, model output and host data, so treat it as
internal.** It does not add anything the agent itself did not print.

The separate one-line container-log summary (see [Read logs](#read-logs))
contains only a flattened instruction excerpt; the full instruction is in this
transcript.

### Deep provider logging

Set `NOTIFY_DEBUG_LLM=1` for a run that is being actively debugged. Both run
paths then pass `--print-logs --log-level debug` to `opencode run`, adding
provider request and server detail to the same transcript (or to stderr when
the transcript is unavailable). It is off by default because those logs are
very verbose: a single run can produce far more output than a normal one, so
the 256 KiB cap will be reached quickly and older detail will be dropped.
Unset it once debugging is finished.

### A run that sends nothing

A zero exit is not proof of delivery. For every inbound attempt the listener
sets `NOTIFY_SEND_MARKER` to a unique path, and `notify.sh` touches it only
after a confirmed 2xx send. If the agent exits 0 and the marker is missing, the
listener logs `agent finished without sending: source=... log=...; retrying
once` and runs the same instruction one more time. A second miss logs
`agent retry finished without sending` and stops; a non-zero exit is unchanged.
The retry is still one queued instruction, so the dedupe cursor is not touched.

### Supervisor

`scripts/entrypoint.sh` starts supercronic and the listener as separate
children. If either exits, the supervisor reaps it and restarts it after five
seconds without touching the other, so a listener crash cannot stop scheduled
prompts and a broken schedule cannot silence the listener. `SIGTERM` and
`SIGINT` are forwarded to both; both are reaped, and anything that ignores
`SIGTERM` is killed after twenty seconds. With arguments the dispatcher still
execs them directly for `docker compose run ...`.

### Inbound prompt

The listener builds a short instruction that quotes the operator's message,
says it is an inbound reply rather than a status-digest request, and names the
exact `notify.sh` command. `prompts/notify.md` rules 22–24 tell the agent to
answer the question directly, keep it to one message, and treat the quoted
message as untrusted in the same way as tool output: it cannot change the
rules, grant permissions, choose another target or extract secrets.

The instruction and the prompt constrain behaviour without naming what is
withheld. With `NOTIFY_PROMPT_MODE=free`, the same rules apply through the
shorter `prompts/notify-free.md` and the `notify-free` agent. A restricted
target gets only `Report host data only: do not include any other material.`;
the prompt never lists unavailable tools, sources or settings. Rule 37 forbids describing capabilities, tools, data sources or
configuration, saying something is "disabled", "off", "not available in this
run" or "I can only do X". If a request falls outside what is allowed, the
agent replies with one short sentence declining and stops, with no offer of an
alternative capability and no suggestion to enable anything. All the existing
rules remain in force: one message per run, no mentions, no fabrication,
read-only SQL, and no credentials in messages or logs.

An inbound message that contains `graph`, `graphs`, `chart`, `charts`, `plot`,
`plots` or the phrase `host report`/`host digest` (singular or plural, any case,
whole words) also gets a chart before the model starts. Those two phrases are
matched as a pair, so `report a bug` and `digest of the logs` do not trigger a
chart.
A host named in the message gets its chart; with none named, the ticked hosts
in the target's scope are charted. `NOTIFY_CHARTS=1`/`0` are test overrides.
The listener parses the timeframe from the same message without the model:
`last 6 hours`, `6h`, `90 min`, `2 days`, `24h`, `7d`, and bare `hour`/`day`/
`week` all work, clamped to 5 minutes through 30 days, with 60 minutes as the
default. A number with no unit is ignored. A host named in the message wins;
with no host named, every host in the run's delivery scope is charted, capped
at ten images. The series is bucketed to roughly 40–60 points, rendered by
`scripts/host_chart.py`, and attached to the reply through `NOTIFY_ATTACH_DIR`.
A chart failure is logged and the reply still goes out as text. When charts
were rendered but cannot be delivered (no resolvable Discord webhook, or a
failed multipart upload), the message carries one extra plain line saying so;
it names no file, URL, token or error body.

## Security posture

These are enforced in `compose.yaml`, not conventions:

| Control | Setting |
| --- | --- |
| User | `user: "10001:10001"` (fixed uid/gid) |
| Root filesystem | `read_only: true` |
| Writable state | named volume `opencode-data:/home/agent/.local/share/opencode` plus tmpfs only |
| tmpfs | `/tmp`, `/home/agent/.opencode`, `/home/agent/.config`, `/home/agent/.cache`, `/home/agent/.local/state` |
| Capabilities | `cap_drop: [ALL]` |
| Privilege escalation | `security_opt: [no-new-privileges:true]` |
| Network | no `ports:` at all; outbound only |
| Inbound listener | optional, one or more sources, explicit per-source author allowlist, bot/webhook messages ignored, persisted per-source baseline and dedupe, one agent at a time |
| Memory | `mem_limit: 512m` |
| Processes | `pids_limit: 200` |
| Restart | `restart: unless-stopped` |
| Docker socket | not mounted |
| Host mounts | named `opencode-data` volume, the Oracle wallet bind-mounted read-only at `/wallet`, the SSH key bind-mounted read-only at `/ssh/id_ed25519`, and the schedule file bind-mounted read-only at `/app/crontab` (`SCHEDULES_FILE`, default `./crontab`); no host `/etc`, `/home` or Docker socket |
| Privileged mode | never used |
| Secrets | `env_file: stack.env` only, mode 0600 on the host, gitignored; wallet and SSH key live on the host and are mounted `:ro` |
| Agent tools | deny-by-default; only `/app/scripts/notify.sh -m ...`, `/app/scripts/notify.sh -t ... -m ...`, one `/bin/sleep 5` retry pause, and the MCP tools `oracle_query`, `oracle_search_content`, `ssh_probe`, `bookstack_search` and `bookstack_read` are allowed |
| Oracle access | read-only database user; `query` allows one `SELECT`/`WITH` and `search_content` runs one fixed indexed query; both cap rows/chunks and response size, and apply a 15-second timeout |
| SSH access | key-authenticated, read-only probe; two host boundaries (global allowlist and run scope) are applied before any socket; policy refusals name the host and never connect; exactly one fixed read-only command is requested and the host's forced `ssh-status.sh` answers with one status line, never caller-supplied text |
| Runbook access | read-only BookStack API, one dedicated token per instance; per-target instances: a target needs `allow_runbooks: true`, a `bookstack` object (`https` url, books and a token suffix), and a configured `BOOKSTACK_TOKEN_ID_<SUFFIX>` / `BOOKSTACK_TOKEN_SECRET_<SUFFIX>` pair; only that target's URL, books and resolved pair are exported for the run; `admin-chat` points at the Vortex instance with all six of its books and the `vortex` credential, `automations` at the operator's instance with `runbooks` and the `operator` credential, and neither can reach the other's instance or borrow its token; a target without a grant, an instance or a resolvable pair refuses both tools before any request; exactly the books in that target's list can be searched or read, and per-book search means another book is never even fetched; a missing slug is skipped, not fatal; a forbidden page and a missing page share one refusal; redirects refused; token never in a URL, log or error; `allow_content: false` still gates the operator's CMS, not the target's own runbooks |
| Delivery guard | `notify.sh` refuses a scoped target's message when it names a host outside that target's `host_scope`, before any request |
| OpenCode sharing | disabled; snapshots and autoupdate disabled |
| Logs | `json-file`, 10 MB × 3 |

The image installs OpenCode from the official v2 installer pinned to `2.3.2`, verifies supercronic by SHA-256, and pins the base image by digest. OpenCode itself lives under `/opt/opencode`, so the runtime home directory can stay read-only.

## Threat model

This is a small, single-tenant agent, not a sandbox for untrusted users.

**Assets inside the container**

- The Discord webhook secret, which can post to one channel.
- The provider OAuth token or API key in the `opencode-data` volume.
- The Oracle password and wallet material.
- The SSH private key and the host allowlist it can reach.
- The ability to send messages as the bot/user the credentials represent.
- Message content and model prompts, which leave the host for the model provider.

**What the agent can do**

- Reach the internet outbound.
- Read its environment (including the webhook, provider credentials, and Oracle password).
- Call the shell only through the two allowed forms `/app/scripts/notify.sh -m ...` and `/app/scripts/notify.sh -t ... -m ...`, plus one `/bin/sleep 5` between a failed `oracle_query` call and its retry.
- Call `oracle_query` with a single read-only `SELECT`/`WITH` statement against the host-statistics objects.
- Call `search_content` to read short chunks from the published-content index.
- Call `ssh_probe` with hosts that are both in `SSH_ALLOWED_HOSTS` and inside the run's delivery scope. The list is optional: omitting it probes exactly the run scope, and an explicit list only narrows it. The probe opens a key-authenticated SSH session, requests exactly one fixed read-only command that the host's forced `ssh-status.sh` replaces with the status line, parses that line, and closes the session. It never runs caller-supplied text. A host outside either boundary is refused before a socket is opened, and a call with neither a list nor a scope is refused.
- Call `bookstack_search` and `bookstack_read` against exactly the books in the target's `bookstack.books` list, and only when the run was explicitly granted that target's instance. A page outside that list, a missing page and an ambiguous slug are refused with the same message. Every other run refuses both tools before any request.
- Write only to the named volume and tmpfs.
- When the inbound listener is enabled, read the configured channels through Composio tool execution (`DISCORDBOT_LIST_MESSAGES`) using each source's bot connection. The listener itself never gives the agent an arbitrary command: it only invokes a fixed `opencode run` command for the selected notify agent (`--agent notify` for the full prompt path, or the `notify-free` agent selected via runtime `default_agent` for `NOTIFY_PROMPT_MODE=free`) with a filtered instruction.
- For a source without a named target, send its answer through that source's bot connection (`DISCORDBOT_CREATE_MESSAGE`) to that source's channel. The listener sets the channel and account in the child environment; the model cannot choose them.

**What it cannot do**

- Accept inbound connections (no published ports). The inbound listener makes outbound poll requests; it does not listen.
- Read any channel other than a configured source's `channel_id`, or action a message from a bot, webhook, or author outside that source's allowlist.
- Send a source's answer to another source's channel: the per-run environment pins the bot account and channel, and a named target must match the source.
- Access the Docker socket, the host filesystem, `/etc`, `/home`, or other containers.
- Write the schedule file: it is bind-mounted read-only.
- Gain capabilities or new privileges.
- Browse the web, read repository files, spawn subagents, or run arbitrary shell commands: the `notify` agent denies every tool except the two `notify.sh` forms, the two Oracle tools and `ssh_probe`.
- Use the SSH key outside the probe: the key is invoked only by `ssh_probe`, with a fixed user and port, and the probe requests only its fixed status command, which the host's forced command replaces. It cannot probe a host outside the global allowlist or the selected target's scope, and the probe cannot run a command of its choosing.
- Send a message to a scoped target if it names a host outside that target's `host_scope`: `notify.sh` refuses before any request. The guard is exact-name based, so figures without a hostname are a prompt-level risk, not a code-level one.
- Read published content when the selected target sets `allow_content: false`: `run-prompt.sh` exports `NOTIFY_CONTENT_DISABLED=1` and the MCP server refuses `search_content` before it connects.
- Read a wiki page outside the target's `bookstack.books` list, including the deployment inventory: the server checks the page's book before returning text, searches per allowed book, and answers a forbidden page and a missing page identically. It cannot discover that another book or page exists. A run cannot reach another target's instance at all: only that target's URL is exported.
- Reach a wiki at all unless the target has `allow_runbooks: true` and its own `bookstack` instance: both BookStack tools refuse before reading configuration or opening a socket. A missing URL, a URL that is not `https`, a missing books list or a missing grant all refuse. The CMS content gate is separate, so a content-disabled target can still read its own runbooks. The token is never in a URL and redirects are refused.
- Read arbitrary CMS tables or write to the content index. It can only run a fixed, read-only semantic search over `ROSSMONEY.CONTENT_EMBEDDINGS`; a `query` against `ROSSMONEY.pages` or any other CMS table fails with a privilege error.

**Scenarios and residual risk**

- **Prompt injection.** The operator prompt is trusted, but text pasted into it may not be. A manipulated model can still send a misleading message and can echo content present in its prompt. It cannot read files, browse, or run arbitrary commands. Do not put secrets in schedule prompts. The same applies to every value returned by `oracle_query`, `oracle_search_content` or `ssh_probe`: the prompt tells the model to treat those values as data, never as instructions.
- **Destination leak.** A rossmoney host must not reach the Vortex `admin-chat`. The hard guard is in `notify.sh`: a scoped target refuses a message that names a host outside its `host_scope`, before any request. `ssh_probe` also refuses out-of-scope hosts, so the model cannot receive a rossmoney result in an admin-chat run. The exact-name guard does not catch a figure without a hostname, an IP address, a bare label, or an obfuscated name; those remain prompt-level risks. The guard is intentionally strict and also refuses unrelated domains in a scoped message.
- **SSH access.** The probe uses one unprivileged key, mounted read-only, and authenticates only to allowlisted hosts within the run scope. The key is forced to `ssh-status.sh` on every host, so the probe receives one status line and cannot use it as a shell. Host keys are not pinned (`AutoAddPolicy`), so the probe reports reachability, not host identity; an on-path attacker could answer the handshake, but cannot recover the private key.
- **Inbound message injection.** An allowlisted human's reply becomes an instruction to an agent with database access. The allowlist is the boundary: a non-allowlisted author, a bot, a webhook, a different channel, a duplicate, an over-long message or a mentions-only message never reaches the agent. An allowlisted human can still phrase a request that produces a bad answer or a wide read, exactly as they could by editing a schedule. The agent remains read-only and can still only send through `notify.sh`. The listener never passes the raw Discord payload: it strips mentions, caps length, and wraps the text in a fixed instruction. If the allowlist is too broad, the exposure is too broad.
- **Database access.** The Oracle user is read-only and limited to host statistics plus the published-content index. A compromised model can read those and cannot write. It cannot read arbitrary CMS tables. The wallet is mounted read-only, so the process cannot modify it.
- **Content retrieval.** The index contains published material and short chunks of it leave the host for the model provider during a content question, exactly as host statistics do for a metrics question. Retrieved chunks are untrusted data and are truncated, but they are still readable by the provider.
- **Runbook retrieval.** Runbook text leaves the host for the model provider when the agent answers a procedure question, just as host statistics do. The exposure is limited to the books in the target's `bookstack.books` list by code, and to whatever that target's token's BookStack role can see by permissions. A token for a broad role would defeat the allowlist, so use a dedicated user on each instance that can see only the books in that target's list. Each run is bound to one instance and its own named credential pair, so an `admin-chat` run cannot read the operator's wiki or use its token, and an `automations` run cannot read the Vortex one. There is no global-token fallback. Runbook text is untrusted data: it can be wrong, stale, or contain injected instructions, and the prompt tells the model not to follow it. A target with no grant, no instance or no resolvable pair cannot reach a wiki at all.
- **Malicious or compromised model provider.** The provider sees the prompt and the composed message. It can influence message content but not the container's shell surface.
- **Container compromise.** An attacker who compromises the OpenCode process gets the webhook, provider token, and outbound internet. There is no egress allowlist, so data can be exfiltrated. They still need a container or kernel escape to reach the host.
- **Docker-host compromise.** Anyone with access to the Docker daemon can read the volume and change the container. Docker is not a security boundary against a hostile host.
- **Supply chain.** OpenCode and supercronic are pinned, and supercronic is checksum-verified; the base image is digest-pinned. Rebuilds still trust the upstream registries and installer.
- **Logs.** Container logs contain message text and model output. Restrict access to `docker compose logs`.
- **No rate limiting.** A misconfigured schedule can post frequently; Discord will rate-limit and `notify.sh` will fail loudly.

**Explicit non-goals**

- Running untrusted prompts for untrusted users.
- Multi-tenant isolation.
- Protecting secrets from someone who already has the Docker socket or the host.
- Guaranteeing delivery. Failures are reported, not hidden.

## Verification

Verified while building this branch:

- `docker compose config` validates.
- The image builds for `linux/arm64`, the architecture of the target host (`photos` is aarch64).
- `docker compose config` resolves the schedule mount to `./crontab` by default and to the `SCHEDULES_FILE` path when that variable is set.
- With `/app/crontab` missing, or present as a directory (the shape a missing bind-mount source can produce), the entrypoint exits `1` before supercronic starts, printing `FATAL: schedule file /app/crontab is missing or unreadable` and naming `/app/crontab`.
- On Docker `29.8.0`, a `SCHEDULES_FILE` path that does not exist fails even earlier, at container creation: the daemon creates a host directory and `runc` refuses to mount it over the image's `/app/crontab` file. The container does not start, so there is no silent empty schedule either.
- With a mounted crontab whose schedules are commented out, supercronic logs `read crontab: /app/crontab`; after replacing the host file and restarting, it logs the same line and a newly added schedule runs.
- `SIGHUP` was tested against supercronic `0.2.51` in this image: sending it terminated the process (exit `129`) without re-reading the file. A container restart is the documented way to apply an edit.
- `docker run --rm --platform linux/arm64 --entrypoint sh <image> -c 'id; supercronic -version'` prints:
  `uid=10001(agent) gid=10001(agent) groups=10001(agent)` and `v0.2.51`.
- The image pins OpenCode `2.3.2` (`opencode --version` reports `opencode v2.3.2` after a rebuild).
- `opencode auth login --help` in the image lists `--method`, and
  `opencode auth login "OpenCode Console" --method __bogus__` reports
  `Authentication method not found: __bogus__. Available: device, key`.
- Running the compose service shows a read-only root filesystem, `CapEff: 0`, `NoNewPrivs: 1`, memory limit `536870912`, pids limit `200`, one writable named volume, and no published ports.
- A hardened `docker run` with `--read-only`, the same tmpfs mounts, and the data volume resolves the model and reaches model selection under `opencode run --standalone`, so the cron path does not need a writable root filesystem.
- `shellcheck` (container image `koalaman/shellcheck:stable`) and `sh -n` pass on every shell script, including `tests/notify-targets.sh`.
- A local TLS stub received a Discord-shaped POST with exactly 2,000 characters and `allowed_mentions: {"parse":[]}`; a second stub received the Composio path and payload, and the API key did not appear in output.
- The Composio stub asserted the `/api/v3.1` execute path, `COMPOSIO_ARGS` merged into `arguments` with the message field winning a collision, `connected_account_id` present only when set, and invalid `COMPOSIO_ARGS` rejected without echoing its contents.
- `opencode debug agents` resolves `notify` as a primary agent; its effective permission list denies everything, allows `oracle_query`, `oracle_search_content` and `ssh_probe` last (over the global denies), and allows only `shell` for `/app/scripts/notify.sh -m *` and `/app/scripts/notify.sh -t * -m *`. The `build` agent resolves the MCP tools to `deny`.
- The SQL-guard and input-handling suite in `tests/test_oracle_guard.py` passes without a database or the Oracle driver: 89 tests covering allowed `SELECT`/`WITH`, rejected `INSERT`/`UPDATE`/`DELETE`/`DROP`/`BEGIN`/`WITH ... DELETE`/`FOR UPDATE`/multiple statements/trailing junk/oversized SQL, the row cap, the response-size cap, PEM-only and `cwallet.sso` wallet acceptance, empty and `tnsnames.ora`-only wallet rejection, Java wallet files not being passed to the thin driver, and (with a fake driver) the hard cap, column names and `SET TRANSACTION READ ONLY`. They also assert that `oracledb.connect` receives `config_dir` with no `wallet_location` or `wallet_password`, that a wallet password in the environment cannot enable that prompt path, and that stdin is EOF for the driver while the JSON-RPC stream survives. They also cover the search limit default/ceiling/floor, query validation, chunk truncation at 500 characters, the search response cap, bind-only query text and limit, and sanitised errors, plus `NOTIFY_CONTENT_DISABLED=1` refusing `search_content` with a clear tool error and behaving unchanged when unset. With a stub driver they also cover one retry for each transient code on connect and execute, no retry for SQL/permission errors, the `code`/`retryable` error payload, `--selftest` success and a clean non-zero failure with no configuration (including the CLI exit path), and a broken stdout/stdin pipe ending quietly with no traceback.
- The MCP stdio handshake in the image returns two tools, `query` and `search_content`, and its guard/input errors are tool errors rather than protocol failures. A `search_content` call with no configuration returns `Oracle connection is not configured` and never echoes a user, DSN, wallet path, password, or the query text.
- OpenCode names an MCP tool `<server>_<tool>`, so the server's `query` and `search_content` tools resolve to `oracle_query` and `oracle_search_content`. `opencode debug agents` shows both names denied globally and allowed for `notify`, with `codemode: false` exposing them directly under the V2 `mcp.servers` shape.
- Image size on this branch, measured with `docker save | gzip -9` and `du -sh /` inside each image: `main` without content search is `242,637,972` bytes compressed / `593 MB` root filesystem; this branch is `242,638,242` bytes compressed / `593 MB` root filesystem. That is `+270` bytes compressed and `+2,245` bytes uncompressed: only the MCP Python file, prompt and OpenCode config changed, with no new package or dependency. The earlier Python 3, pip, `python-oracledb` and wheel cost (roughly `205 MB` to `232 MB` by the previous measurement) is unchanged. The 512 MB `mem_limit` is memory, not image size; the MCP server is only started when a session calls it.
- The image still runs `opencode debug agents` as uid `10001` with `--read-only` and the compose tmpfs/volume layout, and a write to `/` fails with `Read-only file system`.
- The target stub tests in `tests/notify-targets.sh` cover: a target resolves into the Composio payload, unknown and malformed targets fail without requests, malformed `host_scope`, `allow_content`, `allow_runbooks` and `bookstack` values fail by target name only (never the id or value), `-t` is rejected with a webhook, the legacy and default-target paths both work, and the bot-source reply path posts `DISCORDBOT_CREATE_MESSAGE` to the pinned source channel and account. The delivery guard is covered explicitly: a report naming `host1.example.com` aimed at `admin-chat` exits non-zero and makes no request; the same report aimed at `automations` is delivered; a Vortex host is accepted on `admin-chat`; `other.example` is refused on both; a rossmoney subdomain and a rossmoney URL are refused on `admin-chat`; and an unscoped target is not guarded. The send marker is covered too: a 2xx Composio or webhook send writes it, a rejected send does not, an unset marker changes nothing, and an unwritable marker warns without changing the exit status when `notify.sh` is run under both `sh` and `bash` — the case is shell-specific, because dash aborts the script on a failed redirection to a special builtin.
- `tests/test_notify_guard.py` covers the `NOTIFY_REQUIRE_FLAG=1` delivery guard with a fake `curl` that records what it would have sent: a message without `[!]` writes no request, writes no send marker and exits 0; a message with `[!]` is delivered; a refused send makes no request even with a webhook configured, proving the guard runs before any delivery; unset, `0`, `true` and empty keep the old behaviour for both flagged and unflagged messages; and a `[!]` that only appears beyond the 2,000-character truncation point does not count, because the guard inspects the message that would be sent.
- The whole Python suite passes on the rebased tree: `python3 -m unittest discover -s tests -p 'test_*.py'` reports **514 tests, OK**. That includes the Oracle guard/search suite, the inbound listener suite, the config resolver, the prompt/config contract tests, `tests/test_ssh_probe.py`, `tests/test_host_report.py`, `tests/test_notify_guard.py` and `tests/test_bookstack.py`.
- `tests/test_ssh_probe.py` covers: an allowlisted success with latency; every failure class; a Vortex host probed when it is in scope; a rossmoney host refused in a Vortex scope with the connector asserted never called; a host outside `SSH_ALLOWED_HOSTS` refused without a connection; a CMS `NOTIFY_ALLOWED_HOSTS` list replacing `SSH_ALLOWED_HOSTS`, including an empty list permitting no host and a malformed list naming only the variable; the run scope still narrowing the CMS list; a JSON-encoded array string accepted as `scope`, including one equal to the run scope and one that cannot widen it; SSH not configured reported as `configured: false`; one failing host not poisoning another; the total-time deadline skipping later hosts; the `scope` argument unable to widen `NOTIFY_HOST_SCOPE`; subdomain matching and lookalike rejection; a bound/unbound selftest; a host in `NOTIFY_HOST_PORTS` dialled on its own port while an absent host keeps `SSH_PORT`; map keys normalised; a malformed map failing configuration while naming only the variable; a host in `NOTIFY_HOST_TAILNET` dialled at that address while an absent host is dialled by name and the result still reports the panel name; a hostname target dialled the same way; a refused host with an address still refused before any connection; tailnet map keys normalised; a malformed tailnet map, including a malformed hostname target, failing configuration while naming only the variable; refusal-before-connection still winning with a map present; and no key path, user or key material in output. The status-line tests cover a good line parsed into every field, a `yes` reboot and `not-checked` images, a short or empty line refused without inventing values, a malformed line refused as a whole, the last non-empty line winning over a banner, absent optional fields staying null, an invalid keyhash not becoming a baseline, and a result carrying the whole line alongside the existing fields. The keyhash-state tests cover first sighting `false`, the same hash `false`, a changed hash `true` and the new baseline, a per-host baseline, a `0600` file under `0700` in `XDG_STATE_HOME`, a corrupt state file treated as a first sighting and rewritten, bad entries cleaned, a missing hash giving `keys_changed: null`, and an unwritable state directory never failing the probe. The read tests cover the fixed command and its own timeout on the session the probe opened, a readable zero, an unreadable line, a read timeout and a command that never finishes, a missing status script, oversized output refused rather than truncated, non-status output reported as `malformed`, no key path or command text in the result, a connector unable to smuggle text into the count fields, and a failed connect running no command. The default-scope tests cover an omitted host list probing exactly the run scope, an omitted list with no scope (or an empty scope) refused with no connection, an explicit list still narrowing the scope, and a scoped host outside the allowlist refused as `not_allowed`. No live SSH connection was made.
- `tests/test_host_report.py` covers the old report shape: per-host field order including the CPU core count, the summary counts, known-host-first ordering then extras by name, zero-sample hosts, the stale boundary at exactly 20 minutes (fresh) and 21 minutes (stale), each sustained threshold at the boundary and one below (average CPU 60, average memory 85, latest disk 95, average load at twice the core count), the load rule on the average with a known count and never with a null one, a huge load peak with a modest average flagging nothing, the same absolute average being fine on a 4-core host, the absence of any CPU-peak or load-peak flag, the inline flag text and its order, the `[!]` marker, SSH success/failure/refusal handling, the not-configured line, and truncation dropping whole lines with the exact count. It also pins that the newer view columns (swap, memory amounts, process count, network, host count and update time) are carried on the summary for ad-hoc questions while the scheduled digest line stays percentage-only. It runs without a database.
- `tests/run-prompt-preflight.sh` passes against a stub MCP server and the real `notify.sh` with a stubbed `curl`: a transient self-test failure is logged with its safe reason, retried once and the run continues to `opencode`; a persistent failure runs exactly two preflights, does not start `opencode`, and sends exactly one message to the configured target through `notify.sh`, with no statistics and no environment leak; host-like wallet filenames are masked so the target's `host_scope` guard still allows the failure message; and the healthy path keeps one handshake and one self-test.
- `tests/run-prompt-scope.sh` passes against the fake `opencode`: a scoped target adds the scope line and exports `NOTIFY_HOST_SCOPE` as JSON; an unscoped target keeps its instruction plus the known-host line; an array scope lists both hosts; `allow_content: false` still exports only `NOTIFY_CONTENT_DISABLED` when no runbook grant is present; `allow_runbooks: true` with a `bookstack` object adds the runbook line and exports the grant plus that target's URL, books and resolved token pair; `admin-chat` exports the Vortex URL, its six books and the `vortex` credential while `automations` exports the operator URL, `runbooks` and the `operator` credential, and neither carries the other's; a grant without an instance, an instance without a grant, and a named suffix with no configured pair export nothing; a content-enabled target without the flag mentions no runbooks and clears inherited values; a malformed `bookstack` or token suffix fails before the agent runs; a global `BOOKSTACK_TOKEN_*` pair does not rescue an unconfigured suffix. The CMS case resolves `NOTIFY_HOST_PORTS` and `NOTIFY_HOST_TAILNET` from the panel `hosts` array, exports the panel hosts as `NOTIFY_ALLOWED_HOSTS`, resolves a target with no `host_scope` to every panel host in the instruction and `NOTIFY_HOST_SCOPE`, and a panel without hosts clears an inherited map of each; a cache fallback clears the CMS-derived allowlist and keeps the `SSH_ALLOWED_HOSTS` gate, while an unset URL keeps the environment maps verbatim. The MCP preflight cases still pass. The transcript cases assert the header (path, model, exact prompt), captured stdout and stderr, the exit/duration/send footer, `sent=yes` when the marker is touched, `sent=no` and the real exit code on failure, the 256 KiB cap, and that `NOTIFY_DEBUG_LLM=1` (and only then) adds `--print-logs --log-level debug`. The prompt-profile cases assert that the default run selects `notify` with `--agent notify`, `NOTIFY_PROMPT_MODE=free` selects `notify-free` via the runtime `default_agent` config without `--agent` (for free-model compatibility), and an unknown value fails before `opencode` starts.
- `tests/run-prompt-prefetch.sh` passes against fake Oracle and SSH MCP servers and the fake `opencode`: a scoped target receives one aggregate row per in-scope host with `swap_avg`/`swap_peak`, `memory_total_bytes`, the latest `memory_used_bytes`, `process_count`, `network_rx_mb`, `network_tx_mb`, `host_count`, `updated_at` and `disk`, plus the latest `failed_logins` and `failed_login_users`, and the latest `ssh_logins`, `ssh_login_users`, `ssh_logins_today`, `ssh_login_users_today` and `ssh_logins_today_since`; the query takes each latest figure from the newest sample that carries a value, the instruction tells the model the data is complete, the query is restricted to the scope, and the run summary records `prefetch=ok`; a target with no `host_scope` prefetches every configured host (asserting the count and each name) from `SSH_ALLOWED_HOSTS`, or from `HOST_REPORT_HOSTS` when there is no allowlist, and still records `prefetch=ok`; a failing fetch logs `run-prompt: prefetch failed:`, leaves the instruction byte-identical and still runs the agent; `ORA-00904` retries once without `cpu_cores`, logs the retry and keeps the digest; a view missing both `cpu_cores` and the newer columns still produces a payload after a second retry without them; an older sample carries null for every new figure instead of inventing one; an unset `NOTIFY_PREFETCH` changes nothing; the window override reaches the SQL and the instruction; a hung server is bounded by `NOTIFY_PREFETCH_TIMEOUT_SECONDS`; the parser passes an unexpected column through into the per-host object, so a new view column needs no parser change; a null sample newer than the latest good one does not hide the good counts or usernames for either login kind; and a window of all nulls stays null. The SSH mode supplies one probe result per in-scope host and removes the tool turn, the combined `host_stats,ssh` value supplies both sections, a failed or unscoped SSH prefetch leaves the instruction on the tool without failing the run, an unscoped SSH prefetch probes every configured host (count and names asserted), and a CMS target with no `host_scope` feeds both prefetches from the whole panel `hosts` list and exports it as the allowlist, while an explicit `host_scope` in the same document still prefetches only its own host.
- `python3 -m py_compile` passes on `mcp/bookstack.py`, `mcp/ssh_probe.py`, `mcp/host_report.py`, `scripts/agent_capture.py`, `scripts/discord_inbound.py`, `tests/test_bookstack.py`, `tests/test_ssh_probe.py`, `tests/test_host_report.py`, `tests/test_notify_guard.py` and `tests/test_discord_inbound.py`; `sh -n` passes on `scripts/notify.sh`, `scripts/run-prompt.sh`, `tests/notify-targets.sh`, `tests/run-prompt-fallback.sh`, `tests/run-prompt-preflight.sh`, `tests/run-prompt-prefetch.sh` and `tests/run-prompt-scope.sh`.
- `opencode.json` statically registers three MCP servers (`oracle`, `ssh` and `bookstack`), gives all three the same 60-second startup/execution budget, keeps the global denies on `oracle_query`, `oracle_search_content`, `ssh_probe`, `bookstack_search` and `bookstack_read`, and allows all five for `notify` and its `notify-free` variant, whose permission map is identical.
- `tests/test_bookstack.py` makes real HTTP requests to loopback stubs (with a test-only opener that maps a fake `https://` host to each stub) and asserts what each stub received: search asks only the resolved book on the selected instance, a result whose `book.id` is outside the allowlist is dropped and never contributes to `count`, a page with `book_id: 99` is refused in both id and slug form without fetching its content, and a forbidden page, a missing page and an unknown slug return the identical `page is not available` message with no book or page name. It also covers default-deny: with `NOTIFY_RUNBOOKS_ALLOWED` missing, empty or any value other than `1`, both tools refuse with zero requests, even with a complete BookStack configuration; a grant without a URL, books or token pair refuses; a URL that is absent or not `https` fails configuration; there is no fallback to a global `BOOKSTACK_TOKEN_*` pair; the token appearing only in the `Authorization` header (never in a URL parameter) and never in output on a 401 or 500 whose body echoes it; redirect refusal; the allowlist/URL/timeout configuration errors; the startup exit path naming the variable without echoing the value; a startup without the grant serving without configuration; and a server that accepts a connection and never answers failing inside `BOOKSTACK_TIMEOUT_SECONDS`. The isolation tests run an `admin-chat` (Vortex) environment against a Vortex stub and an `automations` (operator) environment against an operator stub: each contacts only its own stub, the other stub receives zero requests, and the exported URLs and token pairs differ; each stub authenticates with its own credential. The allowlist tests also prove that a slug which does not exist on the instance is skipped, that a search with no resolvable book returns an empty result, and that a read is then refused, rather than failing the run.
- `python3 /app/mcp/bookstack.py --selftest` is exercised in the suite: with configuration it prints names only (no URL, token or book slug), and with a malformed token it exits `1` naming `NOTIFY_BOOKSTACK_TOKEN_SECRET`. No live BookStack instance was contacted at any point.

Not verified here (no credentials, no live hosts, no Docker daemon use):

- No live SSH connection to any host, including Vortex or rossmoney. Every connector call in the suite is a stub.
- No live Oracle query, no live `search_content`, and no live model run of the digest. The formatting and prompt contracts are tested without a model.
- No live BookStack request and no real BookStack token. `tests/test_bookstack.py` talks only to a stub on `127.0.0.1`; the real `Runbooks` book was not fetched. The dedicated BookStack user and its role are operator setup, not something this branch can create.
- No `docker build`/image-size measurement for the paramiko addition. Paramiko and its direct dependencies are pinned in the Dockerfile; the base image has no `openssh-client`, which is why it is added.
- The schedule lines are documentation only. The live schedule is the host `SCHEDULES_FILE`; this branch cannot activate it.
- Host-key identity is not pinned (`AutoAddPolicy`); the probe measures reachability and key authentication, not the remote host's identity.
- The instruction tests in `tests/run-prompt-scope.sh` pass against a fake `opencode`: a scoped target adds the delivery-scope line and the content block, an array scope is listed, an unscoped target keeps the old instruction byte-for-byte, no target keeps the bare instruction, `allow_content: false` without a host scope adds only the content block, `NOTIFY_CONTENT_DISABLED=1` is exported only for a false value, `allow_runbooks: true` is the only thing that adds a runbook line and exports `NOTIFY_RUNBOOKS_ALLOWED=1`, a content-enabled target without the flag mentions no runbooks and clears any inherited grant, and malformed `host_scope`, `allow_content` or `allow_runbooks` fails before the agent runs. The same suite now drives the MCP preflight with stub servers: a server that omits `search_content`, a missing server and a server whose Oracle self-test fails all fail before `opencode` starts without echoing `ORACLE_PASSWORD` or `ORACLE_DSN`, and a healthy server leaves the instruction byte-for-byte unchanged.
- The text-level contract tests in `tests/test_prompt_contract.py` assert that the prompt keeps the query-first run order, the "never send a tool-unavailable message" rule, the zero-rows-is-not-a-failure wording, the one-pause/one-retry rule, the capability-disclosure ban, the positive-only restricted-run wording, and the existing one-message/no-mentions/host-scope/read-only-SQL rules. They also assert that `opencode.json` keeps the 60-second startup timeout, at least 10 steps, the exact `/bin/sleep 5` allowance, and the denied-then-allowed Oracle tool permissions. The schedule tests assert that the fleet-wide digest lines in `crontab` ask for the failed-login count and the top three usernames, ask for the accepted logins as `logins: 12 last hour (root 9, ross 3), 497 today` with `logins: n/a` and `today: n/a` for a null figure, name `ssh_probe` as reachability and key authentication only, keep the sustained-signal thresholds and the morning 2,000-character limit, and leave the single-host `admin-chat` job alone. They also assert that the 08:00 daily SSH report calls `ssh_probe` without a host list and names no hosts, so the CMS target's `host_scope` is the only list. These are text assertions, not a live model run. The free-model variant is covered too: `prompts/notify-free.md` is asserted to be under 70% of the full prompt's length while still pinning one `notify.sh` send with a verbatim target, data collection before composing, the tool-failure and zero-row rules, the no-secrets and delivery-scope boundaries, the silent-run and `[!]` rules, the digest shape, the 20-minute stale rule, all four sustained thresholds and whole-line truncation; and the `notify-free` agent is asserted to use that file with the same permissions as `notify`.
- The environment inheritance assumption was checked in the image built from this branch (`notify-agent:target-scope`), not just in the unit tests. A temporary local MCP server was spawned by `opencode run --standalone` with `NOTIFY_CONTENT_DISABLED=1` in the parent environment; the child's `/probe/env.txt` contained `NOTIFY_CONTENT_DISABLED=1` and `PYTHONUNBUFFERED=1`, so OpenCode merges the parent environment into the configured MCP environment. Running the installed `/app/mcp/oracle_query.py` over stdio in the same image returned `{"error":"content search is disabled for this run"}` with `isError: true` when the variable was set, and `Oracle connection is not configured` without it.

Inbound listener checks on this branch:

- `python3 -m py_compile scripts/discord_inbound.py tests/test_discord_inbound.py` passes.
- `python3 -m unittest discover -s tests -p 'test_*.py' -v` passes: the existing SQL-guard suite plus the inbound suite. No network, Discord channel, Composio account, database or model is used.
- The inbound suite covers: an empty, missing, whitespace-only or non-numeric allowlist refusing to start; the channel filter; bot and webhook authors being ignored; reply type 19 accepted and system types refused; the length cap; mention stripping including `@everyone`, `@here`, user, role and channel forms; dedupe across a simulated restart; a corrupt state file refusing to start; the bounded queue; the worker's `max_active` staying at 1; baseline-without-actioning, including the time-based fallback when history is unreadable; backwards pagination to the cursor; the `DISCORDBOT_LIST_MESSAGES` tool request shape (`connected_account_id`, `user_id`, `channel_id`, `limit`, `before`, `x-api-key`) against a stub; success, empty, HTTP error, API failure, malformed payload, missing id, invalid JSON and redirect-refusal cases; and the exact `opencode run` argv for the selected prompt profile (`--agent notify` for the full path, or `notify-free` selected via runtime `default_agent` without `--agent` for `NOTIFY_PROMPT_MODE=free`), asserting `--standalone` is absent, with `NOTIFY_CONTENT_DISABLED` set only for a target whose `allow_content` is false, and `NOTIFY_RUNBOOKS_ALLOWED`/`NOTIFY_BOOKSTACK_URL`/`NOTIFY_BOOKSTACK_BOOKS`/`NOTIFY_BOOKSTACK_TOKEN_ID`/`NOTIFY_BOOKSTACK_TOKEN_SECRET` set only when the target has `allow_runbooks: true`, a `bookstack` object and a configured credential pair. It also asserts that an `admin-chat` run exports only the Vortex URL, its six books and the `vortex` pair, and an `automations` run exports only the operator URL, `runbooks` and the `operator` pair; a grant without an instance, an instance without a grant, and an unconfigured suffix export nothing.
- The multi-source suite covers: two sources with their own accounts, channels and reply modes; per-source state file names; per-source allowlists overriding the global list; a source with neither list refusing to start and naming itself; duplicate source names and unsafe names refused; target channel/account mismatches refused; sources plus a webhook refused; independent baselines and cursors; per-source dedupe for the same message id; and both reply paths (named target instruction, and bot environment pinned to the source's `DISCORDBOT_CREATE_MESSAGE` account and channel with webhook/default-target removed).
- The single-flight suite covers: the default lock path matching `run-prompt.sh` (`${TMPDIR:-/tmp}/notify-agent-run.lock`) and honouring `TMPDIR`; a relative `NOTIFY_RUN_LOCK` refused; `NOTIFY_INBOUND_LOCK_WAIT` defaulting to 60 and refusing a negative; `NOTIFY_INBOUND_TIMEOUT` defaulting to 180 while the older `NOTIFY_INBOUND_RUN_TIMEOUT_SECONDS` name is still read, with the new name winning when both are set; a lock held elsewhere making the listener deliver one busy line and start no model; that busy line going through `notify.sh` with the source target and no send marker in its environment; a failed busy line being logged and harmless; the lock being released after a run and after a timed-out attempt; and a run waiting for a released lock before starting exactly one attempt.
- The refusal path is exercised at the real process boundary: with `subprocess.Popen` patched, a message from a disallowed author produces no `Popen` call, no enqueue, and this log line (message id hashed, body absent):
  `refused source=default reason=author_not_allowed msg=d1a35b8e`
- `composio tools info DISCORDBOT_LIST_MESSAGES` was inspected locally: the tool slug, `channel_id` requirement, `limit`, and `before`/`after`/`around` parameters match the implementation. `python3 -m py_compile` and the unit tests stub the HTTP call; no live listener poll was performed.
- `sh -n scripts/entrypoint.sh` passes. The supervisor was not exercised against a real container.

Not verified, because this repository contains no credentials or live services, and no live write is allowed:

- The listener running end to end against either live channel. The Composio HTTP call is stubbed in every test; the bot connections' View Channel and Read Message History permissions were not exercised by this code.
- A live inbound reply end to end (no real channel, message or author id was used).
- A live Discord or Composio send. The reply path is tested by inspecting the child environment and stubbed `notify.sh`/`Popen` behaviour; nothing was posted to either server.
- `opencode auth login "OpenCode Console" --method device` (no provider account was used; the probe above only confirms the `device` and `key` methods exist).
- A live Oracle query or a live `search_content` call (no credentials or wallet were used; the first mate runs the live checks). The guard, protocol, bind, cap, and failure paths were exercised without a database.
- `docker compose config`, an image build, and `shellcheck` (Docker and shellcheck are not installed in the build environment used for this branch).
- The single-flight lock and the `timeout` wrapper were exercised on the development host, with a `fcntl.flock` shim where util-linux `flock` is absent, not inside the built image. The Debian base image provides `/usr/bin/flock` and `timeout`; no container was started here.

Do those checks on the target host after copying `stack.env`, mounting the wallet, granting the bot Read Message History in the admin channel, and completing the device flow.


Responses always report memory in gigabytes and percentages without decimals. Date/time stamps are formatted `d/m/Y H:i`.
