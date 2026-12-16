"""Render and variant-wiring checks for the OpenShift Virtualization platform."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[2]
CHART = ROOT / "charts/all/openshift-virtualization-config"
VARIANT = ROOT / "variants/standalone/values-standalone.yaml"
NAMESPACE = "openshift-cnv"


@pytest.fixture
def cluster_group():
    return yaml.safe_load(VARIANT.read_text())["clusterGroup"]


def render(tmp_path, values=None, *, variant=False, check=True):
    if shutil.which("helm") is None:
        pytest.skip("helm is required to render chart")
    command = [
        "helm", "template", "openshift-virtualization-config", str(CHART),
        "--namespace", NAMESPACE,
    ]
    if variant:
        command.extend(["-f", str(ROOT / "values-global.yaml"), "-f", str(VARIANT)])
    if values is not None:
        overrides = tmp_path / "values.yaml"
        overrides.write_text(yaml.safe_dump(values))
        command.extend(["-f", str(overrides)])
    return subprocess.run(command, capture_output=True, text=True, check=check)


def resources(stdout):
    return [doc for doc in yaml.safe_load_all(stdout) if doc]


def test_namespace_has_scoped_operator_group_and_monitoring(cluster_group):
    namespace = cluster_group["namespaces"][NAMESPACE]
    assert namespace["operatorGroup"] is True
    assert namespace["targetNamespaces"] == [NAMESPACE]
    assert namespace["labels"]["openshift.io/cluster-monitoring"] == "true"
    assert set(namespace["annotations"]["argocd.argoproj.io/sync-options"].split(",")) == {
        "Prune=confirm", "Delete=confirm",
    }


def test_supported_operator_subscription_is_automatic(cluster_group):
    subscription = cluster_group["subscriptions"]["openshift-virtualization"]
    assert subscription == {
        "name": "kubevirt-hyperconverged",
        "namespace": NAMESPACE,
        "channel": "stable",
        "source": "redhat-operators",
        "sourceNamespace": "openshift-marketplace",
        "installPlanApproval": "Automatic",
    }
    assert sum(
        sub["name"] == "kubevirt-hyperconverged"
        for sub in cluster_group["subscriptions"].values()
    ) == 1


def test_configuration_application_is_wired_to_local_chart(cluster_group):
    application = cluster_group["applications"]["openshift-virtualization-config"]
    assert application["name"] == "openshift-virtualization-config"
    assert application["namespace"] == NAMESPACE
    assert application["argoProject"] in cluster_group["argoProjects"]
    assert ROOT / application["path"] == CHART
    assert (CHART / "Chart.yaml").is_file()
    assert "chart" not in application
    assert "repoURL" not in application


@pytest.mark.parametrize("variant", [False, True])
def test_default_render_activates_operand_without_managing_its_children(tmp_path, variant):
    docs = resources(render(tmp_path, variant=variant).stdout)
    assert len(docs) == 1
    hco = docs[0]
    assert hco["apiVersion"] == "hco.kubevirt.io/v1beta1"
    assert hco["kind"] == "HyperConverged"
    assert hco["metadata"]["name"] == "kubevirt-hyperconverged"
    assert hco["metadata"]["namespace"] == NAMESPACE
    assert hco["spec"] == {}
    assert set(hco["metadata"]["annotations"]["argocd.argoproj.io/sync-options"].split(",")) == {
        "SkipDryRunOnMissingResource=true", "Prune=confirm", "Delete=confirm",
    }


def test_hyperconverged_spec_accepts_cluster_specific_placement(tmp_path):
    spec = {
        "infra": {"nodePlacement": {"nodeSelector": {"node-role.kubernetes.io/worker": ""}}},
        "workloads": {"nodePlacement": {"nodeSelector": {"virtualization": "enabled"}}},
    }
    docs = resources(render(tmp_path, {"hyperconverged": {"spec": spec}}).stdout)
    assert docs[0]["spec"] == spec


@pytest.mark.parametrize("spec", ["invalid", [], None])
def test_invalid_spec_type_fails_before_applying(tmp_path, spec):
    result = render(tmp_path, {"hyperconverged": {"spec": spec}}, check=False)
    assert result.returncode != 0
    assert "spec" in result.stderr


def test_smoke_vm_uses_only_container_disk_and_default_pod_network():
    """Keep the documented VM example usable without an optional network/CSI stack."""
    readme = (CHART / "README.md").read_text()
    manifest = readme.split("<<EOF_VM\n", 1)[1].split("\nEOF_VM", 1)[0]
    vm = yaml.safe_load(manifest)
    assert vm["apiVersion"] == "kubevirt.io/v1"
    assert vm["kind"] == "VirtualMachine"
    assert vm["spec"]["runStrategy"] == "Always"
    spec = vm["spec"]["template"]["spec"]
    assert spec["networks"] == [{"name": "default", "pod": {}}]
    assert spec["domain"]["devices"]["interfaces"] == [
        {"name": "default", "masquerade": {}}
    ]
    assert spec["volumes"] == [
        {"name": "rootdisk", "containerDisk": {"image": "${VM_DISK_IMAGE}"}}
    ]
    assert spec["domain"]["devices"]["disks"][0]["name"] == spec["volumes"][0]["name"]
