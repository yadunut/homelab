# Factorio Space Age on Penguin

Friends join **Penguin - Space Age (US)** from **Multiplayer → Browse public
games** using Space Age 2.1.28 and the game password. Everyone needs a verified
Factorio account. The game is listed publicly, so its name and network endpoint
are discoverable. Share only the game password with friends.

## Before merging

Create a Secure Note called `factorio` in the 1Password `cluster` vault.
Use these exact field names with nonempty single-line values.

| Field | Value |
| --- | --- |
| `FACTORIO_USERNAME` | Factorio account username for the listing |
| `FACTORIO_TOKEN` | Concealed [Factorio account token](https://factorio.com/profile) |
| `GAME_PASSWORD` | Concealed, unique password for players to join |

The operator supplies the three fields as files. Startup rejects blank values
and writes the combined settings to a memory-backed volume. Only saves go to
Longhorn. Restart the pod after rotating the fields.

## How players reach the US server

Factorio advertises the server through its
[matching service](https://factorio.com/blog/post/fff-143). Joining from the
browser triggers UDP NAT traversal. A successful connection carries game
traffic directly between the player and Penguin, bypassing Singapore ingress.
Connecting by IP alone skips this handshake.

The pod uses Penguin's IPv4 network and host resolver because the matching
service passes client IP addresses to the server. The IPv6-only pod network
cannot reach IPv4 literals through DNS64. The deployment reserves UDP 34197
on Penguin, with no Traefik route, public DNS entry, VPN or RCON listener.
The existing stateful firewall allows replies to outbound packets.

## Verify after rollout

```sh
kubectl -n factorio get pods,pvc -o wide
kubectl -n factorio logs deployment/factorio --tail=100
```

Check for Space Age loading, the `InGame` state and successful registration
with the matching server. Readiness checks the UDP socket only. Have a friend
on a different internet connection find the listing, join with the password
and load the map. A client on the same LAN can hit router hairpin limitations.

If the listing is missing, check the account fields and authentication logs.
If players time out, check the server logs for conflicting pingpong addresses.
Penguin preserved the same public IPv4 endpoint on UDP 34197 across two STUN
destinations during setup. This is promising but does not guarantee that
every client and router pair supports hole punching.

If traversal fails and the router has public IPv4, reserve Penguin's LAN IP,
forward only UDP 34197 to it and allow that port on Penguin's LAN interface
in the NixOS firewall. Forwarding alone cannot fix upstream carrier-grade
NAT. In that case a US UDP relay is an alternative. Neither fallback is
enabled by this PR.

## Saves and updates

A single writer creates a fresh world on an empty 10 GiB
[`longhorn-penguin-1r` claim](storage.md) and loads the latest save from
`/factorio/saves` on restart. The game pauses when empty, keeps the last five
autosaves at five-minute intervals and has two minutes to save on shutdown. The volume
uses Penguin's six-hour offsite backup schedule.

Before upgrading, verify the latest completed backup. Update the pinned image
tag and digest in `cluster/apps/factorio/deployment.yaml` and coordinate the
same version and expansion mods with players.
