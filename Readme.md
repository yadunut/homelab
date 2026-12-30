# Homelab Kubernetes

Flux watches `main` at [`./cluster`](cluster/kustomization.yaml). The separate
[nix repository](https://git.yadunut.dev/yadunut/nix) pins this flake for the
NixOS hosts. A push here can change Kubernetes workloads immediately. Host
changes take effect when the nix pin and the affected machines are updated.

## Where to make a change

| Change | Files |
| --- | --- |
| Flux bootstrap | [`cluster/flux-system/kustomization.yaml`](cluster/flux-system/kustomization.yaml) patches the generated `gotk-*` files. |
| Infrastructure | [`cluster/infrastructure.yaml`](cluster/infrastructure.yaml) points to the [component list](cluster/infrastructure/kustomization.yaml). |
| App reconciliation | [`cluster/apps/kustomization.yaml`](cluster/apps/kustomization.yaml) supplies the namespace and Git source. Each `<app>.yaml` owns its path, dependencies, pruning and health checks. |
| Workload resources | `cluster/apps/<app>/kustomization.yaml` lists the app's resources. The [Jellyfin proxy patch](cluster/apps/jellyfin/oauth2-proxy-common.yaml) shares chart and runtime defaults. Each proxy keeps its own issuer, access group, domains and secret reference. |
| Node roles and networking | [Host modules](modules/kubernetes/README.md) are exported by [`flakeModules.kubernetes`](modules/kubernetes.nix). See the [integration guide](docs/host-modules.md) for local builds and deployment. |
| Volumes and backups | [Storage placement and recovery](docs/storage.md) covers replication, backup exclusions and retained data. |

Every app depends on infrastructure. Hermes also waits for LiteLLM. Keep
workload resources in their app directory so the parent namespace transform
only applies to Flux Kustomizations.

## Local checks

Enter the development shell with `nix develop`. The root render checks Flux
bootstrap and reconciliation objects. Flux builds infrastructure and each app
separately, so render the affected directories as well.

```sh
kubectl kustomize cluster >/dev/null
kubectl kustomize cluster/infrastructure >/dev/null
kubectl kustomize cluster/apps/jellyfin >/dev/null
```

Inspect the rendered directory when reviewing a patch. Individual app and
proxy files can omit fields supplied by their parent Kustomization.

With read access to the cluster, check reconciliation status with
`flux get kustomizations` and `flux get helmreleases -A`.

## Operating notes

- Reference [1Password items](cluster/infrastructure/1password/) for workload
  secrets. Hardware, host keys, encrypted secrets and Clan deployment live in nix.
- Pods and Services use IPv6. CoreDNS DNS64 and per-node Jool NAT64 provide
  access to IPv4-only hosts. The cluster domain is `k8s.internal`.

## Open ideas

- Pastebin service
- Kanidm operator
- Monitoring and missing metrics in Lens
- Website follow-up for [yadunut.dev](cluster/apps/yadunut-dev/)
