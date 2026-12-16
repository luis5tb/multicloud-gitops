# OpenShift Virtualization

The active `standalone` variant installs the VM platform alongside the existing
RCA/remediation applications. It does **not** create guest VMs or change the
agent's authorization to manage VMs.

## What is deployed

- `openshift-cnv`, with cluster monitoring enabled and an OperatorGroup targeting
  that namespace.
- The `kubevirt-hyperconverged` OLM Subscription from `redhat-operators` in
  `openshift-marketplace`, on the `stable` channel with automatic approval.
  The catalog selects the virtualization release compatible with the cluster;
  no `startingCSV` from a different OpenShift release is pinned.
- This chart's `hco.kubevirt.io/v1beta1` `HyperConverged` resource, named
  `kubevirt-hyperconverged`. Installing the Subscription alone is not enough:
  this resource activates the operator-managed KubeVirt VM runtime, CDI disk
  import/upload services, networking components, VM templates and console
  integration.

The existing hub/spoke example variants are unchanged. Install or update the
pattern normally after pushing this branch and ensuring the Pattern tracks it:

```bash
./pattern.sh make install
```

The operator's CRD is installed asynchronously by OLM. The HyperConverged resource
uses `SkipDryRunOnMissingResource=true`; an initial apply can still fail before
the CRD exists. The clustergroup-generated Application uses automatic sync with
retries (20 by default), so it retries once OLM supplies the API. If installation
fails, inspect the Subscription/InstallPlan/CSV rather than repeatedly deleting
the Application. Skipping dry-run does not itself wait for operator readiness.

## Cluster prerequisites

- A supported OpenShift cluster and cluster-admin access for installation.
  Confirm `kubevirt-hyperconverged` is available in its Red Hat operator catalog.
- Workers with supported CPUs and hardware virtualization enabled (for example
  Intel VT-x or AMD-V on x86), sufficient CPU/memory for the platform **and**
  guests, and accessible KVM devices. This chart does not enable software
  emulation or provision/resize machines. Do not assume ordinary cloud VM
  workers support production virtualization; use a supported platform and node
  type for your OpenShift release.
- OpenShift-supported persistent storage for persistent guest disks. Configure
  one suitable cluster-default or virtualization-default StorageClass. CDI
  boot-source imports need a default class; a virtualization-specific default
  takes precedence. Without storage, the operator can install but normal
  persistent-disk VM creation/imports will not be ready.
- Registry access for operator, operand and guest disk images (or correctly
  configured disconnected mirrors). Automatic boot-image imports also need
  access to their image sources and available storage capacity.

Inspect the catalog and storage before deployment:

```bash
oc get packagemanifest kubevirt-hyperconverged -n openshift-marketplace \
  -o jsonpath='{.status.defaultChannel}{"\n"}{.status.channels[*].name}{"\n"}'
oc get storageclass
```

If needed, mark an **existing**, suitable class as the virtualization default.
First remove that annotation from any other virtualization-default class; leave
the general cluster default alone if other workloads depend on it:

```bash
oc annotate storageclass <existing-vm-storage-class> \
  storageclass.kubevirt.io/is-default-virt-class=true --overwrite
```

This chart deliberately does not install a storage backend, invent storage
profiles, or overwrite existing StorageClasses. Manage those through the
cluster's storage GitOps configuration. Use shared RWX-capable storage when
required for disk-backed live migration; RWO storage can support ordinary VMs
but does not by itself provide live migration. Snapshot support additionally
requires a compatible CSI driver and VolumeSnapshotClass.

The default pod network with a masquerade interface is enough to launch a VM
(the smoke test below uses it). An additional NMState operator, bridge mappings,
NetworkAttachmentDefinitions, SR-IOV operators or dedicated storage operators
are **not** required for that baseline. Add them separately only if the desired
secondary networks or storage backend need them.

## Configuration and lifecycle

The chart defaults to `hyperconverged.spec: {}` and otherwise leaves operand
configuration to the supported operator defaults. Put cluster-specific settings
on the `openshift-virtualization-config` Application in
`variants/standalone/values-standalone.yaml`, for example:

```yaml
overrides:
  - name: hyperconverged.spec.workloads.nodePlacement.nodeSelector.node-role\.kubernetes\.io/worker
    value: ""
```

Only set fields supported by your installed HyperConverged CRD. Do not manage
operator-owned KubeVirt/CDI/SSP resources separately. This chart does not require
Vault secrets or additional user-facing cluster-admin grants. Existing user
permissions still control who can create/manage VMs in each workload namespace.

The HyperConverged resource and the `openshift-cnv` namespace use ArgoCD
`Prune=confirm,Delete=confirm` annotations. Removing configuration or deleting an
Application must not silently uninstall the virtualization platform or erase
its namespace. Treat teardown as an explicit administrative operation: inspect
VMs and persistent disks, follow the supported uninstall procedure, and approve
ArgoCD deletion only when intended. These annotations are not a backup mechanism
and do not protect against a direct `oc delete`.

## Verify readiness

```bash
oc get subscription,installplan,csv -n openshift-cnv
oc wait --for=create crd/hyperconvergeds.hco.kubevirt.io --timeout=10m
oc wait --for=condition=Established \
  crd/hyperconvergeds.hco.kubevirt.io --timeout=10m
oc wait -n openshift-cnv --for=create \
  hyperconverged/kubevirt-hyperconverged --timeout=10m
oc wait -n openshift-cnv --for=condition=Available \
  hyperconverged/kubevirt-hyperconverged --timeout=15m
oc get hyperconverged kubevirt-hyperconverged -n openshift-cnv \
  -o jsonpath='{range .status.conditions[*]}{.type}{"="}{.status}{"\n"}{end}'
oc get kubevirt,cdi -A
oc get pods -n openshift-cnv
oc get nodes -l kubevirt.io/schedulable=true
oc get storageprofile
oc get dataimportcron,datasource -n openshift-virtualization-os-images
```

The CSV should be `Succeeded`, HyperConverged should report `Available=True`,
`Progressing=False` and `Degraded=False`, and VM-capable nodes should be
schedulable. Inspect PVCs/DataVolumes in `openshift-virtualization-os-images` if
boot-source imports are pending. An ArgoCD `Synced` result alone is not proof
that workers, boot images or persistent storage are VM-ready.

After these checks, use **Virtualization** in the OpenShift console to create a
persistent-disk VM from an available boot source, choosing an appropriate
StorageClass. This checks the disk-provisioning/import path as well as the VM
runtime.

### Optional ephemeral VM smoke test

This checks KVM scheduling and VM launch on the default pod network without
requiring a PVC or imported boot source. It does **not** validate persistent
storage, snapshots, live migration or successful guest OS boot. Set
`VM_DISK_IMAGE` to an approved bootable KubeVirt container-disk image compatible
with the workers' architecture, preferably pinned by digest. No image or VM is
deployed by the pattern itself.

```bash
: "${VM_DISK_IMAGE:?Set VM_DISK_IMAGE to a bootable container-disk image}"
oc create namespace virtualization-smoke --dry-run=client -o yaml | oc apply -f -
oc apply -n virtualization-smoke -f - <<EOF_VM
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: virtualization-smoke
spec:
  runStrategy: Always
  template:
    spec:
      domain:
        resources:
          requests:
            memory: 1Gi
        devices:
          disks:
            - name: rootdisk
              disk:
                bus: virtio
          interfaces:
            - name: default
              masquerade: {}
      networks:
        - name: default
          pod: {}
      volumes:
        - name: rootdisk
          containerDisk:
            image: ${VM_DISK_IMAGE}
EOF_VM
oc wait -n virtualization-smoke --for=create \
  vmi/virtualization-smoke --timeout=5m
oc wait -n virtualization-smoke --for=condition=Ready \
  vmi/virtualization-smoke --timeout=5m
oc get vm,vmi,pods -n virtualization-smoke
# After testing, remove only the dedicated smoke-test namespace:
oc delete namespace virtualization-smoke
```

## Local checks

```bash
helm lint charts/all/openshift-virtualization-config
helm template openshift-virtualization-config \
  charts/all/openshift-virtualization-config --namespace openshift-cnv
python3 -m pytest tests/chart/test_openshift_virtualization_chart.py -q
```

## Upstream references

- [Red Hat OpenShift installation manifests](https://github.com/openshift/openshift-docs/blob/enterprise-4.20/modules/virt-subscribing-cli.adoc)
- [Deploying the HyperConverged operand](https://github.com/openshift/openshift-docs/blob/enterprise-4.20/modules/virt-deploying-operator-cli.adoc)
- [CPU requirements](https://github.com/openshift/openshift-docs/blob/enterprise-4.20/modules/virt-cpu-requirements.adoc)
- [Storage requirements](https://github.com/openshift/openshift-docs/blob/enterprise-4.20/modules/virt-storage-requirements.adoc)
- [Virtualization-default storage class](https://github.com/openshift/openshift-docs/blob/enterprise-4.20/modules/virt-configuring-default-and-virt-default-storage-class.adoc)

These references establish the manifest conventions, not a promise that this
branch was tested on a live OpenShift 4.20 cluster. Consult the support matrix
and API for your cluster's OpenShift/Virtualization release before installation.
