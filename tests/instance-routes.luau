local roblox = require("@lune/roblox")
local Definition = require("../src/Definition")
local BatchFrame = require("../src/internal/BatchFrame")
local NativeRuntime = require("./support/NativeCodec")
local ServerRuntime = require("./support/ServerRuntime")
local ClientRuntime = require("./support/ClientRuntime")

local world = NativeRuntime.World
local scope = roblox.Instance.new("Folder")
scope.Parent = world
local outside = roblox.Instance.new("Folder")
outside.Parent = world
local part = roblox.Instance.new("Part")
part.Parent = scope
local other = roblox.Instance.new("Part")
other.Parent = scope
local outsidePart = roblox.Instance.new("Part")
outsidePart.Parent = outside
local wrongClass = roblox.Instance.new("Folder")
wrongClass.Parent = scope

local function event(id, direction, delivery, queue, many)
    local shape = { type = "Instance", className = "BasePart" }
    if many then shape = { type = "array", element = shape, maximumLength = 16 } end
    shape.name = "target"
    return { id = id, direction = direction, delivery = delivery, queue = queue, fields = { shape } }
end
local definition = assert(Definition.define({ name = "InstanceRoutes", version = 1, events = {
    UnreliableIn = event(1, "ClientToServer", "Unreliable"),
    UnreliableOut = event(2, "ServerToClient", "Unreliable"),
    OrderedIn = event(3, "ClientToServer", "OrderedUnreliable"),
    OrderedOut = event(4, "ServerToClient", "OrderedUnreliable"),
    BatchIn = event(5, "ClientToServer", "Reliable", "Batch"),
    BatchOut = event(6, "ServerToClient", "Unreliable", "Batch"),
    StateIn = event(7, "ClientToServer", "Unreliable", "State"),
    StateOut = event(8, "ServerToClient", "Reliable", "State"),
    ManyIn = event(9, "ClientToServer", "Unreliable", nil, true),
    PlainIn = { id = 10, direction = "ClientToServer", queue = "State",
        fields = { { name = "value", type = "u8" } } },
    MixedRefIn = event(11, "ClientToServer", "Reliable", "State"),
    PlainOut = { id = 12, direction = "ServerToClient", delivery = "Unreliable", queue = "Batch",
        fields = { { name = "value", type = "u8" } } },
    WideIn = { id = 13, direction = "ClientToServer", delivery = "Unreliable", queue = "Batch", fields = {
        { name = "target", type = "Instance", className = "BasePart" },
        { name = "text", type = "string", maximumBytes = 432 },
    } },
} }))
local compiled = assert(Definition.get(definition))
local function options(capacity)
    return { instanceRoot = scope, inboundRate = {
        perPlayer = { capacity = 1024, refillPerSecond = 1 },
        aggregate = { capacity = 4096, refillPerSecond = 1 },
        bytes = {
            perPlayer = { capacity = capacity or 32768, refillPerSecond = 1 },
            aggregate = { capacity = capacity or 32768, refillPerSecond = 1 },
        },
    } }
end
local runtime = ServerRuntime.new()
local player, secondPlayer = runtime:addPlayer(), runtime:addPlayer()
local server = assert(runtime.server.create(definition, options()))
local eventCount = 0
for _ in compiled.events do eventCount += 1 end
assert(#runtime.frameContexts == eventCount + 1,
    "queued codecs are shared with immediate sends except PlainIn, which also needs native tuple validation")
assert(server:Start())
local reliable, unreliable = runtime:remote(), runtime:unreliableRemote()
local clientRuntime = ClientRuntime.create()
local _, _, clientReliable, clientUnreliable = clientRuntime:transport(compiled.descriptor, true)
local client = assert(clientRuntime.module.create(definition, { startupTimeoutSeconds = 3 }))
local function forwardClient(transport, id, ...)
    local target = if transport.Name == "Unreliable" then unreliable else reliable
    target.OnServerEvent:Fire(player, id, ...)
end
clientRuntime.onFire = forwardClient
runtime.afterFire = function(target, id, ...)
    if target ~= player then return end
    local fired = runtime.fires[#runtime.fires]
    local remote = if fired.remote.ClassName == "UnreliableRemoteEvent" then clientUnreliable else clientReliable
    remote.OnClientEvent:fire(id, ...)
end
assert(client:Start(), "native reference stream initialization")
local received = {}
for _, name in { "UnreliableIn", "OrderedIn", "BatchIn", "StateIn", "ManyIn" } do
    assert(server.events[name]:Connect(function(sender, value)
        assert(sender == player)
        if name == "ManyIn" then
            assert(#value == 16)
            for _, reference in value do assert(reference == part) end
        else
            assert(value == part or value == other)
        end
        received[name] = (received[name] or 0) + 1
    end))
end
for _, name in { "UnreliableOut", "OrderedOut", "BatchOut", "StateOut" } do
    assert(client.events[name]:Connect(function(value)
        assert(value == part or value == other)
        received[name] = (received[name] or 0) + 1
    end))
end
assert(server.events.PlainIn:Connect(function(sender, value)
    assert(sender == player and value == 7)
    received.PlainIn = (received.PlainIn or 0) + 1
end))
assert(server.events.MixedRefIn:Connect(function(sender, value)
    assert(sender == player and value == part)
    received.MixedRefIn = (received.MixedRefIn or 0) + 1
end))

assert(client.events.UnreliableIn:Send(part))
assert(server.events.UnreliableOut:Send(player, part))
assert(received.UnreliableIn == 1 and received.UnreliableOut == 1)
assert(client.events.ManyIn:Send(table.create(16, part)) and received.ManyIn == 1,
    "checked reference envelopes admit sixteen sidecars beyond the ordinary argument cap")
assert(client.events.OrderedIn:Send(part))
local ordered = clientRuntime.fires[#clientRuntime.fires]
assert(buffer.readu8(ordered[2], 0) == 6 and ordered.n == 3)
local newer = buffer.create(buffer.len(ordered[2]))
buffer.copy(newer, 0, ordered[2])
buffer.writeu32(newer, 7, 2)
unreliable.OnServerEvent:Fire(player, 3, newer, wrongClass)
assert(received.OrderedIn == 1)
unreliable.OnServerEvent:Fire(player, 3, newer, part)
unreliable.OnServerEvent:Fire(player, 3, newer, part)
assert(received.OrderedIn == 2 and server:GetDiagnostics().events.OrderedIn.stale == 1,
    "a malformed ordered reference does not advance the stream high-water")
assert(server.events.OrderedOut:Send(player, part) and received.OrderedOut == 1)

do
    local stale = assert(client:CreateBatch(0.02))
    local departed = roblox.Instance.new("Part")
    departed.Parent = scope
    assert(stale.events.BatchIn:Send(departed))
    departed.Parent = nil
    local before = #clientRuntime.fires
    local ok, problem, report = stale:Flush()
    assert(not ok and problem.code == "InvalidPayload" and report.logicalHandoffs == 0
        and #clientRuntime.fires == before, "the first handoff must recheck live reference scope")
end

local inputBatch = assert(client:CreateBatch(0.02))
assert(inputBatch.events.BatchIn:Send(part) and inputBatch.events.BatchIn:Send(other))
assert(inputBatch:Flush() and received.BatchIn == 2)
local batch = clientRuntime.fires[#clientRuntime.fires]
assert(batch[1] == 0 and batch.n == 4 and buffer.readu8(batch[2], 0) == 5
    and buffer.readu8(batch[2], 3) == 2, "queued local slots carry concatenated native sidecars")
local beforeInvalid = server:GetDiagnostics().counters.invalidPayload
reliable.OnServerEvent:Fire(player, 0, batch[2], part, outsidePart)
reliable.OnServerEvent:Fire(player, 0, batch[2], part, nil)
assert(received.BatchIn == 2 and server:GetDiagnostics().counters.invalidPayload == beforeInvalid + 2,
    "a bad late record or missing sidecar rejects the entire frame")
local outputBatch = assert(server:CreateBatch({ player }, 0.02))
local plainCalls = 0
assert(client.events.PlainOut:Connect(function() plainCalls += 1 end))
assert(outputBatch.events.PlainOut:Send(7) and outputBatch.events.BatchOut:Send(part) and outputBatch:Flush())
assert(plainCalls == 1 and received.BatchOut == 1)
local outputPacket = runtime.fires[#runtime.fires].values[2]
clientUnreliable.OnClientEvent:fire(0, outputPacket, wrongClass)
assert(plainCalls == 1 and received.BatchOut == 1 and client:GetDiagnostics().events.BatchOut.invalidPayload == 1,
    "a wrong-class final sidecar rejects the entire client frame before the plain callback")
local mixedBatch = assert(client:CreateBatch(0.02))
assert(mixedBatch.events.PlainIn:Send(7) and mixedBatch.events.MixedRefIn:Send(part))
assert(mixedBatch:Flush() and received.PlainIn == 1 and received.MixedRefIn == 1,
    "format5 FIFO frames decode ordinary and reference rows together")
local mixed = clientRuntime.fires[#clientRuntime.fires]
reliable.OnServerEvent:Fire(player, 0, mixed[2], outsidePart)
assert(received.PlainIn == 1 and received.MixedRefIn == 1,
    "a malformed late reference row cannot partially dispatch an earlier ordinary row")

local inputState = assert(client:CreateState(0.02))
assert(inputState.events.StateIn:Put(1, "Normal", part))
assert(inputState:GetStatus().pendingBodyBytes == 13, "retention charges eight units per sidecar")
assert(inputState.events.StateIn:Put(1, "High", other))
assert(inputState:Flush() and received.StateIn == 1 and inputState:GetStatus().pendingBodyBytes == 0)
assert(inputState.events.PlainIn:Put(2, "Normal", 7)
    and inputState.events.MixedRefIn:Put(3, "Normal", part))
assert(inputState:Flush() and received.PlainIn == 2 and received.MixedRefIn == 2,
    "format5 State frames decode mixed ordinary and reference rows atomically")
local outputState = assert(server:CreateState({ player }, 0.02))
assert(outputState.events.StateOut:Put(1, "Normal", part))
assert(outputState:Flush() and received.StateOut == 1)
local outputBroadcastState = assert(server:CreateBroadcastState(0.02))
assert(outputBroadcastState.events.StateOut:Put(2, "Normal", part))
local sharedStateOk, _, sharedStateReport = outputBroadcastState:Flush()
local sharedStateFire = runtime.fires[#runtime.fires]
local sharedStateReferences = { n = 1, sharedStateFire.values[3] }
local sharedStateHeader = assert(BatchFrame.header(sharedStateFire.values[2], 8_192, sharedStateReferences))
assert(sharedStateOk and sharedStateReport.selected == 1 and sharedStateReport.reliableHandoffs == 1
	and sharedStateReport.logicalHandoffs == 1 and sharedStateFire.kind == "broadcast"
	and sharedStateFire.remote == reliable and sharedStateFire.values.n == 3 and sharedStateFire.values[1] == 0
	and sharedStateFire.values[3] == part and sharedStateHeader.format == 5 and sharedStateHeader.kind == 2
	and sharedStateHeader.count == 1 and sharedStateHeader.referenceCount == 1,
	"shared State broadcasts preserve native Instance sidecars in the existing kind-2 format")

local moving = roblox.Instance.new("Part")
moving.Parent = scope
local outputBroadcast = assert(server:CreateBroadcastBatcher(0.02))
assert(outputBroadcast.events.BatchOut:Send(moving) and outputBroadcast:Flush()
	and received.BatchOut == 1, "shared queue broadcasts preserve native Instance sidecars")
local broadcastFire = runtime.fires[#runtime.fires]
local broadcastHeader = assert(BatchFrame.header(broadcastFire.values[2], 900,
	{ n = 1, broadcastFire.values[3] }))
assert(broadcastFire.kind == "broadcast" and broadcastFire.remote == unreliable
	and broadcastFire.values.n == 3 and broadcastFire.values[1] == 0
	and broadcastHeader.format == 5 and broadcastHeader.kind == 1
	and broadcastHeader.count == 1 and broadcastHeader.referenceCount == 1
	and broadcastFire.values[3] == moving,
	"one FireAllClients call carries the exact Instance reference sidecar")
assert(outputBroadcast.events.BatchOut:Send(moving))
moving.Parent = outside
local beforeInvalidBroadcast = #runtime.fires
local broadcastOk, broadcastProblem = outputBroadcast:Flush()
assert(not broadcastOk and broadcastProblem.code == "InvalidPayload"
	and #runtime.fires == beforeInvalidBroadcast and outputBroadcast:GetStatus().state == "Terminal",
	"broadcast flush rechecks Instance scope before native handoff and never replays")
moving.Parent = scope
local invalidState = assert(server:CreateState({ player }, 0.02))
assert(invalidState.events.StateOut:Put(1, "Normal", moving))
moving.Parent = outside
local handoffs = #runtime.fires
local ok, problem = invalidState:Flush()
assert(not ok and problem.code == "InvalidPayload" and #runtime.fires == handoffs
    and invalidState:GetStatus().pendingKeys == 0,
    "queued scope is rechecked and selected invalid work releases references without handoff")
moving.Parent = scope
local invalidBroadcastState = assert(server:CreateBroadcastState(0.02))
assert(invalidBroadcastState.events.StateOut:Put(1, "High", moving))
moving.Parent = outside
local beforeInvalidBroadcastState = #runtime.fires
local invalidBroadcastOk, invalidBroadcastProblem, invalidBroadcastReport = invalidBroadcastState:Flush()
assert(not invalidBroadcastOk and invalidBroadcastProblem.code == "InvalidPayload"
	and invalidBroadcastReport.selected == 1 and invalidBroadcastReport.reliableHandoffs == 0
	and #runtime.fires == beforeInvalidBroadcastState and invalidBroadcastState:GetStatus().pendingKeys == 0,
	"shared State consumes the selected record and rechecks Instance scope before FireAllClients")
moving.Parent = scope
runtime.afterFire = function(target)
    if target == player then moving.Parent = outside end
end
local accepted, failure, sentCount = server.events.OrderedOut:SendTo({ player, secondPlayer }, moving)
assert(not accepted and failure.code == "InvalidPayload" and sentCount == 1,
    "ordered audience sends recheck native scope before every handoff")

local bytes = buffer.len(batch[2]) + 16
local chargedRuntime = ServerRuntime.new()
local chargedPlayer = chargedRuntime:addPlayer()
local charged = assert(chargedRuntime.server.create(definition, options(bytes)))
assert(charged:Start())
local called = 0
assert(charged.events.BatchIn:Connect(function() called += 1 end))
chargedRuntime:remote().OnServerEvent:Fire(chargedPlayer, 0, batch[2], part, outsidePart)
chargedRuntime:remote().OnServerEvent:Fire(chargedPlayer, 0, batch[2], part, other)
local counters = charged:GetDiagnostics().counters
assert(called == 0 and counters.invalidPayload == 1 and counters.perPlayerBytes == 1
    and counters.aggregateBytes == 0,
    "malformed format5 retains complete byte charges and player-first refusal")
charged:Destroy()

-- A nil slot fails the header. A live but out-of-scope Instance fails after endpoint admission.
for _, lateScopeFailure in { false, true } do
    local host = ServerRuntime.new()
    local sender = host:addPlayer()
    local policy = options(2 * bytes)
    policy.inboundRate.perPlayer.capacity = 4
    policy.inboundRate.endpoints = { [5] = { capacity = 2, refillPerSecond = 1 } }
    policy.diagnostics = { traffic = true, reports = true }
    local session = assert(host.server.create(definition, policy))
    assert(session:Start())
    local calls = 0
    assert(session.events.BatchIn:Connect(function() calls += 1 end))
    local ingress = host:remote().OnServerEvent
    ingress:Fire(sender, 0, batch[2], part, if lateScopeFailure then outsidePart else nil)
    local failed = session:GetDiagnostics()
    local endpoint = failed.traffic.endpoints[5].channels.Reliable
    assert(calls == 0 and failed.counters.invalidPayload == 1 and failed.traffic.channels.Reliable.receivedBytes == bytes
        and endpoint.receivedPackets == (if lateScopeFailure then 1 else 0)
        and endpoint.validatedRecords == 0 and failed.traffic.channels.Reliable.validatedRecords == 0
        and failed.reports.entries[1].endpointId == (if lateScopeFailure then 5 else nil))
    local validations = host.validationCalls
    ingress:Fire(sender, 0, batch[2], part, other)
    local retry = session:GetDiagnostics()
    assert(calls == (if lateScopeFailure then 0 else 2)
        and retry.counters.endpointRate == (if lateScopeFailure then 1 else 0)
        and retry.traffic.endpoints[5].channels.Reliable.receivedPackets == endpoint.receivedPackets + 1
        and retry.traffic.channels.Reliable.validatedRecords == calls
        and host.validationCalls - validations == calls,
        "scanned rows are attributed before endpoint admission and a refused frame performs no decode")
    ingress:Fire(sender, 10, 7)
    assert(session:GetDiagnostics().counters.perPlayerRate == 1, "both attempts spent both logical charges")
    session:Destroy()
end

-- Both frames fit in 900 raw bytes. Only the second exceeds the limit with its Instance charges.
do
    local encode = NativeRuntime.loadFrame().compile(compiled.queuedById[13], "encode")
    local function row(length)
        local valid, body, reference = encode(part, string.rep("x", length))
        assert(valid and reference == part)
        return { body = body, references = table.pack(reference) }
    end
    local host = ServerRuntime.new()
    local policy = options()
    policy.inboundRate.perPlayer.capacity = 2
    local session = assert(host.server.create(definition, policy))
    assert(session:Start())
    local calls, validations = 0, host.validationCalls
    assert(session.events.WideIn:Connect(function(_, target, text)
        assert(target == part and #text == 431)
        calls += 1
    end))
    for _, units in { 900, 901 } do
        local sender = host:addPlayer()
        local packet, refs = BatchFrame.wrap(1, { row(431), row(if units == 900 then 431 else 432) }, 8_192)
        assert(buffer.len(packet) + refs.n * 8 == units)
        host:unreliableRemote().OnServerEvent:Fire(sender, 0, packet, refs[1], refs[2])
        assert(calls == 2 and host.validationCalls - validations == 2,
            "only the 900-unit frame reaches decode and dispatch")
        host:remote().OnServerEvent:Fire(sender, 10, 7)
    end
    local counts = session:GetDiagnostics().counters
    assert(counts.invalidPayload == 1 and counts.perPlayerRate == 2,
        "the accepted and rejected envelopes each spend both logical charges")
    session:Destroy()
end

invalidState:Destroy()
outputState:Destroy()
inputState:Destroy()
client:Destroy()
server:Destroy()
scope:Destroy()
outside:Destroy()
print("PASS all Instance event and queue routes, atomicity, scope and admission")
