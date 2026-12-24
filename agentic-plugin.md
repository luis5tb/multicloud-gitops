# agentic-plugin.md — lightspeed-hub as an MCP server + skill, consumed by MAS through a deep agent

Status: **PLAN** (nothing implemented yet). Date: 2026-12-23.

This document is the implementation plan for replacing the lightspeed-hub A2A
adapter with an **MCP server + Agent Skill, packaged as a plugin that conforms
to the [Agent Plugins specification v1.1.0](https://agent-plugins.org/specification)**
(§4), and for connecting it
to MAS through an **in-graph `deep_agent_node`** (the "hub specialist") that the
MAS orchestrator delegates to. It covers decisions, the tool contract, the
identity/token model, and the concrete changes per repository:

| Repo | Path | Section |
| --- | --- | --- |
| lightspeed-hub | `/home/ltomasbo/git_repos/lightspeed-hub` | [§5](#5-lightspeed-hub) |
| lightspeed-agentic-operator | `/home/ltomasbo/git_repos/lightspeed-agentic-operator` | [§6](#6-lightspeed-agentic-operator) |
| MAS (uie-mas-hosted) | `/home/ltomasbo/git_repos/uie-mas-hosted` | [§7](#7-mas-uie-mas-hosted) |
| multicloud-gitops (this repo) | `/home/ltomasbo/git_repos/multicloud-gitops` | [§8](#8-multicloud-gitops) |

Scope: **only the MAS -> lightspeed-hub hop changes.** ACME -> MAS (A2A),
MAS -> Ask Red Hat (A2A via Praxis egress), the Praxis spoke gateways and the
agentic operator's gateway credential mode stay as they are.

---

## 0. Answers to the open questions from the discussion

**Q: Can humans reach the MCP server both directly (OAuth in the server, no Praxis) and through a Praxis route?**
Yes, and the design supports both at the same time:

- The MCP server **always** acts as an OAuth 2.1 protected resource: it verifies
  every bearer token itself (JWKS signature, `iss`, `aud` contains
  `lightspeed-hub-mcp`, `exp`, `azp` allow-list) and serves RFC 9728
  protected-resource metadata. So it works with no Praxis in front (`direct`
  mode, an OpenShift Route to the server).
- Optionally, a **dedicated Praxis "human" gateway** can sit in front
  (`praxis` mode) as an extra policy/audit point; the server still verifies the
  token (defence in depth). This needs a *separate* Praxis gateway instance
  because the main hub gateway accepts exactly one audience (`mas-a2a`) and
  delegates on every request (`charts/all/praxis-proxy/files/policy.yaml`
  L62-69, L240-252).
- The **MAS path always goes through Praxis**: MAS forwards ACME's Token A
  (`aud mas-a2a`) unchanged and has no RFC 8693 code, and the MCP spec forbids a
  server from accepting tokens not issued for it. Praxis exchanges A -> H
  (`aud lightspeed-hub-mcp`), exactly as it does today for the adapter.

**Q: Does wiring the deepagents skill require MAS changes or is it just configuration?**
It needs a **small MAS code change**. deepagents 0.7.22 supports skills
natively (`create_deep_agent(skills=[...])` + `SkillsMiddleware`, reading
`<dir>/SKILL.md` through the backend), but MAS's `DeepAgentNodeConfig`
(`lib/mas/elements/nodes/deep_agent/config.py`) has no skills field, is
`extra=forbid`, and `_build_deep_agent` does not pass `skills=`. Zero-code
stopgap: paste the SKILL.md body into the node's `system_message` (works, but
no progressive disclosure and two copies to keep in sync). See M1 (§7).

---

## 1. Decisions

| # | Decision | Notes |
| --- | --- | --- |
| D1 | lightspeed-hub exposes an **MCP server + Agent Skill**; the **A2A adapter is removed immediately** (no parallel run). | `lightspeed-hub/a2a-adapter`, `config/a2a-adapter`, `docs/a2a-adapter.md` deleted. The ACME -> MAS -> hub chat path is unavailable between the gitops removal and the MAS integration (Phases 2-3) unless those merge together (§9). |
| D2 | The MCP server lives in **lightspeed-hub** as a nested Go module `mcp-server/` (replacing `a2a-adapter/`). | Reuses the adapter's protocol-neutral packages (~1.9k LOC + tests). Uses `github.com/modelcontextprotocol/go-sdk` (v1.9.x, pin after verification V1). |
| D3 | **Handle-based tools, no MCP Tasks** in this plan. The run name is the handle. | Works with every MCP client today (opencode, Claude Code, Codex, MAS's Python SDK). Tasks extension is a later, backward-compatible addition (Phase 5). |
| D4 | MAS consumes the hub through an **in-graph `deep_agent_node` ("Hub Cluster Specialist")** configured with an MCP provider (pointing at Praxis) + the hub skill, delegated to by the orchestrator. | Context isolation without an extra protocol hop; reuses MAS HITL. |
| D5 | MAS path **may approve remediation**: `approve_run` is a MAS **WRITE** tool gated by MAS HITL (`hitl_mode: ask`). | Known limitation kept: on the MAS path the Kubernetes subject is ACME's service account, not a human. |
| D6 | `reject_run` and `revise_run` are **not** HITL-gated in MAS (they never change a target cluster; they stop or re-analyse). `start_investigation` is not gated (analysis is read-only on spokes). | Overridable per provider in the blueprint (`tool_access_modes`). |
| D7 | Human clients: **both** `direct` (Route to the server, OAuth in the server) and optional `praxis` (separate Praxis human gateway). Default for the PoC: `direct`. | §2.3. |
| D8 | Human OAuth: **pre-registered public Keycloak client** `lightspeed-hub-mcp-cli` (auth code + PKCE S256). No DCR/CIMD. | A static bearer header is still possible for testing, but only in the **client's own configuration**. Agent Plugins forbids secrets in `mcp.json` `headers` and defines no OAuth fields (§4). |
| D9 | One confidential Keycloak client **`lightspeed-hub-mcp`** is H's audience, holds the hub roles, and is the H -> R / H -> R_exec exchanger. | Forced by the realm-import guard `hubExchange.clientId == hubExchange.hubAudience` when the hub gateway exchanger is on (`charts/all/keycloak-oidc/templates/keycloak-realm-import.yaml` L156-158). Replaces `lightspeed-hub-a2a`. |
| D10 | The MCP server **creates runs and patches approvals as the caller** (bearer H); it reads, watches, writes Secrets/annotations and applies revisions with its **own ServiceAccount**. | Same split as the adapter. Approval uses **Patch** (optimistic lock), not Update, so the operator's shipped approver role (`patch`) suffices. |
| D11 | R / R_exec are minted from **the identity of the caller performing the action**: `start_investigation` mints R from the requester; `approve_run` mints fresh R + R_exec from the **approver's** H. | Execution therefore runs with the approver's spoke permissions (approval and execution identity match). |
| D12 | Credential renewal is **implicit**: any authorised tool call on a run refreshes `token-a` (and `token-execution` when allowed) if the stored token is close to expiry or the run is `CredentialsExpired`. | Replaces the A2A `auth-required` dance. Pause bounds (`renewal-timeout`, `max-credential-pauses`) are kept server-side. |
| D13 | Target clusters come from a **static allow-list** in this PoC (`hub`), with an optional `SpokeCluster` source. | The lightspeed-hub core operator (SpokeCluster CRD) is **not** deployed by this pattern. |
| D14 | MAS hub-specific A2A approval code (`approvalRequest` schema) is **removed**; the generic outbound `input-required` text relay is kept. | ACME already handles generic `input-required`; its hub DataPart projection becomes inert. |
| D15 | Skill and plugin distribution: the only source is the Agent Plugins package in `lightspeed-hub/plugin/` (skill at `skills/lightspeed-hub/`). `setup-mas-blueprint.sh` reads that package the way a skills-and-MCP client would and **inlines the skill into the MAS blueprint**. Human clients install the same package. | Optionally also served via the MCP Skills extension later. |
| D16 | Annotation prefix moves from `a2a.lightspeed.io/*` to **`hub.openshift.io/*`** (protocol-neutral; the operator already uses `hub.openshift.io/` labels). | Nothing outside the adapter consumes the old annotations except gitops docs/tests. |
| D17 | The plugin **conforms to the [Agent Plugins specification](https://agent-plugins.org/) v1.1.0** (`plugin.json`, `skills/`, `mcp.json`), and the skill conforms to the [Agent Skills specification](https://agentskills.io/specification). The package contains only portable files. Client-native manifests (e.g. Claude Code's `.claude-plugin/`) are **generated from it** only for clients that cannot load the portable package (§4.6). | CI validates conformance against the canonical 1.1.0 schemas (§4.7). No hooks are shipped (§4.5). |

---

## 2. Target architecture

### 2.1 MAS path (ACME chat)

```
User --> ACME --A (aud mas-a2a, azp acme-agent)--> MAS inbound A2A (unchanged)
          MAS orchestrator --delegate_task--> "Hub Cluster Specialist" (deep_agent_node, hitl_mode: ask)
             skills: /skills/lightspeed-hub/SKILL.md
             MCP provider (streamable HTTP, bearer = caller token A, per node execution)
--> Praxis hub gateway (praxis-proxy, public Route)  route /mcp
       validate A (aud mas-a2a, azp allow-list acme-agent)
       delegate(hub-delegator, target: hub-mcp, audience: lightspeed-hub-mcp) as client mas-a2a
--H (aud lightspeed-hub-mcp, azp mas-a2a, groups lightspeed-hub-mcp:agenticrun-creator[,approver])-->
lightspeed-hub MCP server (ClusterIP :8443, TLS service-ca; NetworkPolicy: praxis ns [+ router])
       verify H (JWKS, iss, aud, exp, azp in {mas-a2a, lightspeed-hub-mcp-cli})
       start_investigation: create AgenticRun AS CALLER (H) -> kube RBAC + VAP decide
                            exchange H->R (aud praxis-spoke-gateway) as lightspeed-hub-mcp
                            write Secret ls-run-token-<UID>/token-a (SA)
       approve_run:         record approved-analysis (SA), exchange H->R + R_exec, write both keys (SA),
                            patch AgenticRunApproval AS CALLER (H) -> webhook stamps approver
--> agentic operator --> sandbox --R / R_exec--> praxis-spoke-<id>[-exec] --U--> spoke kube API (unchanged)
```

### 2.2 Human path, `direct` mode (default)

```
opencode / Claude Code (+ lightspeed-hub skill)
   -> GET https://lightspeed-hub-mcp.apps.<base>/mcp  -> 401 + WWW-Authenticate: resource_metadata=...
   -> PRM -> Keycloak (authorization code + PKCE, client lightspeed-hub-mcp-cli)
--H_human (aud lightspeed-hub-mcp, azp lightspeed-hub-mcp-cli, groups from user's Keycloak groups)-->
   Route (reencrypt) -> MCP server (same verification and behaviour as §2.1)
```

### 2.3 Human path, `praxis` mode (optional, Phase 4)

```
client -> praxis-hub-mcp-human gateway (separate Praxis Deployment/Service/Route)
          validate aud lightspeed-hub-mcp, azp allow-list [lightspeed-hub-mcp-cli], NO delegation,
          public GET pass-through for /.well-known/oauth-protected-resource[/mcp]
       -> MCP server (verifies again)
```

Both human modes may be enabled together; the server advertises the correct
`resource` in PRM based on the request host, matched against a configured
allow-list of public URLs.

### 2.4 Tokens

| Token | Minted by | aud | azp | groups (kube, prefixed `keycloak:`) | Lifetime | Used for |
| --- | --- | --- | --- | --- | --- | --- |
| A | Keycloak `client_credentials`, client `acme-agent` (SPIFFE JWT-SVID assertion) | `mas-a2a` | `acme-agent` | `acme-agent-rca` | 300 s | ACME -> MAS, MAS -> Praxis (unchanged) |
| H (MAS) | Praxis `delegate` as client `mas-a2a` | `lightspeed-hub-mcp` | `mas-a2a` | `lightspeed-hub-mcp:agenticrun-creator` (+ `:agenticrun-approver` via remediation group) | 300 s | Praxis -> MCP server; MCP server -> hub kube API |
| H (human) | Keycloak auth code + PKCE, client `lightspeed-hub-mcp-cli` | `lightspeed-hub-mcp` | `lightspeed-hub-mcp-cli` | from the user's groups (`lightspeed-hub-investigators` / `lightspeed-hub-approvers`) | realm access-token lifespan (client refreshes) | client -> MCP server; MCP server -> hub kube API |
| R | MCP server, RFC 8693 as `lightspeed-hub-mcp` | `praxis-spoke-gateway` | `lightspeed-hub-mcp` | none | 1800 s (client lifespan) | sandbox -> spoke read gateway |
| R_exec | MCP server, RFC 8693 as `lightspeed-hub-mcp` (after approval only) | `praxis-spoke-gateway-exec` | `lightspeed-hub-mcp` | none | 1800 s | execution sandbox -> spoke exec gateway |
| U / U_exec | spoke gateways (unchanged) | `praxis-spoke-<id>` | spoke exchanger | `praxis-spoke-<id>:reader` / `:writer` (from the **subject's** groups) | 300 s | spoke kube API |

Note on "token passthrough": the server uses H (whose audience is the server)
against the hub kube API, which also accepts `aud lightspeed-hub-mcp` through
`openshiftOIDC.extraAudiences` — the same pattern as today's H
(`lightspeed-hub-a2a`). If a stricter reading of the MCP spec is wanted for the
internet-facing human Route, add a `--kube-audience` exchange step (H ->
H_kube) later; out of scope for the PoC.

---

## 3. Tool contract (MCP server)

Server name `lightspeed-hub`, endpoint `/mcp` (streamable HTTP) or stdio.
Contract version `v1` reported in the server `instructions` and in every tool
result (`contractVersion`). Every tool returns:

- `structuredContent` validated against a published `outputSchema`, and
- `content[0]` = a compact, self-sufficient text/markdown summary (run name,
  phase, next step, options with index/title/risk). Required because MAS reads
  only `content[0].text` until M6 (§7) lands.

| Tool | Purpose | Input | Output (structured) | MCP annotations | MAS access mode | Kube identity |
| --- | --- | --- | --- | --- | --- | --- |
| `list_target_clusters` | Which clusters can be investigated | `{}` | `{clusters:[{name, ready, message, source}]}` | readOnly | READ | SA (static list / SpokeCluster) |
| `start_investigation` | Create an AgenticRun | `{targetCluster (enum from allow-list), request (<=32 KiB), idempotencyKey?}` | `RunStatus` + `{deduplicated}` | readOnly=false, destructive=false, idempotent=true | READ (ungated, D6) | caller H (create run); SA (Secret) |
| `get_run` | Status snapshot | `{run}` | `RunStatus` | readOnly | READ | SA (visibility check, §3.3) |
| `wait_for_run` | Bounded long-poll | `{run, until?: [phase...] \| "next-change", timeoutSeconds? (default 25, max 50)}` | `RunStatus` + `{changed, timedOut}` | readOnly | READ | SA (informer) |
| `get_analysis` | Remediation options | `{run}` | `{analysisId, actionRequired, diagnosis?, options:[{index, title, summary, diagnosis, remediationPlan{description, actions[], risk, reversible, rollbackPlan}, verification, rbac, components}], selectedOption?}` | readOnly | READ | SA |
| `get_results` | Execution / verification / escalation output | `{run, step?: execution\|verification\|escalation}` | per-step result projection | readOnly | READ | SA |
| `list_runs` | Find runs (handles lost across turns) | `{scope: mine\|pendingApproval, phase?, limit? (<=50)}` | `{runs:[RunSummary]}` | readOnly | READ | SA (filtered) |
| `approve_run` | Approve the pending stage | `{run, option (0-based), analysisId, stage? (default Execution)}` | `{run, stage, option, optionTitle, approver, phase}` | destructive=true | **WRITE (HITL)** | caller H (patch approval); SA (Secret, annotations) |
| `reject_run` | Deny the pending stage | `{run, stage?, reason?}` | `{run, phase}` | destructive=false | WRITE-ungated (D6) | caller H |
| `revise_run` | Re-analyse with feedback | `{run, feedback}` | `{run, phase, generation}` | destructive=false | WRITE-ungated (D6) | SA after owner check (as the adapter) |
| `cancel_run` | **Phase 5**, needs operator `spec.cancelled` (O5) | `{run, reason?}` | | destructive=true | WRITE (HITL) | caller H |
| `get_logs` | **Optional**, sandbox logs | `{run, step}` | `{lines[]}` | readOnly | READ | SA (`pods/log`) |

`RunStatus` = `{contractVersion, run, targetCluster, phase, phaseReason,
pendingApproval: {stage, analysisId, optionCount} | null, steps: {analysis,
execution, verification, escalation: {state, reason, resultName}},
credentials: {state: ok|refreshed|expired|abandoned, expiresAt},
tokenUsage, terminal: bool, createdAt, next: "<suggested next tool>"}`.

### 3.1 Semantics

- **Handles**: run name. Runs created by the server carry
  `hub.openshift.io/created-by=lightspeed-hub-mcp` and
  `hub.openshift.io/principal=<PrincipalID(sub, iss)>`. Namespace = operator
  namespace (`openshift-lightspeed` upstream default, `lightspeed-hub` in this
  pattern) — the operator effectively requires it (approvals, Result CRs, the
  webhook and the run-token Secret all live there).
- **Run spec**: `request`, `targetCluster` (empty = hub-local, only in stdio
  mode), `analysis/execution/verification.agent = --run-agent`,
  `analysisOutput` default.
- **Idempotency** (protects against MAS activity retries, which re-run the
  LLM): with `idempotencyKey` the name is deterministic
  (`hub-<sha256(principal, key)[:16]>`, create-or-get, spec collision ->
  error). Without a key the server de-duplicates: same principal + same target
  + identical request text + non-terminal run created within `--dedupe-window`
  (10 m) -> return the existing run with `deduplicated: true`.
- **Waiting**: `wait_for_run` returns as soon as the phase (or pending stage)
  changes or reaches one of `until`, else after `timeoutSeconds`. Server cap
  `--wait-max` (50 s) stays below common MCP client tool timeouts and MAS's
  configured read timeout (M5 (§7)).
- **Pending stage**: computed from AgenticRun + AgenticRunApproval +
  `ApprovalPolicy/cluster` (logic in §6 O2) until the operator publishes it.
  Expected policy: Analysis Automatic, Execution Manual, Verification and
  Escalation Automatic. If Analysis is Manual, `pendingApproval.stage=Analysis`
  and `approve_run(stage=Analysis)` is accepted.
- **Approval binding**: `approve_run` requires the `analysisId`
  (`<AnalysisResult UID>/<generation>`) returned by `get_analysis`; a mismatch
  (revised analysis) returns `CONFLICT`. Option bounds are checked against the
  latest AnalysisResult before patching (out-of-range indexes fail the run in
  the operator).
- **Approval order** (ported from the adapter, all under the per-run lock):
  1. record `hub.openshift.io/approved-analysis` (SA);
  2. exchange approver H -> R and R -> R_exec, audience guards, write
     `token-a` + `token-execution` atomically (SA) — **before** the approval
     patch to avoid the operator's 30 s pause on launch;
  3. patch `AgenticRunApproval` as the caller (append stage, optimistic lock);
  4. on patch failure re-read; remove `token-execution` only if durably not
     approved. Idempotent replay of an identical approval refreshes
     credentials instead of failing.
- **`token-execution` lifecycle**: removed once `Executed` is True/False or the
  run is terminal (2-min write grace), Secret deleted at terminal +
  `--terminal-cleanup-grace` (ported `reconcileExecutionToken` + sweeper).
- **Revision**: allowed only in `Proposed` with no Execution decision, or in a
  terminal analysis-only run; feedback is suffixed with a nonce so identical
  text still bumps generation (operator hazard §6 O4).
- **Credential refresh (D12)**: on any tool call by a principal allowed to act
  on the run, if `token-a` expires within `--credential-refresh-threshold`
  (10 m) or the run has `CredentialsExpired=True`, exchange a fresh R (and
  R_exec if `executionCredentialAllowed`) and rewrite only changed keys. The
  server ignores the operator's lingering `CredentialsExpired` condition while
  its embedded resourceVersion is older than the one it wrote (§6 O3).
  Pause bounds: `--renewal-timeout` (15 m per pause), `--max-credential-pauses`
  (3); exceeding them marks the run `credentials.state=abandoned` in tool
  output (the run itself stays paused until the operator gains a deadline or
  `spec.cancelled`).

### 3.2 Errors

Transport level: missing/invalid/expired bearer -> **HTTP 401** with
`WWW-Authenticate` (lets MAS's renewal hook M7 (§7)
and OAuth clients react). Everything else is a tool result with
`isError: true` and `structuredContent: {code, message, retryable}`:

`TARGET_UNKNOWN`, `TARGET_NOT_ALLOWED` (VAP denial), `SUSPENDED` (operator
suspension VAP), `FORBIDDEN` (kube RBAC), `NOT_FOUND` (also masks runs the
caller may not see), `NOT_PENDING`, `CONFLICT` (stage decided, analysis
changed), `INVALID_OPTION`, `CREDENTIAL_EXCHANGE_FAILED`, `TIMEOUT`,
`INTERNAL`.

### 3.3 Visibility and authorization

- `get_run`, `wait_for_run`, `get_analysis`, `get_results`, `revise_run`,
  `list_runs(scope=mine)`: owner only (principal match).
- `approve_run`, `reject_run`, `list_runs(scope=pendingApproval)` and reads of
  runs pending approval: owner **or** callers whose verified token carries the
  approver group (`--approver-group`, e.g. `lightspeed-hub-mcp:agenticrun-approver`).
  The actual authority is still kube RBAC on the caller's patch.
- MAS path caveat: all ACME users share one principal (ACME SA), so they share
  visibility and approval capability — documented limitation (D5).

### 3.4 Structured logs (for `scripts/monitor.sh`)

The server emits one JSON log line per event, never logging tokens (only
`auth.Fingerprint`): `event` in `tool.call`, `token.verified`,
`token.rejected`, `run.created`, `run.deduplicated`, `credential.exchanged`
(`kind: R|R_exec`, `aud`), `credential.exchange_failed`, `secret.written`,
`secret.execution_removed`, `approval.patched`, `approval.failed`,
`run.paused`, `run.abandoned`, `revision.applied`; fields `tool`, `run`,
`principal` (hashed), `azp`, `target`, `phase`, `stage`, `option`.

---

## 4. Skill and plugin (Agent Plugins v1.1.0)

The plugin follows the **[Agent Plugins specification](https://agent-plugins.org/specification),
v1.1.0** ("the spec" in this section). Its skill follows the
**[Agent Skills specification](https://agentskills.io/specification)**, which
the spec references for the `SKILL.md` format. Wherever this plan and the
specs disagree, the specs win. The rules below are the ones that apply to this
plugin, cited by spec section.

### 4.1 Package model and layout (spec §4, §6)

An Agent Plugin is a single directory. It has a **required root
`plugin.json`** and optional components at **fixed locations**: `skills/`,
`mcp.json` and `hooks.json`. `plugin.json` cannot relocate components or define
them inline. Absent locations are not errors. Every package path must resolve
inside the plugin root (no `../`, no symlinks pointing outside). Any path
field must begin with `./`.

Source tree in `lightspeed-hub` (only `package/` contents end up in the
published plugin):

```
lightspeed-hub/plugin/
  package/                            # portable package root (copied verbatim into dist/)
    plugin.json                       # REQUIRED manifest (spec §5)
    skills/
      lightspeed-hub/                 # one skill = one immediate child of skills/ (spec §7.1)
        SKILL.md                      # name: lightspeed-hub  (== directory name)
        references/
          run-lifecycle.md            # phases, pending stages, what each step does
          approval-safety.md          # approval rules, risk/RBAC review checklist
          troubleshooting.md          # error codes, credentials, suspension, VAP denials
    assets/icon.png                   # optional; only spec-defined paths allowed in assets/ (spec §4.3)
    LICENSE                           # Apache-2.0 (same as the repo)
    CHANGELOG.md
  mcp/
    remote.mcp.json.tmpl              # build input -> dist/lightspeed-hub/mcp.json
    local.mcp.json                    # build input -> dist/lightspeed-hub-local/mcp.json
  schemas/1.1.0/                      # vendored canonical plugin/mcp schemas, used only by CI (§4.7)
  clients/                            # generators for client-native adapters (§4.6); output only to dist/clients/
  examples/                           # opencode / Claude Code config snippets, docs only
  README.md
dist/                                 # build output (git-ignored)
```

On its own, `package/` (no `mcp.json`) is already a valid skills-only
plugin. The build adds `mcp.json` for each variant.

Naming: docs call it the "lightspeed-hub client skill/plugin" to avoid
confusion with the operator's sandbox skills (`AgenticRun.spec.tools.skills`,
OCI images mounted into sandboxes).

### 4.2 Manifest `plugin.json` (spec §5)

The manifest schema is **closed**. The only allowed top-level fields are
`$schema`, `name`, `displayName`, `version`, `description`, `author`,
`homepage`, `repository`, `license`, `privacyPolicyUrl`, `termsOfServiceUrl`,
`keywords` and `extensions`. `$schema` and `name` are required. Any other data
goes under `extensions`, keyed by a reverse-domain namespace (spec §8).

```json
{
  "$schema": "https://agent-plugins.org/schemas/1.1.0/plugin.schema.json",
  "name": "lightspeed-hub",
  "displayName": "Red Hat Lightspeed hub",
  "version": "1.0.0",
  "description": "Investigate and remediate OpenShift clusters through Lightspeed hub AgenticRuns: analysis, human approval, execution and verification.",
  "author": { "name": "Red Hat OpenShift Lightspeed" },
  "repository": "https://github.com/openshift/lightspeed-hub",
  "license": "Apache-2.0",
  "keywords": ["openshift", "kubernetes", "lightspeed", "troubleshooting", "remediation", "mcp"],
  "extensions": {
    "com.redhat.lightspeed-hub": { "toolContract": "v1" }
  }
}
```

- `name` constraints (spec §5.5): 1-64 characters from `a-z 0-9 - .`, must
  start and end alphanumeric, no `--` or `..`. Names used: `lightspeed-hub`
  (remote variant) and `lightspeed-hub-local` (developer variant, §4.3).
- `version` uses SemVer (spec §10.2) tied to the tool contract:
  - **major**: breaking tool-contract change (tool removed or renamed,
    required input added, semantics changed);
  - **minor**: new tool or new optional field;
  - **patch**: skill wording or docs.
  The `extensions."com.redhat.lightspeed-hub".toolContract` value records the
  contract version. Clients that don't implement the namespace ignore it
  (spec §8.1). The MAS loader (§4.8) and CI (§4.7) check it.

### 4.3 MCP configuration `mcp.json` (spec §7.2)

Rules that apply here:

- **Top level**: `mcp.json` holds exactly `$schema` and `mcpServers`.
  `$schema` must name the same spec version as `plugin.json`
  (`https://agent-plugins.org/schemas/1.1.0/mcp.schema.json`). A mismatch
  disables MCP for the plugin.
- **Server variants are closed**: `stdio` (`command`, `args`, `env`, `cwd`) or
  `streamable-http` (`url`, `headers`), each with optional `extensions`. `sse`
  is deprecated and not used.
- **Remote URLs**: `url` must be an absolute `https` URL (plain http only for
  loopback) with no userinfo and no fragment. **No placeholder or environment
  expansion is applied to `url` or `headers`.** The URL is therefore a literal
  fixed per deployment, so the remote variant is **built per deployment**
  (`make plugin HUB_MCP_URL=...`, §5.5).
- **Auth**: there are **no OAuth or credential fields**. Authorization
  discovery, user interaction and credential storage are client-managed.
  `headers` and `env` are visible package data and **must not contain secrets**,
  so the plugin ships **no `Authorization` header**. Clients discover OAuth
  through the server's 401 + RFC 9728 metadata (§2.2). The pre-registered
  client id (`lightspeed-hub-mcp-cli`, D8) cannot go in a portable field. It is
  documented, optionally recorded as per-server extension data for adapters
  (below), and set in each client's own config. If Keycloak gains CIMD support
  (V4), no client-side OAuth config would be needed at all.
- **stdio `command`**: a single executable token, either a bare name or a
  `./`-relative path, with no placeholder expansion. `args`, `env` and `cwd`
  support `${PLUGIN_ROOT}` and `${PLUGIN_DATA}` only. Plugins must not depend
  on base-environment variables they don't set themselves (spec §9.1).

Remote variant (`dist/lightspeed-hub/mcp.json`; the server name
`lightspeed-hub` is the stable key other configs refer to):

```json
{
  "$schema": "https://agent-plugins.org/schemas/1.1.0/mcp.schema.json",
  "mcpServers": {
    "lightspeed-hub": {
      "type": "streamable-http",
      "url": "https://lightspeed-hub-mcp.apps.<cluster-domain>/mcp",
      "extensions": {
        "com.redhat.lightspeed-hub": { "oauthClientId": "lightspeed-hub-mcp-cli" }
      }
    }
  }
}
```

The URL is the direct Route (D7 `direct`) or the Praxis human gateway
(D7 `praxis`), whichever the deployment publishes for humans.

Developer variant (`dist/lightspeed-hub-local/mcp.json`, stdio, Phase 1):

```json
{
  "$schema": "https://agent-plugins.org/schemas/1.1.0/mcp.schema.json",
  "mcpServers": {
    "lightspeed-hub": {
      "type": "stdio",
      "command": "hub-mcp-server",
      "args": ["--transport", "stdio"]
    }
  }
}
```

Known deviation in the developer variant: the bare command needs
`hub-mcp-server` on the user's PATH, and the server reads the user's
kubeconfig (`KUBECONFIG`/`HOME`), a base-environment dependency that spec
§9.1 says conformant plugins must not rely on. That is why it is a separate,
**developer-only** plugin (`lightspeed-hub-local`) and not part of the
published, conformant `lightspeed-hub` plugin. Bundling per-OS binaries under
`./bin/` is possible later, but it would not remove the kubeconfig dependency.

### 4.4 Skill (spec §7.1 + Agent Skills specification)

Discovery and rules:

- **Discovery**: one skill per immediate child of `skills/` that contains a
  regular file named exactly `SKILL.md`. There is no deeper discovery. An
  invalid skill is skipped, not fatal.
- **Frontmatter** (Agent Skills):
  - `name: lightspeed-hub`: must equal the directory name; 1-64 characters of
    `a-z 0-9 -`; no leading/trailing or doubled hyphen.
  - `description`: 1-1024 characters; says what the skill does *and* when to
    use it, with trigger keywords.
  - `license: Apache-2.0`.
  - `compatibility` (at most 500 characters): "Requires the lightspeed-hub MCP
    server (tool contract v1) configured as MCP server `lightspeed-hub`."
  - `metadata`: string values only, e.g. `toolContract: "v1"`,
    `mcpServer: "lightspeed-hub"`.
  - **Do not use `allowed-tools`.** It is experimental and its tool naming is
    client-specific, and `approve_run` must never be pre-approved.
- **Size and structure**: the body stays under 500 lines (about 5,000 tokens).
  Detail goes into `references/*.md`, one level deep, linked with paths
  relative to the skill root.
- **Tool naming**: tools are referred to as "the `start_investigation` tool of
  the `lightspeed-hub` MCP server", never by a client-specific prefixed name
  such as `mcp__lightspeed-hub__...`.

Draft description: "Investigate and remediate OpenShift/Kubernetes clusters
through Red Hat Lightspeed hub AgenticRuns (analysis -> human approval ->
execution -> verification). Use when asked to troubleshoot, diagnose, find the
root cause of, or fix a problem on a cluster managed by the Lightspeed hub."

Body outline:

1. When to use, and when not to (questions about docs are not for this skill).
2. Workflow:
   1. `list_target_clusters`
   2. `start_investigation`: pass the user's problem verbatim plus relevant
      context; one run per problem
   3. `wait_for_run` loop
   4. `get_analysis`, then present the options
   5. wait for an explicit human decision
   6. `approve_run` / `reject_run` / `revise_run`
   7. `wait_for_run` until terminal, then `get_results`
3. Waiting strategy: use bounded waits. After a few waits with no progress,
   report the run name and phase and stop; the run continues server-side.
   Resume later with `get_run` / `list_runs`.
4. Presenting options: index (1-based for humans, 0-based in the tool), title,
   risk, reversibility, actions, RBAC requested, rollback plan, verification.
5. **Approval rules**:
   - never approve without an explicit human instruction that names the run and
     the option;
   - always pass the `analysisId` you presented; if the analysis changed,
     present it again;
   - never approve on the user's behalf after a timeout;
   - reject only on explicit instruction.
6. Revision: use `revise_run` when the user wants a different approach.
7. Errors (link to `references/troubleshooting.md`).
8. Output format for the final answer.

### 4.5 Hooks (spec §7.3): none shipped

A portable `PreToolUse` hook that denies `approve_run` was considered and
rejected:

- hooks need bundled per-platform executables;
- a hook can only allow or deny, not ask the user;
- approval is already enforced by kube RBAC on the caller's own identity, by
  the server's `analysisId` binding, and by client permission prompts.

Instead, each client's install docs configure `approve_run` to **always
require confirmation** in that client's native permission settings. MAS uses
its HITL gate for this (D5).

### 4.6 Client installation and client-native adapters (spec §11)

Clients map the portable format to their native configuration. Support for
Agent Plugins 1.1.0 varies between clients (V10), so there are two cases:

| Client | Install |
| --- | --- |
| Loads Agent Plugins 1.1.0 natively | Install `dist/lightspeed-hub/` (or `-local`) as is. Configure the OAuth client id and the "always confirm `approve_run`" rule in the client's settings. |
| Claude Code (if it needs its native format) | `make plugin-client-claude` generates `dist/clients/claude-code/lightspeed-hub/` (native manifest plus MCP config derived from `plugin.json` / `mcp.json`, same `skills/`). The adapter is **generated, never hand-edited, and never placed inside the portable package**. |
| opencode | Copy `skills/lightspeed-hub/` into opencode's skills directory (V5). `make plugin-client-opencode` prints the `opencode.json` `mcp.lightspeed-hub` entry (remote url plus OAuth client id, or local command) mapped from `mcp.json`. |
| Other hosts (Codex, Cursor, Gemini CLI, Copilot) | Native Agent Plugins support if available, otherwise skill directory plus native MCP config, as for opencode. |
| MAS | Reads the package as a skills+MCP client (§4.8). |

### 4.7 Build and conformance validation (CI in lightspeed-hub)

`make plugin` builds `dist/lightspeed-hub/` (needs `HUB_MCP_URL`) and
`dist/lightspeed-hub-local/`. `make plugin-validate` runs in a container or
venv (never on the host) and fails on any of the following:

1. Schema validation of every `plugin.json` and `mcp.json` against the
   **vendored** canonical 1.1.0 schemas (`plugin/schemas/1.1.0/`; spec clients
   must not fetch schemas, and pinning keeps CI deterministic).
2. `$schema` version mismatch between `mcp.json` and `plugin.json`, or any
   unknown top-level manifest field.
3. Plugin name constraints; skill `name` equals its directory; frontmatter
   limits; `skills-ref validate plugin/package/skills/lightspeed-hub`.
4. Path rules: path fields start with `./`; nothing resolves outside the root
   (including symlinks); only spec-defined files under `assets/`.
5. Remote `url` is https with no userinfo or fragment; no `headers` or `env`
   values that look like credentials (`Authorization`, `Bearer `, `token`,
   `secret`, `password`); `env` does not define `PLUGIN_ROOT` / `PLUGIN_DATA`.
6. Skill-server sync: every tool name the skill references exists in the
   server's registered tool list (Go test exporting the tool list), and the
   plugin's major `version` matches `toolContract`.
7. `SKILL.md` stays under 500 lines.

### 4.8 MAS as a skills+MCP consumer of the package

MAS is not a general Agent Plugins client. `setup-mas-blueprint.sh` (through a
stdlib-only helper, `scripts/hub_plugin.py`) consumes the package following the
spec's loading rules for the two component types it uses:

1. Load root `plugin.json`. Require a recognised `$schema` (1.1.0) and a valid
   `name`. Report and ignore unknown fields. Read
   `extensions."com.redhat.lightspeed-hub".toolContract` and refuse a major
   version the blueprint wasn't written for.
2. Discover skills from immediate children of `skills/` that contain a regular
   `SKILL.md` resolving inside the root. Validate the frontmatter (name equals
   directory, description present). Skip invalid skills with a warning.
3. Read `mcp.json` (same `$schema` version, otherwise skip MCP and fail the
   hub wiring). Select server `lightspeed-hub` (`HUB_MCP_SERVER_NAME`).
   - Map `streamable-http` to the MAS provider `transport_type: "streamable http"`.
   - Skip `stdio` entries (transport unsupported by MAS, spec §7.2.2).
4. **URL mapping**: MAS reaches the server through Praxis, so the provider URL
   is the client-managed override `HUB_MCP_URL` (Praxis Route + `/mcp`). Spec
   clients map the portable config to native config, so this is allowed. With
   no override, the URL from `mcp.json` is used.
5. Inline every file of the skill directory (text only, size-capped, relative
   paths preserved) into the deep agent's `skills` (M1). The deep agent then
   materialises exactly the Agent Skills layout under `/skills/lightspeed-hub/`.
6. Record `<name>@<version>` (for example `lightspeed-hub@1.0.0`) in the node
   description for traceability.

---

## 5. lightspeed-hub

Branch: new branch from `a2a-split-remediation-reorg` (e.g. `hub-mcp`).

### 5.1 Remove the A2A adapter (D1)

- Delete `a2a-adapter/` (after moving reused packages, §5.2), `config/a2a-adapter/`, `docs/a2a-adapter.md`.
- `Makefile` L145-197 (`##@ A2A adapter`), `Dockerfile` L31-80 (`a2a-adapter-builder`, `a2a-adapter` stages), `.gitignore` L42-43 (`.a2a-image-context/`).
- `README.md` L13-19 ("Optional components") and `AGENTS.md` L21-27: replace with the MCP server and plugin.
- Keep the adapter README's "Contract friction" list (L483-510) — it moves into `mcp-server/README.md`.

### 5.2 New module `mcp-server/`

`go.mod`: module `github.com/openshift/lightspeed-hub/mcp-server`, Go matching
the operator api module (1.25.x) unless go-sdk requires newer (V1); deps
go-sdk, controller-runtime 0.23.x / k8s 0.35.x (same as the operator api),
go-spiffe; `replace github.com/openshift/lightspeed-agentic-operator/api => ../../lightspeed-agentic-operator/api`
(as today). Do **not** import the hub root module's `api/` (k8s 0.37 skew):
SpokeCluster access uses `unstructured` (only for `--targets-source=spokeclusters`).

Package plan (use `git mv` for reused files to keep history):

| Package | Source | Content |
| --- | --- | --- |
| `cmd/hub-mcp-server` | rewrite of `cmd/hub-a2a-adapter/main.go`; keep `serve.go`, `fips.go` | flags, scheme, SA client, informers, exchangers, MCP server (stdio or HTTP), `/healthz`, `/readyz`, PRM handler, TLS |
| `internal/auth` | `exchange.go`, `svid.go`, `expiry.go` (as is); **new** `verifier.go`; `handoff.go` rewritten | JWKS-based `TokenVerifier` (go-sdk `auth.RequireBearerToken`): signature, `iss`, `aud` contains `--audience`, `exp` with skew, `azp` in `--allowed-azp`; builds `Credential{Token, Subject, Issuer, Groups, Fingerprint, PrincipalID}` into `TokenInfo.Extra`; `UserID = PrincipalID` |
| `internal/config` | adapted | flags (§5.3) and validation |
| `internal/run` | `client.go`, `client_ctrl.go`, `token.go` (as is); `creator.go`, `target.go` adapted | per-caller client (BearerToken = H); `NewRun` without A2A fields; deterministic/dedupe naming; `TokenWriter` (annotation prefix -> `hub.openshift.io/`); target allow-list + DNS validation; drop `ResolveTarget` header logic |
| `internal/targets` | new | `static` and `spokeclusters` (unstructured, `Ready`/`Connected` conditions) sources |
| `internal/watch` | `ctrl.go` (as is) | informers on AgenticRun, approvals, 4 result kinds (+ ApprovalPolicy cluster-scoped) |
| `internal/runs` | extracted from `server/{state,analysis_identity,audience,execution_reconcile,runlock,retry,watch}.go` and the neutral parts of `handler.go` (`tokenH`/`runCredential`/`executionCredential`, `submitApprovalDecision`, `renewExecutionApprovalCredentials`, renewal branch, `analysisOptions`, `deniedAtExecution`, artifact/result readers, `recordFromRun`/`Recover`, ownership masking, pre-start expiry check) | protocol-neutral service: `Start`, `Get`, `Wait`, `Analysis`, `Results`, `List`, `Approve`, `Reject`, `Revise`, `RefreshCredentials`; pause tracking + sweeper re-keyed by **run name**; pending-stage computation; run-status projection |
| `internal/mcp` | new | tool registration, input/output JSON schemas, annotations, text summaries, error mapping (§3.2), PRM per-host handler |
| `internal/skill` | new (optional) | embed `plugin/skills/lightspeed-hub` for `instructions` and, later, the MCP Skills extension |

Fixes vs the adapter (found during the investigation):

- Inbound tokens are **verified** (the adapter decoded without verification and trusted network placement).
- Approval uses **Patch with optimistic lock** (adapter used Update; the operator's approver role only grants `patch`).
- Targets validated against the configured source, not only a static flag.
- Fix the stale comment in `server/watch.go` (`RunDeleted` "carries no owner ref" — it does).

### 5.3 Flags

Kept from the adapter: `--listen`, `--tls-cert-file/--tls-key-file`,
`--namespace`, `--keycloak-issuer`, `--keycloak-token-endpoint`,
`--keycloak-client-id`, `--keycloak-client-secret` (`KEYCLOAK_CLIENT_SECRET`),
`--svid-socket`, `--run-token-audience` (now required in HTTP mode),
`--execution-token-audience`, `--run-agent`, `--writer-identity`,
`--clock-skew`, `--renewal-timeout`, `--max-credential-pauses`,
`--terminal-cleanup-grace`, `--sweep-interval`, `--startup-retry-timeout`.

New: `--transport stdio|http` (default http), `--audience` (expected inbound
aud, == Keycloak client id, e.g. `lightspeed-hub-mcp`), `--allowed-azp`
(list), `--resource-urls` (public base URLs for PRM; list),
`--targets-source static|spokeclusters`, `--allowed-targets` (static list),
`--wait-default` (25s), `--wait-max` (50s), `--dedupe-window` (10m),
`--credential-refresh-threshold` (10m), `--approver-group`, `--kubeconfig`
(stdio only).

Dropped: `--hub-audience` (replaced by `--audience`), `--inbound-hub-token`
(always), `--target-header`, `--stream-deadline`, `--stream-poll-interval`,
all `--card-*`.

### 5.4 Modes

- **stdio (local dev)**: no bearer auth; kube client from kubeconfig; principal
  from `SelfSubjectReview`; **no token exchange**, so only runs that do not need
  gateway credentials: hub-local (`targetCluster` empty) or clusters where the
  operator runs in `spoke-sa` mode. `list_target_clusters` returns
  `{name: "", description: "hub (local)"}` plus the static list.
- **http (in-cluster)**: full behaviour (§3). Stateless streamable HTTP if
  go-sdk supports it (V1) — MAS opens a new session per call today.
- Replicas: **1 with `Recreate`** — TEMPORARY, because the per-run lock and
  pause tracking are process-local. Delete this constraint once locking moves
  to a Lease per run or optimistic concurrency on run annotations.

### 5.5 Build, image, CI

- `Makefile` `##@ MCP server`: `build-mcp-server`, `fmt-/vet-/test-mcp-server`, `image-mcp-server` (same vendoring trick as the adapter because of the sibling `replace`), `deploy-/undeploy-mcp-server`.
- `Makefile` `##@ Agent plugin` (§4):
  - `plugin`: builds `dist/lightspeed-hub/` from `plugin/package/` + `plugin/mcp/remote.mcp.json.tmpl`, with `HUB_MCP_URL` required, plus `dist/lightspeed-hub-local/` from `plugin/mcp/local.mcp.json`. The plugin `version` comes from `plugin/package/plugin.json`.
  - `plugin-validate`: runs the §4.7 checks in a container or venv.
  - `plugin-client-claude` and `plugin-client-opencode`: generate the adapters described in §4.6 under `dist/clients/`.
  - `plugin-archive`: produces a tarball of each `dist/` variant for distribution.
- `.gitignore`: `dist/`.
- `Dockerfile`: `mcp-server-builder` + `mcp-server` stages (UBI9 micro, FIPS, `USER 65532`, CA bundle).
- `config/mcp-server/` kustomize: SA, Role (secrets c/g/u/d; agenticruns get/list/watch/update; agenticrunapprovals get/list/watch; results get/list/watch), ClusterRole (approvalpolicies get/list/watch; spokeclusters get/list/watch when used), Deployment, Service (service-ca serving cert), NetworkPolicy (placeholder namespaces).
- CI: add `test-mcp-server` to CI (the adapter tests never ran in CI); add an image pipeline (Tekton) or document the manual push used for the PoC (`quay.io/ltomasbo/lightspeed-hub-mcp-server`).

### 5.6 Tests

- Port as-is: `auth/exchange_test.go`, `auth/expiry_test.go`, `run/token_test.go`, `run/client_test.go` fakes, `server/retry_test.go`, `server/audience_test.go`, FIPS/serve tests, `TruncateLabelValue` and DNS tests.
- Port semantics (rewrite assertions from A2A harness to tool calls), reusing `fakeKube`, `stubExchanger`, `sequenceExchanger`, `testClock`, `makeToken` from `handler_test.go`: the approval/exec-credential set (`TestExecutionApprovalWritesBothCredentialsBeforeCallerPatch`, `...ReplayAfterOptionTrimmingAndRecovery`, `TestExecutionTokenRenewalRejectsMismatchedAnalysisIdentity`, `TestExecutionTokenRemovedWhenCallerApprovalPatchFails`, `TestApprovalUpdateUncertainResponseReplayKeepsAndRenewsCredentials`, `TestConcurrentIdenticalApprovalsSerializeAndRefreshCredentials`, `TestRejectDoesNotMintExecutionOrRunTokens`, `TestRenewalDuringApprovedExecutionRenewsBothKeys`, `TestOmittedApprovalStagesAreImmutableAndNeverAdopted`, `TestRunTokenAudienceGuard*`, `TestExecutionDenialCompletesWithAnalysisArtifact`, `TestOwnershipMasking`, `TestTargetAllowList`) and the pause/sweep/cleanup set from `watch_test.go`.
- New: token verifier (bad sig, wrong iss/aud/azp, expired, missing sub), PRM per-host, tool schemas (golden), dedupe/idempotency, `wait_for_run` bounds, pending-stage computation table, error mapping, stdio mode.
- Optional e2e with go-sdk client against envtest.

### 5.7 Docs

- `mcp-server/README.md` (design decisions, contract friction, invariants, flags), `docs/mcp-server.md` (user doc), `plugin/README.md` (Agent Plugins 1.1.0 conformance notes, the build per deployment, install steps for each client, the developer-variant deviation from §4.3).
- `.ai/spec/what/` entry for the MCP server (greenfield) — tool contract and invariants.

---

## 6. lightspeed-agentic-operator

Branch: continue from `a2a-support-split-remediation-reorg` (gateway credential
mode lives only on the fork, `origin`, not upstream); consider renaming to a
protocol-neutral name. No functional change is **required** for Phases 1-3;
O1 is housekeeping, O2-O4 remove client-side workarounds, O5-O7 are later.

| # | Priority | Change | Where |
| --- | --- | --- | --- |
| O1 | Required (docs) | Generalise "external credential adapter" -> "credential writer (e.g. the lightspeed-hub MCP server)"; replace "maps it to AUTH_REQUIRED" with protocol-neutral wording; fix stale "key token-a" comment (now also `token-execution`); add the missing `gateway-execution-server-url-template` row; regenerate CRD condition descriptions to include `CredentialsExpired`; add `.ai/spec` entries for gateway mode | `docs/gateway-credential-mode.md` L28-34, L87-112; `ARCHITECTURE.md` L156; `api/v1alpha1/agenticrun_types.go` L57-62, L274-285; `controller/agenticrun/{credential_pause.go,gateway.go,sandbox_manager.go}` comments; `docs/inter-operator-handoff-design.md` L23-25; `config/crd/bases` |
| O2 | Recommended | Publish the pending approval: `AgenticRunApproval.status.pendingStage{stage, since, analysisResult, optionCount}` written in each "pending approval" branch (`handlers.go` L51-54, L217-220, L303-306, L855-858) and cleared when the gate opens. Until then the MCP server computes it: Pending+no Analysis entry+policy not Automatic -> Analysis; Proposed+execution configured+no Execution entry+policy not Automatic -> Execution; Verifying+Executed=True+no Verified+no Verification entry -> Verification; Escalating+Escalated=Unknown(VerificationFailed)+policy Manual -> Escalation | `api/v1alpha1/agenticrunapproval_types.go` (empty status type), `controller/agenticrun/handlers.go` |
| O3 | Recommended | Credential pause deadline (ConfigMap `gateway-credential-pause-timeout`, `failStep` with reason `CredentialsExpired` on expiry) and a Secret watch (`ls-run-token-` prefix, label `hub.openshift.io/agentic-run`) for immediate resume instead of the 30 s poll | `controller/agenticrun/credential_pause.go`, `reconciler.go` `SetupWithManager` |
| O4 | Recommended | Revision safety: honour feedback that arrives during analysis (compare with the generation at launch), refuse `revisionFeedback` changes once an Execution entry exists or while `Executing` | `controller/agenticrun/handlers.go` `handleRevision`, `pod_handler.go` `patchStepResult`, CEL/webhook |
| O5 | Phase 5 | `spec.cancelled` per OLS-3298/4131 (one-way bool, reuse `Stopping` + suspension teardown, reason `CancelledByUser`) -> enables `cancel_run` and lets the server stop abandoned runs | `api/v1alpha1/agenticrun_types.go`, `reconciler.go` |
| O6 | Optional | Per-stage approver (webhook stamps new stages), record impersonation/delegation extra; admission check of `execution.option < len(options)` | `webhooks.go`, `agenticrunapproval_types.go` |
| O7 | Optional | Ship an `agentic-run-requester` ClusterRole (create/patch agenticruns, read results, `pods/log`); optional `gateway-run-token-namespace` | `config/rbac/` |

Also: re-vendor the CRDs into `multicloud-gitops/charts/all/lightspeed-hub/templates/agentic-operator-crds.yaml`
from the commit the deployed operator image is built from (the vendored file
currently says branch `a2a-support`, commit `8225d31d`).

---

## 7. MAS (uie-mas-hosted)

Branch: new branch from `a2a-outbound-hitl`. Items marked **required** must
land before the hub specialist is enabled with `approve_run`.

### M1. Skills support in `deep_agent_node` (required for D15)

- `lib/mas/elements/nodes/deep_agent/config.py`: add
  `skills: List[DeepAgentSkill] = []` with `DeepAgentSkill{name: str (deepagents name rules: lowercase, digits, hyphens, <=64, == directory), files: Dict[str, str] (must include "SKILL.md"; relative paths, size-capped)}` and
  `skill_dirs: List[str] = []` (host paths for mounted skills; hidden field).
- `deep_agent_node.py` `_prepare_working_directory`: write inline skills to
  `<work_dir>/skills/<name>/...`; `_build_deep_agent`: pass
  `skills=["/skills/"]` (plus routes for `skill_dirs` via `CompositeBackend`)
  and `permissions=[FilesystemPermission(operations=[write, edit], paths=["/skills/**"], mode="deny")]` (verify signature, V6).
- Inline skills travel with the blueprint stored in Mongo, so any worker
  replica works and no chart change is needed.
- Config validation follows the Agent Skills specification, the same rules
  deepagents' loader applies:
  - `name` is 1-64 characters of `a-z 0-9 -`, with no leading, trailing or
    doubled hyphen, and matches the skill directory;
  - `SKILL.md` has YAML frontmatter with a non-empty `description` of at most
    1024 characters;
  - file paths are relative, have no `..`, and use no absolute or drive paths.
  
  The node writes the files exactly as provided, so the on-disk layout matches
  the plugin's `skills/<name>/` directory (§4.4). MAS does not parse
  `plugin.json` or `mcp.json`; that happens in `setup-mas-blueprint.sh` (§4.8).

### M2. Close the general-purpose subagent HITL bypass (required, security)

deepagents adds a default `general-purpose` subagent with all main-agent tools
but without MAS's `HITLMiddleware`, so the model can call `task` and run
`approve_run` ungated. Add `subagents_enabled: bool = False` to the config;
when false, override the general-purpose subagent with `tools: []` (or omit
it); when true, pass explicit subagent specs carrying `HITLMiddleware`
(`graph.py` applies spec middleware). Affects every HITL-enabled deep agent
today.

### M3. Backend without a shell for the specialist (required, security)

`LocalShellBackend` exposes `execute` (real shell in the worker pod, which
holds the SA token and Vertex credentials; `virtual_mode` does not protect
it). Add `backend: Literal["shell", "filesystem"] = "shell"` (compatibility);
the hub specialist uses `filesystem` (`FilesystemBackend`, no `execute`).

### M4. Per-tool access modes for MCP tools (required)

- `lib/mas/elements/providers/mcp_server_client/config.py`: add
  `tool_access_modes: Dict[str, Literal["read", "write", "destructive"]] = {}`.
- `lib/mas/elements/tools/mcp_proxy/mcp_proxy_tool.py`
  `create_with_cached_schema`: set the instance `access_mode` with precedence
  **config override -> MCP annotations** (`read_only_hint` -> READ,
  `destructive_hint` -> DESTRUCTIVE) **-> WRITE** (today a class-level WRITE,
  annotations ignored).
- Blueprint for the hub: READ for all tools except `approve_run` (WRITE) and,
  per D6, `reject_run` / `revise_run` set to READ (ungated) with a comment.

### M5. MCP timeouts (required)

The authenticated path builds `httpx2.AsyncClient(headers=...)` with httpx2's
**5 s default timeout**, which breaks `wait_for_run`. Add
`timeout_seconds: float = 30` and `read_timeout_seconds: float = 60` to the
provider config; build the client with
`httpx2.Timeout(timeout_seconds, read=read_timeout_seconds)`
(`transport/streamable_http_transport.py` ~L409-414; SSE transport likewise)
and pass `read_timeout_seconds` to `call_tool`. Hub provider:
`read_timeout_seconds >= wait-max + 10` (60).

### M6. MCP result handling and tool errors (required)

- `mcp_proxy_tool.py` `_extract_result_content`: prefer `structured_content`
  (JSON-serialised for the LLM, keep `content[0].text` as summary); honour
  `is_error` by raising a `ToolException` with the structured error.
- `lib/mas/elements/tools/common/converter.py`: set `handle_tool_error=True`
  on the LangChain `StructuredTool` so errors (including MCP JSON-schema
  validation) are returned to the model instead of aborting the deep agent run.

### M7. Credential renewal on MCP 401 (recommended)

Mirror the A2A provider (`providers/a2a_client/provider.py` L250-328):
capture `execution_ctx.credential_renewer` in `mcp_provider_factory.py` when
the token came from the execution context; keep the token in a shared mutable
holder; add an `httpx2.Auth` subclass (`async_auth_flow`) that injects the
bearer, and on HTTP 401 calls the renewer in a thread, updates the holder and
retries once (max 2 renewals per call); cover `list_tools` and `call_tool`.
Without M7 the specialist must keep each step short (the pre-step check only
guarantees ~60 s of token validity; A lives 300 s), see §7.1.

### M8. HITL presentation and MODIFY semantics (recommended)

- `deep_agent/hitl_middleware.py` `_handle_modify`: **merge** `modifiedArgs`
  into the original args (today: wholesale replace), so a human can change only
  `option`.
- Pass the agent's latest AI message as `reasoning` to the gatekeeper so the
  approval prompt carries the option summary the specialist just presented.
- `adapters/outbound/hitl/channel_gate.py`: make prompt-field truncation
  (200 chars) and `tool_args_preview` (300 chars) configurable; raise them for
  the PoC (e.g. 2000).

### M9. Orchestrator card for the specialist (recommended)

Add `description: str = ""` to `DeepAgentNodeConfig` and use it in
`card_builder.py` instead of the generic META text (the orchestrator otherwise
only sees tool names and the full system prompt).

### M10. Tracing for MCP tool calls in deep agents (optional)

Pass `tracing_service` from `deep_agent_node_factory.py`; add a
`wrap_tool_call` tracing middleware recording tool name, args, result and
`is_error`.

### M11. Remove hub-specific A2A approval code (D14)

| Remove / reduce | Location |
| --- | --- |
| Hub `approvalRequest` sanitiser/option resolver | `lib/mas/a2a/approval.py` (delete) |
| Hub decision mapping (`{"approve":{stage,option}}`, `{"revise":...}`, `{"reject":...}`), option validation, AGENT_ACTION build | `lib/mas/elements/nodes/a2a_agent/a2a_agent_node.py` (L9-14, L356-391, L435-491, L493-665, L715-732) -> keep a generic text relay of `input-required` (approve/reject + feedback as text) |
| Hub payload key-set detection and `approval_request` persistence | `adapters/outbound/hitl/channel_gate.py` L29, L52-68, L110-111, L158-179 (keep generic `approval_type`) |
| Strict hub validation on resume, `approvalRequest` DataPart | `adapters/inbound/a2a/orchestrator.py` L14-18, L532-562; `adapters/inbound/a2a/task_mapping.py` L96-107; `lib/mas/a2a/models.py` L61 |
| Tests | `tests/unit/nodes/test_a2a_agent_hitl.py` (hub-shaped), hub parts of `tests/unit/adapters/test_a2a_approval_gate.py` (L58-160), `tests/integration/a2a/test_durable_contract.py` approval section, `tests/fixtures/a2a.py` L134-164 |

Keep: converter `data_parts`/`status_message`, follow-up renewal, per-work-item
`headers` mechanism (generic, now unused by the hub).

### M12. Tests and docs

- New unit tests (none exist today) for `deep_agent_node`: skills materialised
  and read-only, subagent disabled, filesystem backend has no `execute`, HITL
  gates only WRITE tools, MODIFY merge, MCP access-mode precedence, timeouts,
  structured results/errors, 401 renewal.
- A fixture `run/fixtures/blueprint_orch_deep_agent_mcp.yml` (orchestrator +
  deep agent + MCP provider, using `providers:`; note existing fixtures use the
  stale singular `provider:`).
- Docs: `docs/deep-agent-skills.md` (new), update `docs/a2a-inbound*.md` (hub
  approval schema removed).

### 7.1 Specialist behaviour (blueprint content)

- System message (short; the skill carries the procedure): role, "use the
  lightspeed-hub skill", "return to the orchestrator with: run name, phase,
  and — when the run is Proposed — the options and `analysisId`, then stop",
  "never call `approve_run` unless the delegated task contains the user's
  explicit approval naming the run and option".
- Waiting budget per delegation: up to ~4 `wait_for_run` calls (with M7) or
  ~1-2 (without M7); then return status. The run continues server-side.
- Approval UX in the ACME chat:
  1. turn 1: orchestrator delegates "investigate X on cluster hub" -> specialist
     starts the run, waits, returns options at `Proposed` -> ACME shows them;
  2. turn 2: user "approve option 2" -> orchestrator delegates with the run name
     -> specialist calls `approve_run(run, option=1, analysisId)` -> **MAS HITL
     prompt** (tool args + reasoning) -> user confirms in ACME -> execution;
  3. specialist waits / returns; orchestrator re-delegates for status until
     verification completes or the turn budget is spent.
  A HITL timeout (300 s, REJECT) only means `approve_run` was not executed; the
  run stays `Proposed` and can be approved later (unlike the A2A design, where
  the timeout denied the run).

---

## 8. multicloud-gitops

Branch: new branch from the current one. All cluster-specific values stay in
`variants/standalone/values-standalone.yaml`.

### 8.1 `charts/all/keycloak-oidc`

`values.yaml` / `templates/keycloak-realm-import.yaml`:

1. **Rename the hub exchanger** (D9): `hubExchange.clientId` = `hubExchange.hubAudience`
   = `lightspeed-hub-mcp`; `clientName` "lightspeed-hub MCP server token
   exchanger"; `vaultProperty` `lightspeed-hub-mcp-client-secret`;
   `secretName` `lightspeed-hub-mcp-client` (ExternalSecrets in
   `keycloak-system` and `lightspeed-hub`, `templates/hub-exchange-secret.yaml`).
   Keep `runTokenAudience: praxis-spoke-gateway`, `executionTokenAudience:
   praxis-spoke-gateway-exec`, `runTokenLifespanSeconds: 1800`. Update the
   comments that name `lightspeed-hub-a2a` (L268-283, L472-480, L731-736).
2. **Hub gateway exchanger** (`hubGatewayExchanger`, client `mas-a2a`):
   unchanged, now minting `aud lightspeed-hub-mcp` + roles-as-groups for
   `lightspeed-hub-mcp` (L766-810 follow `hubAudience`).
3. **New public client for CLIs** (`hubMcpCli`, new values block + template):
   `clientId: lightspeed-hub-mcp-cli`, `publicClient: true`,
   `standardFlowEnabled: true`, `directAccessGrantsEnabled: false`,
   PKCE `S256` required (`pkce.code.challenge.method`), optional
   `oauth2.device.authorization.grant.enabled: true` (headless token minting
   for the header fallback), `redirectUris` from values (loopback URIs used by
   opencode / Claude Code, V4/V5), `fullScopeAllowed: false`; protocol mappers:
   audience `lightspeed-hub-mcp`, roles-as-groups for `lightspeed-hub-mcp`
   client roles (same mapper shape as the `mas-a2a` one, L797-808), and
   `clientScopeMappings` granting the `lightspeed-hub-mcp` roles to the CLI
   client. Collision checks (L828) extended.
4. **Human groups** (`hubUsers`, new): `investigatorsGroup:
   lightspeed-hub-investigators` (hub role `agenticrun-creator`, spoke role
   `reader`), `approversGroup: lightspeed-hub-approvers` (adds
   `agenticrun-approver` and spoke `writer` via `exchangeRoles.remediation`).
   Extend the `$knownGroups` guard (L208-216) so `exchangeRoles.groups` /
   `remediation.groups` accept these. Optional `hubUsers.testUsers[]`
   (username, groups, password from Vault) — the realm has no human users today
   except `consoleAdminUser`.
5. `templates/openshift-authentication.yaml`: no template change;
   `openshiftOIDC.extraAudiences` swaps `lightspeed-hub-a2a` for
   `lightspeed-hub-mcp` (variant). Kube groups become
   `keycloak:lightspeed-hub-mcp:agenticrun-creator|approver`.
6. README sections to update: L1-31, L516-572 (hub exchanger), L573-609
   (audience-only clients, `for aud in lightspeed-hub-a2a ...`), L610-710
   (hub gateway exchange), L711-847 (exchange roles, remediation); add "Human
   MCP clients".

### 8.2 `charts/all/praxis-proxy`

Main (hub) gateway — replace `a2aUpstream` with `hubMcpUpstream`:

| File | Change |
| --- | --- |
| `values.yaml` L439-517 | Remove `a2aUpstream.*` (and the stale comment L446-451). Add `hubMcpUpstream: {enabled: false, service: lightspeed-hub-mcp, namespace: lightspeed-hub, port: "8443", path: /mcp, exchange: {clientId: mas-a2a, audience: lightspeed-hub-mcp, secretName: praxis-hub-exchange-client, secretKey: client-secret}, deniedTools: []}`. Delegation is always on when enabled (no `exchangeAtPraxis` toggle). |
| `files/praxis.yaml` L60-159 | Replace the `a2aUpstream` block: one router route `path_prefix: {{ .path }}` -> cluster `hub-mcp`; drop the agent-card pass-through routes and per-spoke `X-Hub-Cluster` header routes; load balancer cluster `hub-mcp` with TLS `ca_path: /etc/praxis/hub-mcp-ca/service-ca.crt`, SNI = service host. Optional `deniedTools`: router routes matching header `Mcp-Name: <tool>` -> `static_response` 403 (spike V3 first; defence in depth only — kube RBAC is the boundary). Update the L15-17 comment. |
| `files/policy.yaml` L135-155, L232-252 | Remove the agent-card public GET exemptions (keep `/readiness`, egress card paths); catch-all `delegate(hub-delegator, target: hub-mcp, audience: lightspeed-hub-mcp)`. |
| `templates/configmap.yaml` L45-53 | `__delegation` from `hubMcpUpstream` (`target "hub-mcp"`). |
| `templates/_helpers.tpl` L131-177 | `hubMcpUpstreamHost/Endpoint/Validation`: require service/namespace/port/path/exchange fields and `policy.enabled`; **drop** the `targetHeader` and non-empty `spokeGateways` requirements. |
| `templates/a2a-upstream-ca-configmap.yaml` | Rename to `hub-mcp-ca-configmap.yaml` (`praxis-hub-mcp-ca`, inject-cabundle). |
| `templates/deployment.yaml` L61-72, L136-142, L190-196 | Env `PRAXIS_HUB_EXCHANGE_CLIENT_SECRET` and CA mount driven by `hubMcpUpstream`. |
| Spoke gateways | `spokeGatewayConfig.allowedCallers` and `execution.allowedCallers` become `lightspeed-hub-mcp` (R's azp) — variant change only. |
| Route | `route.timeout` can drop from `22m` to e.g. `120s` (tool calls are short). |

Optional human gateway (Phase 4, D7 `praxis` mode): new templates
`hub-mcp-human-gateway-{configmap,deployment,service,route,networkpolicy}.yaml`
modelled on the egress gateways; values `hubMcpHumanGateway: {enabled: false,
audience: lightspeed-hub-mcp, allowedCallers: [lightspeed-hub-mcp-cli],
upstream: (same service), route: {...}}`; jwt validation, `claim.azp`
allow-list, **no delegation**, public GET pass-through for
`/.well-known/oauth-protected-resource` and
`/.well-known/oauth-protected-resource/mcp`, `/readiness`. Blocker to verify
(V3): Praxis must return `WWW-Authenticate` on its own 401 for MCP OAuth
discovery; otherwise clients need explicit OAuth config or the header fallback.

README: rewrite L16, L24-70 (agent card), L155-187, L398-545 ("A2A upstream")
into "Hub MCP upstream"; add the human gateway section.

### 8.3 `charts/all/lightspeed-hub`

| File | Change |
| --- | --- |
| `Chart.yaml` | Description "lightspeed-hub MCP server plus the lightspeed-agentic-operator stack"; keyword `mcp` instead of `a2a`. |
| `values.yaml` L1-274 | Replace `adapter.*` with `mcpServer.*`: `image`, `port: 8443`, `tls`, `audience` (REQUIRED), `allowedAzp: []`, `resourceUrls: []`, `runAgent: default`, `runTokenAudience`, `executionTokenAudience`, `targets: {source: static, allowed: []}`, `wait: {defaultSeconds: 25, maxSeconds: 50}`, `dedupeWindow: 10m`, `credentialRefreshThreshold: 10m`, `approverGroup`, `renewalTimeout`, `maxCredentialPauses`, `terminalCleanupGrace`, `sweepInterval`, `clockSkew`, `keycloak.{issuerUrl, tokenUrl, clientId, clientSecretSecret, caTrust}`, `svid`, `runCreatorsGroup`, `runApproversGroup`, `resources`. Remove `agentCard`, `targetHeader`, `streamDeadline`, `inboundHubToken`, `hubAudience`. Add `humanAccess.route: {enabled: false, host: ""}` (TLS reencrypt). Mark `replicaCount: 1` TEMPORARY (§5.4). |
| `templates/deployment.yaml` | Container `mcp-server`, args per §5.3 (drop `--card-*`, `--target-header`, `--stream-deadline`, `--inbound-hub-token`, `--hub-audience`); keep the CA-bundle init container (`files/build_keycloak_ca_bundle.sh`), SVID/secret exclusivity guards, execution-audience cross-guards; Deployment/Service name `lightspeed-hub-mcp`. |
| `templates/service.yaml` | Name `lightspeed-hub-mcp`, serving-cert annotation; replace the "no Route, ever" comment. |
| `templates/route.yaml` (new) | Rendered only when `humanAccess.route.enabled`; reencrypt to the service-ca cert. |
| `templates/networkpolicy.yaml` | Ingress from `praxisNamespace`, plus the OpenShift router namespace (`policy-group.network.openshift.io/ingress`) when the Route is enabled. |
| `templates/run-token-writer-rbac.yaml` -> `mcp-server-rbac.yaml` | Role as today (secrets c/g/u/d; agenticruns get/list/watch/update — `update` for `hub.openshift.io/*` annotations; approvals get/list/watch; results get/list/watch; optional `pods/log`) + ClusterRole/Binding: `approvalpolicies` get/list/watch (and `spokeclusters` when `targets.source=spokeclusters`). |
| `templates/run-creators-rbac.yaml` | Value rename `mcpServer.runCreatorsGroup`; comments. |
| `templates/run-approvers-rbac.yaml` | Verbs `get, patch` (was `get, update`). |
| `templates/admission-policy.yaml` | Logic unchanged; allow-list key renamed in the variant. |
| `templates/agentic-agent.yaml` | Agent name from `mcpServer.runAgent`. |
| `templates/_helpers.tpl` | Drop `agentCardUrl`; `adapterImage` -> `mcpServerImage`. |
| `templates/agentic-operator-crds.yaml` | Re-vendor (§6). |
| `README.md` | Rewrite adapter sections (L1-40, L53-241, L389-565, register L567-611): MCP server contract, tokens, RBAC, Route/human access, cross-chart contract table (audience, exchange client, allowed targets, groups), TEMPORARY single replica. |

### 8.4 MAS charts and blueprint

- `charts/all/mao/mas-a2a/templates/deployment.yaml` L28, L67: add
  `lightspeed-hub-mcp` to the reserved-audience list (keep
  `lightspeed-hub-a2a` reserved); README L185-187.
- `charts/all/mao/mas-worker`: no change when skills are inlined (D15). (If
  `skill_dirs` is used instead: add a ConfigMap volume + mount; the chart has
  no extra-volumes hook today.)
- `setup-mas-blueprint.sh`:
  - Replace `HUB_ADAPTER_A2A_URL`, `HUB_ADAPTER_AGENT_NAME`,
    `HUB_ADAPTER_TARGET_HEADER`, `HUB_ADAPTER_HITL_MODE`, `HUB_ADAPTER_CLUSTERS`
    (L38-89, L209-228) with:
    - `HUB_PLUGIN_DIR`: path to a built Agent Plugins package, e.g.
      `lightspeed-hub/dist/lightspeed-hub` or `lightspeed-hub/plugin/package`
    - `HUB_MCP_SERVER_NAME` (default `lightspeed-hub`)
    - `HUB_MCP_URL`: client-managed URL override, Praxis Route + `/mcp` (§4.8)
    - `HUB_SPECIALIST_NAME` ("Hub Cluster Specialist")
    - `HUB_MCP_READ_TIMEOUT` (60)
    - `HUB_SPECIALIST_HITL_MODE` (`ask`)
  - New stdlib-only helper `scripts/hub_plugin.py`. It loads the package by the
    Agent Plugins rules in §4.8 (manifest `$schema`/`name`, `skills/`
    discovery, Agent Skills frontmatter checks, `mcp.json` server selection and
    transport mapping, the `toolContract` check) and prints the provider config
    and the inline skill files as JSON for the shell script.
  - Step 1f (L598-668) becomes:
    - (a) upsert a `providers` resource: `type: mcp_server`,
      `transport_type: "streamable http"` (mapped from the `mcp.json` entry),
      `mcp_url: $HUB_MCP_URL` (or the `mcp.json` URL), `bearer_token: ""`,
      `tool_names: [...]`, `tool_access_modes: {approve_run: write, ...read}`,
      timeouts.
    - (b) upsert a `nodes` resource: `type: deep_agent_node`,
      `llm: "$ref:${LLM_RID}"`, `providers: ["$ref:<provider rid>"]`,
      `system_message` (§7.1), `description` (including the plugin's
      `<name>@<version>`), `skills: [<skills discovered from
      $HUB_PLUGIN_DIR/skills/, all files with relative paths>]`,
      `backend: filesystem`, `subagents_enabled: false`, `hitl_mode: ask`.
    - (c) add the plan step `hub_specialist` plus orchestrator
      `after`/`branches`, replacing `hub_investigate`.
  - Orchestrator prompts (L274-336): remove the header-spelling rules
    (L281-285, L295-297, L321-330); new guidance: delegate cluster
    investigation/remediation to the specialist with the cluster name and the
    user's words; relay options to the user; relay explicit approvals with the
    run name and option; re-delegate for status while the run is in progress.
  - `--without-ask-redhat` now requires `HUB_MCP_URL`.
- After re-authoring, re-pin `mao-a2a` `a2a.blueprintId` in the variant
  (L899-902).
- MAS images (mao-worker/mao-api/mao-a2a, variant L786-896): bump to the image
  with M1-M8 + M11.

### 8.5 ACME (`agents/acme_agent`)

No functional change required: `approval.py` already binds generic
`input-required` (lifecycle L134-243); `_project_approval_options` (L71-95)
only enriches hub `approvalRequest` DataParts and becomes inert. Review
`routing_prompt.py` / `agent.py` for hub-approval wording; optionally remove
the projection. Verify end-to-end (V7).

### 8.6 `variants/standalone/values-standalone.yaml`

| Area (lines) | Change |
| --- | --- |
| keycloak-oidc L140-153 | CA sync comment ("for MCP server H -> R exchange"). |
| L170-177 | `openshiftOIDC.extraAudiences[0]`: `lightspeed-hub-mcp`. |
| L331-367 | `hubExchange.vaultKey: secret/data/global/lightspeed-hub-mcp`, `hubAudience` and `clientId`: `lightspeed-hub-mcp`; comments. |
| L374-414 | `exchangeRoles.groups`: add `lightspeed-hub-investigators`; `remediation.groups`: add `lightspeed-hub-approvers`; enable `hubMcpCli` + `hubUsers` (redirect URIs, optional test users). |
| praxis-proxy L436-454 | `route.timeout: 120s`; comments. |
| L561-579 | `spokeGatewayConfig.allowedCallers[0]` and `execution.allowedCallers[0]`: `lightspeed-hub-mcp`. |
| L590-651 | Replace `a2aUpstream.*` with `hubMcpUpstream: {enabled: "true", exchange: {clientId: mas-a2a, audience: lightspeed-hub-mcp}}`; replace the blueprint-env comment (`HUB_MCP_URL=https://praxis-proxy.apps.<base>/mcp`). |
| lightspeed-hub L994-1154 | `adapter.*` -> `mcpServer.*`: `audience: lightspeed-hub-mcp`, `keycloak.clientId: lightspeed-hub-mcp`, `clientSecretSecret.name: lightspeed-hub-mcp-client`, `allowedAzp: [mas-a2a, lightspeed-hub-mcp-cli]`, `resourceUrls: [https://lightspeed-hub-mcp.apps.<base>]`, `runTokenAudience`, `executionTokenAudience`, `targets.allowed: [hub]`, `approverGroup: lightspeed-hub-mcp:agenticrun-approver`, image `quay.io/ltomasbo/lightspeed-hub-mcp-server` + tag/digest, `runCreatorsGroup: keycloak:lightspeed-hub-mcp:agenticrun-creator`, `runApproversGroup: keycloak:lightspeed-hub-mcp:agenticrun-approver`, `admissionPolicy.allowTargets.keycloak\:lightspeed-hub-mcp\:agenticrun-creator: [hub]`, `humanAccess.route.enabled: "true"`. |
| mao-* L786-975 | Images; `a2a.blueprintId` re-pinned. |

### 8.7 `values-secret.yaml.template`

- L90-105: rename `lightspeed-hub-adapter` / `lightspeed-hub-adapter-client-secret`
  to `lightspeed-hub-mcp` / `lightspeed-hub-mcp-client-secret` (Keycloak client
  `lightspeed-hub-mcp`; the Go exchanger form-encodes, so the default policy is
  fine). Comment rewritten.
- Optional: passwords for `hubUsers.testUsers`.
- Unchanged: `praxis-hub-exchange` (client `mas-a2a`), spoke gateway secrets.

### 8.8 Tests

| File | Action |
| --- | --- |
| `tests/chart/test_lightspeed_hub_chart.py` | Rewrite adapter tests (L29-38 `ENABLE_SETS`, L66-466, L548-629): MCP server resources, flags, RBAC (approvers `patch`), Route gating, NetworkPolicy router ingress, variant registration (`mcpServer.*`). |
| `tests/chart/test_praxis_a2a_upstream.py` | Replace with `test_praxis_hub_mcp_upstream.py` (route `/mcp` -> `hub-mcp`, delegation audience `lightspeed-hub-mcp`, no card/header routes, disabled render byte-identical, validation); move the Keycloak tests (L420-779) to a keycloak test file with renamed clients. |
| `tests/chart/test_praxis_no_static_agent_card.py` | Update docstring; keep the "no backend" assertions. |
| `tests/chart/test_praxis_spoke_gateways.py` L562-589 | `lightspeed-hub-mcp`; key `mcpServer.keycloak.clientId`. |
| `tests/chart/test_lightspeed_hub_ca_trust.py` | Deployment name `lightspeed-hub-mcp`. |
| `tests/chart/test_remediation_execution.py` | `lightspeed-hub-a2a` -> `lightspeed-hub-mcp`; `mcpServer.*` keys; approver group. |
| `tests/chart/test_fresh_cluster_bootstrap.py` L88-156 | Clients/audiences/groups renamed; `mcpServer.targets.allowed`. (Pre-existing mismatch: L110-112 expects an empty `blueprintId`.) |
| `tests/chart/test_keycloak_exchange_secrets.py` L89 | Default client id. |
| New keycloak tests | `hubMcpCli` client (public, PKCE, mappers, scope mappings), `hubUsers` groups and the `$knownGroups` guard. |
| `tests/mao/test_mas_a2a_chart.py` L190-214 | Reserved audiences include `lightspeed-hub-mcp`. |
| `tests/scripts/test_setup_mas_blueprint.py` | Replace the `HubAdapter*` cases with provider, deep agent, skill inlining and plan wiring; hub-only blueprint with `HUB_PLUGIN_DIR` + `HUB_MCP_URL`. |
| `tests/scripts/test_hub_plugin.py` (new) | Loader conformance with fixture packages. Valid package. Unknown manifest field: warned and ignored. Wrong or missing `$schema`: rejected. Invalid plugin name: rejected. `mcp.json` with a different `$schema` version: MCP skipped. Skill whose name doesn't match its directory: skipped. `SKILL.md` symlinked outside the root: skipped. `stdio`-only server: skipped. Major `toolContract` mismatch: refused. URL override applied. |
| `tests/scripts/test_keycloak_execution_brownfield.py` + `scripts/remediation/keycloak_execution_brownfield.py` L440 | Default `--hub-audience lightspeed-hub-mcp`. |
| `tests/scripts/test_monitor.py` | Fixtures and adapter cases -> MCP server events (§3.4). |

### 8.9 Monitor scripts

`scripts/monitor.sh` (hop diagram L8-17, `--hub` help L28, endpoints
L205-224) and `scripts/monitor-lib.sh`: selector `SEL_HUB` -> the MCP server
Deployment; `parse_adapter` (L1304-1432) -> `parse_mcp_server` on the
structured events of §3.4; remove `X-Hub-Cluster` / card / `exchangeAtPraxis`
diagnostics (L322, L351-358, L411-430, L1066, L1083, L1164); Keycloak client
lists and stage labels (L1137, L1672-1679, L1745) -> `lightspeed-hub-mcp`;
`scripts/README.md` tables (L152-153, L306-332, L347, L393-487).

### 8.10 Docs

| Doc | Action |
| --- | --- |
| `docs/LIGHTSPEED_HUB_ADAPTER_DESIGN.md` | Mark superseded; new `docs/LIGHTSPEED_HUB_MCP_DESIGN.md` derived from this plan. |
| `docs/ARCHITECTURE.md` L106-157 | New request path (§2). |
| `agents/AUTHENTICATION.md` L122-281, L389-606 | Tokens, clients, per-hop, approved execution via MAS HITL + `approve_run`; human clients. |
| `docs/GATEWAY_MODE_SCOPED_TOKEN_EXCHANGE.md` §2-§7 | Rename audiences/clients; approval path; drop `exchangeAtPraxis` row. |
| `docs/lightspeed-hub-deployment-runbook.md` A1-B4 | Build/push MCP image, Vault keys, values, blueprint env, verification, human client setup. |
| `docs/LESSONS_LEARNED.md` | Add entries for findings while implementing (how hit, why not caught); mark A2A-only entries (§5 agent card, §7 stream caps) as historical where relevant. |
| `docs/A2A_REMEDIATION_*`, `docs/FRESH_CLUSTER_DEPLOYMENT.md`, `docs/LIGHTSPEED_HUB_IDENTITY_DESIGN.md`, `docs/EXTERNAL_IDP_EGRESS.md` L41, `PLAN-lightspeed-hub-migration.md` | Update or add a "superseded by MCP" note. |
| HTML diagrams (`docs/agentic-architecture-overview*.html`, `docs/agentic-e2e-token-flow.html`, `docs/lightspeed-hub-architecture-deck.html`, `docs/a2a-api-watch-map.html`) | Replace "hub A2A adapter" with "hub MCP server", MAS hub node with the deep agent, tokens per §2.4; add the human client path. |
| `docs/lightspeed-hub-deployment-runbook.md` (addition) | Build the plugin for the deployment (`make -C lightspeed-hub plugin HUB_MCP_URL=https://lightspeed-hub-mcp.apps.<base>/mcp`), validate it, install it in each client, and set the client-side OAuth client id and the confirmation rule for `approve_run`. |
| `AGENTS.md`, `README.md` | Payload description, "Where do I change X" rows (hub tools/skill -> lightspeed-hub `mcp-server/` + `plugin/`; specialist -> `setup-mas-blueprint.sh`). |
| Chart READMEs | §8.1-8.4. |

---

## 9. Phased plan

Phases 2 and 3 touch the deployed chat path; because the adapter is removed
immediately (D1), **merge the gitops parts of Phases 2 and 3 together** if the
ACME -> MAS -> hub demo must keep working.

| Phase | Repos | Deliverables | Exit criteria |
| --- | --- | --- | --- |
| 0. Contract | lightspeed-hub | Tool schemas (§3) as JSON Schema + golden files; `plugin/package/` skeleton (`plugin.json`, `skills/lightspeed-hub/SKILL.md` + references) per Agent Plugins 1.1.0 / Agent Skills; vendored 1.1.0 schemas; `make plugin-validate` | Contract v1 reviewed; `make plugin-validate` passes on the skills-only package |
| 1. Local MVP | lightspeed-hub (+ operator O1) | `mcp-server` stdio mode, `internal/runs` ported, unit tests; `dist/lightspeed-hub-local` (stdio `mcp.json`) built and validated; client adapters for opencode and Claude Code (§4.6) if needed; adapter deleted | Installed **from the plugin package** in opencode **and** Claude Code on a dev cluster: investigate (hub-local) -> options -> explicit approval -> execution -> verification. Skill evals (triggering and behaviour) pass. The skill-server tool-name sync check passes. |
| 2. Remote + humans | lightspeed-hub, gitops (keycloak, lightspeed-hub chart, praxis cleanup, variant, secrets, tests) | HTTP mode, verifier, PRM, R/R_exec, Secret writer, static targets, image; `dist/lightspeed-hub` built for the PoC Route URL and validated; Keycloak `lightspeed-hub-mcp` + `-cli` + groups; Route | opencode/Claude, with the remote plugin installed and OAuth set up in client settings (no credentials in `mcp.json`), on the PoC cluster run target `hub` through the spoke gateway; webhook records the human approver; investigator without approver group gets `FORBIDDEN` on `approve_run`; `make run-ci-tests` green |
| 3. MAS | MAS (M1-M6 required, M7-M9 recommended, M11, M12), gitops (praxis `hubMcpUpstream`, blueprint script, mao images, blueprintId, monitor, docs) | Hub specialist wired from the same plugin package (`HUB_PLUGIN_DIR`, `scripts/hub_plugin.py`) | ACME chat: investigate -> options -> "approve option N" -> MAS HITL confirm -> execution -> verification; HITL timeout leaves run `Proposed`; no ungated path to `approve_run` (subagent/shell closed); long analysis survives token expiry (M7 or step boundaries) |
| 4. Hardening | praxis-proxy, gitops | Spikes V2/V3; optional `praxis` human gateway; optional `deniedTools` | Human access works through the Praxis human gateway or the spike documents why not |
| 5. Later | operator (O2-O7), lightspeed-hub, MAS | Pending-stage status, pause deadline + Secret watch, revision safety, `spec.cancelled` + `cancel_run`, MCP Tasks dual mode, Temporal-based waiting in MAS, MCP Skills extension, tool tracing, multi-replica server | Each item removes a documented workaround |

---

## 10. Test scenarios (end-to-end)

1. Happy path (human, direct): list -> start -> wait -> analysis -> approve -> verify -> results.
2. Happy path (ACME/MAS) with HITL confirm.
3. Rejection: explicit reject -> run `Denied`, no `token-execution` minted.
4. Revision before approval -> new `analysisId`; approving the old id -> `CONFLICT`.
5. Out-of-range option -> `INVALID_OPTION` (no run failure).
6. Duplicate start (MAS activity retry) -> `deduplicated: true`.
7. Token expiry: run paused `CredentialsExpired` -> next tool call refreshes -> resumes (<= 30 s poll).
8. Abandoned pause (no calls for > renewal timeout) -> `credentials.state=abandoned`.
9. Investigator (no approver group) `approve_run` -> `FORBIDDEN`; target not allowed by VAP -> `TARGET_NOT_ALLOWED`; suspended operator -> `SUSPENDED`.
10. Token with wrong `aud` / `azp` -> HTTP 401; Praxis bypass attempt blocked by NetworkPolicy.
11. HITL timeout -> run stays `Proposed`; later approval works.
12. MAS: model tries `task` / shell to reach `approve_run` -> not possible (M2/M3).
13. `token-execution` removed after execution; Secret deleted after terminal grace.
14. Server restart mid-run -> state recovered from annotations; pause deadline not extended.
15. Plugin conformance: `make plugin-validate` passes for both variants. The remote variant loads in at least one client that supports Agent Plugins 1.1.0 natively (V10) without client-specific files. Changing a tool name in the server without updating the skill fails CI.

---

## 11. Risks, limitations and verifications

Limitations kept (documented):

- MAS path subject is ACME's service account (shared principal; ACME can remediate when its SA is in the remediation group).
- Single-replica MCP server (TEMPORARY, §5.4).
- LLM-driven polling cost in MAS until Temporal-based waiting (Phase 5).
- H used against the hub kube API with the server's audience (§2.4 note).
- `cancel_run` unavailable until operator O5; abandoned runs stay paused until TTL without O3/O5.

Verifications (do before or during the phase that needs them):

| # | Verify | Phase |
| --- | --- | --- |
| V1 | go-sdk version/min Go, stateless streamable HTTP option, `RequireBearerToken` + PRM APIs, protocol negotiation with MAS's `mcp` 2.3.0 client | 1 |
| V2 | Whether MAS's Python client sends `Mcp-Method` / `Mcp-Name` headers (2026-07-28) | 4 |
| V3 | Praxis 0.4.1: `WWW-Authenticate` on JWT rejection; router header match on `Mcp-Name` + static 403; whether its MCP protocol-classifier mode (`require_protocol_metadata`) helps | 4 |
| V4 | Keycloak: loopback redirect URIs with dynamic ports, PKCE enforcement, device grant, behaviour with RFC 8707 `resource` parameter | 2 |
| V5 | opencode and Claude Code: pre-registered OAuth client id support, callback ports, skill directories, default MCP tool-call timeouts vs `wait-max` | 1-2 |
| V6 | deepagents 0.7.22 `FilesystemPermission` signature, skills path resolution with `FilesystemBackend` / `CompositeBackend` | 3 |
| V7 | ACME handles generic TOOL_EXECUTION `input-required` end to end (prompt shows args + reasoning) | 3 |
| V8 | Hub kube API accepts `aud lightspeed-hub-mcp` and maps `keycloak:` groups as expected | 2 |
| V9 | Approver attribution with human tokens (`keycloak:<sub>` username; consider `preferred_username` claim mapping) | 2 |
| V10 | Which target clients load Agent Plugins **1.1.0** packages natively (root `plugin.json`, `skills/`, `mcp.json`): Claude Code, opencode, Codex, Cursor, Copilot, Gemini CLI. This decides whether the adapters in §4.6 are needed, and which per-client settings hold the OAuth client id and the "always confirm `approve_run`" rule. | 0-1 |
| V11 | Canonical schemas at `https://agent-plugins.org/schemas/1.1.0/{plugin,mcp}.schema.json` vendored and pinned; `skills-ref` validator version pinned (run in a container or venv) | 0 |
