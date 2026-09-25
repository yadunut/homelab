# Factorio on Penguin

The game runs on Penguin in the US. A dedicated Tailscale device named
`factorio` forwards [UDP 34197](https://wiki.factorio.com/Multiplayer)
to the same port on pod loopback using
[Tailscale userspace networking](https://github.com/tailscale/tailscale/blob/v1.106.5/wgengine/netstack/netstack.go#L2138-L2151).
The pod has no Service, public DNS record, host listener or RCON. Singapore
Traefik and the Kubernetes control plane are outside the gameplay path.

## Before merging

1. Create a **one-off, non-ephemeral** Tailscale auth key for the game device.
   Use a dedicated tag such as `tag:factorio` and allow the intended players
   to reach only UDP 34197 on that tag. Check for broader grants too.
   Anyone who can reach the port and pass Factorio account verification can
   join. The game has no separate password.
2. In the 1Password `cluster` vault, create a Secure Note named
   `factorio-tailscale` with the key in a concealed field named `TS_AUTHKEY`.
   The operator supplies it to the sidecar. Only the sidecar mounts the
   Tailscale identity volume. A new identity needs a fresh key.

## Join and verify

After Flux reconciles `factorio`, check that both containers are ready on
Penguin and the game log reaches `InGame`.

```sh
kubectl -n factorio get pods,pvc -o wide
kubectl -n factorio logs deployment/factorio -c factorio --tail=30
kubectl -n factorio exec deployment/factorio -c tailscale -- tailscale ip -4
```

On a player device connected to Tailscale, use **Multiplayer → Connect to
address** with `factorio:34197` (MagicDNS) or the printed Tailscale IPv4
address and port. Use vanilla Factorio 2.1.25 with the expansion mods disabled.
The first launch creates a new world. The game pauses when empty.

Run `tailscale ping factorio` on the client to check the path and latency.
Look for a direct endpoint or the reported relay region. The pod's IPv6-only
network and NAT can require a [Tailscale relay](https://tailscale.com/docs/reference/connection-types).
A US server does not guarantee an all-US route. If the game fails during
startup, check access to `auth.factorio.com` through cluster DNS64/NAT64.

## Saves and updates

A single writer uses `/factorio/saves` on a 10 GiB
[`longhorn-penguin-1r` claim](storage.md). It keeps five rolling autosaves
at five-minute intervals and loads the latest save on restart. The separate
1 GiB identity claim uses the same retention and six-hour backup policy.
Protect its backups like credentials. Leave both claims in place when
stopping the game.

For upgrades, check the latest completed backup, update the image tag and
digest in `cluster/apps/factorio/deployment.yaml`, and coordinate the same
version with players. Recreate stops the old server before starting the
new one. Allow up to two minutes for shutdown and saving.
