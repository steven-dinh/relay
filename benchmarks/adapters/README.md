# External benchmark adapters

Each binding passes a library's decoded payloads to `AdapterContract` for
correctness checks. Installing a library, qualifying its payloads and admitting
it to a benchmark each require a separate check.

The [library lock](../libraries.lock.json) records the versions, revisions,
licenses and checksums. Git ignores downloaded source, compilers and generated
modules. The acquisition verifier reads each installed artifact and checks it
against the lock. The checksum covers each file's relative path, byte length
and contents, sorted by path and separated by NUL bytes.

## Bindings and library interfaces

Paths below are relative to `benchmarks/`. Every adapter uses
`adapters/<id>/init.luau`. Runtime bindings receive their library through
`context.resourceRoot.Library`.

| ID | Pinned source or tool | Decoded callback | Reliable send and broadcast |
| --- | --- | --- | --- |
| `quicknet` | `vendor/quicknet/src` | One record; server receives `(Player, record)` | `FireServer(record)` / `FireAllClients(record)` |
| `bytenet` | `vendor/bytenet/src` | One record; server receives `(record, Player)` | `send(record)` / `sendToAll(record)` |
| `satset` | `vendor/satset/src` | One record; server `listen` receives `(record, Player)` | `fireServer(record)` / `fireAllClients(record)` |
| `suphi-packet` | `vendor/suphi-packet/Packet` | Positional values; server receives `Player` first | `Fire(...)` on either side; server Fire broadcasts |
| `warp` | `vendor/warp/src` | Positional values; server receives `Player` first | Client `Fire(true, ...)` / server `Fires(true, ...)` |
| `blink` | `vendor/blink/blink.exe` and generated runtime | Positional values via `On`; server receives `Player` first | `Fire(...)` / `FireAll(...)`; `StepReplication()` flush |
| `blinkblox` | `vendor/blinkblox/blinkblox.exe` and generated runtime | One record via `On`; server receives `(Player, record)` | `Fire(record)` / `FireAll(record)`; `StepReplication()` flush |
| `zap` | `vendor/zap/zap.exe` and generated runtime | Positional values via `SetCallback` for `SingleSync`; server receives `Player` first | `Fire(...)` / `FireAll(...)`; `SendEvents()` flush |
| `netray-compile` | `vendor/netray-compile/NetRay-Compile.exe` and generated runtime | Positional values via `On`; server receives `Player` first | `Fire(...)` / `FireAll(...)`; `StepReplication()` flush |

Tiny carries `sequence: u32` and `enabled: boolean`. State carries
`sequence: u32`, `entityId: u16`, `position: Vector3F32`, `yaw: f32`, and
`health: u8`. Schemas preserve those logical values; Warp chooses numeric storage
widths dynamically. C2S sender metadata comes from the library's engine-supplied
`Player`, never a payload field. Adapters preserve original decoded records or
captured positional values so malformed, missing, or extra fields remain visible
to the comparator.

QuickNet's server limit defaults to 60 calls per second. The adapter sets it
to `1_000_000` so it can accept four messages per frame. Warp's default of
200 calls per two seconds also requires an explicit override for this workload.
QuickNet serializes each broadcast once and copies it to each recipient's queue.
The catalog classifies it and Warp's `Fires` method as `AdapterFanOut`.

QuickNet tagged `v0.4.0-beta` before committing its new runtime. The lock pins
the tag and the later source revision separately. All eight ModuleScript
sources in `d4eade71bab087c878483f466d0d8b43f3d7ce38` match the release
model byte for byte. The model's SHA-256 is
`315e2bb386b80264d13f46a6ef8a82ecb974d4e20c23363431f6f97eeb269538`.
[QuickNet release model](https://github.com/breadboardengineer1234/QuickNet/releases/download/v0.4.0-beta/QuickNet.rbxm)

## Qualification and isolation

Run these commands from the repository root. If a pin has changed since the
last install, first move that library's directory out of `benchmarks/vendor/`.
Acquisition verifies existing installations and refuses to overwrite a mismatch.

```powershell
lune run scripts/acquire-benchmark-libraries.luau --all
lune run scripts/generate-benchmark-adapters.luau --all
```

Before qualification, verify the installed inputs and generated outputs, then
run the payload check:

```powershell
lune run scripts/acquire-benchmark-libraries.luau --verify
lune run scripts/generate-benchmark-adapters.luau --verify
lune run benchmarks/tests/external-library-payloads.luau quicknet 30
```

The payload command accepts any library ID in the table. For a single
generated adapter, pass `--library <id>` to the generator. BlinkBlox uses
`blinkblox` for events and `blinkblox-rpc` for requests. The generator compiles
each tracked schema twice and checks that the runtime modules match byte for
byte. Before loading an adapter, the payload command verifies the downloaded
library and any generated modules against their schema and compiler manifest.

For generated bindings, `resourceRoot.Library` is a folder containing the
generated `Server`, `Client`, and `Types` ModuleScripts. Blink and Zap use manual
replication. Their public flush runs inside the final operation of each frame.
The BlinkBlox and NetRay adapters also flush at the frame boundary. Both
generated runtimes keep their Heartbeat flush connections.

Each payload check runs the unmodified library serializer and decoder in a
fresh simulated engine. Fixed Tiny and State fixtures check values, sender
identity, delivery order and count, input preservation and broadcast to every
recipient. These checks run without timing. Studio transport measurements,
Result V1/V2 and rankings require a measured host run. The host independently
checks source, replication readiness, correctness, process isolation and the
evidence required by the result version.

The libraries' global remotes, scheduler connections, registries, or queues outlive an
adapter callback disconnect. Teardown closes callback admission and releases
runner references before disconnecting any supported subscription. Satset
returns a connection that the adapter disconnects at teardown. ByteNet has no
public listener removal, so its binding leaves the internal listener array alone.
Persistent mode keeps the physical side and its receiver alive across windows.
Legacy mode restarts the process for each repetition.
Neither mode treats callback disconnection as a complete library reset.
Warp's pinned `Destroy` calls `remove` on a buffer already
cleared by its constructor and throws; the adapter uses the supported
`Disconnect(key)` operation and leaves the endpoint to process teardown.

Potentially yielding library initialization must finish before entering the
non-yielding adapter lifecycle; readiness only inspects cached state. Generated
callbacks may replay queued traffic when attached, so attachment alone cannot
establish a clean repetition.

Warp additionally requires `adapters/warp/Endpoint.luau` mapped as
`resourceRoot.Endpoint`, beside the vendor `Library`. The measured host requires
that module during
bounded untimed startup, server first and then each client, before constructing
adapter sides. Its client constructor always yields. The adapter only requires
the cached endpoint during setup. The host also awaits replicated
library remotes, registration attributes, and ByteNet namespace values before
entering non-yielding setup; the simulated world has immediate replication.

QuickNet, ByteNet, Satset, Warp, Blink, BlinkBlox, Zap and NetRay-Compile are selectable
by the measured Windows host. `PersistentBenchmark` uses one fresh session with
30 logical windows; legacy `Benchmark` uses 30 fresh process groups and host-only
fragment aggregation. See [the execution profiles](../README.md) for readiness,
cleanup, provenance, and comparison requirements. Suphi-Packet is
recognized but rejected before execution for the sender-frame reason below.

Suphi-Packet's client flush is gated by accumulated time above 1/60 second. That
does not establish Event V1's maximum of one added sender frame, and the module
exports no supported flush. Qualification therefore makes no scheduling-bound or
benchmark-eligibility claim for it.
Payload qualification does not certify decoder security against malicious byte streams.

## Historical and updated comparison inputs

Keep comparison cohorts tied to an exact repository revision and its lock and
generated manifest. The historical lock at `9cb4ca19ff7e94540c4bf44c4860a152c6d38411`
pins QuickNet `0.3.4-beta` (`a2b95ff624acccd935109468b7f84d51089b54e3`) and
Blink `0.18.8` (`73695d11a113ba632cef12b6b2c6fe821827855e`). Reproduce those
results in a separate checkout of the measured revision, with its own ignored
vendor/generated directories; do not mix them with updated cohort outputs.

The lock at `a4c7a947f3c6cfe57e15a05f63dd91f2d7379da0` used QuickNet
`0.3.5-beta`, with release tag revision
`e499567d5dab959cb969a548eaa0d74f2d4da1cd` and published runtime revision
`b8736b85bea0951be7932fa8e15d357952dffa02`, plus stable Blink `0.18.9`
(`86b04ef50101fea622f7b701eaf936924040e5cd`). The earlier QuickNet source
matched the [0.3.5-beta model](https://github.com/breadboardengineer1234/QuickNet/releases/download/v0.3.5-beta/QuickNet.rbxm)
(SHA-256 `a2f205e9aba6ea422b0d8b5c1322998c29c20a5cd243ac1962092913ae2eee57`)
apart from a trailing line feed missing from three scripts. Its positional
unpacker padded two arguments to four and five to eight, so the adapter used a
single record. Label QuickNet as beta even
when release metadata does not mark it prerelease. Testing Blink `1.0.0-pre.10`
requires qualifying its schema and adapter in a separate experimental cohort.

Acquisition and generated-adapter verification plus 30 fresh simulated
payload repetitions passed for those QuickNet and Blink revisions, with 94,200
deliveries each. Those checks cover input and payload correctness only.
