# Interest management example

Build the standalone Studio place from the repository root:

```sh
rojo build examples/interest-management/default.project.json --output .tmp/relay-interest-management-example.rbxlx
```

Open the place in Studio. It maps Relay to the current checkout's `../../src`,
places the trusted `Groups` companion and shared definition in
`ReplicatedStorage`, and enables `Workspace.UseNewLuauTypeSolver`.

`Groups.new(players)` is an optional server-side helper for replacing and
snapshotting named audiences:

```lua
local groups = Groups.new(game:GetService("Players"))
local ok, problem = groups:Set("room:arena", authorizedPlayers)
local members, missing = groups:Members("room:arena")
```

`Set` atomically replaces the full membership, accepts an empty dense array, and
deduplicates repeated Players. It rejects names that are empty or over 64 bytes,
more than 16 groups, arrays with over 64 raw entries, metatables, keyed or sparse
arrays, non-Player entries, and Players unless both `Parent == players` and
`players:GetPlayers()` contains them. Duplicate entries count toward the 64
raw-entry limit. Invalid audience input leaves the existing group unchanged.
Failures return `InvalidGroup`, `InvalidAudience`, `GroupLimit`, or
`NotCurrentPlayer`; `Members` returns a fresh array filtered against the current
Players roster, or `MissingGroup`. `Delete` is idempotent and succeeds for an
absent group. Calls after idempotent `Destroy` fail with `Destroyed`; destroy
disconnects its `PlayerRemoving` listener and clears all memberships. The helper
removes a departing Player from every group.

The server chooses all membership from the trusted current player roster; clients
cannot claim a room, team, or spectator role. In roster order, every fourth
player is a spectator. Other players enter `room:arena` when their roster index
is 1 modulo 3, and `room:lobby` otherwise; every other active player enters
`team:red`. A roster over 64 stops the demo with one `PlayerLimit` warning.
Roster compaction can change roles, including promoting a former spectator.

`Notice` uses `SendTo` for room and red-team messages. Its only `SendExcept`
message is the public active-player announcement. It excludes spectators and
players who are not due for a notice.
A group membership change does not change recipients already captured by a
State lane. The server explicitly excludes the departing Player, replaces the
groups, then compares the validated spectator list in order. An identical list
keeps the lane and its pending score. A different list destroys the old lane and,
when spectators remain, creates a new one and seeds the latest absolute score
with a strictly increasing tick.

The `Score` event uses one key on the `State` queue. Newer unsent snapshots
replace older ones; destroying a lane discards its pending snapshot. A new lane
gets current state from an explicit seed, not automatic replay. The one-second
producer publishes a fresh score after a delayed step without catch-up. State
handoffs and successful Notice sends are not delivery receipts.

On each one-second step the server checks Relay listener readiness. A ready
active player receives current room, team (if applicable), and public notices
when first observed, after a role change, or when the score changes. With no
spectators the score stays fixed, so a stable audience gets no repeat notices.
Only the server assigns roles. Readiness is sampled and reports a listener
claim; it does not acknowledge individual notices. A missed startup claim may
require `RefreshReadiness()`; a disconnect and reconnect between two samples can
go unobserved. Deploy the updated shared
definition on both sides because enabling readiness changes its descriptor.

### Proximity audiences for visual traffic

If visual membership repeatedly changes as sampled distance jitters around one
edge, use a smaller enter radius and a slightly larger exit radius. This reduces
audience churn while keeping a visual relevant farther out and delaying some
first appearances. Keep authorization independent of the radius band, remove
revoked Players before another handoff, and seed current State when someone
re-enters. If the outer distance is a hard limit between samples, enforce it at
the handoff instead of relying on the band.
