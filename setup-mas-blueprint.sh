#!/bin/bash
# MAS A2A Blueprint Setup Script
#
# NOTE (Task A, PLAN-lightspeed-hub-migration.md): the OLS investigation
# backend was removed from this repo, so by default this script emits
# NON-INVESTIGATION blueprints (orchestrator + Ask Red Hat, plus an optional
# HITL approval gate). Setting HUB_ADAPTER_A2A_URL (see below) additionally
# wires the Task-B replacement: a hub-adapter investigation node reached
# through the Praxis front door. The LIVE blueprint pinned in
# variants/standalone/values-standalone.yaml (a2a.blueprintId) still contains
# its OLS investigation nodes and is deliberately unchanged -- replacing it
# is the separate runtime cutover (G3) in that plan.
#
# Correct Architecture:
# 1. Register LLM resource → get LLM_RID
# 2. Register Orchestrator Node (referencing LLM_RID) → get ORCHESTRATOR_RID
# 3. Register A2A Agent Node(s) → get their RIDs
# 4. Create blueprint where node.rid = inventory resource RID (no config needed)
#
# Usage:
#   export LITELLM_API_KEY="your-key"
#   export LITELLM_API_BASE="https://maas-rhdp.apps.maas.redhatworkshops.io/v1"
#   export LITELLM_MODEL="gpt-oss-20b"
#   ./setup-mas-blueprint.sh [--dry-run] [--without-ask-redhat] [simple|multi-cluster|multi-cluster-hitl]
#
# --dry-run skips all MAS API calls (connectivity check, resource
# registration, blueprint save), emits the blueprint it WOULD save as the
# exact blueprint.save JSON payload (with placeholder resource RIDs), and
# exits 0. Useful for validating blueprint structure in tests and in the G3
# cutover runbook before touching live inventory.
#
# --without-ask-redhat creates a hub-only orchestrated blueprint: no Ask Red
# Hat inventory registration, node, routing references, or agent-card lookup.
# Requires multi-cluster (or multi-cluster-hitl) and HUB_ADAPTER_A2A_URL.
# Existing inventory/blueprints are not deleted; a separate orchestrator resource
# name prevents the hub-only prompt from changing the default router's prompt.
#
# Hub-adapter investigation node (Task B / PLAN-lightspeed-hub-migration.md
# M2-M4 boundary; see docs/LIGHTSPEED_HUB_ADAPTER_DESIGN.md §11 "Blueprint
# re-authoring"). Off unless HUB_ADAPTER_A2A_URL is set:
#   HUB_ADAPTER_A2A_URL       Praxis PUBLIC A2A route
#                             (https://praxis-proxy.apps.<domain>/a2a or the
#                             a2aUpstream path your praxis-proxy exposes).
#                             MUST be the Praxis front door, NOT the hub
#                             adapter's internal Service: the adapter is
#                             internal-only by design (design doc §1) and
#                             MAS's delegated Token A must be validated +
#                             routed (X-Hub-Cluster) by Praxis. Empty (the
#                             default) omits the node and its plan step
#                             entirely, preserving the post-Task-A
#                             non-investigation blueprint.
#   HUB_ADAPTER_AGENT_NAME    Display name of the investigation node
#                             (default "Hub Cluster Investigator").
#   HUB_ADAPTER_TARGET_HEADER Routing header Praxis matches on
#                             (default X-Hub-Cluster; must equal
#                             praxis-proxy a2aUpstream.targetHeader).
#   HUB_ADAPTER_HITL_MODE     hitl_mode of the investigation node (default
#                             "ask"): every hub run pauses for a human
#                             Execution approval, which MAS relays to the
#                             caller as INPUT_REQUIRED (needs a MAS image with
#                             outbound A2A HITL, branch a2a-outbound-hitl).
#                             Set empty to omit the field on older images; the
#                             node then reports the pause without relaying it.
#   HUB_ADAPTER_CLUSTERS      Comma-separated closed list of target cluster
#                             names (e.g. "east,west"). When set together
#                             with HUB_ADAPTER_A2A_URL, the orchestrator
#                             prompt's investigation-routing rule enumerates
#                             the list: the model may ONLY target one of the
#                             listed names and must copy it verbatim into
#                             the delegate_task data.headers value. Keep it
#                             identical to the praxis-proxy spokeGateways
#                             keys (and the lightspeed-hub chart's
#                             adapter.allowedTargets). Empty (default) with
#                             the URL set: the prompt keeps the open wording
#                             and the adapter's fail-fast unknown-target
#                             message (its --allowed-targets flag) is the
#                             only spelling guard.
#
# The target cluster travels as the VALUE of that header inside the
# delegate_task "data" argument (structured tool-arg data, per design §4.2 --
# never free text in the message body). KNOWN LIMITATION, recorded deviation
# from design §4.2 rule 1 ("the model never constructs header names"): MAS
# offers no node-config header mechanism (A2AAgentNodeConfig has no headers
# field), so the header NAME is still model-spelled inside the data dict and
# forwarded verbatim by the a2a_agent_node (task.data["headers"] ->
# set_call_headers on the deployed image). Mitigation is identical to the
# pre-Task-A X-OLS-Cluster approach: temperature 0 + the exact-spelling rule
# in the orchestrator prompt below. The durable fix is deterministic header
# injection in MAS (see UPSTREAM_CONTRIBUTIONS.md).
#
# multi-cluster-hitl is multi-cluster plus an approval gate before the
# orchestrator, to test human approval (TASK_STATE_INPUT_REQUIRED) and token
# expiry deterministically: a custom agent with hitl_mode=ask runs one
# read-only `oc whoami` through the oc_exec tool, which always needs approval.
# It needs a cluster token for that tool:
#   HITL_OC_TOKEN   token for HITL_OC_SERVER; or set HITL_CREATE_SA=true to
#                   create a view-only ServiceAccount (mas-hitl-test in mao)
#                   and a 30-day token with `oc` (needs cluster-admin).
#   HITL_OC_SERVER  defaults to https://api.${CLUSTER_DOMAIN}:6443

set -e

# Parse options before any API calls; flags may appear before or after the type.
DRY_RUN=false
ASK_REDHAT_ENABLED=true
BLUEPRINT_TYPE=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --without-ask-redhat) ASK_REDHAT_ENABLED=false ;;
    --help|-h)
      echo "Usage: $0 [--dry-run] [--without-ask-redhat] [simple|multi-cluster|multi-cluster-hitl]"
      exit 0
      ;;
    --*) echo "❌ Unknown option '$arg'" >&2; exit 1 ;;
    *)
      if [ -n "$BLUEPRINT_TYPE" ]; then
        echo "❌ Only one blueprint type may be supplied" >&2
        exit 1
      fi
      BLUEPRINT_TYPE="$arg"
      ;;
  esac
done
BLUEPRINT_TYPE="${BLUEPRINT_TYPE:-simple}"

# Configuration
export KUBECONFIG="${KUBECONFIG:-$HOME/gitops.kubeconfig}"
export MAS_API_URL="${MAS_API_URL:-https://$(oc get route mas-api -n mao -o jsonpath='{.spec.host}' 2>/dev/null)}"
export MAS_TOKEN="${MAS_TOKEN:-dev-token}"
MAS_API_CA_BUNDLE="${MAS_API_CA_BUNDLE:-}"
MAS_API_INSECURE_TLS="${MAS_API_INSECURE_TLS:-false}"

# Keep TLS verification enabled unless an operator explicitly opts out for a
# temporary non-production test. Prefer MAS_API_CA_BUNDLE for private ingress
# CAs so the API token remains protected by certificate verification.
MAS_API_CURL_TLS_ARGS=()
if [ -n "$MAS_API_CA_BUNDLE" ]; then
  if [ ! -r "$MAS_API_CA_BUNDLE" ]; then
    echo "❌ MAS_API_CA_BUNDLE is not a readable file: $MAS_API_CA_BUNDLE"
    exit 1
  fi
  MAS_API_CURL_TLS_ARGS+=(--cacert "$MAS_API_CA_BUNDLE")
elif [ "$MAS_API_INSECURE_TLS" = "true" ]; then
  MAS_API_CURL_TLS_ARGS+=(--insecure)
elif [ "$MAS_API_INSECURE_TLS" != "false" ]; then
  echo "❌ MAS_API_INSECURE_TLS must be 'true' or 'false'"
  exit 1
fi

mas_api_curl() {
  curl "${MAS_API_CURL_TLS_ARGS[@]}" "$@"
}

# Create a MAS inventory resource, or update the already-registered
# same-named one. resource.save rejects a duplicate (category, type, name)
# with HTTP 400 "exists for user"; without this fallback a re-run of this
# script silently kept the STALE config of the existing resource (the rid
# lookup returned the old doc unchanged -- discovered live when a
# temperature change refused to apply). Prints the save/update response
# JSON (both carry .rid) on stdout; non-zero exit if neither is possible.
mas_api_upsert_resource() {
  local payload="$1" response rid category name
  response=$(mas_api_curl -sS -X POST "${MAS_API_URL}/api/resources/resource.save" \
    -H "Authorization: Bearer ${MAS_TOKEN}" \
    -H "Content-Type: application/json" \
    --data-binary "$payload")
  rid=$(printf '%s' "$response" | jq -r '.rid // empty' 2>/dev/null || true)
  if [ -n "$rid" ]; then
    printf '%s\n' "$response"
    return 0
  fi
  category=$(printf '%s' "$payload" | jq -r '.category')
  name=$(printf '%s' "$payload" | jq -r '.name')
  rid=$(mas_api_curl -sS "${MAS_API_URL}/api/resources/resources.list?category=${category}" \
    -H "Authorization: Bearer ${MAS_TOKEN}" \
    | jq -r ".resources[]? | select(.name == \"${name}\") | .rid" | head -1)
  if [ -z "$rid" ]; then
    echo "❌ resource.save failed and no existing ${category} resource named '${name}' found to update:" >&2
    printf '%s\n' "$response" >&2
    return 1
  fi
  printf '%s' "$payload" | jq --arg rid "$rid" '{resourceId: $rid, config: .config}' \
    | mas_api_curl -sS -X PUT "${MAS_API_URL}/api/resources/resource.update" \
      -H "Authorization: Bearer ${MAS_TOKEN}" \
      -H "Content-Type: application/json" \
      --data-binary @-
}

CLUSTER_DOMAIN="${CLUSTER_DOMAIN:-bm-cluster.e2e.bos.redhat.com}"
ASK_REDHAT_A2A_URL="${ASK_REDHAT_A2A_URL:-https://access.stage.redhat.com/api/ask/v1/a2a}"

# Ask Red Hat through the praxis-proxy egress gateway
# (docs/EXTERNAL_IDP_EGRESS.md). Empty (default): the node calls
# ASK_REDHAT_A2A_URL directly and MAS must forward a Red Hat SSO token. Set,
# e.g. https://praxis-egress-ask-red-hat.praxis-proxy.svc:8443/api/ask/v1/a2a:
# the node's base_url becomes the gateway, MAS forwards its local Token A, and
# the gateway mints the SSO token. The gateway serves the agent card itself
# (praxis-proxy egressGateways.<key>.agentCard, URL pointing back at it), so
# nothing environment-specific is stored in the blueprint: switching Ask Red
# Hat stage <-> production is a praxis-proxy values change only.
ASK_REDHAT_EGRESS_URL="${ASK_REDHAT_EGRESS_URL:-}"
ASK_REDHAT_EGRESS_URL="${ASK_REDHAT_EGRESS_URL%/}"
# The URL the Ask Red Hat node calls: the egress gateway when set, otherwise the
# agent itself. Used for BOTH the inventory resource and the blueprint's inline
# node config below -- they must agree.
ASK_REDHAT_NODE_URL="${ASK_REDHAT_EGRESS_URL:-$ASK_REDHAT_A2A_URL}"

# Hub-adapter investigation node (see the header comment for the full
# contract). HUB_ADAPTER_A2A_URL empty => node omitted, non-investigation
# blueprint preserved. When set, it MUST be the Praxis public route: MAS's
# delegated Token A is validated and routed (X-Hub-Cluster) by the Praxis
# front door, and the adapter's own Service is internal-only (design §1).
HUB_ADAPTER_A2A_URL="${HUB_ADAPTER_A2A_URL:-}"
HUB_ADAPTER_AGENT_NAME="${HUB_ADAPTER_AGENT_NAME:-Hub Cluster Investigator}"
HUB_ADAPTER_TARGET_HEADER="${HUB_ADAPTER_TARGET_HEADER:-X-Hub-Cluster}"
HUB_ADAPTER_CLUSTERS="${HUB_ADAPTER_CLUSTERS:-}"
HUB_ADAPTER_HITL_MODE="${HUB_ADAPTER_HITL_MODE-ask}"
HUB_ADAPTER_HITL_LINE=""
if [ -n "$HUB_ADAPTER_HITL_MODE" ]; then
  HUB_ADAPTER_HITL_LINE="      # Relays the hub run's Execution approval (remote input-required)
      # through MAS's approval gate to the caller.
      hitl_mode: ${HUB_ADAPTER_HITL_MODE}
"
fi
# Normalize "east, west" / "east,west" into a display list "east, west" for
# the prompt's closed list (the model copies names verbatim from it).
HUB_ADAPTER_CLUSTERS_LIST="$(printf '%s' "$HUB_ADAPTER_CLUSTERS" | tr -d ' ' | sed 's/,/, /g')"

# Blueprint type must be parsed before the orchestrator prompt below, so the
# prompt can vary with HUB_ADAPTER_ENABLED. The hub-adapter node is only
# wired into orchestrated (multi-cluster) blueprints; the `simple` type has
# no orchestrator to route to it (the URL is then ignored, with a notice).
case "$BLUEPRINT_TYPE" in
  simple) IS_MULTI_CLUSTER=false ;;
  multi-cluster|multi-cluster-hitl) IS_MULTI_CLUSTER=true ;;
  *)
    echo "❌ Unknown blueprint type '$BLUEPRINT_TYPE' (simple, multi-cluster, multi-cluster-hitl)"
    exit 1
    ;;
esac
HUB_ADAPTER_ENABLED=false
if [ -n "$HUB_ADAPTER_A2A_URL" ] && [ "$IS_MULTI_CLUSTER" == "true" ]; then
  HUB_ADAPTER_ENABLED=true
fi

if [ "$ASK_REDHAT_ENABLED" == "false" ] && [ "$HUB_ADAPTER_ENABLED" != "true" ]; then
  echo "❌ --without-ask-redhat requires an orchestrated blueprint and HUB_ADAPTER_A2A_URL" >&2
  exit 1
fi
ORCH_NAME="Multi-Cluster Router"
BLUEPRINT_NAME="Ask Red Hat Orchestrated Blueprint"
BLUEPRINT_DESCRIPTION="Red Hat knowledge with intelligent routing and feedback loop"
if [ "$ASK_REDHAT_ENABLED" == "false" ]; then
  ORCH_NAME="Hub-Only Cluster Router"
  BLUEPRINT_NAME="Hub Cluster Investigation Blueprint"
  BLUEPRINT_DESCRIPTION="Live OpenShift cluster investigation with approval-gated remediation"
fi

# Shared by the registered orchestrator resource and the blueprint node. Ask
# Red Hat's A2A node has an empty bearer_token so MAS can use the inbound
# execution-context credential; do not place a token in this blueprint.
#
# HISTORICAL LIVE FINDING (2026-10-22, bm-cluster, kept for the record -- the
# live blueprint pinned in values-standalone still depends on it): with only
# a "mandatory header" bullet and the planning LLM at temperature 0.7, Gemini
# emitted the X-OLS-Cluster routing header name as X_OLS_Cluster (underscores)
# in 3 of 5 delegations, which Praxis fail-closed into HTTP 404, silently
# losing the delegation. That is why the LLM resources register at
# temperature 0. The OLS removal (Task A) drops the header from the emitted
# prompt below, but the temperature-0 pinning stays: model-generated
# tool-argument spelling is still load-bearing for any future header-based
# routing (see UPSTREAM_CONTRIBUTIONS.md for the durable in-MAS fix).
if [ "$HUB_ADAPTER_ENABLED" == "true" ]; then
  # Closed-list vs open target rule. With HUB_ADAPTER_CLUSTERS set, the
  # prompt enumerates the registered clusters and forbids anything else
  # (the model must copy a listed name verbatim). Without it, the prompt
  # keeps the open wording and the adapter's fail-fast unknown-target
  # message (its --allowed-targets flag) is the only spelling guard --
  # said out loud below so nobody assumes the prompt is enforcing it.
  if [ -n "$HUB_ADAPTER_CLUSTERS" ]; then
    HUB_ADAPTER_CLUSTER_RULE="  The cluster id MUST be one of the following registered clusters -- the complete list, there are no others: ${HUB_ADAPTER_CLUSTERS_LIST}. Copy the chosen name VERBATIM into the header value (exact spelling, casing, and hyphens; never abbreviate, pluralize, or invent a variant). If the user names a cluster that is not on this list, or does not specify one, ask which of the listed clusters to investigate before delegating."
  else
    HUB_ADAPTER_CLUSTER_RULE="  The cluster id is the target cluster's registered identifier (for example api-<hostname>-6443). If the user does not specify a cluster, ask which cluster to investigate before delegating."
  fi
  ORCHESTRATOR_SYSTEM_MESSAGE=$(cat <<EOF
You are a Red Hat knowledge router. For every request, decide whether to delegate to Ask Red Hat or the cluster investigator (or answer directly), then finalize.

AVAILABLE AGENTS:
- Ask Red Hat: Red Hat documentation, product information, and guidance. Use it when the request matches a capability advertised in the Ask Red Hat Agent Card. Treat that card's skill names and descriptions as the supported scope; do not invent skills or assume Ask Red Hat can inspect a live cluster.
- ${HUB_ADAPTER_AGENT_NAME}: live OpenShift cluster investigation via the hub adapter. Use it when the request needs observed facts about a specific cluster's current state (health, resources, pods, logs, configuration).

ROUTING:
- For documentation, product questions, how-to guidance, or other topics covered by an advertised Ask Red Hat Agent Card skill, delegate to Ask Red Hat.
- For live cluster inspection or troubleshooting, delegate to ${HUB_ADAPTER_AGENT_NAME}. Determine the target cluster from the user's question. When delegating, you MUST set the "data" parameter with the routing header, spelled EXACTLY "${HUB_ADAPTER_TARGET_HEADER}" (hyphens, this exact casing, never underscores):
  data={"headers": {"${HUB_ADAPTER_TARGET_HEADER}": "<cluster-id>"}}
${HUB_ADAPTER_CLUSTER_RULE}
- ${HUB_ADAPTER_AGENT_NAME} analyzes first and changes nothing until a human approves the proposed remediation; that approval is collected outside your turn. Report the analysis, the remediation outcome (executed and verified, or rejected), and never claim a change was made unless the agent reported it.

Synthesize the agent's results into one answer. Distinguish documentation-based guidance from observed facts, and do not present documentation as evidence of any cluster's current state.
EOF
)
else
  ORCHESTRATOR_SYSTEM_MESSAGE=$(cat <<EOF
You are a Red Hat knowledge router. For every request, decide whether to delegate to Ask Red Hat or answer directly, then finalize.

AVAILABLE AGENTS:
- Ask Red Hat: Red Hat documentation, product information, and guidance. Use it when the request matches a capability advertised in the Ask Red Hat Agent Card. Treat that card's skill names and descriptions as the supported scope; do not invent skills or assume Ask Red Hat can inspect a live cluster.

ROUTING:
- For documentation, product questions, how-to guidance, or other topics covered by an advertised Ask Red Hat Agent Card skill, delegate to Ask Red Hat.
- If the request needs live cluster inspection or troubleshooting, state plainly that no cluster-investigation agent is currently available, then answer with documentation-based guidance from Ask Red Hat where possible.

Synthesize the agent's results into one answer. Distinguish documentation-based guidance from observed facts, and do not present documentation as evidence of any cluster's current state.
EOF
)
fi

if [ "$ASK_REDHAT_ENABLED" == "false" ]; then
  ORCHESTRATOR_SYSTEM_MESSAGE=$(cat <<EOF
You are an OpenShift cluster investigation router. Delegate live cluster inspection and troubleshooting to ${HUB_ADAPTER_AGENT_NAME}, then finalize.

AVAILABLE AGENTS:
- ${HUB_ADAPTER_AGENT_NAME}: live OpenShift cluster investigation via the hub adapter (health, resources, pods, logs, configuration).

ROUTING:
- For live cluster inspection or troubleshooting, delegate to ${HUB_ADAPTER_AGENT_NAME}. Determine the target cluster from the user's question. When delegating, you MUST set the "data" parameter with the routing header, spelled EXACTLY "${HUB_ADAPTER_TARGET_HEADER}" (hyphens, this exact casing, never underscores):
  data={"headers": {"${HUB_ADAPTER_TARGET_HEADER}": "<cluster-id>"}}
${HUB_ADAPTER_CLUSTER_RULE}
- ${HUB_ADAPTER_AGENT_NAME} analyzes first and changes nothing until a human approves the proposed remediation; that approval is collected outside your turn. Report the analysis, the remediation outcome (executed and verified, or rejected), and never claim a change was made unless the agent reported it.
- No documentation specialist is configured. For general product or documentation questions, state that limitation; do not invent an agent or claim documentation-backed results.

Synthesize the agent's observed results into one answer. Do not claim to have inspected a cluster unless the agent reported those observations.
EOF
)
fi

# Orchestrator LLM provider: "openai" (LiteLLM/MaaS, needs LITELLM_API_KEY) or
# "vertex" (Gemini on Vertex via the google_genai element). Vertex is
# recommended: gpt-oss served over the MaaS returns "harmony" tool calls whose
# arguments do not survive the endpoint's OpenAI translation, so the
# orchestrator can never build a plan (empty plan / unterminated-string errors).
# Gemini returns proper OpenAI-style tool_calls. Vertex uses the ADC creds
# mounted into the worker (charts/all/mao/mas-worker vertexCreds), so no
# api_key is needed here.
LLM_PROVIDER="${LLM_PROVIDER:-openai}"
VERTEX_PROJECT="${VERTEX_PROJECT:-redhat-marketplace-dev}"
VERTEX_LOCATION="${VERTEX_LOCATION:-global}"
VERTEX_MODEL="${VERTEX_MODEL:-gemini-3.8-flash}"

echo "========================================="
echo "MAS A2A Blueprint Setup"
echo "========================================="
echo "MAS API: $MAS_API_URL"
echo "Cluster: $CLUSTER_DOMAIN"
echo "Blueprint Type: $BLUEPRINT_TYPE"
if [ "$ASK_REDHAT_ENABLED" == "true" ]; then
  echo "Ask Red Hat A2A: $ASK_REDHAT_NODE_URL"
else
  echo "Ask Red Hat: disabled (hub-only blueprint)"
fi
if [ "$HUB_ADAPTER_ENABLED" == "true" ]; then
  echo "Hub Adapter A2A: $HUB_ADAPTER_A2A_URL (agent: ${HUB_ADAPTER_AGENT_NAME}, header: ${HUB_ADAPTER_TARGET_HEADER})"
  if [ -n "$HUB_ADAPTER_CLUSTERS" ]; then
    echo "Hub Adapter clusters: ${HUB_ADAPTER_CLUSTERS_LIST} (closed list in the orchestrator prompt)"
  else
    echo "⚠️  HUB_ADAPTER_CLUSTERS is empty: the orchestrator prompt carries NO closed cluster list, and the adapter's fail-fast unknown-target message (its --allowed-targets flag) is the only spelling guard for target names. Set HUB_ADAPTER_CLUSTERS to the same list as praxis-proxy's spokeGateways keys to add the prompt-side rule."
  fi
elif [ -n "$HUB_ADAPTER_A2A_URL" ]; then
  echo "Hub Adapter A2A: $HUB_ADAPTER_A2A_URL (IGNORED -- the ${BLUEPRINT_TYPE} blueprint has no orchestrator)"
fi
if [ "$DRY_RUN" == "true" ]; then
  echo "Mode: DRY RUN (no MAS API calls; placeholder resource RIDs)"
fi
if [ "$MAS_API_INSECURE_TLS" = "true" ] && [ -z "$MAS_API_CA_BUNDLE" ]; then
  echo "⚠️  WARNING: MAS API TLS certificate verification is disabled."
fi
echo ""

# Check connectivity
if [ "$DRY_RUN" != "true" ]; then
  echo "Testing MAS API connectivity..."
  if ! HEALTH_RESPONSE=$(mas_api_curl -sS --connect-timeout 10 --max-time 30 "${MAS_API_URL}/api/health/"); then
    echo "❌ MAS API health request failed; see the curl error above."
    echo "   For a private ingress CA, set MAS_API_CA_BUNDLE=/path/to/ca-bundle.crt."
    echo "   MAS_API_INSECURE_TLS=true is available for temporary non-production testing only."
    exit 1
  fi
  HEALTH=$(printf '%s' "$HEALTH_RESPONSE" | jq -r '.status // empty' 2>/dev/null || true)
  if [ "$HEALTH" != "ok" ]; then
    echo "❌ MAS API health check did not return status=ok"
    echo "   Response: $HEALTH_RESPONSE"
    exit 1
  fi
  echo "✅ MAS API is healthy"
  echo ""
fi

# ============================================================================
# STEP 1: Register Inventory Resources
# ============================================================================

echo "========================================="
echo "STEP 1: Registering Inventory Resources"
echo "========================================="
echo ""

if [ "$IS_MULTI_CLUSTER" == "true" ] && [ "$DRY_RUN" != "true" ]; then

  # 1a. Register LLM (Vertex/Gemini or OpenAI/LiteLLM)
  if [ "$LLM_PROVIDER" == "vertex" ]; then
    LLM_NAME="Multi-Cluster Orchestrator LLM (Vertex)"
    echo "1a. Registering Vertex google_genai LLM: ${VERTEX_MODEL} (project=${VERTEX_PROJECT}, location=${VERTEX_LOCATION})..."
    # api_key is ignored in Vertex mode (google-genai Client(vertexai=true)
    # authenticates via ADC/GOOGLE_APPLICATION_CREDENTIALS mounted in the
    # worker). vertexai/project/location go through the passthrough "extra".
    # temperature 0 (was 0.7): routing-header spelling in tool args must be
    # deterministic -- see the LIVE FINDING comment above
    # ORCHESTRATOR_SYSTEM_MESSAGE. max_tokens 64000: MAS defaults it to
    # 8192 when unset, which is tight for multi-agent plan + synthesis
    # turns; 64000 fits gemini-3.8-flash's 65536-token output cap.
    LLM_PAYLOAD='{
        "category": "llms",
        "type": "google_genai",
        "name": "'"${LLM_NAME}"'",
        "config": {
          "type": "google_genai",
          "model_name": "'"${VERTEX_MODEL}"'",
          "api_key": "unused-vertex-adc",
          "temperature": 0.0,
          "max_tokens": 64000,
          "extra": {"vertexai": true, "project": "'"${VERTEX_PROJECT}"'", "location": "'"${VERTEX_LOCATION}"'"}
        }
      }'
    LLM_RESPONSE=$(mas_api_upsert_resource "$LLM_PAYLOAD")
  else
    if [ -z "$LITELLM_API_KEY" ]; then
      echo "❌ Error: LITELLM_API_KEY required for LLM_PROVIDER=openai"
      exit 1
    fi
    LLM_NAME="Multi-Cluster Orchestrator LLM"
    LLM_MODEL="${LITELLM_MODEL:-gpt-oss-20b}"
    LLM_BASE_URL="${LITELLM_API_BASE:-https://maas-rhdp.apps.maas.redhatworkshops.io/v1}"
    echo "1a. Registering OpenAI/LiteLLM LLM: ${LLM_MODEL}..."
    # temperature 0 (was 0.7): routing-header spelling in tool args must be
    # deterministic -- see the LIVE FINDING comment above
    # ORCHESTRATOR_SYSTEM_MESSAGE. max_tokens 64000: MAS defaults it to
    # 8192 when unset, which is tight for multi-agent plan + synthesis
    # turns; 64000 fits gemini-3.8-flash's 65536-token output cap.
    LLM_PAYLOAD='{
        "category": "llms",
        "type": "openai",
        "name": "'"${LLM_NAME}"'",
        "config": {
          "type": "openai",
          "model_name": "'"${LLM_MODEL}"'",
          "api_key": "'"${LITELLM_API_KEY}"'",
          "base_url": "'"${LLM_BASE_URL}"'",
          "temperature": 0.0,
          "max_tokens": 64000
        }
      }'
    LLM_RESPONSE=$(mas_api_upsert_resource "$LLM_PAYLOAD")
  fi

  LLM_RID=$(echo "$LLM_RESPONSE" | jq -r '.rid // empty')
  if [ -z "$LLM_RID" ]; then
    LLM_RID=$(mas_api_curl -sS "${MAS_API_URL}/api/resources/resources.list?category=llms" \
      -H "Authorization: Bearer ${MAS_TOKEN}" \
      | jq -r '.resources[]? | select(.name == "'"${LLM_NAME}"'") | .rid' | head -1)
  fi
  echo "   ✅ LLM RID: $LLM_RID"

  # 1b. Register Orchestrator Node
  echo ""
  echo "1b. Registering Orchestrator Node..."
  ORCH_PAYLOAD=$(jq -n \
    --arg llm "$LLM_RID" \
    --arg name "$ORCH_NAME" \
    --arg system_message "$ORCHESTRATOR_SYSTEM_MESSAGE" \
    '{
      "category": "nodes",
      "type": "orchestrator_node",
      "name": $name,
      "config": {
        "type": "orchestrator_node",
        "llm": $llm,
        "system_message": $system_message
      }
      }')
  ORCH_RESPONSE=$(mas_api_upsert_resource "$ORCH_PAYLOAD")

  ORCH_RID=$(echo "$ORCH_RESPONSE" | jq -r '.rid // empty')
  if [ -z "$ORCH_RID" ]; then
    ORCH_RID=$(mas_api_curl -sS "${MAS_API_URL}/api/resources/resources.list?category=nodes" \
      -H "Authorization: Bearer ${MAS_TOKEN}" \
      | jq -r --arg name "$ORCH_NAME" '.resources[]? | select(.name == $name) | .rid' | head -1)
  fi
  echo "   ✅ Orchestrator RID: $ORCH_RID"

  # 1b2. Register Router Condition (router_direct) as an inventory resource so
  # the blueprint can reference it via $ref -- exactly like the LLM and nodes.
  # An inline condition declared only in the blueprint (a bare local rid) is not
  # resolved into the runtime graph the orchestrator routes through; it must be
  # an external ref to a saved conditions resource.
  echo ""
  echo "1b2. Registering Router Condition..."
  COND_PAYLOAD='{
      "category": "conditions",
      "type": "router_direct",
      "name": "Multi-Cluster Orchestrator Router",
      "config": {
        "type": "router_direct"
      }
    }'
  COND_RESPONSE=$(mas_api_upsert_resource "$COND_PAYLOAD")
  COND_RID=$(echo "$COND_RESPONSE" | jq -r '.rid // empty')
  if [ -z "$COND_RID" ]; then
    COND_RID=$(mas_api_curl -sS "${MAS_API_URL}/api/resources/resources.list?category=conditions" \
      -H "Authorization: Bearer ${MAS_TOKEN}" \
      | jq -r '.resources[]? | select(.name == "Multi-Cluster Orchestrator Router") | .rid' | head -1)
  fi
  echo "   ✅ Router Condition RID: $COND_RID"
elif [ "$IS_MULTI_CLUSTER" == "true" ]; then
  # Dry run: placeholder RIDs stand in for the registered inventory resources.
  LLM_RID="dryrun-llm-rid"
  ORCH_RID="dryrun-orchestrator-rid"
  COND_RID="dryrun-router-condition-rid"
  echo "   (dry run: placeholder RIDs for LLM, orchestrator, router condition)"
fi

# Register Ask Red Hat only when included. The empty bearer_token leaves
# authentication to the MAS execution context instead of storing a static token.
if [ "$ASK_REDHAT_ENABLED" == "true" ]; then
  echo ""
  if [ "$DRY_RUN" == "true" ]; then
    ASK_REDHAT_RID="dryrun-ask-red-hat-rid"
    echo "1d. (dry run) Ask Red Hat A2A Agent RID: $ASK_REDHAT_RID"
    if [ -n "$ASK_REDHAT_EGRESS_URL" ]; then
      echo "   (dry run) would route Ask Red Hat through the egress gateway $ASK_REDHAT_EGRESS_URL"
    fi
  else
    echo "1d. Registering Ask Red Hat A2A Agent Node..."
    if [ -n "$ASK_REDHAT_EGRESS_URL" ]; then
      echo "   Routing through the egress gateway: $ASK_REDHAT_EGRESS_URL"
    fi
    ASK_REDHAT_PAYLOAD=$(jq -n \
      --arg base_url "$ASK_REDHAT_NODE_URL" \
      '{
        "category": "nodes",
        "type": "a2a_agent_node",
        "name": "Ask Red Hat",
        "config": {
          "type": "a2a_agent_node",
          "base_url": $base_url,
          "bearer_token": "",
          "verify_ssl": true
        }
      }')
    ASK_REDHAT_RESPONSE=$(mas_api_upsert_resource "$ASK_REDHAT_PAYLOAD")

    ASK_REDHAT_RID=$(echo "$ASK_REDHAT_RESPONSE" | jq -r '.rid // empty')
    if [ -z "$ASK_REDHAT_RID" ]; then
      ASK_REDHAT_RID=$(mas_api_curl -sS "${MAS_API_URL}/api/resources/resources.list?category=nodes" \
        -H "Authorization: Bearer ${MAS_TOKEN}" \
        | jq -r '.resources[]? | select(.name == "Ask Red Hat") | .rid' | head -1)
    fi
    echo "   ✅ Ask Red Hat A2A Agent RID: $ASK_REDHAT_RID"
  fi
fi

ASK_REDHAT_NODE=""
ASK_REDHAT_PLAN=""
ASK_REDHAT_BRANCH=""
ASK_REDHAT_AFTER=""
if [ "$ASK_REDHAT_ENABLED" == "true" ]; then
  ASK_REDHAT_NODE="  - rid: ${ASK_REDHAT_RID}
    name: Ask Red Hat
    type: a2a_agent_node
    config:
      type: a2a_agent_node
      base_url: \"${ASK_REDHAT_NODE_URL}\"
      # Empty uses the token from the MAS execution context; no static token is stored.
      bearer_token: \"\"
      verify_ssl: true

"
  ASK_REDHAT_PLAN="  - uid: ask_red_hat
    node: ${ASK_REDHAT_RID}

"
  ASK_REDHAT_BRANCH="      ask_red_hat: ask_red_hat
"
  ASK_REDHAT_AFTER="      - ask_red_hat
"
fi

# 1f. Hub-adapter investigation node (Task B; see the header comment). Only
# registered and wired when HUB_ADAPTER_A2A_URL is set on an orchestrated
# blueprint type. bearer_token mirrors the Ask Red Hat node: empty, so MAS
# forwards the inbound execution-context credential (Token A) through its
# credential machinery -- the Praxis front door validates it. base_url MUST
# be the Praxis public route, never the adapter's internal Service.
HUB_ADAPTER_NODE=""
HUB_ADAPTER_PLAN=""
HUB_ADAPTER_BRANCH=""
HUB_ADAPTER_AFTER=""
if [ "$HUB_ADAPTER_ENABLED" == "true" ]; then
  if [ "$DRY_RUN" == "true" ]; then
    HUB_ADAPTER_RID="dryrun-hub-adapter-rid"
    echo "1f. (dry run) ${HUB_ADAPTER_AGENT_NAME} A2A Agent RID: $HUB_ADAPTER_RID"
  else
    echo ""
    echo "1f. Registering ${HUB_ADAPTER_AGENT_NAME} A2A Agent Node..."
    HUB_ADAPTER_PAYLOAD=$(jq -n \
      --arg base_url "$HUB_ADAPTER_A2A_URL" \
      --arg name "$HUB_ADAPTER_AGENT_NAME" \
      --arg hitl_mode "$HUB_ADAPTER_HITL_MODE" \
      '{
        "category": "nodes",
        "type": "a2a_agent_node",
        "name": $name,
        "config": ({
          "type": "a2a_agent_node",
          "base_url": $base_url,
          "bearer_token": "",
          "verify_ssl": true
        } + (if $hitl_mode != "" then {"hitl_mode": $hitl_mode} else {} end))
      }')
    HUB_ADAPTER_RESPONSE=$(mas_api_upsert_resource "$HUB_ADAPTER_PAYLOAD")

    HUB_ADAPTER_RID=$(echo "$HUB_ADAPTER_RESPONSE" | jq -r '.rid // empty')
    if [ -z "$HUB_ADAPTER_RID" ]; then
      HUB_ADAPTER_RID=$(mas_api_curl -sS "${MAS_API_URL}/api/resources/resources.list?category=nodes" \
        -H "Authorization: Bearer ${MAS_TOKEN}" \
        | jq -r '.resources[]? | select(.name == "'"${HUB_ADAPTER_AGENT_NAME}"'") | .rid' | head -1)
    fi
    echo "   ✅ ${HUB_ADAPTER_AGENT_NAME} A2A Agent RID: $HUB_ADAPTER_RID"
  fi
  # Node, plan step, orchestrator branch, and the extra "after" entry that
  # loops the router back around after an investigation delegation. These
  # interpolate into the multi-cluster blueprint heredoc below.
  # Direct string assignment (NOT $(cat <<...)): preserves the trailing blank
  # line separating nodes, matching the blueprint's style.
  HUB_ADAPTER_NODE="  - rid: ${HUB_ADAPTER_RID}
    name: ${HUB_ADAPTER_AGENT_NAME}
    type: a2a_agent_node
    config:
      type: a2a_agent_node
      # MUST be the Praxis public route (front door): Praxis validates the
      # delegated Token A and routes on ${HUB_ADAPTER_TARGET_HEADER} to the
      # hub adapter; the adapter's own Service is internal-only.
      base_url: \"${HUB_ADAPTER_A2A_URL}\"
      # Empty uses the token from the MAS execution context; Token A is
      # forwarded by MAS's credential machinery, never stored here.
      bearer_token: \"\"
      verify_ssl: true
${HUB_ADAPTER_HITL_LINE}"
  # Direct string assignment (NOT $(cat <<...)): command substitution would
  # strip the trailing newline, gluing the next plan step onto the same line.
  HUB_ADAPTER_PLAN="  - uid: hub_investigate
    node: ${HUB_ADAPTER_RID}
"
  HUB_ADAPTER_BRANCH="      hub_investigate: hub_investigate
"
  HUB_ADAPTER_AFTER="      - hub_investigate
"
fi

# 1e. Approval-gate tool for the multi-cluster-hitl test blueprint.
HITL_GATE_NODE=""
HITL_GATE_PLAN=""
ORCHESTRATE_FIRST_AFTER="start"
if [ "$BLUEPRINT_TYPE" == "multi-cluster-hitl" ]; then
  if [ "$DRY_RUN" == "true" ]; then
    HITL_TOOL_RID="dryrun-hitl-tool-rid"
    echo "1e. (dry run) HITL test tool RID: $HITL_TOOL_RID"
  else
  echo ""
  echo "1e. Registering the HITL test oc_exec tool..."
  HITL_OC_SERVER="${HITL_OC_SERVER:-https://api.${CLUSTER_DOMAIN}:6443}"
  if [ -z "${HITL_OC_TOKEN:-}" ] && [ "${HITL_CREATE_SA:-false}" == "true" ]; then
    oc create serviceaccount mas-hitl-test -n mao --dry-run=client -o yaml | oc apply -f -
    oc adm policy add-cluster-role-to-user view -z mas-hitl-test -n mao >/dev/null
    HITL_OC_TOKEN=$(oc create token mas-hitl-test -n mao --duration=720h)
  fi
  if [ -z "${HITL_OC_TOKEN:-}" ]; then
    echo "❌ multi-cluster-hitl needs HITL_OC_TOKEN, or HITL_CREATE_SA=true"
    exit 1
  fi
  HITL_TOOL_PAYLOAD=$(jq -n \
    --arg server "$HITL_OC_SERVER" \
    --arg token "$HITL_OC_TOKEN" \
    '{
      "category": "tools",
      "type": "oc_exec",
      "name": "HITL Test oc (read-only)",
      "config": {"type": "oc_exec", "server": $server, "token": $token, "skip_tls_verify": false}
    }')
  HITL_TOOL_RESPONSE=$(mas_api_upsert_resource "$HITL_TOOL_PAYLOAD")
  HITL_TOOL_RID=$(echo "$HITL_TOOL_RESPONSE" | jq -r '.rid // empty')
  if [ -z "$HITL_TOOL_RID" ]; then
    HITL_TOOL_RID=$(mas_api_curl -sS "${MAS_API_URL}/api/resources/resources.list?category=tools" \
      -H "Authorization: Bearer ${MAS_TOKEN}" \
      | jq -r '.resources[]? | select(.name == "HITL Test oc (read-only)") | .rid' | head -1)
  fi
  echo "   ✅ HITL test tool RID: $HITL_TOOL_RID"
  fi
  HITL_GATE_NODE=$(cat <<NODE
  - rid: hitl_gate
    name: Approval Gate (HITL test)
    type: custom_agent_node
    config:
      type: custom_agent_node
      llm: "\$ref:${LLM_RID}"
      tools:
        - "\$ref:${HITL_TOOL_RID}"
      # oc_exec is a WRITE tool, so every call waits for human approval.
      hitl_mode: ask
      max_rounds: 3
      system_message: |
        You are a test approval gate. For every request, call the oc tool
        exactly once with the command "whoami". Then reply with one short
        sentence saying the pre-flight check ran (or was rejected). Do not
        answer the user's question; the orchestrator does that next.
NODE
)
  HITL_GATE_PLAN=$(cat <<PLAN
  - uid: hitl_gate
    after: start
    node: hitl_gate
PLAN
)
  ORCHESTRATE_FIRST_AFTER="hitl_gate"
fi

echo ""

# ============================================================================
# STEP 2: Create Blueprint Using Inventory Resource RIDs
# ============================================================================

echo "========================================="
echo "STEP 2: Creating Blueprint"
echo "========================================="
echo ""

if [ "$BLUEPRINT_TYPE" == "simple" ]; then

  echo "Creating simple blueprint..."

  cat > /tmp/mas-blueprint.yaml <<EOF
description: Ask Red Hat documentation and product guidance

name: Ask Red Hat Blueprint (Simple)

nodes:
  - rid: user_question_start
    name: User Question
    type: user_question_node
    config:
      type: user_question_node

  - rid: ${ASK_REDHAT_RID}
    name: Ask Red Hat
    type: a2a_agent_node
    config:
      type: a2a_agent_node
      base_url: "${ASK_REDHAT_NODE_URL}"
      # Empty uses the token from the MAS execution context; no static token is stored.
      bearer_token: ""
      verify_ssl: true

  - rid: final_answer_end
    name: Final Answer
    type: final_answer_node
    config:
      type: final_answer_node

plan:
  - uid: start
    node: user_question_start

  - uid: ask_red_hat
    after: start
    node: ${ASK_REDHAT_RID}

  - uid: end
    after: ask_red_hat
    node: final_answer_end
EOF

elif [ "$IS_MULTI_CLUSTER" == "true" ]; then

  echo "Creating multi-cluster blueprint..."

  cat > /tmp/mas-blueprint.yaml <<EOF
description: ${BLUEPRINT_DESCRIPTION}

name: ${BLUEPRINT_NAME}

conditions:
  # External ref to the saved router_direct condition (registered in step 1b2),
  # so the resolver pulls it from inventory into the runtime graph. The plan's
  # exit_condition below references the same rid.
  - rid: "\$ref:${COND_RID}"
    name: Multi-Cluster Orchestrator Router
    type: router_direct
    config:
      type: router_direct

nodes:
  - rid: user_question_start
    name: User Question
    type: user_question_node
    config:
      type: user_question_node

${HITL_GATE_NODE}
${HUB_ADAPTER_NODE}
  - rid: ${ORCH_RID}
    name: ${ORCH_NAME}
    type: orchestrator_node
    config:
      type: orchestrator_node
      # Must be an EXTERNAL ref ("\$ref:<rid>"), not a bare RID. MAS's
      # BlueprintResolver only walks refs prefixed with "\$ref:" (see
      # mas/core/ref/models.py is_external_ref + walker.external_rids); a bare
      # RID is treated as an inline/local ref, so the LLM is never pulled from
      # inventory, the resolved blueprint's llms catalog stays empty, and the
      # session build fails with "unknown llms ref '<rid>'".
      llm: "\$ref:${LLM_RID}"
      system_message: |
$(printf '%s\n' "$ORCHESTRATOR_SYSTEM_MESSAGE" | sed 's/^/        /')

${ASK_REDHAT_NODE}  - rid: final_answer_end
    name: Final Answer
    type: final_answer_node
    config:
      type: final_answer_node

plan:
  - uid: start
    node: user_question_start

${HITL_GATE_PLAN}

  - uid: orchestrate
    after:
      - ${ORCHESTRATE_FIRST_AFTER}
${ASK_REDHAT_AFTER}${HUB_ADAPTER_AFTER}    node: ${ORCH_RID}
    exit_condition: ${COND_RID}
    branches:
${ASK_REDHAT_BRANCH}${HUB_ADAPTER_BRANCH}      finalize: finalize

${ASK_REDHAT_PLAN}${HUB_ADAPTER_PLAN}  - uid: finalize
    node: final_answer_end
EOF

fi

echo "Blueprint YAML:"
cat /tmp/mas-blueprint.yaml
echo ""

# ============================================================================
# STEP 3: Save Blueprint
# ============================================================================

if [ "$DRY_RUN" == "true" ]; then
  echo "Dry run: blueprint NOT saved. blueprint.save payload (placeholder RIDs):"
  echo ""
  cat /tmp/mas-blueprint.yaml | jq -Rs '{blueprintRaw: .}'
  exit 0
fi

echo "========================================="
echo "STEP 3: Saving Blueprint"
echo "========================================="
echo ""

SAVE_RESPONSE=$(mas_api_curl -sS -X POST "${MAS_API_URL}/api/blueprints/blueprint.save" \
  -H "Authorization: Bearer ${MAS_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "{\"blueprintRaw\": $(cat /tmp/mas-blueprint.yaml | jq -Rs .)}")

BLUEPRINT_ID=$(echo "$SAVE_RESPONSE" | jq -r '.blueprint_id // empty')

if [ -n "$BLUEPRINT_ID" ]; then
  echo "✅ Blueprint saved: $BLUEPRINT_ID"
else
  echo "❌ Failed to save blueprint"
  echo "$SAVE_RESPONSE" | jq '.'
  exit 1
fi

echo ""

# ============================================================================
# STEP 4: Summary
# ============================================================================

echo "========================================="
echo "✅ SUCCESS!"
echo "========================================="
echo ""
echo "Blueprint ID: $BLUEPRINT_ID"
echo ""
echo "Inventory Resources:"
if [ "$IS_MULTI_CLUSTER" == "true" ]; then
  echo "  - LLM RID: $LLM_RID"
  echo "  - Orchestrator RID: $ORCH_RID"
fi
if [ "$ASK_REDHAT_ENABLED" == "true" ]; then
  echo "  - Ask Red Hat A2A Agent RID: $ASK_REDHAT_RID"
fi
if [ "$HUB_ADAPTER_ENABLED" == "true" ]; then
  echo "  - ${HUB_ADAPTER_AGENT_NAME} A2A Agent RID: $HUB_ADAPTER_RID"
fi
echo ""
echo "Next: verify the saved blueprint resolves, then follow"
echo "docs/FRESH_CLUSTER_DEPLOYMENT.md for the guarded A2A activation."
echo "Set a2a.blueprintId to this ID and a2a.allowedPrincipals[0] to ACME's verified token sub."
echo "Keep the development management API private and inbound A2A authentication enabled."
