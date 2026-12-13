# Quick Studio benchmark

Run every selected adapter sequentially in one Studio Play session. This is a
short diagnostic for local iteration; use the [canonical benchmark](../README.md#run-the-current-benchmarks)
for repeatable comparisons. Quick runs do not produce Result V1/V2 artifacts or
pooled rankings.

From the repository root, using the tools pinned in `rokit.toml`:

```powershell
lune run benchmarks/quick/build.luau
```

Open `.tmp/relay-quick.rbxlx` in Studio and press **F5 / Play**. Use one client.
The benchmark starts automatically and prints results to the client Output.
The default compares Native RemoteEvent and the current local Relay source,
including uncommitted changes. No external library installation is needed.

To save a Quick diagnostic from a built place on Windows, create a fresh ignored
output directory and pass the Studio executable, place, and directory to the
archive command. It uses one-client multiplayer for ordinary diagnostics and
solo Play for LibMP builds. Its receipt records the exact archived JSON digest.
For LibMP, inspect `captureQuality` alongside `deliverySuccessful`. Each
round lists the sender and receiver scan stop, observed root pairs, and child
stage counts. The expected counts describe the whole round. At four sends per
frame, one sender root encloses four handoffs.

```powershell
New-Item -ItemType Directory .tmp/quick-archive
lune run benchmarks/quick/archive.luau 'C:/path/to/RobloxStudioBeta.exe' .tmp/relay-quick.rbxlx .tmp/quick-archive
```

The archive checks short Studio log frames for completeness and retains the
launch inputs, logs, and diagnostic JSON. A successful receipt requires client
and server completion and rejects a session invalidation in the collected logs,
including during shutdown. These results remain outside rankings.

## Compare consumer payload categories

Build one category for a single library, or run all five categories for every
selected library in one Play session:

```powershell
lune run benchmarks/quick/build.luau --adapters quicknet --category strings
lune run benchmarks/quick/build.luau --all --category all
```

`--category` accepts `booleans`, `strings`, `numbers`, `vectors`, `mixed`,
`composite`, `rpc`, or `all`. It selects Tiny booleans, a 64-byte string, signed
numbers, Vector3, or the existing mixed State payload. `--adapters <ids>` chooses one or more
libraries; `--all` selects all ten timing-eligible libraries. A single
library run initializes only that library. The all-category run preloads one
instance of each selected library, then advances through the categories without
reopening Studio. Rerunning `.run()` repeats the same declared categories in the
loaded session.

The matched inventory and RPC diagnostics are separate categories and are not
included in `all`:

```powershell
lune run benchmarks/quick/build.luau --category composite
lune run benchmarks/quick/build.luau --category rpc
```

The composite selection defaults to Native RemoteEvent, Relay, and BlinkBlox.
RPC defaults to Relay and BlinkBlox and measures actual request/reply APIs.
Pass `--adapters` to choose a supported subset for either category.
With `Config.caseId = "tiny-rpc"`, a build without `--category` or `--case`
selects RPC automatically. An explicit `--category` or `--case` takes precedence.

The BlinkBlox adapter sends each position as three bounded Float32 fields to
match Relay's per-component bounds. The measurement includes splitting each
Vector3 on send and rebuilding it on receipt.

One-way event workloads submit their configured message count per sender frame,
with direction and payload set by the case; exact delivery/input checks run
outside timing. Round-trip and RPC workloads instead use sequential reply-gated
loops. RPC captures actual replies, and both report RTT including public API and
scheduling costs. Each event category prints a sender-FPS-sorted table, with FPS
scale against Native and engine send KB/s.
`--category all` returns flat rows grouped in
category order; each row retains its `caseId`. These local diagnostics remain
separate from canonical ranking evidence.

To repeat the same workload without restarting Play, run this in Studio's
**client** Command Bar after the previous run finishes:

```luau
require(game.ReplicatedStorage.RelayBenchmark.Quick.Session).run()
```

## Iterate

Edit [Config.luau](Config.luau) to choose the workload and duration. Defaults are
`state-burst-c2s`, 30 warmup frames, 120 measured frames, 0.25 seconds of quiet,
a 15-second timeout, and `autoRun = true`. Set `autoRun = false` for manual runs.
Round-trip requests share one `timeoutSeconds` budget per warmup or measured
phase, including event-echo waits for `tiny-round-trip` and the actual RPC
reply for `tiny-rpc`.
Each `.run()` performs complete rotations with at least three rounds, using those
frame counts per round and warmup before each adapter's measurement. The default
two-adapter selection runs four rounds; all ten adapters run ten rounds. Every
adapter occupies each position equally often within a run. The first adapter
rotates one position each round and one position across reruns; results print
only after every round passes. The same Play session and initialized libraries
are reused, so balanced positions do not remove shared-session or time-varying
load effects. The rotation balances position, not predecessor: for adapters
listed as A, B, C, D, each adapter has the same predecessor whenever it is not
first. The plan does not control carryover across round boundaries.

| `caseId` | Payload category | Work per frame |
| --- | --- | --- |
| `tiny-steady-c2s` | Booleans | 1 Tiny message |
| `state-steady-c2s` | Mixed state | 1 State message |
| `state-burst-c2s` | Mixed state | 4 State messages |
| `state-broadcast-s2c` | Mixed state | 1 State broadcast to the single client |
| `state-broadcast-burst-s2c` | Mixed state | 4 State broadcasts to the single client; quick diagnostic only |
| `tiny-round-trip` | Booleans | Sequential Tiny event echo; frame settings become request counts |
| `tiny-rpc` | Booleans | Sequential Tiny reply through Relay Request/Await or BlinkBlox Invoke; RTT includes public API and Heartbeat scheduling |
| `schema-signed-c2s` | Numbers | 1 sequence + i8/i16/i32 tuple; matched libraries with `--category numbers` |
| `schema-vector2-c2s` | Vectors | 1 sequence + native Vector2 tuple; Relay only |
| `schema-string-c2s` | Strings | 1 sequence + varied 64-byte string tuple; matched libraries with `--category strings` |
| `schema-vector3-c2s` | Vectors | 1 sequence + Vector3F32 tuple; matched libraries with `--category vectors` |
| `schema-cframe-c2s` | CFrames | 1 sequence + native CFrame tuple; Relay only |
| `schema-composite-c2s` | Entity arrays | 1 sequence + 16 `{entityId:u16, score:i32, enabled:boolean}` records; matched native, Relay, and BlinkBlox (121-byte Relay frame) |
| `schema-compact-numbers-c2s` | Compact numbers | 1 sequence + a struct containing u24, i24, f16, f24, f64; Relay only |
| `schema-buffer-c2s` | Buffers | 1 sequence + a varied binary buffer up to 64 bytes; Relay only |
| `schema-bounded-c2s` | Bounded collections | 1 sequence + explicit minimum/fixed-length strings, buffers, arrays, maps and sets; Relay only |
| `schema-quantized-c2s` | Quantized values | 1 sequence + wide scalar grids, quantized Vector2/Vector3 and compact CFrame; Relay only |
| `schema-packed-c2s` | Packed values | 1 sequence + packed booleans, enums, optionals and arrays; Relay only |
| `schema-color3-c2s` | Colors | 1 sequence + native Color3 and RGB8 Color3; Relay only |

Tiny is `{sequence:u32, enabled:boolean}`. State is `{sequence:u32,
entityId:u16, position:Vector3, yaw:f32, health:u8}`. The sequence field is
present in every schema diagnostic too; the category describes the additional
payload data.

Build an individual schema diagnostic without editing Config:

```powershell
lune run benchmarks/quick/build.luau --case schema-compact-numbers-c2s
lune run benchmarks/quick/build.luau --case schema-buffer-c2s
```

`--case` accepts the `schema-*` case IDs above and selects only `relay-reliable`.
It overrides the case in the built place while retaining Config's durations and
other settings. It cannot be combined with `--category`, `--all`, or receive
profiling. The existing five-category `--category all` suite, adapter schemas,
and Event V1 baselines are unchanged.

The new cases exercise Relay's whole-tuple buffer path. Compact numeric and
quantized formats are separate workloads from the legacy native-tuple numbers
and state cases. Inputs include values that round during encoding; receive
comparisons independently check the expected precision or grid, while local
input checks remain exact. Buffer and nested collection captures own their
copies, so later mutation cannot change a captured receipt. The packed case
alone enables definition-level `bitPacking`. Fixture construction and final
payload verification stay outside timing; capture validation/copying remains
part of the receive callback. These are local diagnostics without cross-library
ranking or measured performance claims.

The `schema-*` cases remain Relay-only when selected directly through `Config`;
the `--category` suite uses matched shared endpoints for strings, numbers,
Vector3, and the fixed 16-record composite across their supported libraries.
Build the composite comparison with `--category composite`; it selects native,
Relay, and BlinkBlox by default. Vector2 and CFrame remain Relay-only
diagnostics. Select a Relay-only case in Config, then build with
`--adapters relay-reliable`, or select it using `--case`. Only `schema-composite-c2s` supports receive
profiling; other schema cases reject it. These diagnostics do not extend Event
V1. Fixture construction stays outside timing. CFrame input preservation checks
all local components and zero signs exactly; delivery comparison requires exact
fixture translation and finite rotation-component differences at most 0.0001.

To sync edits into the open place with the Rojo Studio plugin:

```powershell
rojo serve .tmp/relay-quick.project.json
```

Stop Play, sync changes, and press F5 again after editing source or Config;
already-required modules retain their cached values during a running session.
Rerunning `.run()` is for additional measurements of the loaded code. The
generated project references source files directly, so rebuilding or syncing
uses your latest edits. With `--case`, Config is copied into the project at build
time; rebuild after changing its defaults. Rebuild and reopen the place when changing adapter
selection. The default project can also be built directly:

```powershell
rojo build benchmarks/quick/quick.project.json --output .tmp/relay-quick.rbxlx
```

## Include installed external libraries

Use the existing pinned dependencies and generated adapters:

```powershell
lune run benchmarks/quick/build.luau --all
lune run benchmarks/quick/build.luau --adapters native-reliable,relay-reliable,quicknet,zap
```

Available external IDs are `quicknet`, `bytenet`, `satset`, `warp`, `blink`,
`blinkblox`, `zap`, and `netray-compile`. Suphi-Packet remains excluded. Missing or changed
pinned artifacts fail the build; the quick builder does not download or regenerate
anything. For first-time preparation,
follow the [adapter guide](../adapters/README.md). Generated-adapter verification
also checks the complete installed dependency set through the existing verifier.

## Profile receive callbacks

The default `state-burst-c2s` case supports profiling. You can also select
`tiny-steady-c2s`, `state-steady-c2s`, `state-broadcast-s2c`, or
`state-broadcast-burst-s2c`, then build the native/Relay profile:

```powershell
lune run benchmarks/quick/build.luau --profile-receive
```

For the existing RR3 composite fixture, select `schema-composite-c2s` in Config
and build its Relay-only profile:

```powershell
lune run benchmarks/quick/build.luau --profile-receive --adapters relay-reliable
```

This profile retains the same fixed 16 records and 121-byte reliable frame;
it adds no new schema or workload. Other adapter selections reject before the
profile snapshot is created.

The builder prints a unique place and project under
`.tmp/relay-quick-profile-<token>/`. Open that place and press Play. It contains
isolated copies of every project input, including fixtures, contracts and shared
support code. Its manifest records the source and snapshot hashes plus the
finished project and place hashes. Rebuild to capture later edits; the ordinary
quick project continues to use live source. Profiling accepts only
`native-reliable` and `relay-reliable` and never changes production source files.

[ReceiveInstrumentation](ReceiveInstrumentation.luau) selects the two Relay
sessions and the native adapter by their exact snapshot paths. It uses
[ProfileSource](ProfileSource.luau) to find calls inside their owning functions,
ignoring whitespace, comments and text inside strings. The manifest saves the
four original callback bindings. A missing, ambiguous or unsupported call
stops the build. If a measured function moves or changes its argument layout,
check the scope boundaries and run `lune run benchmarks/tests/quick-receive-profile.luau`.

Rows labeled `profile=receive-callback` include callback elapsed mean, median and
p95 alongside the existing sender public-call timings. The timer wraps the actual
server callback for C2S or client callback for S2C, including Relay's validation,
admission on the server, RR3 buffer decoding for the composite fixture, and
dispatch plus the shared capture sink. It excludes
network transit, engine decoding and scheduling before callback entry. Elapsed time can include
callback yields and adds instrumentation overhead; these rows must remain
separate from `profile=unprofiled` diagnostics. Neither elapsed metric is isolated
CPU time, and sender and receiver samples must not be added into a latency figure.
Composite samples include the bounded nested capture copy and do not isolate
codec cost.
Round-trip and the other five `schema-*` cases remain unsupported by this profile.
Changed source or fixture hashes require a separate diagnostic cohort; never
relabel an earlier snapshot as measuring the new inputs.

Each round retains `receiveCallbackSamples` and its `receiveCallbacks` summary.
Recording is bounded to 2,400 callbacks per warmup or measured phase; incorrect
counts, incomplete callbacks or deliveries outside their phase invalidate the
profile. Round summaries remain separate rather than pooling their samples.
For C2S, server samples are returned only after delivery/input verification and
the quiet interval, outside sender timing. Late profile faults still invalidate
earlier rows from the same Play session.

## Capture send and receive CPU scopes with LibMP

Add the pinned SDK to the existing receive-profile build:

```powershell
lune run benchmarks/quick/build.luau --profile-receive --libmp <path-to-pinned-LibMP.luau>
```

The builder accepts SDK revision `23573b949ed027fdf8820f969bea525b96c357cc`,
verifies its SHA-256, and copies it into the isolated profile snapshot. Ordinary
builds do not include or load the SDK. This option supports the existing Tiny,
State, and Relay-only composite C2S workloads with the receive-profile adapters.
S2C, round-trip, and category suites reject it.

Open the generated place and use ordinary client Play. Each measured phase
wraps the actual non-yielding send loop in
`RelayQuickCPU/<session-token>/<capture-ordinal>` directly inside `PreSimulation`.
The report retains the case and adapter IDs; unique markers keep short reruns
from matching earlier phases in the rolling buffer. After four additional
Heartbeats, the client copies a compressed snapshot without pausing the shared
profiler. Solo Play uses separate user-managed slots 1 and 2 for the client and
server so their capture, save and reset operations can overlap. Each side
resets its slot after saving, including when saving fails. The delay helps
collect trailing scopes without establishing a drain fence. The bounded reader
matches exact CPU enter/exit pairs by timer, thread,
and regular/absolute frame IDs in the latest eight frames. Capture retains 16
frames; the reader also accepts older captures of up to 32 frames.

Rows use `profile=receive-callback+libmp-cpu`; each `row.rounds` entry retains
`cpuCapture`, including pairs, normalized-tick durations, format versions, and
scan status. `receiverCpuCapture` retains the server's separately marked receive
capture from the same measured round. The server starts capture at the existing
Begin boundary and pauses/snapshots four Heartbeats after the final expected delivery,
after the callback scopes close. This preserves the receiver window before
sender analysis can evict it; the delay remains diagnostic, not a drain fence.
Ordinary Play uses a process-wide profiler source: unique marker roots separate
send and receive work. The receiver owns the final pause so late deliveries stay
recorded; the two buffers can contain different frame windows.

Each measured round prints a compact report for both sides: capture/scan status,
observed marked-work pairs, inclusive stage means/maxima, and the three slowest
frame intervals in the latest-eight-frame scan window. Inspect the exact root
pair count and the observed stage totals on each frame and thread before
attributing work to a slow frame. Stage markers in isolated
Relay copies cover `send.validate-encode`, `send.handoff`,
`receive.validate-decode`, and `receive.dispatch`; the existing callback wrapper
adds `receive.total`. Validation and codec work stay fused where Relay already
combines them. Dispatch includes the non-yielding benchmark handler and capture
sink. For plain reliable sends, two child scopes inside `send.handoff` cover
the live integrity check (`send.check-transport`) and the protected synchronous
call through Relay's fire helper to `RemoteEvent:FireServer` (`send.fire-server`).
The enclosing scope also includes bookkeeping and the child marker overhead.
Parent and child durations overlap; do not add them or call them isolated CPU
utilization. These scopes support synchronous fixtures, not yielding handlers.
Ordinary and receive-only builds do not insert the extra stage wrappers.
Native timer names are limited to 63 bytes, so stage names use two-byte suffixes
under the unique root (`sv`, `sh`, `ct`, `fs`, `rt`, `rv`, `rd`); reports show the readable
stage names above.

Code sharing the running Session module can read its latest report or buffer
in either client or server context:

```luau
local quick = require(game.ReplicatedStorage.RelayBenchmark.Quick.Session)
local report = quick.getCpuReport()
local snapshot = quick.getCpuSnapshot()
if report then
	print(require(game.ReplicatedStorage.RelayBenchmark.Quick.CpuProfile).render(report))
end
```

The native smoke's MCP command contexts returned nil from these module-local
getters; use the printed compact reports in that environment.

Only the latest compressed buffer is retained, up to 4 MiB after capture
allocation; SDK decoding can use more memory. Scans
stop at 32,768 steps and retain at most 128 pairs; caps and failures remain in
the report. A stopped scan does not prove marker absence. These are instrumented
scope observations with `timingQualified = false` and `rankingQualified = false`.
PreSimulation pacing and capture/analysis overhead make these rows separate
from ordinary and receive-only profiles. CPU analysis is outside sender timing
but precedes the delivery acknowledgement, so these rounds omit delivery
confirmation and acknowledgement-tail metrics. The SDK backend must be available.
A State-burst C2S smoke on Studio `0.742.0.7421053` verified all 1,440 measured
deliveries over three rounds, with sender/receiver pairs and all five stage
markers observed in every round. This validates that collector path; it does
not qualify timing or rankings, other workloads, or other Studio versions.
A follow-up smoke with 1,000 ms outbound delay also verified all deliveries
and observed both sides and all stages, with receive windows over 200 frames
later than send windows. It exercises active compressed sender snapshots and
continued recording through late receive work.
Two fresh State-burst C2S runs on Studio `0.748.0.7481526` with separate slots
also verified 1,440 deliveries per run and observed both sides and all five
stage markers in every round.

For investigations, start with one real workload in the working execution
context and check its exact enter/exit pair before expanding descriptor or
thread searches. Reuse a retained LibMP buffer or the
[saved HTML analysis CLI](../profiling/html/README.md) before collecting again;
use computer use only for a specific visual or capture-control question.
For edits here, run the affected existing checks: `libmp-cpu-profile.luau` for
the reader, `quick-benchmark.luau` for session behavior, and
`quick-receive-profile.luau` for builds, all under `benchmarks/tests/`.
Repeat a passing check only after a relevant edit or a concrete new concern.

### Profile one State burst transport check

The `relay-reliable` adapter sends a State-shaped payload through ordinary
[reliable event sends](CoreAdapters.luau). This probe measures transport work.
It bypasses the State queue, replacement and drain paths.

With `Config.caseId` set to `state-burst-c2s`, build a place for one probe:

```powershell
lune run benchmarks/quick/build.luau --profile-receive --libmp $sdk --adapters relay-reliable --transport-probe descriptor
```

Set `$sdk` to the pinned SDK file. Run the printed place in Solo Play or pass it
to the [archive command](archive.luau) with a fresh output directory. Use the
same command without `--transport-probe` for a control. Choose one probe per
build so that the other probes do not add overhead to the measured send.

| Probe | Work inside the marker | Native suffix |
|---|---|---|
| `descriptor` | Read the live descriptor value and compare it with the compiled descriptor | `dv` |
| `names` | Read and check the descriptor and reliable remote names | `ln` |
| `identity` | Compare the two returned children with the owned leaves in either order. Enumeration and the length check precede this scope. | `ci` |
| `empty` | Call an empty helper to observe the cost inside an otherwise empty marker | `em` |

In `receipt.json`, each client entry in `captureQuality.captures` has a
`matchedTransport` summary for the selected probe. `meanDurationMs` and
`parentMeanDurationMs` use the same `matchedSends` denominator.
`durationRatio` compares the probe total with the `send.check-transport` total.
A frame and thread contribute only when all four sender stages and the probe
have the expected send count for the observed roots. This check compares counts.
Individual interval containment requires inspecting the [saved HTML marker intervals](../profiling/html/README.md),
so `scopeNestingVerified` is false in this summary. With no matching
sends, the receipt omits timings. Keep the empty probe as a separate observation:
some profiler work falls outside the child markers. Record drift between control
launches before interpreting a candidate change.

```powershell
$receipt = Get-Content .tmp/quick-archive/receipt.json -Raw | ConvertFrom-Json
$receipt.captureQuality.captures | Where-Object side -eq 'client' | ForEach-Object matchedTransport
```

## Read the output

Every metric prints the median and `[min..max]` of the round values. For
example, `frame p95` is the median of the per-round p95s, not a pooled p95.
The range describes observed spread; it is not a confidence interval. Returned
rows retain each round in `row.rounds` and the aggregate statistics in
`row.summary`. Verified counts total the measured deliveries across all rounds.
Each round also retains `callSamples`, `frameSamples`, and `floorSamples` in
seconds, using the bounded arrays collected by the existing timing loop. Frame
samples are empty for the sequential round-trip probe. Summaries are computed
after timing, and rounds and reruns remain separate observations.

After the per-adapter lines, `.run()` prints a compact summary table. Workload
rows sort by median sender FPS, highest first; ties sort by adapter ID. FPS scale
is each row's median sender FPS divided by the `native-reliable` median from this
same run. It is `N/A` when that run has no single positive native baseline. For
S2C workloads, `NativeBroadcast` and `AdapterFanOut` use separate tables, each
with its own order and native baseline; a fan-out table without a native row
shows `N/A` scale. Do not compare values across those broadcast modes. Send KB/s
is the median time-weighted engine-wide `Stats.DataSendKbps` rate, not per-library
wire size. The table's order is for local diagnostics only: quick rows keep
`rankingEligible = false`, `.run()` returns adapters in their original order,
and the values are not a canonical or independent-session ranking. RTT-only
runs instead sort average request/echo RTT from lowest to highest and show RTT
average and p95 in milliseconds; RTT is never converted to FPS. `Sent / verified`
shows the measured messages sent and verified after the run completes.
S2C rows also retain their resolved `broadcastMode` (`NativeBroadcast` or
`AdapterFanOut`) in returned and archived data. Other workloads omit that
field.

For one-way workloads, `offered msg/s` uses the paced sender interval, so it
describes offered load, not the adapter's maximum throughput. Quick submits a
fixed number of messages per sender frame rather than at a fixed wall-clock
rate, so slower frames can produce fewer submissions within a shared time
window. Round-trip and RPC workloads instead wait for each echo or reply before
sending the next request. Use a separate fixed-rate study when the comparison
requires equal planned load, accounting for missed slots, local refusals, and
deliveries that were not verified.
`delivery confirmation` measures from the start of the measured send window
until delivery is acknowledged, using only the sender's local clock. C2S ends
when the receiver's acknowledgement returns; S2C ends when the receiver's
acknowledgement reaches the sender. This includes
the paced window and control-message/scheduling overhead, but excludes deliberate
quiet waits and full payload verification. It is not pure network latency or
an exact last-delivery timestamp. The round-trip case reports request/echo RTT
instead of this extra confirmation metric.

Public-call average, median and p95 measure raw microseconds per message,
including loop overhead and explicit flushes before return; deferred transport
and receive work are outside those metrics. For burst cases, each sample is the
four-call frame duration divided by four, so its p95 is a p95 of frame-batch means,
not a distribution of individually timed messages. `no-op floor avg` runs the identical timed loop with an
empty operation before each paced phase. It makes the harness timing floor
visible without subtracting it or changing the real measurements. Differences
near that floor need more evidence before attributing them to a library.

The acknowledgement tail measures from final submission return until the same
delivery acknowledgement, using the sender's local clock. It excludes the paced
send window but includes acknowledgement/control/scheduling overhead. It is not
the canonical shared-clock drain or an exact last-receipt timestamp. Both timing
definitions stay separate, and RTT remains the request/echo metric.

The burst broadcast workload reuses the State payload and existing flush boundary
without changing the canonical Event V1 workload. Its results cannot be compared
as if they were canonical `state-broadcast-s2c` results.

Frame average/p95 and sender FPS measure sender frame intervals. Raw engine send
KB/s (kilobytes per second) is an engine-wide diagnostic, not per-library wire size.

Deterministic payloads and exact delivery are checked outside timing; failures
invalidate the session's results. Setup, warmup, and quiet intervals are outside
measurement. All adapters share one local Studio session, so order, frame caps,
background load, and retained library state can affect these short samples.
Do not mix them with the canonical benchmark results.
For fresh-session baseline/identical-control comparisons, use the existing
[paired broadcast study](../README.md#collect-a-paired-broadcast-study).
Repeating `.run()` retains the same loaded source; it does not create an
independent process sample or reload an edited candidate.

Receivers keep observing between runs. A late delivery failure sets `QuickStatus`
to `Failed` and prints an invalidation warning, including while the client is
idle. All rows returned by `.run()` share `row.validity`; a terminal failure sets
`row.validity.valid` to `false` and records `row.validity.failure`, invalidating
earlier runs from the same Play session too. Stop/Play after a failure.

After both sides finish validation, stopping Play closes the session without
invalidating successful results or printing a failure warning. Departure during
an unfinished run remains a failure. A closed session requires a new Play session;
normal closure tears down adapters, so deliveries suppressed by teardown are no
longer checked.
