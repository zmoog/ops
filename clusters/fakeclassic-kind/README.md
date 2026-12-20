# fakeclassic-kind

Single-node Kind cluster on `fakeclassic`. It has its own Argo CD root app and does not reconcile the Pi's `homelab-kind` profile. The infrastructure includes External Secrets, the Azure Key Vault store, and the OpenTelemetry gateway and node agent. Personal workloads are cut over individually; the Pi and this cluster must not run the same poller, scheduled job, or bot at the same time.

## Bootstrap and recover

1. Install Docker Engine, Kind **v0.33.0**, and `kubectl` **v1.37.0** from their verified releases. Enable the system Docker service at boot. The node image is pinned by digest in `kind-config.yaml`.
2. Create the cluster with the config below. Use an account authorized for Docker; if running Kind via `sudo`, install the admin kubeconfig with mode `0600` for the intended operator rather than granting Docker access just to run `kubectl`.

   ```bash
   kind create cluster --name fakeclassic-kind \
     --config clusters/fakeclassic-kind/kind-config.yaml \
     --kubeconfig "$HOME/.kube/fakeclassic-kind" --wait 120s
   docker update --restart unless-stopped fakeclassic-kind-control-plane
   export KUBECONFIG="$HOME/.kube/fakeclassic-kind"
   ```

3. Install the pinned Argo CD release, **v3.6.7**, before applying the root app. The API binds to host loopback only; use an SSH tunnel or run `kubectl` on the host. Argo CD and OTLP also stay private. No ingress or public NodePorts are needed.

   ```bash
   kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
   kubectl apply --server-side -n argocd \
     -f https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.7/manifests/install.yaml
   ```

4. Provision the following bootstrap secrets out of band from the approved credential source. Never save a populated secret manifest to Git. When restoring from an existing cluster, use a protected pipe rather than printing secret data or writing temporary manifests.

   | Namespace | Secret | Keys |
   | --- | --- | --- |
   | `external-secrets` | `azure-sp-secret` | `client-id`, `client-secret` |
   | `observability` | `otel-backend` | `OTEL_BACKEND_OTLP_ENDPOINT`, `OTEL_BACKEND_OTLP_AUTH_HEADER` |
   | `home-telemetry` | `home-telemetry-collector-secrets` | [Receiver and Elastic credentials](../../apps/home-telemetry-collector/README.md), including the configured ZCS installations |

5. On `fakeclassic`, bootstrap trust for the kubelet's serving CA, then apply the root app with the approved profile on `main`:

   ```bash
   bash clusters/fakeclassic-kind/bootstrap-kubelet-ca.sh
   kubectl --context kind-fakeclassic-kind apply \
     -f clusters/fakeclassic-kind/root-app.yaml
   kubectl --context kind-fakeclassic-kind -n argocd get applications
   ```

   After the External Secrets CRDs and webhook are ready, check that `ClusterSecretStore/azure-kv` is Ready. If it failed to sync while the CRD was installing, refresh and sync the secret-store app again.

## Home telemetry handoff

The home collector writes to the existing Elastic datasets. It shares the Pi's receiver settings; each cluster's Argo application declares its own replica count. Before raising the destination count to one, verify the Pi Deployment is at zero and no collector pod is left. For rollback, scale the destination to zero in Git, wait for the pod to exit, then set the Pi count back to one in a separate Git change. Verify fresh Shelly/heating data and the other feeds at their expected cadence.

## IFQ handoff

The `ifq` CronJob runs at **05:00 UTC**. The destination uses External Secrets to recreate `ifq-job-secrets` from `azure-kv`. Before activating it, verify the Pi CronJob is suspended and has no active or retrying Jobs. Change only one schedule at a time, outside the scheduled window. On rollback, suspend the destination first and check whether it already delivered today's PDF; unsuspending a CronJob can start missed runs. Verify the first scheduled Job and the matching Dropbox output before retiring the Pi schedule.

## Observability and acceptance

The single OTel gateway exports cluster object metrics, collector metrics, and OTLP metrics/logs/traces to the existing off-host Elastic endpoint. The node DaemonSet forwards pod logs and kubelet CPU and memory metrics (`/metrics/resource`) to the gateway. It uses its service account, validates the kubelet certificate's node DNS name, and trusts the CA captured on the local Docker bridge. Re-run the CA bootstrap after a cluster rebuild or planned kubelet serving-CA rotation, then roll the agent so it loads the new CA. Collector container logs are excluded from this pipeline to prevent exporter errors from feeding back into it. Filter in Elastic by the resource attribute `k8s.cluster.name=fakeclassic-kind`.

The [Kibana rule definition](observability/kubelet-telemetry-missing.json) checks every two minutes for a node CPU metric from `fakeclassic-kind` within the past ten minutes. It detects a gap in the kubelet/agent/gateway/export path, not necessarily a host failure. Load it in the off-host Elastic deployment with `POST /api/alerting/rule/92ac9722-bb09-5da8-8fc5-9c73e9c8cf03` and a credential authorized to manage Stack Rules. Argo CD does not own it. The rule notifies the selected Slack connector when it first detects a gap, rather than on every check. The connector ID is specific to this Kibana deployment; substitute an approved connector ID if restoring elsewhere.

Before migrating workloads: verify Docker, Kind, Argo and the collectors after a host reboot; verify metrics and a new test pod log in Elastic; and verify that an off-host no-data alert reaches its recipient when a test signal stops. The agent observes the Kind node, not the physical Omarchy host; physical disk/host metrics need a separate host-side collector or monitor. This is single-node, not HA, and Kind node storage is not a backup.
