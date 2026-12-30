# Kubernetes host modules

Homelab owns both `modules/kubernetes/` and the Flux manifests in `cluster/`.
The nix repository consumes `flakeModules.kubernetes` in its existing
flake-parts module graph. Homelab does not import nix.

## Consumer contract

The consuming flake provides:

- `inputs.import-tree` to discover the Kubernetes feature modules.
- The flake-parts `flake.modules` support and `configurations.nixos` machine registry.
- `make-shells` for the existing certificate tooling in the development shell.
- The `secretLib.mkGenerated` module argument and agenix/agenix-rekey NixOS integration.
- `homelab.kubernetes.adminAddress`, the control-plane Yggdrasil address.
- `homelab.kubernetes.publicAddresses`, keyed by `nut-gc1`, `nut-gc2`, and
  `penguin`, with null for nodes without a public endpoint.
- `homelab.kubernetes.wireguardPublicKeys`, keyed by the same node names.

The adapter in nix's `modules/homelab.nix` supplies these values from its host
inventory and existing public secret companions. Private keys, encrypted
secrets, rekeyed host copies, and generator identities remain in nix. The
module evaluates against the consumer's nixpkgs and secret helper.

The [node inventory](../modules/kubernetes/00-kubernetes.nix) assigns stable
addresses and roles. It feeds both the WireGuard topology and the NixOS
machine registry. Every node imports the [shared settings](../modules/kubernetes/00-common.nix)
and compute role. The control plane adds etcd and the API server. Penguin
enables the NVIDIA runtime. See the [module map](../modules/kubernetes/README.md#module-map)
for the individual services.

## Local validation

Check a local change before publishing it. From the nix checkout, enter
`nix develop` and set `source` to a directory containing Homelab's
`flake.nix`, `flake.lock` and `modules/`. Include any new module files.
Use a clean source directory to avoid copying Git metadata or sockets.

```sh
source=path:/absolute/path/to/homelab-source
nix flake check --no-build --no-write-lock-file --override-input homelab "$source" path:.
nix build --no-link --print-out-paths --no-write-lock-file \
  --override-input homelab "$source" \
  path:.#nixosConfigurations.{nut-gc1,nut-gc2,penguin}.config.system.build.toplevel
```

For a Git checkout, `source=git+file:///absolute/path/to/homelab` also works
once Git tracks the new files. For a refactor, compare the three store paths
with the same build using nix's pinned input. Identical system paths require
no host rollout.

Check Flux manifests [from Homelab](../Readme.md#local-checks).

## Publishing and deployment

1. Commit and publish the homelab module changes.
2. In nix, run `nix flake update homelab` to pin the published revision in
   `flake.lock`, then evaluate the affected machines without an input override.
3. If secrets or recipients changed, run `agenix rekey` from nix and include
   the rekeyed files. Validate and publish the nix changes and lockfile.
4. Deploy changed systems individually with Clan and verify cluster health
   between machines.

Flux continues to reconcile `cluster/` from homelab's `main` branch. Host
deployment and Flux reconciliation remain separate operations, so coordinate
their order when changing both sides of a networking or storage interface.
