"""Exercise standalone Application overrides, not just the chart defaults."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[2]
VARIANT = ROOT / "variants/standalone/values-standalone.yaml"
DOMAIN = "ocp.gxndn.sandbox393.opentlc.com"
API = f"https://api.{DOMAIN}:6443"
ISSUER = f"https://keycloak.apps.{DOMAIN}/realms/rca"
MAS_URL = f"https://mao-a2a-mas-a2a-mao.apps.{DOMAIN}"


@pytest.fixture
def variant():
    return yaml.safe_load(VARIANT.read_text())


def overrides(variant, name):
    return {
        item["name"]: item["value"]
        for item in variant["clusterGroup"]["applications"][name]["overrides"]
    }


def render(variant, name, **changes):
    if shutil.which("helm") is None:
        pytest.skip("helm is required to render chart")
    app = variant["clusterGroup"]["applications"][name]
    command = [
        "helm", "template", name, str(ROOT / app["path"]),
        "--namespace", app["namespace"], "-f", str(ROOT / "values-global.yaml"),
        "-f", str(VARIANT),
    ]
    for path in app.get("extraValueFiles", []):
        command.extend(["-f", str(ROOT / path.lstrip("/"))])
    # clustergroup emits ordinary Argo Helm parameters, not forceString=true.
    # In particular --set-string enabled=false would incorrectly turn a
    # disabled feature into a truthy string in templates using `if enabled`.
    for key, value in (overrides(variant, name) | changes).items():
        escaped = str(value).replace(",", "\\,")
        command.extend(["--set", f"{key}={escaped}"])
    result = subprocess.run(command, check=True, capture_output=True, text=True)
    return [doc for doc in yaml.safe_load_all(result.stdout) if doc]


def test_new_cluster_has_no_old_targets_or_live_identity_ids(variant):
    assert variant["global"]["clusterBaseDomain"] == DOMAIN
    text = VARIANT.read_text()
    for stale in (
        "bm-cluster.e2e.bos.redhat.com", "api.mario-ipi.", "praxis-spoke-mario-ipi",
        "186d47a6-b956-4c51-8546-5d40e3fe4e11",
        "bae292cb-d792-4bb1-a1b4-8e18fbaad924",
    ):
        assert stale not in text
    assert overrides(variant, "praxis-proxy")["spokeGateways.hub.remoteAPIServer"] == API
    assert overrides(variant, "mao-a2a")["a2a.publicBaseUrl"] == MAS_URL
    assert overrides(variant, "acme-agent")["a2a.remoteAgents[0].endpoint"] == MAS_URL


def test_bootstrap_preserves_login_and_still_creates_recovery_identity(variant):
    docs = render(variant, "keycloak-oidc")
    assert not any(doc["kind"] == "Authentication" for doc in docs)
    recovery = next(
        doc for doc in docs
        if doc["kind"] == "ServiceAccount" and doc["metadata"]["name"] == "admin-break-glass"
    )
    assert recovery["metadata"]["namespace"] == "openshift-config"
    binding = next(
        doc for doc in docs
        if doc["kind"] == "ClusterRoleBinding"
        and doc["metadata"]["name"] == "admin-break-glass-cluster-admin"
    )
    assert binding["roleRef"]["name"] == "cluster-admin"
    secret = next(
        doc for doc in docs
        if doc["kind"] == "Secret" and doc["metadata"]["name"] == "admin-break-glass-token"
    )
    assert secret["type"] == "kubernetes.io/service-account-token"
    realm = next(doc["spec"]["realm"] for doc in docs if doc["kind"] == "KeycloakRealmImport")
    clients = {client["clientId"] for client in realm["clients"]}
    assert {"acme-agent", "lightspeed-hub-a2a", "praxis-spoke-hub"} <= clients
    assert "praxis-spoke-mario-ipi" not in clients
    groups = {group["name"]: group for group in realm["groups"]}
    assert groups["acme-remediation-hub"]["clientRoles"] == {
        "lightspeed-hub-a2a": ["agenticrun-approver"],
        "praxis-spoke-hub": ["writer"],
    }


def test_explicit_oidc_cutover_trusts_both_hub_hops_and_keeps_break_glass(variant):
    docs = render(variant, "keycloak-oidc", **{"openshiftOIDC.enabled": "true"})
    auth = next(doc for doc in docs if doc["kind"] == "Authentication")
    assert auth["spec"]["type"] == "OIDC"
    provider = auth["spec"]["oidcProviders"][0]
    assert provider["issuer"]["issuerURL"] == ISSUER
    assert set(provider["issuer"]["audiences"]) == {
        "openshift-cli", "openshift-console", "lightspeed-hub-a2a", "praxis-spoke-hub",
    }
    assert provider["claimMappings"]["groups"] == {"claim": "groups", "prefix": "keycloak:"}
    assert any(doc["kind"] == "ServiceAccount" and doc["metadata"]["name"] == "admin-break-glass" for doc in docs)


def test_mas_stays_dormant_until_new_inventory_and_subject_are_configured(variant):
    assert overrides(variant, "mao-a2a")["a2a.blueprintId"] == ""
    assert not any(key.startswith("a2a.allowedPrincipals[") for key in overrides(variant, "mao-a2a"))
    assert render(variant, "mao-a2a") == []
    docs = render(variant, "mao-a2a", **{
        "a2a.enabled": "true",
        "a2a.blueprintId": "test-fresh-blueprint",
        "a2a.allowedPrincipals[0]": "test-fresh-acme-sub",
    })
    assert any(doc["kind"] == "Deployment" for doc in docs)
    route = next(doc for doc in docs if doc["kind"] == "Route")
    # Default Route host is assigned by OpenShift from this name + namespace.
    assert route["metadata"]["name"] == "mao-a2a-mas-a2a"
    assert variant["clusterGroup"]["applications"]["mao-a2a"]["namespace"] == "mao"
    assert ISSUER in yaml.safe_dump(docs)
    assert MAS_URL in yaml.safe_dump(docs)


def test_private_ui_and_management_api_have_no_public_routes(variant):
    for name in ("acme-agent", "mao-api"):
        assert not any(doc["kind"] == "Route" for doc in render(variant, name))


def test_praxis_only_proxies_to_new_hub_api_with_tls_verification(variant):
    docs = render(variant, "praxis-proxy")
    assert any(doc["kind"] == "Route" for doc in docs)
    deployments = {doc["metadata"]["name"] for doc in docs if doc["kind"] == "Deployment"}
    assert {name for name in deployments if name.startswith("praxis-spoke-")} == {
        "praxis-spoke-hub", "praxis-spoke-hub-exec",
    }
    for mode in ("praxis-spoke-hub", "praxis-spoke-hub-exec"):
        config = next(doc for doc in docs if doc["kind"] == "ConfigMap" and doc["metadata"]["name"] == mode)
        proxy = yaml.safe_load(config["data"]["praxis.yaml"])
        upstream = proxy["filter_chains"][0]["filters"][-1]["clusters"][0]
        assert upstream["endpoints"] == [API.removeprefix("https://")]
        assert upstream["tls"]["verify"] is True
        assert upstream["tls"]["sni"] == f"api.{DOMAIN}"
    assert ISSUER in yaml.safe_dump(docs)
    text = yaml.safe_dump(docs)
    assert "praxis-spoke-hub-api-ca" in text
    assert "api.mario-ipi." not in text


def test_single_target_lists_and_no_implicit_workload_write_grant(variant):
    keycloak = overrides(variant, "keycloak-oidc")
    hub = overrides(variant, "lightspeed-hub")
    for prefix in (
        "keycloak.spokeGatewayExchanger.spokeAudiences[",
        "keycloak.spokeGatewayExecExchanger.spokeAudiences[",
        "keycloak.exchangeRoles.remediation.spokeAudiences[",
    ):
        assert [value for key, value in keycloak.items() if key.startswith(prefix)] == ["praxis-spoke-hub"]
    assert [value for key, value in hub.items() if key.startswith("adapter.allowedTargets[")] == ["hub"]
    assert [value for key, value in hub.items() if key.startswith("admissionPolicy.allowTargets.")] == ["hub"]
    docs = render(variant, "lightspeed-hub")
    assert not any(doc["metadata"]["name"].endswith("-spoke-executor") for doc in docs)
    enabled = render(variant, "lightspeed-hub", **{
        "spokeExecutorRBAC.enabled": "true",
        "spokeExecutorRBAC.groups[0]": "keycloak:praxis-spoke-hub:writer",
        "spokeExecutorRBAC.namespaces[0]": "remediation-e2e",
    })
    bindings = [doc for doc in enabled if doc["metadata"]["name"].endswith("-spoke-executor")]
    assert {doc["kind"] for doc in bindings} == {"ClusterRole", "RoleBinding"}
    grant = next(doc for doc in bindings if doc["kind"] == "RoleBinding")
    assert grant["metadata"]["namespace"] == "remediation-e2e"
    assert grant["subjects"][0]["name"] == "keycloak:praxis-spoke-hub:writer"
