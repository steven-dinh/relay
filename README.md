# Relay

Relay is a standalone Roblox event library with fixed schemas, reliable delivery
by default, and optional per-event unreliable delivery. It has no runtime
dependencies. This checkout documents Relay `0.3.1`. The Wally package is
private. Each GitHub release starting with `v0.2.0` preserves matching docs
and examples in its tag and source ZIP.

## Documentation

### Get started

- [Quickstart](https://steven-dinh.github.io/relay/)
- [API and protocol guide](https://steven-dinh.github.io/relay/guide.html)
- [Examples](examples/README.md)

### API and compatibility

- [Development API and protocol reference](https://github.com/steven-dinh/relay/blob/main/docs/reference.md)
- [Upgrade compatibility](docs/reference.md#upgrade-compatibility)
- [Environment and support](docs/reference.md#environment-support-and-reporting)
- [Published v0.2.0 API and protocol reference](https://github.com/steven-dinh/relay/blob/v0.2.0/docs/reference.md)

### Project information

- [Changelog](https://steven-dinh.github.io/relay/changelog.html)
- [Benchmarks](https://steven-dinh.github.io/relay/benchmarks.html)
- [Security policy](SECURITY.md)
- [Relay Tools development integration](scripts/tooling/README.md)

## Install Relay

Download [Relay v0.3.1](https://github.com/steven-dinh/relay/releases/download/v0.3.1/Relay-v0.3.1.rbxmx)
and import the model into `ReplicatedStorage`. Add the ModuleScript and scripts
from [`examples/quickstart/`](examples/quickstart/) to the locations shown on the
[quickstart page](https://steven-dinh.github.io/relay/), then press Play.
The server prints each received Ping in Studio's Output window. Change
`Ping:Send(1)` in the client script to `Ping:Send(2)` to verify that your edit
arrives at the server.

The [0.3.1 source ZIP](https://github.com/steven-dinh/relay/releases/download/v0.3.1/Relay-v0.3.1-source.zip)
includes the matching [API reference](https://github.com/steven-dinh/relay/blob/v0.3.1/docs/reference.md)
and [examples](https://github.com/steven-dinh/relay/tree/v0.3.1/examples).

Build the quickstart place from the repository root:

```sh
rojo build examples/quickstart/default.project.json --output relay-quickstart.rbxlx
```

## Development setup

Install [Rokit](https://github.com/rojo-rbx/rokit) `v1.2.0`. From the repository
root, build Relay:

```sh
rokit install
rojo build default.project.json --output relay.rbxmx
```

Import `relay.rbxmx` into `ReplicatedStorage`. For strict consumer typing, enable
Workspace's `UseNewLuauTypeSolver` in Studio and use `--!strict` in your scripts.
Place the shared definition module in `ReplicatedStorage` so both server and
client can require it.

## Shared definition

```lua
--!strict
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Relay = require(ReplicatedStorage.Relay)
local s = Relay.schema

local definition, definitionError = Relay.define({
    name = "Gameplay",
    version = 1,
    events = {
        Input = s.clientToServer(1, s.fields(
            { sequence = s.u32() },
            { enabled = s.boolean() }
        )),
    },
})

assert(definition, definitionError and definitionError.message)
return definition
```

Use the [server](examples/reliable-events/Server.server.luau) and
[client](examples/reliable-events/Client.client.luau) scripts as a starting
point. Both show listener and session cleanup. See [all examples](examples/README.md)
for more patterns.

## Protocol and abuse limits

Relay validates and bounds incoming payload work, but schemas do not authorize
gameplay. Your game owns permission checks. See the [full protocol and
abuse-limit contract](docs/reference.md#protocol-and-abuse-limits).

## Contributing

On a clean checkout, use the pinned tools and prepare the benchmark inputs as in
[CI](.github/workflows/ci.yml). With Rokit v1.2.0 installed, run from the
repository root:

```sh
rokit install
lune run scripts/acquire-benchmark-libraries.luau --all
lune run scripts/generate-benchmark-adapters.luau --all
lune run scripts/verify-foundation.luau
```

For an advisory first check during development, use
`lune run scripts/verify-foundation.luau --first --dry-run`, then omit `--dry-run`
to execute the displayed plan. Selection uses the net worktree diff against
HEAD and includes untracked files. The plan prints its mappings and reasons.
Unknown files, deletions, renames and an empty change set fall back to the full gate.
Always run the default full command before completion. Advisory checks do not
replace correctness, package, build, CI or independent review requirements.

Each invocation without `--dry-run` reserves an ignored `.tmp/verification/`
directory. Its `report.json` records the revision, dirty source fingerprint and
each check with its status, including passed, failed, blocked or skipped.
Successful runs remove generated artifacts. Failed runs retain them.
Interrupted runs may leave owned directories for inspection. Clean up only the
exact completed run directory.
The type check covers every module in `src/`, positive and negative consumer
fixtures, and the examples. It uses pinned, hash-verified definitions and
isolated sourcemaps. The legacy definitions cache is read-only. Verification
does not launch Studio or qualify benchmark measurements. Native checks require
a coordinated quiet window.

## License

[MIT](LICENSE)
