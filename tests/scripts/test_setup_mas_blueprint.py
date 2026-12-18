"""Offline blueprint-structure checks for setup-mas-blueprint.sh.

Uses the script's --dry-run mode (no MAS API calls, placeholder resource
RIDs) to validate the emitted blueprint.save JSON payload:

- default (no HUB_ADAPTER_A2A_URL): the post-Task-A non-investigation
  blueprint -- Ask Red Hat chain unchanged, no investigation node;
- hub-adapter mode: the hub_investigate node/step/branch added, pointing at
  the Praxis public route, with the exact-spelling header rule in the
  orchestrator prompt;
- hub-adapter mode + HUB_ADAPTER_CLUSTERS: the routing rule gains the
  enumerated closed list (only listed names, copied verbatim); without it,
  the script emits a notice that the adapter's fail-fast unknown-target
  message (its --allowed-targets flag) is the only spelling guard;
- default (no HUB_ADAPTER_A2A_URL): byte-identical to the pre-CLUSTERS
  blueprint;
- hub-only mode: no Ask Red Hat registration, prompt, or graph references,
  with the non-dry-run save path covered by a fake curl transport.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

SCRIPT = Path(__file__).resolve().parents[2] / "setup-mas-blueprint.sh"
HUB_URL = "https://praxis-proxy.apps.example.com/a2a"


def run_dry(blueprint_type="multi-cluster", options=(), **env):
    """Run the script in --dry-run; return the parsed blueprint dict.

    Also records the raw stdout on ``run_dry.last_stdout`` for notice
    (stderr/stdout banner) assertions.
    """
    proc = subprocess.run(
        [str(SCRIPT), "--dry-run", *options, blueprint_type],
        capture_output=True,
        text=True,
        env={**os.environ, "KUBECONFIG": "/nonexistent", **env},
        timeout=120,
    )
    assert proc.returncode == 0, f"dry-run failed:\n{proc.stderr}"
    run_dry.last_stdout = proc.stdout
    # The payload is the last JSON object printed ({"blueprintRaw": "..."}).
    lines = proc.stdout.splitlines()
    start = max(i for i, line in enumerate(lines) if line.startswith("{"))
    payload = json.loads("\n".join(lines[start:]))
    assert set(payload) == {"blueprintRaw"}, payload
    return yaml.safe_load(payload["blueprintRaw"])


run_dry.last_stdout = ""


class DefaultBlueprint(unittest.TestCase):
    """No HUB_ADAPTER_A2A_URL: byte-shape of the post-Task-A blueprint."""

    def setUp(self):
        self.bp = run_dry()

    def test_ask_red_hat_chain_unchanged(self):
        uids = [step["uid"] for step in self.bp["plan"]]
        self.assertEqual(
            uids, ["start", "orchestrate", "ask_red_hat", "finalize"]
        )
        ask = [n for n in self.bp["nodes"] if n["name"] == "Ask Red Hat"]
        self.assertEqual(len(ask), 1)
        self.assertEqual(
            ask[0]["config"]["base_url"],
            "https://access.stage.redhat.com/api/ask/v1/a2a",
        )
        # Execution-context credential, never a stored token.
        self.assertEqual(ask[0]["config"]["bearer_token"], "")

    def test_no_investigation_node(self):
        self.assertNotIn(
            "Hub Cluster Investigator", [n["name"] for n in self.bp["nodes"]]
        )
        for step in self.bp["plan"]:
            self.assertNotIn("hub_investigate", step.get("branches", {}))

    def test_graceful_degradation_wording(self):
        system_message = self._system_message()
        self.assertIn(
            "no cluster-investigation agent is currently available",
            system_message,
        )
        self.assertNotIn("X-Hub-Cluster", system_message)

    def test_default_byte_identical_regardless_of_clusters(self):
        # The default (no HUB_ADAPTER_A2A_URL) behavior is byte-identical:
        # HUB_ADAPTER_CLUSTERS alone must not change a single output byte.
        run_dry()
        without = run_dry.last_stdout
        run_dry(HUB_ADAPTER_CLUSTERS="east,west")
        self.assertEqual(without, run_dry.last_stdout)

    def _system_message(self):
        orch = [n for n in self.bp["nodes"] if n["type"] == "orchestrator_node"]
        self.assertEqual(len(orch), 1)
        return orch[0]["config"]["system_message"]


class HubAdapterBlueprint(unittest.TestCase):
    """HUB_ADAPTER_A2A_URL set: the investigation node is wired in."""

    def setUp(self):
        self.bp = run_dry(HUB_ADAPTER_A2A_URL=HUB_URL)

    def test_node_points_at_praxis_front_door(self):
        hub = [
            n for n in self.bp["nodes"] if n["name"] == "Hub Cluster Investigator"
        ]
        self.assertEqual(len(hub), 1)
        cfg = hub[0]["config"]
        self.assertEqual(cfg["base_url"], HUB_URL)
        # Token A is forwarded by MAS's credential machinery, not baked in.
        self.assertEqual(cfg["bearer_token"], "")

    def test_plan_and_branch_wiring(self):
        uids = [step["uid"] for step in self.bp["plan"]]
        self.assertEqual(
            uids,
            ["start", "orchestrate", "ask_red_hat", "hub_investigate", "finalize"],
        )
        orch = [s for s in self.bp["plan"] if s["uid"] == "orchestrate"][0]
        self.assertEqual(
            orch["branches"],
            {
                "ask_red_hat": "ask_red_hat",
                "hub_investigate": "hub_investigate",
                "finalize": "finalize",
            },
        )
        self.assertIn("hub_investigate", orch["after"])

    def test_ask_red_hat_still_present(self):
        ask = [n for n in self.bp["nodes"] if n["name"] == "Ask Red Hat"]
        self.assertEqual(len(ask), 1)

    def test_prompt_header_rule(self):
        system_message = next(
            n["config"]["system_message"]
            for n in self.bp["nodes"]
            if n["type"] == "orchestrator_node"
        )
        # Deterministic target handling: the target travels as the value of
        # the routing header inside the delegate_task data argument, with an
        # exact-spelling rule (known §4.2 deviation: the name is
        # model-spelled; mitigated by temperature 0 + this rule).
        self.assertIn('data={"headers": {"X-Hub-Cluster": "<cluster-id>"}}', system_message)
        self.assertIn('spelled EXACTLY "X-Hub-Cluster"', system_message)
        self.assertIn("Hub Cluster Investigator", system_message)
        self.assertNotIn(
            "no cluster-investigation agent is currently available",
            system_message,
        )

    def test_no_clusters_notice(self):
        # URL set, HUB_ADAPTER_CLUSTERS empty: the open wording stays, and
        # the script says out loud that the adapter's fail-fast
        # unknown-target message (its --allowed-targets flag) is the only
        # spelling guard.
        system_message = next(
            n["config"]["system_message"]
            for n in self.bp["nodes"]
            if n["type"] == "orchestrator_node"
        )
        self.assertIn(
            "registered identifier (for example api-<hostname>-6443)",
            system_message,
        )
        self.assertIn("HUB_ADAPTER_CLUSTERS is empty", run_dry.last_stdout)
        self.assertIn("--allowed-targets", run_dry.last_stdout)
        self.assertIn("only spelling guard", run_dry.last_stdout)
        self.assertNotIn(
            "closed list in the orchestrator prompt", run_dry.last_stdout
        )


class HubAdapterClosedClusters(unittest.TestCase):
    """HUB_ADAPTER_A2A_URL + HUB_ADAPTER_CLUSTERS: closed list in the prompt."""

    def setUp(self):
        self.bp = run_dry(
            HUB_ADAPTER_A2A_URL=HUB_URL, HUB_ADAPTER_CLUSTERS="east,west"
        )

    def _system_message(self):
        return next(
            n["config"]["system_message"]
            for n in self.bp["nodes"]
            if n["type"] == "orchestrator_node"
        )

    def test_prompt_enumerates_closed_list(self):
        system_message = self._system_message()
        self.assertIn(
            "complete list, there are no others: east, west", system_message
        )
        self.assertIn("Copy the chosen name VERBATIM", system_message)
        # The closed list replaces the open registered-identifier wording.
        self.assertNotIn(
            "registered identifier (for example api-<hostname>-6443)",
            system_message,
        )
        self.assertIn(
            "ask which of the listed clusters to investigate",
            system_message,
        )

    def test_header_rule_still_present(self):
        system_message = self._system_message()
        self.assertIn(
            'data={"headers": {"X-Hub-Cluster": "<cluster-id>"}}',
            system_message,
        )
        self.assertIn('spelled EXACTLY "X-Hub-Cluster"', system_message)

    def test_banner_lists_clusters_no_notice(self):
        self.assertIn(
            "Hub Adapter clusters: east, west (closed list in the orchestrator prompt)",
            run_dry.last_stdout,
        )
        self.assertNotIn("HUB_ADAPTER_CLUSTERS is empty", run_dry.last_stdout)

    def test_blueprint_shape_unchanged(self):
        # The list changes prompt wording only -- node/plan/branch wiring
        # is identical to plain hub-adapter mode.
        self.assertEqual(
            [s["uid"] for s in self.bp["plan"]],
            ["start", "orchestrate", "ask_red_hat", "hub_investigate", "finalize"],
        )
        hub = [
            n for n in self.bp["nodes"] if n["name"] == "Hub Cluster Investigator"
        ]
        self.assertEqual(len(hub), 1)
        self.assertEqual(hub[0]["config"]["base_url"], HUB_URL)
        self.assertEqual(hub[0]["config"]["bearer_token"], "")


class SimpleType(unittest.TestCase):
    """The simple blueprint has no orchestrator; the URL is ignored."""

    def test_simple_unchanged_with_url(self):
        with_url = run_dry("simple", HUB_ADAPTER_A2A_URL=HUB_URL)
        self.assertEqual(
            [n["name"] for n in with_url["nodes"]],
            ["User Question", "Ask Red Hat", "Final Answer"],
        )
        self.assertEqual(
            [s["uid"] for s in with_url["plan"]],
            ["start", "ask_red_hat", "end"],
        )


class EgressGatewayBlueprint(unittest.TestCase):
    """ASK_REDHAT_EGRESS_URL: the Ask Red Hat node calls the praxis-proxy egress
    gateway (docs/EXTERNAL_IDP_EGRESS.md) -- base_url only, no stored card, in
    the blueprint's inline node config of every blueprint type."""

    EGRESS = "https://praxis-egress-ask-red-hat.praxis-proxy.svc:8443/api/ask/v1/a2a"
    # Blank on purpose: the run must not depend on the caller's shell.
    CLEAN = {"HUB_ADAPTER_A2A_URL": "", "HUB_ADAPTER_CLUSTERS": "", "ASK_REDHAT_EGRESS_URL": ""}

    def _ask_node(self, blueprint):
        return next(n for n in blueprint["nodes"] if n["name"] == "Ask Red Hat")["config"]

    def test_egress_url_is_the_node_base_url(self):
        for blueprint_type in ("simple", "multi-cluster", "multi-cluster-hitl"):
            with self.subTest(blueprint_type=blueprint_type):
                cfg = self._ask_node(run_dry(blueprint_type, **{**self.CLEAN, "ASK_REDHAT_EGRESS_URL": self.EGRESS + "/"}))
                self.assertEqual(cfg["base_url"], self.EGRESS)  # trailing slash trimmed
                self.assertEqual(cfg["bearer_token"], "")
                self.assertNotIn("agent_card", cfg)  # the gateway serves the card

    def test_default_calls_ask_red_hat_directly(self):
        cfg = self._ask_node(run_dry("multi-cluster", **self.CLEAN))
        self.assertEqual(cfg["base_url"], "https://access.stage.redhat.com/api/ask/v1/a2a")


class HubOnlyBlueprint(unittest.TestCase):
    ENV = {
        "MAS_API_URL": "http://127.0.0.1:18002",
        "HUB_ADAPTER_A2A_URL": HUB_URL,
        "HUB_ADAPTER_CLUSTERS": "hub",
        "ASK_REDHAT_EGRESS_URL": "https://unreachable.example.com/a2a",
        "HUB_ADAPTER_HITL_MODE": "ask",
        "MAS_API_INSECURE_TLS": "false",
        "MAS_API_CA_BUNDLE": "",
    }

    def blueprint(self, blueprint_type="multi-cluster", **env):
        return run_dry(
            blueprint_type,
            options=("--without-ask-redhat",),
            **{**self.ENV, **env},
        )

    def test_no_ask_node_prompt_url_or_routing_references(self):
        bp = self.blueprint()
        raw = yaml.safe_dump(bp)
        for forbidden in ("Ask Red Hat", "ask_red_hat", "unreachable.example.com"):
            self.assertNotIn(forbidden, raw)
        self.assertEqual(
            [step["uid"] for step in bp["plan"]],
            ["start", "orchestrate", "hub_investigate", "finalize"],
        )
        router = next(step for step in bp["plan"] if step["uid"] == "orchestrate")
        self.assertEqual(router["after"], ["start", "hub_investigate"])
        self.assertEqual(
            router["branches"],
            {"hub_investigate": "hub_investigate", "finalize": "finalize"},
        )
        # No branch, dependency, or node reference may be left dangling.
        uids = {step["uid"] for step in bp["plan"]}
        rids = {node["rid"] for node in bp["nodes"]}
        for step in bp["plan"]:
            self.assertIn(step["node"], rids)
            after = step.get("after", [])
            if isinstance(after, str):
                after = [after]
            self.assertTrue(set(after) <= uids)
            self.assertTrue(set(step.get("branches", {}).values()) <= uids)

    def test_hub_security_routing_approval_and_external_refs_preserved(self):
        bp = self.blueprint(HUB_ADAPTER_TARGET_HEADER="X-Test-Cluster")
        hub = next(node for node in bp["nodes"] if node["type"] == "a2a_agent_node")
        self.assertEqual(hub["config"]["base_url"], HUB_URL)
        self.assertIs(hub["config"]["verify_ssl"], True)
        self.assertEqual(hub["config"]["bearer_token"], "")
        self.assertEqual(hub["config"]["hitl_mode"], "ask")
        orch = next(node for node in bp["nodes"] if node["type"] == "orchestrator_node")
        self.assertEqual(orch["config"]["llm"], "$ref:dryrun-llm-rid")
        prompt = orch["config"]["system_message"]
        self.assertIn('data={"headers": {"X-Test-Cluster": "<cluster-id>"}}', prompt)
        self.assertIn("complete list, there are no others: hub", prompt)
        self.assertIn("until a human approves", prompt)
        self.assertEqual(bp["conditions"][0]["rid"], "$ref:dryrun-router-condition-rid")

    def test_hub_only_has_separate_router_name(self):
        bp = self.blueprint()
        orch = next(node for node in bp["nodes"] if node["type"] == "orchestrator_node")
        self.assertEqual(orch["name"], "Hub-Only Cluster Router")
        self.assertNotIn("Multi-Cluster Router", [node["name"] for node in bp["nodes"]])

    def test_hitl_gate_remains_optional_and_wired(self):
        bp = self.blueprint("multi-cluster-hitl")
        router = next(step for step in bp["plan"] if step["uid"] == "orchestrate")
        self.assertEqual(router["after"], ["hitl_gate", "hub_investigate"])
        self.assertIn("hitl_gate", [step["uid"] for step in bp["plan"]])
        self.assertNotIn("Ask Red Hat", yaml.safe_dump(bp))

    def test_invalid_modes_fail_before_any_api_calls(self):
        for blueprint_type, hub_url in (("simple", HUB_URL), ("multi-cluster", "")):
            with self.subTest(blueprint_type=blueprint_type, hub_url=hub_url):
                proc = subprocess.run(
                    [str(SCRIPT), "--without-ask-redhat", blueprint_type],
                    capture_output=True, text=True, timeout=10,
                    env={**os.environ, **self.ENV, "HUB_ADAPTER_A2A_URL": hub_url},
                )
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn("requires an orchestrated blueprint and HUB_ADAPTER_A2A_URL", proc.stderr)
                self.assertNotIn("Testing MAS API connectivity", proc.stdout)

    def test_live_path_skips_ask_inventory_and_saves_hub_only_blueprint(self):
        # Fake only curl: exercise the real non-dry-run registration/save path.
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            trace = directory / "requests.jsonl"
            curl = directory / "curl"
            curl.write_text(f"#!{sys.executable}\n" + r"""
import json
import os
from pathlib import Path
import sys
args = sys.argv[1:]
url = next(arg for arg in args if arg.startswith("http"))
data = None
for flag in ("--data-binary", "-d"):
    if flag in args:
        value = args[args.index(flag) + 1]
        data = json.loads(sys.stdin.read() if value == "@-" else value)
with Path(os.environ["MAS_TEST_TRACE"]).open("a") as output:
    output.write(json.dumps({"url": url, "data": data, "insecure": "--insecure" in args}) + "\n")
if url.endswith("/api/health/"):
    print(json.dumps({"status": "ok"}))
elif url.endswith("/api/resources/resource.save"):
    print(json.dumps({"rid": "test-" + data["name"].replace(" ", "-")}))
elif url.endswith("/api/blueprints/blueprint.save"):
    print(json.dumps({"blueprint_id": "test-hub-only-blueprint"}))
else:
    sys.exit("Unexpected request: " + url)
""")
            curl.chmod(0o700)
            proc = subprocess.run(
                [str(SCRIPT), "multi-cluster", "--without-ask-redhat"],
                capture_output=True, text=True, timeout=30,
                env={
                    **os.environ, **self.ENV,
                    "PATH": str(directory) + os.pathsep + os.environ["PATH"],
                    "MAS_TEST_TRACE": str(trace), "MAS_TOKEN": "dev-token",
                    "LLM_PROVIDER": "vertex", "VERTEX_PROJECT": "test-project",
                },
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            calls = [json.loads(line) for line in trace.read_text().splitlines()]
            self.assertEqual(len(calls), 6)  # health, LLM, router, condition, hub, save
            self.assertFalse(any(call["insecure"] for call in calls))
            resources = [call["data"] for call in calls if call["url"].endswith("resource.save")]
            self.assertNotIn("Ask Red Hat", [resource["name"] for resource in resources])
            router = next(resource for resource in resources if resource["type"] == "orchestrator_node")
            self.assertEqual(router["name"], "Hub-Only Cluster Router")
            self.assertNotIn("Ask Red Hat", router["config"]["system_message"])
            hub = next(resource for resource in resources if resource["type"] == "a2a_agent_node")
            self.assertEqual(hub["config"]["base_url"], HUB_URL)
            self.assertIs(hub["config"]["verify_ssl"], True)
            self.assertEqual(hub["config"]["bearer_token"], "")
            self.assertEqual(hub["config"]["hitl_mode"], "ask")
            saved = yaml.safe_load(calls[-1]["data"]["blueprintRaw"])
            self.assertNotIn("Ask Red Hat", yaml.safe_dump(saved))
            self.assertIn("Blueprint ID: test-hub-only-blueprint", proc.stdout)


if __name__ == "__main__":
    unittest.main()
