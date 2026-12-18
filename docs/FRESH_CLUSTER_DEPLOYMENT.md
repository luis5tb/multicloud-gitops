# Fresh cluster: safe bootstrap to full RCA, remediation and VMs

Use this sequence for the **`ocp-virt` branch on a fresh cluster**, not to move an
existing deployment between clusters. All real cluster settings live in
[`variants/standalone/values-standalone.yaml`](../variants/standalone/values-standalone.yaml).
The cluster is both the hub and the sole investigation target, called **`hub`**.
There is no dependency on the old `mario-ipi` cluster.

## Safety and ordering

The committed bootstrap has:

| Application / setting | Initial state |
| --- | --- |
| keycloak-oidc `openshiftOIDC.enabled` | `"false"`: leave the cluster's current login unchanged |
| keycloak-oidc `breakGlass.enabled` | `"true"`: independent admin ServiceAccount/token |
| mao-a2a `a2a.enabled` / `a2a.blueprintId` | `"false"` / empty; no old principal is authorized |
| mao-api `route.enabled` | `"false"`: dev API is not public |
| acme-agent `route.enabled` | `"false"`: use a loopback port-forward |
| lightspeed-hub `spokeExecutorRBAC.enabled` | default `false`: no workload write grant |

**Disabling native OpenShift OIDC does not disable Keycloak, SPIFFE or the
application token exchanges.** It only avoids changing `Authentication/cluster`.
However, the complete investigation path **does require** enabling native OIDC
later: the Kubernetes API must accept Token H and the hub's Token U. Do not call
an OIDC-off deployment end-to-end ready.

`make admin-break-glass-kubeconfig` is the actual "kubeadmin workaround" target;
there is no `make kubeadmin`. It creates an independent ServiceAccount kubeconfig,
not a new kubeadmin password or a browser login. Treat it as a long-lived
cluster-admin credential. OIDC cutover changes console and CLI login cluster-wide;
keep a tested independent administrative session throughout.

Auto-sync is enabled: **push each phase separately and wait for convergence
before the next**. Editing files without committing/pushing changes nothing on
the cluster. Never enable native OIDC, authorize an unverified subject and grant
writes together in one initial push.

## 1. Log in, discover prerequisites, then push the bootstrap

Use Bash and a temporary tooling container/venv; `pattern.sh` runs the Pattern
Ansible tooling in its utility container (requires Podman on a workstation).
You also need `oc`, Git, make, Helm, jq, curl and Python 3. If already inside a
container, `pattern.sh` executes commands there, so it must contain the tooling.

```bash
git switch ocp-virt
export VALUES=variants/standalone/values-standalone.yaml
export CLUSTER_DOMAIN="$(sed -n 's/^  clusterBaseDomain: //p' "$VALUES")"
export CLUSTER_API="https://api.${CLUSTER_DOMAIN}:6443"
umask 077
export PRIVATE="$(mktemp -d "$HOME/ocp-virt-private.XXXXXX")"
export KUBECONFIG="$PRIVATE/bootstrap.kubeconfig"
oc login "$CLUSTER_API"       # use the supplied cluster-admin login, not a token in history
test "$(oc whoami --show-server)" = "$CLUSTER_API"
test "$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')" = "apps.$CLUSTER_DOMAIN"
oc auth can-i '*' '*' --all-namespaces
oc get clusterversion
oc explain authentication.spec.oidcProviders --api-version=config.openshift.io/v1
oc explain authentication.spec.oidcProviders.oidcClients --api-version=config.openshift.io/v1
oc get svc dns-default -n openshift-dns -o jsonpath='{.spec.clusterIP}{"\n"}'
oc get ds dns-default -n openshift-dns \
  -o jsonpath='{.spec.template.spec.containers[?(@.name=="dns")].image}{"\n"}'
oc get storageclass
oc get nodes -o wide
```

Stop if external OIDC is unavailable/unsupported for this cluster version or
service. Do not turn on an irreversible preview feature gate just to make it
work. Verify the supported cluster authentication configuration first.

Before pushing, edit **only the standalone values** for these discoveries:

- Confirm `global.clusterBaseDomain` and praxis-proxy
  `spokeGateways.hub.remoteAPIServer` match the login endpoint. Confirm actual
  ingress and Keycloak hosts, not just the API domain.
- Set praxis-proxy `dnsIPv4Only.clusterDnsIP` and `.image` to the discovered
  DNS Service IP and DNS container image. The committed IP/image are inherited
  bootstrap assumptions, not validation of this new cluster. Keep the workaround
  enabled if needed for the pinned client on IPv4-only egress; do not guess DNS IPs.
- Check the ZTWIM trust domain once available; if it differs from
  `apps.<clusterBaseDomain>`, align ACME `identity.clusterSpiffeID.trustDomain`
  and the SPIFFE provider settings before testing tokens.
- Verify catalog availability/channels for **all four** subscriptions (ESO,
  ZTWIM, RHBK, `kubevirt-hyperconverged`). Verify CPU/KVM support and a suitable
  persistent StorageClass for VM disks. Installing the operator cannot give
  ordinary cloud VM workers hardware virtualization.
- Review pinned application images and registry pull access. MAS API, worker and
  A2A must use the same build. The sandbox still uses a floating upstream image:
  resolve/test an Execution+Verification-capable build and pin its digest in
  `agenticOperator.sandbox.image` before claiming a reproducible remediation
  deployment. See [image build/test gates](A2A_REMEDIATION_E2E.md#2-build-and-push-the-four-application-images).
- Verify ACME's LiteLLM URL/model and the Hub's Vertex project/region/model against
  your credentials. These are provider-specific, not provisioned by this pattern.

```bash
$EDITOR "$VALUES"
git diff --check
git add "$VALUES"
# Only if you changed discoveries; the bootstrap commit already exists otherwise.
git diff --cached --quiet || git commit -m "config: record fresh cluster prerequisites"
git remote -v                 # must be your intended GitOps repository
git push -u origin ocp-virt
```

Do not continue if push fails: ArgoCD needs the pushed commits and read access to
that repository. There is no force-push requirement for the additional commits.

## 2. Prepare secrets, API trust and install the pattern

```bash
mkdir -p "$HOME/.config/hybrid-cloud-patterns"
cp values-secret.yaml.template \
  "$HOME/.config/hybrid-cloud-patterns/values-secret-multicloud-gitops.yaml"
chmod 600 "$HOME/.config/hybrid-cloud-patterns/values-secret-multicloud-gitops.yaml"
$EDITOR "$HOME/.config/hybrid-cloud-patterns/values-secret-multicloud-gitops.yaml"
python3 - <<'PY' > "$PRIVATE/fernet-keys.json"
import base64, json, os
print(json.dumps([base64.urlsafe_b64encode(os.urandom(32)).decode()]))
PY
```

The local secrets file is **never committed**. Retain all generated exchanger
entries and `alphaNumericPolicy`. Supply:

- Vertex ADC JSON at the configured `llm-creds-vertex` path, with access to the
  selected project/models (shared by the MAS worker and Hub sandbox provider).
- ACME's LiteLLM API key.
- For `mao-run-credentials.keys`, the JSON array in the private file above at
  the load-secrets prompt. All three MAS services must use the same keys.
- **Uncomment and populate both** Red Hat SSO production **and** stage entries:
  both external IdPs are configured in this variant, even though the selected
  Ask Red Hat egress gateway uses stage. Without their credentials the realm
  reconciliation/egress path cannot finish. If only one environment is available,
  deliberately remove the unused provider's entire override block (reindex if
  needed) and select the matching praxis egress environment file before install;
  do not disable the local Keycloak trust chain.

The read/exec gateways also need the **API CA**, not the ingress CA. Pre-create
the reference Secret on this fresh cluster:

```bash
oc config view --minify --raw --flatten \
  -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
  | base64 -d > "$PRIVATE/hub-api-ca.crt"
test -s "$PRIVATE/hub-api-ca.crt"
oc --certificate-authority="$PRIVATE/hub-api-ca.crt" \
  --insecure-skip-tls-verify=false get --raw=/version
oc create namespace praxis-proxy --dry-run=client -o yaml | oc apply -f -
oc -n praxis-proxy create secret generic praxis-spoke-hub-api-ca \
  --from-file=ca.crt="$PRIVATE/hub-api-ca.crt" --dry-run=client -o yaml | oc apply -f -
./pattern.sh make validate-origin
./pattern.sh make show         # inspect repo/revision and standalone variant
./pattern.sh make install      # installs framework and loads configured secrets
```

If the kubeconfig uses only system trust or insecure TLS, obtain/validate the
actual API signer chain through your cluster administrator instead of inventing
a CA or using `--insecure`. The authenticated `oc` check above must succeed
with certificate verification explicitly enabled.

If secrets need correcting after install, use `./pattern.sh make load-secrets`,
not repeated installation. Check Vault/ExternalSecrets, subscription CSVs and
resource conditions before advancing:

```bash
oc get csv -A
oc get externalsecrets -A
oc get keycloak,keycloakrealmimport -n keycloak-system
oc get applications.argoproj.io -A -o json | jq -r '
 .items[] | [.metadata.namespace,.metadata.name,
 ((.spec.sources // [.spec.source]) | map((.repoURL // "") + " " +
 (.path // .chart // "") + " @ " + (.targetRevision // "")) | join("; ")),
 (.status.sync.status // ""),(.status.health.status // "")] | @tsv'
```

Confirm parent and child Applications track the pushed branch/repository.
Discover their **actual names** from this listing; do not assume the control-plane
namespace or generated names. Use ArgoCD UI/CLI to refresh/sync the parent first,
then the affected children, and wait for Synced/Healthy **and** runtime checks.
The mao-a2a application intentionally has no workloads yet. The hub adapter can
be unready while its Kubernetes OIDC authentication is not enabled; do not wait
for full end-to-end health as a prerequisite to generating break-glass access.

## 3. Materialize and test break-glass access (before any OIDC edit)

Wait for `admin-break-glass-token` to have a populated token, then:

```bash
oc get secret admin-break-glass-token -n openshift-config -o json \
  | jq -e '.data.token | length > 0' >/dev/null
make admin-break-glass-kubeconfig
mv admin-break-glass.kubeconfig "$PRIVATE/admin-break-glass.kubeconfig"
export BREAK_GLASS="$PRIVATE/admin-break-glass.kubeconfig"
oc --kubeconfig="$BREAK_GLASS" whoami
oc --kubeconfig="$BREAK_GLASS" auth can-i '*' '*' --all-namespaces
oc --kubeconfig="$BREAK_GLASS" get nodes
```

Expected user: `system:serviceaccount:openshift-config:admin-break-glass`;
permission check: `yes`. Store the file securely outside the checkout with mode
600, back it up in your approved credential vault and test it in another terminal.
Keep it for recovery; do not delete the Secret/SA/binding during OIDC cutover.

## 4. Preflight, then deliberately switch OpenShift to native OIDC

Follow the [full OIDC preflight](../charts/all/keycloak-oidc/README.md#pre-flight-checklist-do-this-before-setting-openshiftoidcenabledtrue),
including **all** of these live gates:

- Break-glass credentials from step 3 still get nodes and have cluster-admin.
- Keycloak/realm Ready/Done; issuer discovery reachable with verified ingress TLS
  from the control-plane network, not just your laptop.
- `openshift-config/keycloak-oidc-ca` and `openshift-console-oidc` Secrets/ConfigMaps
  exist as appropriate; console client Secret key is `clientSecret`, and its value
  matches the registered client. The realm secrets reconciler succeeded.
- The Keycloak user `cluster-admin` exists in `cluster-admins`; retrieve its
  initial password securely from `keycloak-system/console-admin-user` (key
  `password`), change it on first login and verify group membership. This is a
  Keycloak admin user for the cluster console, not the old kubeadmin identity.
- Prepare/verify the live `openshift-console` client's redirect URI
  `https://<actual-console-route>/auth/callback` in Keycloak **before the cutover**.
  The PostSync reconciler also fixes it when enabled, but relying only on that
  hook can briefly break login after `Authentication` changes.
- Review a local Helm render with `openshiftOIDC.enabled=true`, applying the
  application's actual overrides. The provider must include `lightspeed-hub-a2a`
  **and** `praxis-spoke-hub`, plus platform cli/console audiences; `groups` must
  map with the `keycloak:` prefix. Server-side dry-run the Authentication manifest
  against this cluster; stop on unsupported fields/validation errors.

In **keycloak-oidc** change only `openshiftOIDC.enabled` from `"false"` to
`"true"`; keep `breakGlass.enabled="true"`. Commit and push separately:

```bash
$EDITOR "$VALUES"
git add "$VALUES"
git commit -m "config: enable native OIDC after verified break-glass preflight"
git push origin ocp-virt
# Use the independent credential for all further admin operations.
export KUBECONFIG="$BREAK_GLASS"
oc get authentication.config.openshift.io cluster -o yaml
oc get clusteroperators authentication kube-apiserver console
oc get nodes
```

Wait for parent → keycloak-oidc sync and reconciler completion, no related
Degraded conditions, and successful console login as the Keycloak admin. Retest
break-glass after the switch. Do **not** expect the old kubeadmin/OAuth `oc login`
flow to continue working once native OIDC replaces it. Keep a separate kubeconfig
for any OIDC user testing; do not overwrite the working recovery credential.

**Recovery:** if login breaks, use `$BREAK_GLASS` immediately:

```bash
oc --kubeconfig="$BREAK_GLASS" patch authentication.config.openshift.io cluster \
  --type=merge -p '{"spec":{"type":"","oidcProviders":null}}'
```

Pause reconciliation of the owning Applications if necessary so auto-sync cannot
undo the emergency patch. Immediately revert `openshiftOIDC.enabled` to `"false"`
in Git, commit/push, and verify the cluster retains its restored OAuth state.
Merely changing the flag to false does **not** explicitly restore Authentication:
the chart stops rendering it; the recovery patch restores the cluster's spec.
Do not delete `Authentication/cluster`, the realm or the break-glass resources.

## 5. Create the MAS blueprint through the private management API

First verify Keycloak is Ready, the `rca` import is Done, the secrets reconciler
Job completed, and the MAS API/worker and Praxis are ready. The Ask Red Hat
egress must also be ready if that agent is included.
If the realm import raced Keycloak, use the healer/recovery steps in the
[Keycloak README](../charts/all/keycloak-oidc/README.md#pre-flight-checklist-do-this-before-setting-openshiftoidcenabledtrue).
No old realm or Mongo blueprint data is reused.

In a separate terminal with the same administrative kubeconfig:

```bash
oc -n mao port-forward --address 127.0.0.1 svc/mas-api 8002:8002
```

In the working terminal (use the Vertex settings reviewed in step 1):

```bash
export MAS_API_URL=http://127.0.0.1:8002
export MAS_TOKEN=dev-token     # ONLY for this private development API
export LLM_PROVIDER=vertex
# Set VERTEX_PROJECT, VERTEX_LOCATION, VERTEX_MODEL to match the Hub values.
export HUB_ADAPTER_A2A_URL="https://$(oc -n praxis-proxy get route praxis-proxy -o jsonpath='{.spec.host}')/a2a"
export HUB_ADAPTER_TARGET_HEADER=X-Hub-Cluster
export HUB_ADAPTER_CLUSTERS=hub
export HUB_ADAPTER_HITL_MODE=ask
export ASK_REDHAT_EGRESS_URL=https://praxis-egress-ask-red-hat.praxis-proxy.svc:8443/api/ask/v1/a2a
./setup-mas-blueprint.sh --dry-run multi-cluster
./setup-mas-blueprint.sh multi-cluster
```

For a Hub-only deployment with no Ask Red Hat dependency, use these commands
**instead of** the two setup commands above (the same environment applies):

```bash
./setup-mas-blueprint.sh --dry-run --without-ask-redhat multi-cluster
./setup-mas-blueprint.sh --without-ask-redhat multi-cluster
```

This skips registration and agent-card lookup of the omitted agent; it does
not disable TLS verification or remove existing inventory/egress deployments.

Use **`multi-cluster` even for this single target**: it selects the orchestrator
with the Hub investigation node (and Ask Red Hat unless explicitly omitted).
`multi-cluster-hitl` adds an unrelated pre-orchestrator approval gate. The Hub
node must use the **Praxis public front door**, not the adapter's internal
Service, and keep its bearer empty to
forward the caller's Token A. MAS validates/fetches the agent cards when saving;
repair upstream CA/card failures instead of bypassing TLS.

Record the returned **Blueprint ID**; confirm it resolves:

```bash
export BLUEPRINT_ID='<returned blueprint_id>'
curl --fail --silent --show-error \
  -H "Authorization: Bearer $MAS_TOKEN" \
  "$MAS_API_URL/api/blueprints/available.blueprints.resolved.get?blueprintId=$BLUEPRINT_ID" \
  > "$PRIVATE/resolved-blueprint.json"
```

Inspect that response for the actual saved Hub/Ask Red Hat nodes, closed target
list and HITL settings; do not accept an error JSON as a successful resolution.
The script upserts same-named inventory resources and writes `/tmp/mas-blueprint.yaml`;
run it in an isolated/trusted shell with `umask 077`. Do not publish its logs.
Use the exact host and indexed principal overrides below, **never** dev-mode
authentication on inbound MAS A2A.

## 6. Discover ACME's subject, activate MAS A2A, commit and push

ACME's SPIFFE client authentication must work before you authorize its subject.
Mint through the deployed ACME workload and print **only selected claims**, not
the bearer token:

```bash
oc -n acme-agent exec deploy/acme-agent -- python -m acme_agent.mint_token \
  | python3 -c 'import base64,json,sys; p=sys.stdin.read().strip().split(".")[1]; c=json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4))); print(json.dumps({k:c.get(k) for k in ("iss","aud","azp","sub")},indent=2))'
```

Expect local Keycloak issuer, `aud` containing `mas-a2a`, `azp=acme-agent` and a
nonempty `sub`. Decoding is for discovery, not signature verification; compare
that subject with the `acme-agent` service-account user's ID in Keycloak admin.
It is **not** the client UUID, SPIFFE ID, username, or an old deployment's UUID.

Edit the **mao-a2a** application's `overrides` in `$VALUES`:

```yaml
- name: a2a.enabled
  value: "true"
- name: a2a.blueprintId
  value: "<returned blueprint_id>"
- name: a2a.allowedPrincipals[0]
  value: "<this realm's verified ACME sub>"
```

Preserve the configured new-cluster `a2a.publicBaseUrl`; ACME
`a2a.remoteAgents[0].endpoint` must be **identical** to it and the MAS A2A Route
origin. Do not use the management API Route. Keep the verified native OpenShift OIDC configuration from step 4, `identity.oidcVerifySsl=true`, audience `mas-a2a`, both UI token
debug/override flags off, and the dev API Route closed.

```bash
$EDITOR "$VALUES"
git diff --check
git add "$VALUES"
git commit -m "config: activate fresh MAS blueprint and ACME principal"
git push origin ocp-virt
```

Wait for the parent and mao-a2a child to converge, then inspect deployment logs,
readiness and its public agent card. MAS authorization must reject other subjects;
a public card or green readiness alone does not demonstrate that authorization.
Do not reuse this branch's cluster-specific activation values for another cluster.

## 7. Read-only gate, scoped remediation, then VM readiness

With OIDC healthy, verify adapter/gateway readiness and use a private ACME UI:

```bash
oc -n acme-agent port-forward --address 127.0.0.1 svc/acme-agent 8080:8080
# Browser: http://127.0.0.1:8080
```

Ask a Red Hat knowledge question, then: "Investigate pod health on cluster hub;
read-only, do not execute changes." In another terminal run
`bash scripts/monitor.sh` and inspect `oc -n lightspeed-hub get agenticruns`.
Confirm ACME → MAS → Praxis → Hub → read gateway → this API, not an old URL.
A completed knowledge answer is not evidence the investigation chain works.

For **approval-gated remediation**, create an isolated `remediation-e2e` namespace and
a disposable failing workload using [the remediation test procedure](A2A_REMEDIATION_E2E.md#6-create-the-disposable-workload-then-phase-d--enable-the-hub-path),
adapting every target from `mario-ipi` to **`hub`**. Do not run its brownfield
Keycloak migration or copy its old domains, UUIDs or broad settings. Keep
privileged ServiceAccounts/credentials out of this namespace. Then uncomment
exactly these existing **lightspeed-hub** overrides:

```yaml
- name: spokeExecutorRBAC.enabled
  value: "true"
- name: spokeExecutorRBAC.groups[0]
  value: keycloak:praxis-spoke-hub:writer
- name: spokeExecutorRBAC.namespaces[0]
  value: remediation-e2e
```

Commit/push this **separate** write opt-in and wait for parent/Hub sync. The
Keycloak `acme-remediation-hub` group and separate exec exchange/gateway already
exist from bootstrap; no realm re-import is needed. Grants are namespaced
RoleBindings, not a write ClusterRoleBinding. Do not grant access to
`openshift-cnv`, `lightspeed-hub` or other system/credential namespaces.
The default writer rules do **not** include VM APIs; installing virtualization
is separate from granting the agent permission to mutate guest VMs.

Test **reject first** (no Execution), then a fresh investigation and an explicit
approved option: Execution must use the `-exec` gateway/R_exec and be followed
by automatic read-only Verification. Check run/approval status, workload health
and that no writes escaped `remediation-e2e`. ACME uses a **shared service-account
identity**: approval is not attributable to a human. Keep its Route disabled;
only expose the UI after adding an authenticated, authorized access gate.

Finally run the [virtualization readiness checks and VM smoke test](../charts/all/openshift-virtualization-config/README.md#verify-readiness).
Require CSV Succeeded, HyperConverged Available/not Degraded, KVM-schedulable
nodes and usable storage/boot sources. Create a persistent-disk VM to validate
storage/import as well as runtime. A container-disk smoke VM alone does not prove
persistent storage works.

Final checklist: pushed/tracked revisions correct; relevant Applications synced;
ExternalSecrets Ready; console **and** break-glass usable; local Token A accepted
only for the authorized principal; knowledge and investigation paths successful;
rejection/approved Execution/Verification demonstrated; VM boot/storage tested.
This guide is an installation procedure, **not a claim that this cluster has
already been deployed or validated**.
