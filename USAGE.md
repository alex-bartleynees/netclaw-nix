# Using netclaw

netclaw is a self-hosted AI operations agent: a CLI (`netclaw`) plus a background daemon
(`netclawd`), built on Akka.NET. This guide covers what it is, how it's configured, how we
package/deploy it on NixOS via this flake, and the specific gotchas we hit getting a real
instance running. Sourced from https://netclaw.dev plus hands-on testing against v0.24.4.

Where something below is inferred rather than stated outright in netclaw's own docs, it's
flagged explicitly — wrong documentation is worse than missing documentation.

## Contents

- [What it is](#what-it-is)
- [Packaging it on NixOS (this flake)](#packaging-it-on-nixos-this-flake)
- [Core concepts](#core-concepts)
- [Config files & env vars](#config-files--env-vars)
- [CLI reference](#cli-reference)
- [Deployment patterns](#deployment-patterns)
- [Multi-agent architecture](#multi-agent-architecture)
- [Worked example: GitHub PR monitoring → daily digest](#worked-example-github-pr-monitoring--daily-digest)
- [Troubleshooting cheat-sheet](#troubleshooting-cheat-sheet)

---

## What it is

Design philosophy, per netclaw's own docs:
- Complexity is the biggest threat — if a feature can live in an MCP server instead of core,
  it should. No voice mode, no web dashboard for daily use, no autonomous skill-lifecycle
  management without human oversight.
- **Chat-first**: your chat app (Slack/Discord/Mattermost/CLI) *is* the interface. There's no
  separate web UI to operate day-to-day.
- **Default-deny security** via four independent layers (see [Security model](#security-model)).
- Trust is modeled as **audiences** (Personal / Team / Public), not user accounts or an
  identity provider.
- Designed to run on small models via progressive tool disclosure — docs cite testing down to
  ~9B parameter models.
- Memory forms automatically, distilled without an extra LLM call during your turn.

Two binaries ship together: `netclaw` (CLI — chat, config, admin) and `netclawd` (daemon —
inference, tool execution, session state, channel connections). The daemon binds to
`127.0.0.1:5199` by default.

## Packaging it on NixOS (this flake)

`netclaw`/`netclawd` are published upstream as **self-contained, single-file .NET publishes**
(all of coreclr + managed assemblies + a few native libs embedded/bundled into one ELF binary
per component). That shape caused two real bugs when packaging for Nix, both fixed in
`package.nix`:

1. **`stdenv`'s default strip pass corrupts the bundle.** A single-file .NET publish appends
   its payload after the ELF's last section as a raw trailer, located at runtime via a byte
   offset baked in at publish time. `strip`/`objcopy` only understand ELF sections and don't
   know about that trailer — running them silently truncates/corrupts it, producing this exact
   runtime error:
   ```
   Failure processing application bundle; possible file corruption.
   Arithmetic overflow while reading bundle.
   ```
   Fix: `dontStrip = true;`. (`autoPatchelfHook`/`patchelf` themselves are **not** the problem —
   verified directly: patchelf-modified binaries ran fine under normal kernel exec. The
   dead-end we hit along the way was invoking the binary via an explicit
   `ld.so --library-path ... ./netclaw` wrapper instead of patchelf — that breaks a *different*
   way, because .NET's single-file host locates its own bundle via `/proc/self/exe`, and manual
   `ld.so` invocation makes that resolve to `ld.so` itself, not the real binary.)

2. **`icu`/`openssl`/`zlib`/`libunwind`/`krb5` are `dlopen()`'d at runtime**, not declared as ELF
   `DT_NEEDED` entries — so `autoPatchelfHook`'s dependency scan never finds them and can't add
   them to `RPATH` on its own. Fix: `makeWrapper` setting `LD_LIBRARY_PATH` alongside
   `autoPatchelfHook` (which still correctly handles the ELF interpreter + the libs that *are*
   declared `NEEDED`, e.g. `libstdc++`).

`package.nix` exposes both `netclaw` and `netclawd` under `$out/bin`. `flake.nix` also exposes
`nixosModules.netclaw` — a standalone system-service module (dedicated system user,
`autoPatchelfHook`, `dontStrip`) — for anyone who wants to run `netclawd` on a plain NixOS host
directly, independent of the per-microvm pattern this doc mostly focuses on below.

## Core concepts

### Identity & system prompt

The system prompt lives at `~/.netclaw/identity/SOUL.md` — plain markdown, no schema, loaded
verbatim. Default content on a pristine install:
```markdown
# You are Netclaw

Be concise and direct. Act autonomously — use your tools to do things rather than telling the user how.
```
`netclaw init`'s wizard interviews you (role, team, tools, workflows) and writes the answers
into it; editing the file directly afterward also works. Two related dirs sit alongside it,
both empty by default: `identity/agents/` (per-subagent overrides) and `identity/soul/`
(undocumented as user-facing). `identity/tooling/shadow/` is auto-generated (lists currently
available tools/MCP servers) — don't hand-edit it.

### Providers & models

A **provider** is a named connection to an LLM backend. Managed:
`Type` = `"anthropic"` | `"openai"` | `"openrouter"` | `"github-copilot"` | `"veniceai"`.
Self-hosted: `Type` = `"ollama"` (auto-discovers models via `/api/tags`) or
`"openai-compatible"` (llama.cpp, vLLM, etc. — **set `Endpoint` explicitly**, the documented
default port doesn't match llama.cpp's actual default of 8080).

```bash
netclaw provider add openai openai --api-key sk-proj-...
netclaw provider add my-ollama ollama --endpoint http://gpu-box:11434
netclaw provider list / rename / remove
```

A **model role** points a named provider+model at one of three jobs, in `netclaw.json` under
`Models` (or `NETCLAW_Models__<Role>__Provider` / `__ModelId` env vars):

| Role | Required? | Behavior |
|---|---|---|
| `Main` | yes | Primary model for everything |
| `Fallback` | no | Used if `Main` fails — 3 retries w/ backoff, then fails over. Only if `Main` fails *before* the first streamed chunk reaches the caller; mid-stream failures don't trigger it. Defaults to `Main` if unset. |
| `Compaction` | no | Cheaper/faster model for context summarization. Defaults to `Main` if unset. |

```bash
netclaw model discover openai              # list models the key can actually see
netclaw model set main openai gpt-5.4-nano
netclaw model set fallback anthropic claude-sonnet-5
netclaw model clear fallback
```

### MCP servers

Added via CLI, **fail-closed by default** (new servers get zero tool grants until explicitly
approved):
```bash
netclaw mcp add --transport stdio memorizer -- npx -y @memorizer/mcp-server
netclaw mcp add --transport http --header "Authorization: Bearer tok" myapi https://api.example.com/mcp
netclaw daemon restart
netclaw mcp permissions      # interactive TUI — grant per-audience tool access
netclaw mcp auth <name>      # OAuth-enabled servers only
netclaw mcp list
```
Also settable via `NETCLAW_McpServers__<name>__{Type,Url,Enabled,...}` env vars — the
`Enabled`/`Url`/`Transport` shape is env-settable the same way providers are, but any
**secret** (API key, auth header) still has to go through the CLI/`secrets.json`, same
limitation described under [Secrets](#secrets--why-sops-cant-write-them-directly) below.
Access is granted per-audience under `Tools.AudienceProfiles.<Audience>.AllowedMcpServers` /
`McpServerToolGrants`.

### Skills

A skill is a markdown file (`SKILL.md`, YAML frontmatter + body) following the **AgentSkills.io
standard** — explicitly cross-compatible with Claude Code (skills written for one work in the
other). Only the one-line `description` loads into the system prompt per skill; full content
loads on demand, so a large skill library costs almost nothing in context.

Three sources, in priority order **native > server feeds > external sources**:
- `~/.netclaw/skills/` — your own, plus `.system/` (bundled) and `.server-feeds/` (synced).
- A **skill server**: self-hosted private registry (separate `skillserver` binary), versioned
  and content-addressed. Client config: `SkillFeeds.Feeds[]` (`Name`/`Url`/`Enabled`) in
  `netclaw.json`.
- **External sources**: point at another tool's skill directory on disk —
  `ExternalSkills.Sources[]`, each entry either `Path` (absolute dir) or `WellKnown` (alias:
  `claude-code` → `~/.claude/skills/`+`~/.claude/commands/`, `open-code` → `~/.open-code/skills/`).
  Note: external skills **skip netclaw's prompt-injection content scanner** (assumed
  user-curated).

```bash
netclaw skill list / show <name> / validate <path> / search <query>
netclaw skill source add claude-code --well-known claude-code
netclaw skill source add team-skills --path /opt/skills/shared
```

*(One doc page, `/skills/skill-feeds/`, failed to render content across multiple fetch
attempts during research — treat the "skill feeds" surface above as reconstructed from
cross-references on other pages, not independently confirmed against its own page.)*

### Subagents

Ephemeral, task-scoped helpers **within a single session** — not separate long-running
personas (see [Multi-agent architecture](#multi-agent-architecture) for that distinction).
Defined as `~/.netclaw/agents/{name}.md`:
```yaml
---
name: unique-identifier
description: One-line description shown to the parent agent for routing decisions
modelRole: Main|Compaction   # default: Compaction
timeoutSeconds: 5-600        # default: 60
visibility: user-facing|internal
tools: []                    # advisory only — does NOT grant/restrict tools
---
System prompt text — loaded verbatim as the subagent's system prompt, no templating.
```
Invoked via the model's own `spawn_agent` tool (`agent`, `task`, optional `context` params),
capped at **30 tool iterations** before being forced to a text answer. Inherits the parent
session's project directory, working directory, and **trust audience** — subagents can't be
spawned from `Public`-audience sessions. Files are hot-reloaded (no daemon restart needed).

### Memory

Global/cross-session (not per-session), **SQLite-only** — the `netclaw.db` file you'll see in
`~/.netclaw/`. No vector DB, no embeddings, no external service: recall uses SQLite FTS5
keyword search, fully deterministic. Three classes:

| Class | Retention | Auto-recalled? |
|---|---|---|
| Durable fact | permanent | yes, prioritized |
| Evidence | 30 days | sometimes |
| Trace | 72 hours | never |

Tools: `find_memories` (keyword search), `get_memories` (fetch by ID), `store_memory`
(explicit save), `update_memory` (correct/supersede). Config: `Memory.Enabled` (default
`true`), `Memory.RecallTimeoutMs` (default `300`), `Memory.AutoRecallMaxItems` (default `3`).
**`Public`-audience sessions have zero memory access** — no recall, no writes, no search.

### Channels (Slack / Discord / Mattermost)

All three share one failure mode, called out repeatedly in netclaw's own troubleshooting docs
as the single most common setup mistake: **empty allow-list + no default channel = every
message denied.** Always set a `DefaultChannelId`/`DefaultChannelName` even for quick testing.

| | Auth | Required setup | Netclaw config keys |
|---|---|---|---|
| **Slack** | App-level token `xapp-...` (scope `connections:write`) + Bot token `xoxb-...` | Bot scopes incl. `chat:write`, `channels:history`, `im:history`, etc. | `Slack.Enabled`, `Slack.DefaultChannelName`, secrets `Slack.BotToken`/`Slack.AppToken` |
| **Discord** | Bot token (Developer Portal → Bot → Reset Token, shown once) | Enable **Message Content** privileged intent; invite via OAuth2 URL with `bot` scope | `Discord.Enabled`, `Discord.DefaultChannelId` (canonical ID, not display name), secret `Discord.BotToken` |
| **Mattermost** | Personal access token (not OAuth) | System Console: enable **Bot Account Creation** and **Personal Access Tokens** (both off by default — "the most common setup snag") | `Mattermost.Enabled`, `Mattermost.ServerUrl`, `Mattermost.DefaultChannelId`, secret `Mattermost.BotToken` |

Defaults across all three: `MentionOnly: true`, `AllowDirectMessages: false`,
`AllowedChannelIds: []`. Config changes require `netclaw daemon restart`.

### Webhooks (inbound)

Routes let external services (GitHub, Slack, etc.) trigger agent sessions over HTTP. Stored at
`~/.netclaw/config/webhooks/<route>.json`, served at `/api/webhooks/<route>`:

```jsonc
{
  "Enabled": true,
  "Prompt": "...",                 // required — becomes the agent session's prompt + payload
  "Verification": {
    "Kind": "Hmac",                 // or "HeaderSecret"
    "Secret": "...",
    "SignatureHeaderName": "X-Hub-Signature-256",
    "SignaturePrefix": "sha256=",
    "HmacAlgorithm": "SHA256"       // only SHA-256 supported
  },
  "Events": ["issues", "issue_comment"],  // default [] = all
  "Audience": "Team",               // Public (default) | Team | Personal
  "MaxBodyBytes": 1048576,
  "RateLimitPerMinute": 30
}
```
Pipeline: enabled check → route lookup → body-size check → JSON parse → signature verify (401
on failure) → event filter (202 if ignored) → dedup (202) → rate limit (429) → async session
dispatch, returning `202` immediately.

```bash
netclaw webhooks list / show <route> / set <route> [opts] / delete <route> / validate <route>
```

### Reminders (scheduled autonomous sessions)

**"Reminders are autonomous agent sessions that fire on a schedule"** — not passive
notifications. The `<prompt>` becomes a full agent turn with tool access.

```bash
netclaw reminder create digest-todo cron "0 9 * * *" "Summarize today's GitHub PR activity into a todo list" \
  --delivery channel --transport slack --address "#todos"
netclaw reminder list / show <id> / history <id> / status <id> / cancel <id> / delete <id>
```
Schedule types: `once`, `interval` (`30m`, `2h`, `1d`), `cron` (5-field UTC). Recurring
reminders automatically get an appended instruction telling the agent to call
`cancel_reminder` once its purpose is permanently fulfilled.

**Gotcha:** reminders run headless — any tool gated behind an interactive approval prompt is
**auto-denied** in that context. Set the relevant tools to `Auto` mode (per-audience or
per-tool override) or the reminder will silently fail to use them.

### Security model

Four independent, default-deny layers, checked in order before anything reaches the session:

1. **Operation hard-deny** (`ShellCommandPolicy`) — blocks `rm -rf /`, `sudo`, fork bombs,
   daemon self-kill, regardless of audience.
2. **Resource hard-deny** (`ToolPathPolicy`) — blocks `secrets.json`, key material, control-plane
   files, `~/.netclaw/config/webhooks/`.
3. **Tool access grant** (`ToolAccessPolicy`) — per-audience allowlist; ungranted tools are
   **invisible** to the model, not just refused.
4. **Approval gate** (interactive only) — Once / This chat / Always here / Always anywhere /
   Deny, 5-minute timeout auto-denies, persisted to `~/.netclaw/config/tool-approvals.json`.

Default per-audience tool grants: **Personal** = everything; **Team** = file read/list/write/
edit, attach, web search/fetch, skills, reminders; **Public** = read-only file access only.
With **no config file at all**, the default posture is Public + shell off.

Other notable pieces:
- Secret redaction covers known patterns only: `sk-*`, `ghp_*`, `AKIA*`, Slack `xox[baprs]-`,
  Bearer headers, JWT/PEM, common JSON secret field names.
- Prompt-injection detection is **regex-based, not semantic** (high/medium/low risk tiers).
- `ShellExecutionMode`: `Off` | `SandboxOnly` (as of v0.22.1, behaves identically to `Off` —
  not real sandboxing yet) | `HostAllowed`.
- Hardening checklist: `chmod 600 ~/.netclaw/config/secrets.json`,
  `chmod 700 ~/.netclaw/config/webhooks/`, `chmod 700 ~/.netclaw/keys/`,
  `netclaw doctor --format json | jq -e '.exitCode == 0'` in CI after config changes.

#### Secrets — why sops can't write them directly

`secrets.json` values are stored `ENC:`-prefixed, encrypted via ASP.NET's Data Protection API
using key material at `~/.netclaw/keys/` (scoped `"Netclaw.Secrets.v1"`) — **both** the keys
directory and `secrets.json` are required to decrypt; lose the keys directory and encrypted
values are unrecoverable (no rotation built in either — re-running `secrets set` just
overwrites). This is why our nix-config deployment doesn't try to render into `secrets.json`
directly: sops can't reproduce netclaw's own encryption, so provider/MCP secrets get injected
as **environment variables** instead (highest-priority config layer, no `ENC:` wrapping
needed) — see [Deployment patterns](#deployment-patterns).

### Exposure modes & remote access

| Mode | Meaning |
|---|---|
| `local` (default) | Loopback only, `127.0.0.1:5199` |
| `reverse-proxy` | Behind your own TLS-terminating proxy |
| `tailscale-serve` / `tailscale-funnel` | Tailnet-only / public-internet via Tailscale |
| `cloudflare-tunnel` | Public internet via Cloudflare Tunnel |

Case-insensitive. `Daemon.Host`/`Daemon.Port`/`Daemon.ExposureMode` (or
`NETCLAW_Daemon__Host`/`__Port`/`__ExposureMode`) — **the daemon refuses to bind a non-loopback
host while still in `local` mode.** Changing exposure mode requires a daemon restart (excluded
from hot-reload deliberately). Public-internet modes require confirmation at `netclaw init`
and at least one paired device before they'll come up.

Remote pairing: `netclaw daemon pair` (host, generates a single-use code, 5-minute expiry) →
`netclaw pair http://host:5199` (client). Daemon stores only a salted SHA-256 hash of the
token, never the raw value. `netclaw daemon devices` / `devices revoke <name>`.

### Observability

- **Health**: `GET /api/health/ready` (no auth, plain-text `200 healthy`) and
  `GET /api/health/status` (auth required, JSON: `overall`/`connectors`/`memory`/`model`).
  Docker: `HEALTHCHECK --interval=15s --timeout=5s --start-period=30s --retries=3 CMD curl -sf http://127.0.0.1:5199/api/health/ready || exit 1`.
- **Operational alerts**: outbound webhook POSTs only (no email/SMS) — Slack Block Kit
  (auto-detected via `hooks.slack.com` in the URL) or generic JSON. Configured under
  `Notifications.Webhooks[]`. Events include `daemon.crashing`, `provider.unreachable`,
  `channel.disconnected`, `mcp.auth.expired`, `webhook.route.invalid`,
  `reminder.execution.failed`, `update.available`.
- **OpenTelemetry**: `Telemetry.Enabled` (default `false`), gRPC OTLP **only**
  (`http://127.0.0.1:4317` — an HTTP/4318-only collector will silently fail). Exports logs +
  two metric meters (`Netclaw.Sessions`, `Netclaw.Channels`); traces are explicitly off for now.

## Config files & env vars

| Path | Contents |
|---|---|
| `~/.netclaw/config/netclaw.json` | Main config — `Providers`, `Models`, `McpServers`, `Slack`/`Discord`/`Mattermost`, `Search`, `Tools.AudienceProfiles`, `Daemon`, `Memory`, `Telemetry`, `Notifications` |
| `~/.netclaw/config/secrets.json` | `ENC:`-encrypted credentials, decrypted via `~/.netclaw/keys/` |
| `~/.netclaw/config/webhooks/<route>.json` | One file per inbound webhook route |
| `~/.netclaw/config/tool-approvals.json` | Persisted approval grants (schema v2, per-audience) |
| `~/.netclaw/identity/SOUL.md` | System prompt |
| `~/.netclaw/agents/*.md` | Subagent definitions |
| `~/.netclaw/schedules/reminders/*.json` | Reminder definitions + `.history.jsonl` execution logs |
| `~/.netclaw/skills/`, `.system/`, `.server-feeds/` | Skill sources |

**Env var convention** (highest-priority config layer, `.NET` double-underscore nesting):
`NETCLAW_<Section>__<Key>__<SubKey>=value`, e.g. `NETCLAW_Providers__openai__ApiKey`,
`NETCLAW_Models__Main__ModelId`, `NETCLAW_Daemon__ExposureMode`. Also: `NETCLAW_HOME` (default
`~/.netclaw`), `NETCLAW_DAEMON_ENDPOINT` (default `http://127.0.0.1:5199`),
`NETCLAW_DAEMON_PATH` (tells the CLI where to find `netclawd` if not alongside it).

**Important gotcha we hit directly:** the daemon refuses to operate at all
(`daemon not configured - please run netclaw init`) if `netclaw.json` doesn't exist, even when
every individual setting is otherwise fully supplied via env vars. A minimal
`{"configVersion":1}` seed file satisfies this check — the actual `Providers`/`Models` values
still resolve from env vars layered on top. See `microvms/agent-vm.nix` in nix-config for how
we made that seed declarative (a home-manager activation script, not `home.file` — it needs to
stay a normal mutable file netclaw itself might rewrite later, not a read-only store symlink).

## CLI reference

```
netclaw chat [-p "prompt"] [--resume <id>] [--json]   Interactive or headless chat
netclaw sessions [--once] [--json]                     Browse/list sessions
netclaw doctor [--format json] [--fix] [--dry-run]     Config diagnostics
netclaw status / stats                                 Daemon health / usage stats
netclaw daemon start|stop|status|install|uninstall|pair|devices
netclaw provider add|list|rename|remove
netclaw model set|discover|clear|list
netclaw mcp add|auth|list|get|remove|enable|disable|permissions|tools
netclaw skill list|show|validate|remove|issues|search|source <add|remove|enable|disable>
netclaw webhooks list|show|set|delete|validate
netclaw reminder list|create|cancel|delete|disable|enable|import|validate|show|history|status
netclaw secrets set <key> <value>
netclaw approvals [list|revoke|trust-verb|tui]
netclaw init / config / update / version / pair
```
Exit codes: `0` success, `1` runtime failure, `2` usage error. Config: `netclaw.json` +
`secrets.json`; env vars override both.

Two casing inconsistencies worth knowing about: `netclaw chat --json` output uses camelCase
(`sessionId`, `toolCalls`), while `netclaw sessions --json` uses PascalCase (`.Status`,
`.PersistenceId`) — don't assume one schema covers both.

## Deployment patterns

### Upstream's own pattern: `systemd --user`

`netclaw daemon install` generates a **user** systemd unit
(`~/.config/systemd/user/netclaw.service`), not a system service:
```ini
[Service]
Type=simple
ExecStart=/path/to/netclawd
ExecStop=/path/to/netclaw daemon stop
Restart=always
RestartSec=5
Environment=DOTNET_ENVIRONMENT=Production
[Install]
WantedBy=default.target
```
netclaw's own docs argue against a system-wide/root service explicitly: a system-level unit
"would run as root, or force you to provision a dedicated netclaw user... netclaw's threat
model has no use for either." `netclaw daemon start/stop/status` all shell out to
`systemctl --user`, so anything that manages the daemon a different way (a plain NixOS
`systemd.services.*` unit, say) breaks those CLI subcommands.

### Our pattern: one dedicated NixOS microvm per agent

See `microvms/agent-vm.nix` and `users/netclaw.nix` in the `nix-config` repo for the full,
working example. Key decisions and why:

- **Systemd unit**: `home-manager.users.<user>.systemd.user.services.netclawd`, *not* a NixOS
  system service — restores compatibility with `netclaw daemon start/stop/status`, matches the
  upstream-recommended shape above.
- **`users.users.<user>.linger = true;`** — required because a microvm is headless (no login
  session). Lingering starts the account's systemd --user instance at boot regardless, and it
  keeps running independent of any later SSH session.
- **No `wheel`/sudo on the agent's own account.** This is an AI agent daemon with its own
  tool/skill/shell execution — giving that account sudo means any bug, prompt injection, or
  compromised MCP server that gets it to run a shell command is one `sudo` away from root. The
  one thing that seemed to need root (generating the sops age key) was moved into a
  declarative oneshot **system**-level service that runs as root at boot and writes only the
  **public** key world-readable (`chmod 644`) — the agent account never gets a sudo path at all.
- **Secrets via sops-nix**, rendered as an env file (`sops.templates`), not into `secrets.json`
  — see [Secrets](#secrets--why-sops-cant-write-them-directly) above for why. One detail that
  matters: the rendered template needs `owner = <agent-user>;` — sops-nix's default
  root:root 0400 works fine for a *system* unit (root reads it before dropping to `User=`), but
  a `systemd --user` unit runs as the account itself and can't read a root-owned file.
- **Home volume sized per agent**: `mkMicrovmSystem`'s shared helper hardcoded a 40GB
  `/home/<user>` volume and host-shared `workspaces`/`Documents` virtiofs mounts sized for a
  full dev environment (`dev-vm`) — neither is needed for an agent whose state is just a
  SQLite DB + session/key files, so `mk-microvm-system.nix` grew a `homeVolumeSize` parameter
  (agent-vm uses 8GB) and the `workspaces`/`Documents` shares moved out of the shared helper
  and into `dev-vm.nix` specifically, opt-in via `extraShares`.
- **`environment.systemPackages`** must explicitly include the netclaw package — referencing it
  only inside a systemd unit's `ExecStart` (a raw store path) doesn't put `netclaw`/`netclawd`
  on `PATH` for interactive use.
- **Minimal `netclaw.json` seed**, per the gotcha above — a home-manager activation script, not
  `home.file` (which would create a read-only store symlink that conflicts with the app's own
  future writes to that file).

## Multi-agent architecture

netclaw's own architecture docs are explicit: **"One daemon, one machine, one actor system."**
A single instance has exactly one identity (`SOUL.md`), one set of providers/MCP
servers/reminders, one loopback endpoint, single-instance enforcement via PID/lock file. There
is no built-in workspace/persona segmentation within a daemon — `spawn_agent` subagents are
ephemeral task helpers within one session, inheriting the parent's tools/audience, not
independent standing personas (see [Subagents](#subagents) above).

**Consequence**: genuinely separate assistants — e.g. a personal assistant with calendar access
vs. a work assistant with GitHub/Jira credentials — need **separate daemon instances**, not
separate configs of one. That's why this setup runs **one netclaw agent per microvm**: each
gets its own identity, its own sops-managed secrets, its own MCP servers/channels, and its own
network identity, so a compromise or misconfiguration of one agent's credentials/tools can't
reach another's. The resource cost (a second VM, a second age key to bootstrap, a second
persistent volume) buys a real blast-radius boundary between "has my personal calendar" and
"has my work repo tokens" — worth it for that specific split; a same-VM second user account
would be cheaper but shares a kernel/VM boundary between the two.

## Worked example: GitHub PR monitoring → daily digest

netclaw documents the *pieces* for this but not a combined, ready-made pattern — treat the
integration below as an inferred design, not a documented feature.

**Documented**: webhook routes with GitHub HMAC verification (`X-Hub-Signature-256`,
`sha256=` prefix) — the docs' own worked example scopes `Events` to `["issues",
"issue_comment"]` for issue triage. A `pull_request` events entry by analogy is *not* something
the docs show verbatim. Separately, **cron reminders are full autonomous agent sessions with
tool access** — the digest half is well-documented.

**Not documented**: any built-in mechanism for a webhook-triggered session to persist state
that a later reminder-triggered session then reads back (there's no described event
queue/store bridging the two). A workable design:

1. **Webhook** (`~/.netclaw/config/webhooks/github-prs.json`): `Audience: "Team"`, HMAC
   verification, `Events` scoped to PR-related types, `Prompt` telling the agent to record the
   event (e.g. via `store_memory`, or appending to a file) for later digesting.
2. **Reminder**: a `cron` reminder firing daily
   (`netclaw reminder create digest-todo cron "0 9 * * *" "..." --delivery channel --transport slack --address "#todos"`)
   whose prompt tells the agent to review what it's recorded since the last run and produce a
   todo digest.

An alternative that sidesteps the missing bridge entirely: skip webhooks, and just give the
daily reminder direct tool access to query the GitHub/Jira APIs itself each time it fires
(reminders get full tool access per their documented behavior) — simpler, though "reminders
poll an external API" isn't a pattern the docs describe either, so this is equally an inference,
just a smaller one.

## Troubleshooting cheat-sheet

| Symptom | Cause | Fix |
|---|---|---|
| `Failure processing application bundle... Arithmetic overflow` | `stdenv` stripped the single-file binary | `dontStrip = true;` in the derivation |
| `netclaw`/`netclawd` command not found (systemd deploy) | Package only referenced in `ExecStart`, never added to `PATH` | Add to `environment.systemPackages` |
| `daemon not configured - please run netclaw init` even with env vars set | Daemon requires `netclaw.json` to exist regardless of env-var completeness | Seed `{"configVersion":1}` |
| `netclaw init` re-prompts for a key already in your secrets manager | Env vars are scoped to the daemon's own unit environment, invisible to your interactive shell; `secrets.json` is a separate `ENC:`-encrypted store the CLI writes to, not something sops can pre-populate | Provide provider/model purely via env vars and skip `init`'s provider step, or accept the key gets stored twice |
| systemd --user unit can't read its `EnvironmentFile` | sops-nix template defaults to root:root 0400 — fine for a system unit, unreadable by a `--user` unit running as the account itself | Set `owner = <user>;` on the `sops.templates.*` entry |
| `netclaw daemon start/stop/status` do nothing / error | Daemon deployed as a NixOS system service instead of `systemd --user` | Switch to `home-manager.users.<user>.systemd.user.services`, add `users.users.<user>.linger = true;` |
| All channel messages denied | Empty `AllowedChannelIds` + no default channel (Slack/Discord/Mattermost's #1 setup mistake) | Set `DefaultChannelId`/`DefaultChannelName` |
| Reminder silently doesn't use a tool | Headless sessions (reminders/webhooks) auto-deny approval-gated tools | Set the tool to `Auto` mode for that audience/tool override |
| Non-loopback `Daemon.Host` rejected | Daemon refuses non-loopback binds while `ExposureMode` is `local` | Set a non-local `ExposureMode` first |
| HTTP OTLP collector gets nothing | Netclaw only speaks gRPC OTLP (4317), not HTTP (4318) | Point `Telemetry.Otlp.Endpoint` at a gRPC-accepting collector |
