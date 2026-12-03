# Examples

## Contents

- [First event](#first-event)
- [Stop a replaceable producer](#stop-a-replaceable-producer)
- [Other examples](#other-examples)
  - [Reliable events](#reliable-events)
  - [Combat and inventory](#combat-and-inventory)
  - [State snapshots](#state-snapshots)
  - [Long-running State keys](#long-running-state-keys)
  - [Visual proxy payloads](#visual-proxy-payloads)
  - [Visual playback](#visual-playback)
  - [Readiness and audience changes](#readiness-and-audience-changes)
  - [Queue pressure and failed handoffs](#queue-pressure-and-failed-handoffs)
  - [Paced input with deferred State](#paced-input-with-deferred-state)
  - [Shared broadcast batching](#shared-broadcast-batching)
  - [Coordinated definition upgrades](#coordinated-definition-upgrades)

## First event

The [quickstart](quickstart/) uses three scripts. Put `Definition` in
`ReplicatedStorage`, `ExampleServer` in `ServerScriptService`, and `ExampleClient`
in `StarterPlayerScripts`. After importing the Relay model into `ReplicatedStorage`,
press Play. The server prints `Received Ping 1 from <player>` in Studio's Output.
Change `Ping:Send(1)` to `Ping:Send(2)` and run again to verify the connection.

Build the quickstart place from the repository root with:

```sh
rojo build examples/quickstart/default.project.json --output relay-quickstart.rbxlx
```

For editor type diagnostics, analyze the quickstart with `examples/quickstart` as
the project working directory and a sourcemap generated from its
`default.project.json`. Rojo's relative source paths resolve from that project
directory, so analyzing the same files from the repository root can report
unknown `require` paths even when the project is valid. The pinned quickstart
type check runs as part of `lune run tests/public-types.luau`.

## Stop a replaceable producer

When a producer can be replaced during play, keep cleanup in a controller that
outlives it. In Deferred signal mode, a script's own `Destroying` callback is
skipped when the script is destroyed. The controller can stop work while the
producer and its connections are still available. [Roblox `Destroying` reference](https://create.roblox.com/docs/reference/engine/classes/Instance#Destroying)

For a producer with one update connection and its own Relay session, run this
from the controller before destroying or replacing the producer script.

```luau
local stopped = false
local function stop()
	if stopped then return end
	stopped = true
	updateConnection:Disconnect()
	session:Destroy()
end

stop()
producerScript:Destroy()
```

If the producer also owns a task or queue, stop that work before destroying its
session. With a shared session, disconnect the producer's own work and let the
session owner handle session teardown.

## Other examples

For runnable consumer integration tests and a Studio Network Simulator fixture,
see the [consumer testing kit](../scripts/consumer-testing/README.md). It covers
RPC timeout/cancel, startup listeners, queue pressure, disconnect and cleanup.

The [operation-ID RPC reward shop](operation-id-rpc/README.md) demonstrates
bounded server-owned receipts, duplicate/conflicting claims and explicit result
lookup after a timeout. Its in-memory lifetime does not survive crashes or teleports.

The [interest-management companion](interest-management/README.md) provides a
bounded server-owned group helper and runnable rooms, teams and spectators demo.
It stays outside the Relay runtime and uses public audience sends and State lanes.

The [session-drain recipe](session-drain/README.md) shows application-owned
shutdown admission, active-work tracking, a finite BindToClose deadline and
explicit Relay queue discard.

The [entity-state companion](entity-state/README.md) establishes a bounded
multi-target HUD baseline, authoritative updates, explicit deletion and audience
re-entry recovery using existing reliable events and RPC. Build it with:

```sh
rojo build examples/entity-state/default.project.json --output .tmp/relay-entity-state.rbxlx
```

### Reliable events

The `reliable-events` example uses only Relay's public API. Build its Studio place
from the repository root:

```sh
rojo build examples/reliable-events/default.project.json --output relay-example.rbxlx
```

Open `relay-example.rbxlx` in Studio. The project places Relay, `Spec.luau`,
`Definition.luau`, and `ordered.luau` in `ReplicatedStorage`, the server script in
`ServerScriptService`, and the client script in `StarterPlayerScripts`. It enables
the new type solver through `Workspace.UseNewLuauTypeSolver`. When copying the
scripts into another place, set that property to `Enabled` there too.

`Spec.luau` is the one raw schema, using `s.fields(...)` to preserve field order
and strict payload types. `Definition.luau` compiles it for both Roblox sides;
the offline checker loads that same source:

```sh
lune run scripts/check-schema.luau examples/reliable-events/Spec.luau
```

The schema setup belongs to the consumer, not Relay's exports.

For new definitions, prefer `Relay.schema.fields({ name = shape }, ...)` to
preserve field order and inferred payload types. The `combat-inventory` and
`shared-broadcast` projects show this authoring form; the original `ordered(...)`
helper remains supported.

Run `lune run tests/public-types.luau` to check mapped example scripts with the
pinned new solver.

The example connects before startup and shows explicit cleanup. Choose rates and
game-side validation for your application. A successful send is a transport
handoff; arrange startup in your application when receiving early events matters.
When porting asynchronous handlers, enqueue work into a bounded game-owned
queue and return promptly: a yielding handler holds its receive lease, so later
traffic for that endpoint can be dropped as busy. See
[FIFO receive behavior](../docs/reference.md#explicit-fifo-batches).

### Combat and inventory

The `combat-inventory` example composes two event modules with `Relay.schema.compose`
and adds an `Inspect` request with a typed `{ owned, count }` response. The server
reads inventory by the actual Player and logs attack intent; game authorization
must precede any damage or inventory change. The client connects before startup
and handles a request failure explicitly. Build it from the repository root:

```sh
rojo build examples/combat-inventory/default.project.json --output .tmp/relay-combat-inventory-example.rbxlx
```

The example prints the one-shot `Inspect` result. If a request feeds a
replaceable panel, associate the request with the current panel generation and
check that generation again when rendering after `Await`. Cancel pending work on
close or replacement, but do not let a late successful result update a newer
panel; cancellation cannot retract a settled reply or stop server work. See the
[request contract](../docs/reference.md#requests).

### State snapshots

The `state-snapshots` example sends absolute replaceable state through a fixed
caller-selected audience. Its shared definition enables listener readiness;
the client connects before startup. The server intersects the game's authorized
audience with Pose's latest listener claims before creating a lane. Its hooks
show repeated Put, queue pressure, status, manual Flush, Remove and cleanup;
connect them to the game's authoritative pose updates.
The single-entity client rejects stale ticks. Ticks must continue increasing
across lane recreation; choose a new application epoch before u32 exhaustion.
New Players are not added to a captured audience automatically. Build it with:

```sh
rojo build examples/state-snapshots/default.project.json --output .tmp/relay-state-snapshots-example.rbxlx
```

#### Long-running State keys

For bounded traffic views, assign each page a stable key and send the complete
absolute page under that key. Keep `pageCount` fixed for the stream lifetime and
send an empty snapshot when a page empties; shrinking the count silently leaves
stale entities on clients. `Put` replaces the pending payload for the key as a
whole, and `Flush` does not free it. A newer received full page repairs values
missed by a client. Keep active keys across all State lanes within the shared
64-key cap even after they flush, and pending body bytes within the shared
16,384-byte budget.

```luau
for page = 1, pageCount do
	local snapshot = makeAbsolutePage(page, currentTraffic)
	-- Page declares (pageId, tick, poses), with IDs in each pose row.
	local queued, problem = lane.events.Page:Put(page, "Normal", page, tick, snapshot)
	if not queued then
		assert(problem and problem.code == "QueueFull", problem and problem.message)
	end
end
```

Size each page to fit one packet on its channel and leave room in both shared
limits for other lanes. If temporary pressure returns `QueueFull`, skip that
sample and submit the current full page on the next update. A page that exceeds
the packet limit needs smaller pages.

The `Page` event must be declared as a State event, and `snapshot` must contain
the whole current page. The `page` Put key is sender-local, so the payload's
`pageId` identifies the received page. On receipt, ignore an older page tick,
then replace that page in the client's view, removing IDs omitted from the new
snapshot. If using patches instead, represent deletions explicitly and define
how lost or overwritten patches are repaired. If page membership is reshuffled,
include a layout generation and reconcile all pages for the new generation. If
the audience changes, seed current full pages for the new lane.

Use FIFO `Batch` when records must stay distinct. It preserves accepted order
within each channel. `QueueFull` refuses a row that exceeds the count or that
channel's packet limit. Its terminal `Flush` reports local handoffs and does not
retry. See the [State contract](../docs/reference.md#latest-unsent-state) and
[FIFO contract](../docs/reference.md#explicit-fifo-batches).

#### Visual proxy payloads

For a flat visual proxy, quantized XYZ plus cyclic yaw can fit more poses in
one State flush. A portable fixture encoded 32 poses with a u16 entity ID, u32
tick and f64 sample time per pose. With XYZ on a 0.25-stud grid and one byte
for yaw, all 32 fit in an 835-byte Relay packet. Compact CFrame on the same
grid needed 871 bytes for the first 28 and 127 bytes for the last four.
These are Relay buffer sizes. Keep full orientation where grade or bank
matters and check the visible error in the target scene.

#### Visual playback

Interpolation needs an authoritative sample time in the payload; the example's
tick provides ordering only. With two dropped samples, the fixture had 47, 14,
and 5 bracket misses at 100, 150, and 250 ms playback delay. Packet loss creates
gaps; added delay reduces unbracketed samples but makes stops appear later. Keep
playback visual, with physics and authority on the game server.
The [ordered stream example](../docs/reference.md#scheduled-ordered-streams)
shows timestamped interpolation.

#### Readiness and audience changes

Call `_beginPoseStream(authorizedAudience)` after server startup and when the
game chooses to replace the stream's audience. It snapshots `GetReadyPlayers`,
intersects that claim with the supplied authorized Players, destroys the old
lane, and creates a new lane only for a nonempty result. Destroy discards old
unsent poses. Submit the current authoritative pose after rebuilding; Relay
does not seed or replay state for new recipients. Rebuilding also releases the
old key and timer. Keep ticks increasing across rebuilds.

An empty readiness snapshot is valid, including immediately after client Start;
it leaves no active stream. The game owns a bounded initialization deadline and
decides when to query again. Readiness claims can change after lane creation;
the lane does not track them automatically. Clients can make false claims, so
readiness grants no game permission or receipt. The client hook
`_refreshPoseReadiness()` sends one best-effort Ack or Hello; pass `true` only
when requesting a fresh Challenge is appropriate. It does not wait for server
acceptance. Choose a bounded recovery policy instead of polling or retry loops.
See the [readiness contract](../docs/reference.md#optional-listener-readiness).

#### Queue pressure and failed handoffs

`_publishPose` returns `queued, problem, status`; `status` is absent when no
stream is active. A `QueueFull` result skips that sample and leaves the previous
pending pose intact. Submit a fresh absolute pose on a later authoritative
update; retaining rejected samples defeats latest-unsent state. Observe
`status.activeKeys`, `pendingKeys`, `pendingBodyBytes`, and `lastFlush` outside
hot update loops. These counts cover this lane; the four-lane, 64-key and
16384-body-byte caps are shared by the session. A single small demo pose rarely
reaches them, but other lanes can consume the shared budget. `QueueLimit` from
CreateState means the session already owns four lanes. Flush does not release
active keys; Remove or Destroy does. Remove sends no deletion to clients.

Normal service continues after a rejected Put. Avoid immediate flush/retry loops
and growing retry queues. `_flushPose` reports successful local handoffs even
when a later handoff fails; selected bodies have already left the queue.
`lastFlush` also exposes automatic flush results. Neither result proves receipt.
Keep authoritative state in the game and use subsequent absolute updates or an
explicit game recovery exchange. See the
[State contract](../docs/reference.md#latest-unsent-state).

### Paced input with deferred State

The `paced-state` example pairs a timestamped client `Input` Batch with an
absolute server `Snapshot` State value. Build it from the repository root:

```sh
rojo build examples/paced-state/default.project.json --output .tmp/relay-paced-state-example.rbxlx
```

Any current Player may send the bounded public scalar; real gameplay must add
application authorization before acting on client input. Relay stamps the
client input, and the server handler receives the Player, normalized timestamp
and value. The timestamp is an untrusted freshness hint, not gameplay authority.
The server puts the accepted demo sample under one State key for a fixed snapshot
of current Players. It destroys and rebuilds that lane when the roster changes,
then sends a fresh sample later. New players receive no replay. The independent
audience is limited to 64; the example pauses State publication above that cap.

The manual `CreatePacedBatcher` is stepped from `RunService.Heartbeat`. A delayed
step creates one current sample instead of a catch-up burst. `CreateState` uses
deferred outbound service and Independent progress, so one player's exhausted
outbound budget does not block another. A refused `QueueFull` sample is skipped;
later absolute updates replace pending values without a growing retry list.
Terminal queue or native handoff failures stop the producer and clean up the
pacer, lane, connections and sessions.

The server compares its monotonic transport-failure counter with the value
captured after startup on each Heartbeat, so a later successful recipient
handoff cannot hide an earlier failure from `lastFlush`. This check reads a
diagnostics snapshot each Heartbeat; those snapshots allocate. Traffic counters
and bounded reports print every ten seconds outside packet handlers. Their byte
counts describe Relay content units; native handoffs do not prove receipt or
physical wire bytes.

The project enables `Workspace.UseNewLuauTypeSolver` and maps `Relay` to this
checkout's `../../src`, so it is a source-based Studio example. Users of the
published v0.2.0 package should use its [matching reliable-events example](https://github.com/steven-dinh/relay/tree/v0.2.0/examples/reliable-events)
and [published API reference](https://github.com/steven-dinh/relay/blob/v0.2.0/docs/reference.md);
the paced-state source example uses APIs added after that published version.

### Shared broadcast batching

The `shared-broadcast` example batches a public round number and announcement
into one reliable FIFO window. The server broadcasts to the current full player
roster; it sends no client-controlled global messages or private data. New
players receive later samples, with no replay. Build it from the repository root:

```sh
rojo build examples/shared-broadcast/default.project.json --output .tmp/relay-shared-broadcast-example.rbxlx
```

Open the place in Studio. Like the other projects, it maps `Relay` to the current
checkout's `../../src` and enables `Workspace.UseNewLuauTypeSolver`; it is a
source-based development example. Published v0.2.0 users should use the
[matching v0.2.0 reliable-events example](https://github.com/steven-dinh/relay/tree/v0.2.0/examples/reliable-events)
and [published API reference](https://github.com/steven-dinh/relay/blob/v0.2.0/docs/reference.md).

| Need | Choose | What it does |
| --- | --- | --- |
| A small event that should hand off immediately | Immediate event | Sends each event separately without a queue window. |
| Ordered reliable records that can share a short window | FIFO `Batch` | Retains accepted records in order; the shared broadcast handle uses one native handoff per populated channel. |
| Replaceable absolute snapshots where newer unsent values supersede older ones | `State` | Keeps the latest unsent value per key; use the state guide for audience, queue-pressure, and recovery behavior. |

The server starts a stable `CreateBroadcastBatcher(1 / 60)` and samples once
per elapsed second from `RunService.Heartbeat`. A delayed step publishes one
current sample rather than a catch-up burst. Both sends queue before automatic
service. `lastFlush.report.logicalHandoffs` counts records in successful local
handoffs; `reliableHandoffs` counts native calls. Neither proves receipt or
per-player delivery. A queue error or failed automatic flush stops the producer, warns
once, cancels the batcher, disconnects Heartbeat, and destroys the session. It
does not retry or preserve a growing backlog. See the
[shared broadcast batcher contract](../docs/reference.md#shared-broadcast-batchers).

For offline authored-schema checks, see the
[schema checker usage guide](../scripts/check-schema.md). Its modules run as
trusted Lune code; it does not emulate Studio or replace the runtime compiler.

### Coordinated definition upgrades

The `reliable-events` example gives a small upgrade exercise. Make a separate
copy of that project as a proposed version 2. In its shared `Spec.luau`,
change `version = 1` to `version = 2` and append a `maximumHealth` field to the
`State` event, keeping its existing ID and earlier field order:

```lua
State = s.serverToClient(2, s.fields(
	{ sequence = s.u32() },
	{ health = s.u8(nil, 100) },
	{ maximumHealth = s.u8(nil, 100) }
)),
```

In that same proposed project, update the server's `State:Send` and `Broadcast`
calls to supply `maximumHealth` after `health`, and the client's `State:Connect`
handler to accept the third field. Keep `Input` unchanged. Build and type-check
the complete proposed project before using it. The actual example in this
repository remains a working version 1 baseline.

| Server definition | Client definition | Startup result |
| --- | --- | --- |
| Version 1, original two-field `State` | Same version 1 definition | May start after the usual transport checks. |
| Version 2, three-field `State` | Version 1 | `DefinitionMismatch`; the old client cannot reuse its failed session. |
| Version 2, three-field `State` | Same version 2 definition | A newly created client session may start. |
| Restored version 1 server and handlers | Matching version 1 client | A newly created client session may start after rollback. |

Deploy the server, client, shared Spec and Definition as one matched application
revision. Keep the previous complete revision available for rollback. Do not
edit `RelayRemotes.Definition.Value` or hot-swap a live Relay session: the server
owns the transport, and a changed descriptor or remote identity ends an active
session. Pause application sends and settle or explicitly abandon pending game
work according to its own rules before replacing a session. Destroy old session
handles, start new ones with the matching definition, reconnect listeners before
client `Start`, and resend current authoritative state when the new client is
ready. Relay has no replay or automatic migration of queued State, batches, or
pending requests. An uncertain request outcome needs application reconciliation
before a replacement command; a transport handoff alone is not a receipt.

The example client handles `DefinitionMismatch` by releasing its listener and
session, warning once and stopping further sends. If a rollout or rollback
leaves a client with the other definition, use a fresh matching client build and
session. Do not retry the destroyed handle or fall back to the old schema within
one running session. `Relay.VERSION` and the schema's numeric `version` do not
prove compatibility by themselves: startup compares the entire compiled
descriptor and remote topology. Check the [protocol contract](../docs/reference.md#protocol-and-abuse-limits)
and [lifecycle rules](../docs/reference.md#lifecycle-and-admission).

The portable client-session test covers real version/shape mismatch, terminal
cleanup, and a fresh matching startup. The pinned public-type gate checks the
shipped example scripts; the full foundation gate also builds the example place.
Those checks do not prove a live mixed-version deployment or an install/rollback
of a packaged place. Test those separately before an application rollout.
