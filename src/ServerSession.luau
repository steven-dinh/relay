local Definition = require(if script then script.Parent.Definition else "./Definition")
local Limits = require(if script then script.Parent.internal.ProtocolLimits else "./internal/ProtocolLimits")
local Ownership = require(if script then script.Parent.internal.TransportOwnership else "./internal/TransportOwnership")
local EndpointZero = require(if script then script.Parent.internal.EndpointZero else "./internal/EndpointZero")
local SessionGuid = require(if script then script.Parent.internal.SessionGuid else "./internal/SessionGuid")
local RequestReceiver = require(if script then script.Parent.internal.RequestReceiver else "./internal/RequestReceiver")
local PendingRequests = require(if script then script.Parent.internal.PendingRequests else "./internal/PendingRequests")
local Frame = require(if script then script.Parent.internal.Frame else "./internal/Frame")
local TokenBucket = require(if script then script.Parent.internal.TokenBucket else "./internal/TokenBucket")
local Diagnostics = require(if script then script.Parent.internal.Diagnostics else "./internal/Diagnostics")
local ByteUnits = require(if script then script.Parent.internal.ByteUnits else "./internal/ByteUnits")
local RpcFrame = require(if script then script.Parent.internal.RpcFrame else "./internal/RpcFrame")
local ReadinessFrame = require(if script then script.Parent.internal.ReadinessFrame else "./internal/ReadinessFrame")
local OrderedFrame = require(if script then script.Parent.internal.OrderedFrame else "./internal/OrderedFrame")
local Queue = require(if script then script.Parent.internal.QueueLifecycle else "./internal/QueueLifecycle")
local Batch = require(if script then script.Parent.internal.Batch else "./internal/Batch")
local SessionCodecs = require(if script then script.Parent.internal.SessionCodecs else "./internal/SessionCodecs")
local BatchReceiver = require(if script then script.Parent.internal.BatchReceiver else "./internal/BatchReceiver")
local StateQueue = require(if script then script.Parent.internal.StateQueue else "./internal/StateQueue")
local Streams = require(if script then script.Parent.internal.Streams else "./internal/Streams")
local Timestamps = require(if script then script.Parent.internal.Timestamps else "./internal/Timestamps")
local InstanceRefs = require(if script then script.Parent.internal.InstanceRefs else "./internal/InstanceRefs")

local activeSessions = {}

local failure = Definition.error
local MAXIMUM_AUDIENCE = 1024
local MAXIMUM_READINESS_GENERATION = 4_294_967_295

local function closeRequestContext(contextState)
    contextState.closed = true
    contextState.player = nil
    contextState.players = nil
end

local function requestContextState(contextState)
    if contextState.closed then return "Closed" end
    if contextState.player.Parent ~= contextState.players then
        closeRequestContext(contextState)
        return "Closed"
    end
    contextState.clockHighWater = math.max(contextState.clockHighWater, os.clock())
    if contextState.expired or contextState.clockHighWater >= contextState.deadline then
        contextState.expired = true
        return "DeadlineExceeded"
    end
    return "Open"
end

local function onlyKeys(value, firstKey, secondKey, thirdKey, fourthKey, fifthKey)
    if type(value) ~= "table" or getmetatable(value) ~= nil then
        return false
    end
    for key in value do
        if key ~= firstKey and key ~= secondKey and key ~= thirdKey and key ~= fourthKey and key ~= fifthKey then
            return false
        end
    end
    return true
end

local function stateQueueOptions(options)
    if options == nil then return true, false, false end
    if not onlyKeys(options, "deferOutbound", "progress") then return false, false, false end
    local deferOutbound = rawget(options, "deferOutbound")
    if deferOutbound ~= nil and type(deferOutbound) ~= "boolean" then return false, false, false end
    local progress = rawget(options, "progress")
    if progress ~= nil and progress ~= "Independent" then return false, false, false end
    if progress == "Independent" and deferOutbound ~= true then return false, false, false end
    return true, deferOutbound == true, progress == "Independent"
end

local function validRate(value, capacityLimit, refillLimit)
    if not onlyKeys(value, "capacity", "refillPerSecond") then
        return false
    end
    local capacity, refill = value.capacity, value.refillPerSecond
    return type(capacity) == "number" and capacity % 1 == 0
        and capacity >= 1 and capacity <= capacityLimit
        and type(refill) == "number" and refill > 0 and refill <= refillLimit
end

local function validOptions(options, compiled)
    if not onlyKeys(options, "inboundRate", "instanceRoot", "diagnostics", "namespace")
        or not onlyKeys(options.inboundRate, "perPlayer", "aggregate", "endpoints", "bytes", "fairness") then
        return false
    end
    if not Ownership.validNamespace(options.namespace) then return false end
    if not Diagnostics.validOptions(options.diagnostics) then return false end
    if compiled.hasReferences then
        if not InstanceRefs.isLiveRoot(options.instanceRoot) then
            return false
        end
    elseif options.instanceRoot ~= nil then
        return false
    end
    local rate = options.inboundRate
    if not validRate(rate.perPlayer, 4096, 2048) or not validRate(rate.aggregate, 32768, 16384)
        or rate.aggregate.capacity < rate.perPlayer.capacity
        or rate.aggregate.refillPerSecond < rate.perPlayer.refillPerSecond then
        return false
    end

    local bytes = rate.bytes
    if bytes ~= nil then
        if not onlyKeys(bytes, "perPlayer", "aggregate")
            or not validRate(bytes.perPlayer, 33_554_432, 16_777_216)
            or not validRate(bytes.aggregate, 268_435_456, 134_217_728)
            or bytes.aggregate.capacity < bytes.perPlayer.capacity
            or bytes.aggregate.refillPerSecond < bytes.perPlayer.refillPerSecond then
            return false
        end
    end

    local fairness = rate.fairness
    if fairness ~= nil then
        if not onlyKeys(fairness, "maxPeers", "reserve")
            or type(fairness.maxPeers) ~= "number" or fairness.maxPeers % 1 ~= 0
            or fairness.maxPeers < 1 or fairness.maxPeers > 64
            or not validRate(fairness.reserve, 4096, 2048)
            or fairness.reserve.capacity > rate.perPlayer.capacity
            or fairness.reserve.refillPerSecond > rate.perPlayer.refillPerSecond
            or fairness.maxPeers * fairness.reserve.capacity >= rate.aggregate.capacity
            or fairness.maxPeers * fairness.reserve.refillPerSecond >= rate.aggregate.refillPerSecond then
            return false
        end
    end

    local endpoints = rate.endpoints
    if endpoints == nil then
        return true
    end
    if type(endpoints) ~= "table" or getmetatable(endpoints) ~= nil then
        return false
    end
    local count = 0
    for id, endpointRate in endpoints do
        count += 1
        if count > 64 or type(id) ~= "number" or id % 1 ~= 0 or id < 1 or id > 65_535
            or not validRate(endpointRate, 4096, 2048) then
            return false
        end
        local event = compiled.byId[id]
        local request = compiled.requestsById[id]
        if (event == nil or event.direction ~= "ClientToServer")
            and (request == nil or (request.direction or "ClientToServer") ~= "ClientToServer") then
            return false
        end
    end
    return true
end

local function audienceLength(value)
    if type(value) ~= "table" or getmetatable(value) ~= nil then
        return nil
    end
    local count, maximum = 0, 0
    for key, player in value do
        count += 1
        if count > MAXIMUM_AUDIENCE or type(key) ~= "number" or key % 1 ~= 0
            or key < 1 or key > MAXIMUM_AUDIENCE
            or typeof(player) ~= "Instance" or player.ClassName ~= "Player" then
            return nil
        end
        maximum = math.max(maximum, key)
    end
    -- Positive integer keys with matching maximum/count prove density.
    return if maximum == count then count else nil
end

local function create(definition, options)
    if game == nil or not game:GetService("RunService"):IsServer() then
        return nil, failure("WrongRuntimeSide")
    end
    local compiled = Definition.get(definition)
    if compiled == nil then
        return nil, failure("InvalidDefinition")
    end
    if not validOptions(options, compiled) then
        return nil, failure("InvalidOptions")
    end
    local rootName = Ownership.names(options.namespace)

    local players = game:GetService("Players")
    local storage = game:GetService("ReplicatedStorage")
    local playerCapacity = options.inboundRate.perPlayer.capacity
    local playerRefill = options.inboundRate.perPlayer.refillPerSecond
    local aggregateCapacity = options.inboundRate.aggregate.capacity
    local aggregateRefill = options.inboundRate.aggregate.refillPerSecond
    local fairness = options.inboundRate.fairness
    local fairnessMaxPeers = if fairness == nil then nil else fairness.maxPeers
    local fairnessReserveCapacity = if fairness == nil then nil else fairness.reserve.capacity
    local fairnessReserveRefill = if fairness == nil then nil else fairness.reserve.refillPerSecond
    local outboundBytes = compiled.outboundBytes
    local state = "Created"
    local identity = {}
    local referenceContext = if compiled.hasReferences then { server = true, root = options.instanceRoot } else nil
    local codecs = SessionCodecs.compile(compiled, "ServerToClient", Frame.compile, referenceContext)
    local requestRuntimes = codecs.requests
    local hasClientRequests, hasServerRequests = codecs.hasIncomingRequests, codecs.hasOutgoingRequests
    local hasRefusalMethods = codecs.hasRefusalMethods
    local root, descriptor, remote, unreliableRemote, serverGuid, serverRpcGuid = nil, nil, nil, nil, nil, nil
    local connections, listeners, requestListeners, roster, storageSiblingWatchers = {}, {}, {}, {}, {}
    local orderedSendSequences = {}
    local removed = nil
    local aggregate = nil
    local fairnessSlots = nil
    local fairnessShared = nil
    local aggregateBytes = nil
    local inFlight = 0
    local serverRpcCallIdCounter = 0
    local pendingTotal = if hasServerRequests then { count = 0 } else nil
    local aggregateRefusalBucket = if hasRefusalMethods then TokenBucket.new(64, 64) else nil
    local rpcNow = Timestamps.monotonic(os.clock)
    local batchOwner = nil
    local diagnostics = Diagnostics.create(compiled.events, "Server", options.inboundRate, {
        perPlayerEndpoint = 1,
        perPlayer = 8,
        global = 64,
    }, outboundBytes, compiled.requests, options.diagnostics)
    local count, validatedTraffic, validatedRows, sentControl = Diagnostics.recorders(diagnostics)
    local batchReceiver = BatchReceiver.compile(compiled, codecs.decoders, diagnostics, count)

    local endpointRates = diagnostics.inboundRate.endpoints
    local hasEndpointRates = endpointRates ~= nil and next(endpointRates) ~= nil
    local byteRates = diagnostics.inboundRate.bytes
    local hasByteRates = byteRates ~= nil

    local function takeEndpointRate(entry, eventId, timestamp, eventCounters, delivery)
        local buckets = entry.endpointBuckets
        local bucket = if buckets == nil then nil else buckets[eventId]
        if bucket ~= nil and not bucket:take(timestamp) then
            count("endpointRate", eventCounters, eventId, delivery)
            return false
        end
        return true
    end

    local function takeAggregate(entry, timestamp, endpointId, delivery)
        if fairnessSlots ~= nil then
            local slot = entry.fairnessSlot
            if (slot == nil or not slot.bucket:take(timestamp)) and not fairnessShared:take(timestamp) then
                count("aggregateRate", nil, endpointId, delivery)
                return false
            end
        end
        if not aggregate:take(timestamp) then
            count("aggregateRate", nil, endpointId, delivery)
            return false
        end
        return true
    end

    local function currentPlayer(player)
        return typeof(player) == "Instance" and player.ClassName == "Player" and player.Parent == players
    end

    local function reserveOutbound(targets, bytes, singlePlayer, endpointId, delivery)
        if outboundBytes == nil then return true end
        local timestamp = os.clock()
        if singlePlayer then
            if not currentPlayer(targets) then return true end
            local entry = roster[targets]
            local bucket = if entry ~= nil and entry.active then entry.outboundBucket else nil
            if bucket == nil or not bucket:take(timestamp, bytes) then
                count("outboundByteRejected", nil, endpointId, delivery)
                return false
            end
            Diagnostics.add(diagnostics.counters, "outboundBytesCharged", bytes)
            return true
        end
        local targetCount = #targets
        local eligible = 0
        for index = 1, targetCount do
            local player = targets[index]
            if currentPlayer(player) then
                local entry = roster[player]
                local bucket = if entry ~= nil and entry.active then entry.outboundBucket else nil
                if bucket == nil or not bucket:canTake(timestamp, bytes) then
                    count("outboundByteRejected", nil, endpointId, delivery)
                    return false
                end
                eligible += 1
            end
        end
        for index = 1, targetCount do
            local player = targets[index]
            if currentPlayer(player) then
                local bucket = roster[player].outboundBucket
                -- No yield separates preflight from debit, so each checked take must succeed.
                bucket:take(timestamp, bytes)
            end
        end
        Diagnostics.add(diagnostics.counters, "outboundBytesCharged", bytes * eligible)
        return true
    end

    local function intact()
        -- Cached classes are fixed at construction; only mutable topology needs rechecking.
        if root == nil or descriptor == nil or remote == nil
            or root.Name ~= rootName or root.Parent ~= storage
            or descriptor.Name ~= "Definition" or remote.Name ~= "Reliable"
            or descriptor.Value ~= compiled.descriptor then
            return false
        end
        if compiled.hasUnreliable then
            return unreliableRemote ~= nil and unreliableRemote.Name == "Unreliable"
                and unreliableRemote.Parent == root and descriptor.Parent == root and remote.Parent == root
                and #root:GetChildren() == 3
        end
        if unreliableRemote ~= nil then return false end
        -- The exact pair of direct children also proves both cached leaves' parentage.
        local children = root:GetChildren()
        return #children == 2 and ((children[1] == descriptor and children[2] == remote)
            or (children[1] == remote and children[2] == descriptor))
    end

    local function uniqueRoot()
        return root ~= nil and Ownership.unique(storage, rootName, root)
    end

    local function retirePlayer(entry, reason)
        entry.active = false
        PendingRequests.settleAll(entry.pending, reason)
        entry.pending = nil
        entry.inboundRequests = nil
        entry.refusalBucket = nil
        if entry.fairnessSlot ~= nil then
            entry.fairnessSlot.player = nil
            entry.fairnessSlot = nil
        end
        if entry.handlerContexts ~= nil then
            for contextState in entry.handlerContexts do closeRequestContext(contextState) end
            table.clear(entry.handlerContexts)
            entry.handlerContexts = nil
        end
        inFlight -= entry.inFlight
        entry.inFlight = 0
        table.clear(entry.slots)
        if entry.readiness ~= nil then
            entry.readiness.phase = "Closed"
            entry.readiness.generation = 0
            entry.readiness.clientGuid = nil
            entry.readiness.revision = 0
            entry.readiness.mask = nil
        end
        entry.orderedHighWater = nil
        entry.orderedGeneration = nil
        entry.endpointBuckets = nil
        entry.byteBucket = nil
        entry.outboundBucket = nil
    end

    local function destroy(transportLost)
        if state == "Destroyed" then
            return
        end
        if transportLost and state == "Started" then
            count("transportLosses")
        end
        state = "Destroyed"
        diagnostics.active = false
        local reason = if transportLost then "Disconnected" else "Destroyed"
        for _, entry in roster do retirePlayer(entry, reason) end
        table.clear(roster)
        if referenceContext ~= nil then
            referenceContext.root = nil
        end
        if batchOwner ~= nil then
            batchOwner.alive = false
            batchOwner.terminalError = failure("Destroyed")
            Streams.destroy(batchOwner)
            Batch.destroy(batchOwner)
            StateQueue.destroy(batchOwner)
        end
        Ownership.release(activeSessions, rootName, identity)
        for _, listener in listeners do
            listener.active = false
            listener.handler = nil
            listener.validate = nil
        end
        table.clear(listeners)
        RequestReceiver.clearListeners(requestListeners)
        Ownership.disconnectAll(connections)
        Ownership.disconnectAll(storageSiblingWatchers)
        if fairnessSlots ~= nil then table.clear(fairnessSlots) end
        fairnessSlots = nil
        fairnessShared = nil
        table.clear(orderedSendSequences)
        removed = nil
        aggregate = nil
        aggregateBytes = nil
        aggregateRefusalBucket = nil
        inFlight = 0

        local function destroyEmpty(instance)
            if instance == nil then
                return true
            end
            local ok, destroyed = pcall(function()
                if instance:FindFirstChildWhichIsA("Instance") ~= nil then
                    return false
                end
                instance:Destroy()
                return true
            end)
            return ok and destroyed
        end
        local descriptorGone = destroyEmpty(descriptor)
        local remoteGone = destroyEmpty(remote)
        local unreliableRemoteGone = destroyEmpty(unreliableRemote)
        if descriptorGone and remoteGone and unreliableRemoteGone then
            destroyEmpty(root)
        end
        root, descriptor, remote, unreliableRemote, serverGuid, serverRpcGuid = nil, nil, nil, nil, nil, nil
    end

    local function siblingRenamed(name)
        if state == "Started" and name == rootName then
            destroy(true)
        end
    end

    local function trackSibling(child)
        Ownership.trackSibling(storageSiblingWatchers, storage, child, child == root, siblingRenamed)
    end

    local function checkIntegrity()
        if state ~= "Started" or activeSessions[rootName] ~= identity then
            return false
        end
        local ok, valid = pcall(intact)
        if not ok or not valid then
            destroy(true)
            return false
        end
        return true
    end

    local function addPlayer(player)
        if (state ~= "Starting" and state ~= "Started") or not currentPlayer(player)
            or (removed ~= nil and removed[player]) or roster[player] ~= nil then
            return
        end
        local fairnessSlot
        if fairnessSlots ~= nil then
            for index = 1, #fairnessSlots do
                local slot = fairnessSlots[index]
                if slot.player == nil then
                    slot.player = player
                    fairnessSlot = slot
                    break
                end
            end
        end
        roster[player] = {
            active = true,
            bucket = TokenBucket.new(playerCapacity, playerRefill),
            fairnessSlot = fairnessSlot,
            slots = {},
            inFlight = 0,
            inboundRequests = if hasClientRequests then RequestReceiver.new() else nil,
            refusalBucket = if hasRefusalMethods then TokenBucket.new(8, 8) else nil,
            pending = if hasServerRequests then PendingRequests.new(rpcNow, pendingTotal) else nil,
            readiness = if compiled.readiness ~= nil then {
                phase = "Idle",
                generation = 0,
                clientGuid = nil,
                revision = 0,
                mask = nil,
            } else nil,
            orderedGeneration = 0,
            orderedHighWater = if compiled.hasOrderedClientToServer then {} else nil,
            endpointBuckets = if hasEndpointRates then {} else nil,
            byteBucket = if hasByteRates then TokenBucket.new(byteRates.perPlayer.capacity,
                byteRates.perPlayer.refillPerSecond) else nil,
            outboundBucket = if outboundBytes == nil then nil else TokenBucket.new(outboundBytes.capacity,
                outboundBytes.refillPerSecond),
        }
        if hasEndpointRates then
            for id, rate in endpointRates do
                roster[player].endpointBuckets[id] = TokenBucket.new(rate.capacity, rate.refillPerSecond)
            end
        end
    end

    local function removePlayer(player)
        if state ~= "Starting" and state ~= "Started" then
            return
        end
        if removed ~= nil then
            removed[player] = true
        end
        if batchOwner ~= nil then
            Streams.prune(batchOwner, player)
            Batch.prune(batchOwner, player)
            StateQueue.prune(batchOwner, player)
        end
        local entry = roster[player]
        if entry ~= nil then
            retirePlayer(entry, "Disconnected")
            roster[player] = nil
        end
    end

    local function disconnectListener(eventId, listener)
        if not listener.active then
            return
        end
        listener.active = false
        listener.handler = nil
        listener.validate = nil
        if listeners[eventId] == listener then
            listeners[eventId] = nil
        end
    end

    local function dispatch(entry, event, listener, player, eventCounters, contentBytes, valid, ...)
        if not valid then
            count("invalidPayload", eventCounters, event.id, event.delivery)
            return
        end
        validatedTraffic(event.id, event.delivery, contentBytes)
        local handler = listener.handler
        entry.slots[event.id] = true
        entry.inFlight += 1
        inFlight += 1
        if listener.once then
            disconnectListener(event.id, listener)
        end
        count("dispatched", eventCounters)
        local ok = pcall(handler, player, ...)
        if not ok and state == "Started" then
            count("handlerErrors", eventCounters, event.id, event.delivery)
        end
        if state == "Started" and entry.active and roster[player] == entry then
            entry.slots[event.id] = nil
            entry.inFlight -= 1
            inFlight -= 1
        end
    end

    local function normalizeTimestamp(event, values, serverNow, eventCounters)
        local normalized = Timestamps.normalize(values[2], event.timestampWindow, serverNow)
        if normalized == nil then
            count("invalidPayload", eventCounters, event.id, event.delivery)
            return false
        end
        values[2] = normalized
        return true
    end

    local function sendRequestResponse(entry, player, method, header, kind, body, ...)
        if kind == 3 or kind == 4 then count("handlerErrors", nil, method.id, "Reliable") end
        if state ~= "Started" or not entry.active or roster[player] ~= entry or player.Parent ~= players
            or not checkIntegrity() then
            return false
        end
        local referenceCount = select("#", ...)
        local version = method.envelopeVersion or 1
        if body ~= nil and (typeof(body) ~= "buffer" or (referenceCount > 0
            and not InstanceRefs.scopeArguments(referenceContext, body, ...))) then
            count("invalidPayload", nil, method.id, "Reliable")
            kind, body, referenceCount = 4, nil, 0
        end
        local packet = RpcFrame.wrap(kind, method.id, header.callId, header.sessionGuid, body,
            kind == 5, version, referenceCount)
        if packet == nil then
            count("invalidPayload", nil, method.id, "Reliable")
            return false
        end
        if outboundBytes ~= nil and not reserveOutbound(player,
            buffer.len(packet) + referenceCount * RpcFrame.REFERENCE_BYTES, true, method.id, "Reliable") then
            if kind >= 6 and kind <= 8 then return false end
            packet = RpcFrame.wrap(5, method.id, header.callId, header.sessionGuid, nil, true, version)
            if packet == nil then return false end
            if version ~= 1 and not reserveOutbound(player, buffer.len(packet), true, method.id, "Reliable") then
                return false
            end
            body, referenceCount = nil, 0
        end
        if referenceCount > 0 and not InstanceRefs.scopeArguments(referenceContext, body, ...) then
            count("invalidPayload", nil, method.id, "Reliable")
            return false
        end
        local submittedBytes = Diagnostics.submitRpc(diagnostics, method.id, packet, referenceCount)
        local ok
        if referenceCount == 0 then
            ok = pcall(remote.FireClient, remote, player, 0, packet)
        else
            ok = pcall(remote.FireClient, remote, player, 0, packet, ...)
        end
        if ok then
            sentControl(packet, method.id, submittedBytes)
        else
            count("transportFailures", nil, method.id, "Reliable")
            checkIntegrity()
        end
        return ok
    end

    local function dispatchRequest(entry, player, method, listener, header, decoded)
        local handler = listener.handler
        entry.inFlight += 1
        inFlight += 1

        local contextState, handlerContext
        if listener.contextTimeoutSeconds ~= nil then
            local contextNow = os.clock()
            contextState = {
                deadline = contextNow + listener.contextTimeoutSeconds,
                clockHighWater = contextNow,
                player = player,
                players = players,
                closed = false,
            }
            entry.handlerContexts = entry.handlerContexts or {}
            entry.handlerContexts[contextState] = true
            handlerContext = table.freeze({
                deadline = contextState.deadline,
                GetState = function()
                    return requestContextState(contextState)
                end,
            })
        end

        count("dispatched")
        local invocation = if handlerContext == nil
            then table.pack(pcall(handler, player, table.unpack(decoded, 2, decoded.n)))
            else table.pack(pcall(handler, player, handlerContext, table.unpack(decoded, 2, decoded.n)))
        if contextState ~= nil then
            closeRequestContext(contextState)
            if entry.handlerContexts ~= nil then entry.handlerContexts[contextState] = nil end
        end
        if state == "Started" and entry.active and roster[player] == entry and player.Parent == players then
            local encode = requestRuntimes[method.id].encodeResponse
            sendRequestResponse(entry, player, method, header, RequestReceiver.response(encode, invocation))
        end
        if RequestReceiver.release(entry.inboundRequests, header) then
            entry.inFlight -= 1
            inFlight -= 1
        end
    end

    local function takeRefusalTokens(entry, timestamp)
        if entry.refusalBucket == nil or not entry.refusalBucket:take(timestamp) then return false end
        return aggregateRefusalBucket ~= nil and aggregateRefusalBucket:take(timestamp)
    end

    local function receiveRequest(delivery, player, entry, timestamp, packet, ...)
        if delivery ~= "Reliable" then
            count("wrongChannel", nil, nil, delivery)
            return
        end
        local sidecarCount = select("#", ...)
        local header = RpcFrame.peek(packet, true, outboundBytes ~= nil, sidecarCount)
        if header == nil then
            count("invalidPayload", nil, nil, delivery)
            return
        end
        local method = compiled.requestsById[header.methodId]
        if method == nil then
            count("invalidEndpoint", nil, nil, delivery)
            return
        end
        Diagnostics.observeMethod(diagnostics, method.id, delivery, header)
        if (method.direction or "ClientToServer") ~= "ClientToServer" or header.kind ~= 1 then
            count("invalidEndpoint", nil, method.id, delivery)
            return
        end
        if (header.envelopeVersion or 1) ~= (method.envelopeVersion or 1) then
            count("invalidPayload", nil, method.id, delivery)
            return
        end
        local endpointAllowed = not hasEndpointRates
            or takeEndpointRate(entry, method.id, timestamp, nil, delivery)
        local replayed, concurrent = RequestReceiver.inspect(entry.inboundRequests, header)
        if replayed then
            count("busy", nil, method.id, delivery, endpointAllowed)
            return
        end
        local listener = requestListeners[method.id]
        local refusalCode
        if not endpointAllowed then
            refusalCode = "EndpointRateLimited"
        elseif listener == nil or not listener.active then
            refusalCode = "NoListener"
            count("noListener", nil, method.id, delivery)
        elseif concurrent >= (method.concurrency or 1) or entry.inFlight >= 8 or inFlight >= 64 then
            refusalCode = "Busy"
            count("busy", nil, method.id, delivery)
        end
        if refusalCode ~= nil and (method.refusals ~= true or not takeRefusalTokens(entry, timestamp)) then return end

        if sidecarCount > RpcFrame.MAXIMUM_REFERENCES or header.referencesValid == false
            or (sidecarCount > 0 and not InstanceRefs.scopeArguments(referenceContext, packet, ...)) then
            count("invalidPayload", nil, method.id, delivery, refusalCode == nil)
            return
        end
        local request = requestRuntimes[method.id]
        local decoded = RequestReceiver.decode(method.request, request.decodeRequest, packet, header, ...)
        if decoded == nil then
            count("invalidPayload", nil, method.id, delivery, refusalCode == nil)
            return
        end
        validatedTraffic(method.id, delivery, header.admissionBytes or header.bodyBytes)
        RequestReceiver.remember(entry.inboundRequests, header, refusalCode == nil)
        if refusalCode ~= nil then
            sendRequestResponse(entry, player, method, header, PendingRequests.refusalKind(refusalCode))
            return
        end
        dispatchRequest(entry, player, method, listener, header, decoded)
    end

    local function receiveServerResponse(delivery, entry, packet, ...)
        if delivery ~= "Reliable" then
            count("wrongChannel", nil, nil, delivery)
            return
        end
        local sidecarCount = select("#", ...)
        local header, rejected = RpcFrame.peek(packet, true, true, sidecarCount)
        if header == nil then
            count("invalidPayload", nil, nil, delivery)
            -- Only server-to-client v2 methods can own an entry in this pending set.
            PendingRequests.rejectMalformed(entry.pending, rejected)
            return
        end
        local method = compiled.requestsById[header.methodId]
        if method == nil then
            count("invalidEndpoint", nil, nil, delivery)
            return
        end
        if (method.direction or "ClientToServer") ~= "ServerToClient" then
            count("invalidEndpoint", nil, method.id, delivery)
            return
        end
        Diagnostics.observeMethod(diagnostics, method.id, delivery, header)
        if (header.envelopeVersion or 1) ~= (method.envelopeVersion or 1) then
            count("invalidPayload", nil, method.id, delivery)
            return
        end
        if header.kind == 1 then
            count("invalidEndpoint", nil, method.id, delivery)
            return
        end
        local record = PendingRequests.match(entry.pending, header)
        if record == nil then
            count("invalidEndpoint", nil, method.id, delivery)
            return
        end
        PendingRequests.receiveResponse(record, method, header, packet, referenceContext, count, validatedTraffic, ...)
    end

    local function sendReadinessChallenge(player, entry, generation)
        if state ~= "Started" or roster[player] ~= entry or not entry.active or player.Parent ~= players
            or not checkIntegrity() then
            return
        end
        local packet = ReadinessFrame.challenge(serverGuid, generation)
        if packet == nil then
            return
        end
        local ok = pcall(remote.FireClient, remote, player, 0, packet)
        if state ~= "Started" or activeSessions[rootName] ~= identity then
            return
        end
        if ok then
            sentControl(packet)
        else
            count("transportFailures", nil, nil, "Reliable")
            checkIntegrity()
        end
    end

    local function receiveReadiness(player, entry, packet)
        local header = ReadinessFrame.peek(packet, true, compiled.readiness.count)
        if header == nil then
            count("invalidPayload", nil, nil, "Reliable")
            return
        end
        local record = entry.readiness
        if record == nil then
            count("invalidEndpoint", nil, nil, "Reliable")
            return
        end
        if header.kind == 16 then
            if record.phase == "Exhausted" then
                return
            end
            if record.generation >= MAXIMUM_READINESS_GENERATION then
                record.phase = "Exhausted"
                record.clientGuid = nil
                record.revision = 0
                record.mask = nil
                return
            end
            local generation = record.generation + 1
            record.generation = generation
            record.phase = "Offered"
            record.clientGuid = nil
            record.revision = 0
            record.mask = nil
            sendReadinessChallenge(player, entry, generation)
            return
        end
        if header.serverGuid ~= serverGuid or header.generation ~= record.generation then
            return
        end
        if header.kind == 18 then
            if record.phase ~= "Offered" and record.phase ~= "Bound" then
                return
            end
            if record.phase == "Bound" then
                if header.clientGuid ~= record.clientGuid or header.revision < record.revision then
                    return
                end
                if header.revision == record.revision then
                    return
                end
            end
            record.phase = "Bound"
            record.clientGuid = header.clientGuid
            record.revision = header.revision
            record.mask = header.maskString
            return
        end
        if header.kind == 19 and (record.phase == "Offered"
            or (record.phase == "Bound" and header.clientGuid == record.clientGuid)) then
            record.phase = "Closed"
            record.clientGuid = nil
            record.revision = 0
            record.mask = nil
        end
    end

    local function receiveOrderedInitialization(player, entry, packet)
        local clientGuid = OrderedFrame.readHello(packet)
        if clientGuid == nil then
            count("invalidPayload", nil, nil, "Reliable")
            return
        end
        if entry.orderedGeneration >= OrderedFrame.MAXIMUM_GENERATION then
            return
        end

        local generation = entry.orderedGeneration + 1
        entry.orderedGeneration = generation
        table.clear(entry.orderedHighWater)
        local response = OrderedFrame.initialization(clientGuid, generation)
        if response == nil then
            return
        end
        local ok = pcall(remote.FireClient, remote, player, 0, response)
        if ok then
            sentControl(response)
        else
            count("transportFailures", nil, nil, "Reliable")
            checkIntegrity()
        end
    end

    local function chargeBatchRecords(entry, timestamp, recordCount, delivery)
        for _ = 2, recordCount do
            if not entry.bucket:take(timestamp) then
                count("perPlayerRate", nil, nil, delivery)
                return false
            end
            if not takeAggregate(entry, timestamp, nil, delivery) then return false end
        end
        return true
    end

    local function dispatchBatch(player, entry, rows, tuples)
        for index, row in rows do
            local event = row.event
            local eventId = event.id
            local values = tuples[index]
            tuples[index] = nil
            if state ~= "Started" or not entry.active or roster[player] ~= entry or player.Parent ~= players then
                break
            end
            local eventCounters = diagnostics.byId[eventId]
            local listener = listeners[eventId]
            if listener == nil or not listener.active then
                count("noListener", eventCounters, eventId, event.delivery)
            elseif entry.slots[eventId] ~= nil or entry.inFlight >= 8 or inFlight >= 64 then
                count("busy", eventCounters, eventId, event.delivery)
            else
                local lease = {}
                entry.slots[eventId] = lease
                entry.inFlight += 1
                inFlight += 1
                task.spawn(coroutine.create(function()
                    if state ~= "Started" or not entry.active or roster[player] ~= entry
                        or entry.slots[eventId] ~= lease then
                        return
                    end
                    if player.Parent == players and listener.active then
                        local handler = listener.handler
                        if listener.once then disconnectListener(eventId, listener) end
                        count("dispatched", eventCounters)
                        local ok = pcall(handler, player, table.unpack(values, 2, values.n))
                        if not ok and state == "Started" then
                            count("handlerErrors", eventCounters, eventId, event.delivery)
                        end
                    end
                    if state == "Started" and entry.active and roster[player] == entry
                        and entry.slots[eventId] == lease then
                        entry.slots[eventId] = nil
                        entry.inFlight -= 1
                        inFlight -= 1
                    end
                end))
            end
        end
        table.clear(tuples)
    end

    local function receiveBatch(delivery, player, entry, timestamp, packet, kind, references)
        local packetBytes = buffer.len(packet)
        if packetBytes < 3 then
            count("invalidPayload", nil, nil, delivery)
            return
        end
        local recordCount = buffer.readu8(packet, 2)
        if recordCount < 1 or recordCount > Limits.MAXIMUM_BATCH_RECORDS then
            count("invalidPayload", nil, nil, delivery)
            return
        end
        if not chargeBatchRecords(entry, timestamp, recordCount, delivery) then
            return
        end

        local rows, readBody = batchReceiver.scan(delivery, packet, kind, references)
        if rows == nil then return end
        if hasEndpointRates then
            for _, row in rows do
                local event = row.event
                if not takeEndpointRate(entry, event.id, timestamp, diagnostics.byId[event.id], delivery) then
                    return
                end
            end
        end

        local tuples, hasTimestamps = batchReceiver.decode(rows, readBody)
        if tuples == nil then return end
        if hasTimestamps then
            local serverNow = Timestamps.sample()
            for index, row in rows do
                local event = row.event
                if event.timestampWindow ~= nil
                    and not normalizeTimestamp(event, tuples[index], serverNow, diagnostics.byId[event.id]) then
                    table.clear(tuples)
                    return
                end
            end
        end
        validatedRows(delivery, rows)
        dispatchBatch(player, entry, rows, tuples)
    end

    local function receiveEndpointZero(delivery, player, entry, timestamp, packet, ...)
        local extra = select("#", ...)
        local route, kind = EndpointZero.classify("Server", compiled, delivery, packet, extra)
        if route == "request" then
            receiveRequest(delivery, player, entry, timestamp, packet, ...)
        elseif route == "response" then
            receiveServerResponse(delivery, entry, packet, ...)
        elseif route == "batch" then
            receiveBatch(delivery, player, entry, timestamp, packet, kind, if extra > 0 then table.pack(...) else nil)
        elseif route == "ordered" then
            receiveOrderedInitialization(player, entry, packet)
        elseif route == "readiness" then
            receiveReadiness(player, entry, packet)
        else
            count(route, nil, nil, delivery)
        end
    end

    local function receive(delivery, player, endpointId, ...)
        if not checkIntegrity() then
            return
        end
        count("received")
        local measuredTraffic = diagnostics.active and diagnostics.traffic ~= nil
        local observedBytes = if measuredTraffic
            then Diagnostics.observePacket(diagnostics, compiled, delivery, endpointId, ...) else nil
        local reportEndpointId = if diagnostics.reports ~= nil and endpointId ~= 0
            then Diagnostics.knownEndpointId(compiled, endpointId) else nil
        local entry = roster[player]
        -- Roster admission already proves the immutable Instance type and class.
        if entry == nil or not entry.active or player.Parent ~= players then
            count("ineligible", nil, reportEndpointId, delivery)
            return
        end
        local timestamp = os.clock()
        if not entry.bucket:take(timestamp) then
            count("perPlayerRate", nil, reportEndpointId, delivery)
            return
        end
        if not takeAggregate(entry, timestamp, reportEndpointId, delivery) then return end
        if hasByteRates then
            local cost = ByteUnits.admissionCost(endpointId, byteRates.perPlayer.capacity,
                observedBytes, measuredTraffic, ...)
            if not entry.byteBucket:take(timestamp, cost) then
                count("perPlayerBytes", nil, reportEndpointId, delivery)
                return
            end
            if not aggregateBytes:take(timestamp, cost) then
                count("aggregateBytes", nil, reportEndpointId, delivery)
                return
            end
        end
        if endpointId == 0 then
            receiveEndpointZero(delivery, player, entry, timestamp, ...)
            return
        end
        local event = Frame.resolve(compiled, "ClientToServer", endpointId)
        if event == nil then
            count("invalidEndpoint", nil, reportEndpointId, delivery)
            return
        end
        local eventCounters = diagnostics.byId[event.id]
        if event.delivery ~= delivery then
            count("wrongChannel", eventCounters, event.id, delivery)
            return
        end
        local listener = listeners[event.id]
        if hasEndpointRates and not takeEndpointRate(entry, event.id, timestamp, eventCounters, delivery) then
            return
        end
        if listener == nil or not listener.active then
            count("noListener", eventCounters, event.id, delivery)
            return
        end
        if entry.slots[event.id] or entry.inFlight >= 8 or inFlight >= 64 then
            count("busy", eventCounters, event.id, delivery)
            return
        end
        if event.ordered then
            local values, sequence, reason = OrderedFrame.read(event, endpointId, entry.orderedGeneration,
                entry.orderedHighWater[event.id], listener.validate, ...)
            if values == nil then
                count(reason, eventCounters, event.id, delivery)
                return
            end
            if event.timestampWindow ~= nil
                and not normalizeTimestamp(event, values, Timestamps.sample(), eventCounters) then
                return
            end
            entry.orderedHighWater[event.id] = sequence
            local contentBytes = if observedBytes == nil then nil else observedBytes - OrderedFrame.OVERHEAD_BYTES
            dispatch(entry, event, listener, player, eventCounters, contentBytes,
                table.unpack(values, 1, values.n))
            return
        end
        if event.timestampWindow == nil then
            dispatch(entry, event, listener, player, eventCounters, observedBytes, listener.validate(...))
            return
        end
        local values = table.pack(listener.validate(...))
        if values[1] == true
            and not normalizeTimestamp(event, values, Timestamps.sample(), eventCounters) then
            return
        end
        dispatch(entry, event, listener, player, eventCounters, observedBytes,
            table.unpack(values, 1, values.n))
    end

    local function start()
        if state == "Destroyed" then
            return false, failure("Destroyed")
        end
        if state ~= "Created" then
            return false, failure("AlreadyStarted")
        end
        local conflict = Ownership.claim(activeSessions, rootName, identity)
        if conflict ~= nil then
            if conflict == "RemoteOwnershipConflict" then destroy() end
            return false, failure(conflict)
        end
        state = "Starting"
        local startupError = "TransportFailure"
        local ok = pcall(function()
            if compiled.readiness ~= nil then
                serverGuid = SessionGuid.generate(game)
                if serverGuid == nil then
                    return
                end
            end
            if hasServerRequests then
                serverRpcGuid = SessionGuid.generate(game)
                if serverRpcGuid == nil then return end
            end
            if Ownership.conflict(storage, rootName, nil) ~= nil then
                startupError = "RemoteOwnershipConflict"
                return
            end
            root = Instance.new("Folder")
            root.Name = rootName
            descriptor = Instance.new("StringValue")
            descriptor.Name = "Definition"
            descriptor.Value = compiled.descriptor
            remote = Instance.new("RemoteEvent")
            remote.Name = "Reliable"
            if compiled.hasUnreliable then
                unreliableRemote = Instance.new("UnreliableRemoteEvent")
                unreliableRemote.Name = "Unreliable"
            end
            if fairnessMaxPeers ~= nil then
                local startTimestamp = os.clock()
                local startClock = function() return startTimestamp end
                aggregate = TokenBucket.new(aggregateCapacity, aggregateRefill, startClock)
                fairnessShared = TokenBucket.new(aggregateCapacity - fairnessMaxPeers * fairnessReserveCapacity,
                    aggregateRefill - fairnessMaxPeers * fairnessReserveRefill, startClock)
                fairnessSlots = table.create(fairnessMaxPeers)
                for index = 1, fairnessMaxPeers do
                    fairnessSlots[index] = {
                        player = nil,
                        bucket = TokenBucket.new(fairnessReserveCapacity, fairnessReserveRefill, startClock),
                    }
                end
            else
                aggregate = TokenBucket.new(aggregateCapacity, aggregateRefill)
            end
            if hasByteRates then
                aggregateBytes = TokenBucket.new(byteRates.aggregate.capacity, byteRates.aggregate.refillPerSecond)
            end
            removed = {}
            table.insert(connections, players.PlayerAdded:Connect(addPlayer))
            table.insert(connections, players.PlayerRemoving:Connect(removePlayer))
            for _, player in players:GetPlayers() do
                addPlayer(player)
            end
            for player, entry in roster do
                if removed[player] or not currentPlayer(player) then
                    retirePlayer(entry, "Disconnected")
                    roster[player] = nil
                end
            end
            removed = nil
            table.insert(connections, remote.OnServerEvent:Connect(function(player, endpointId, ...)
                receive("Reliable", player, endpointId, ...)
            end))
            if unreliableRemote ~= nil then
                table.insert(connections, unreliableRemote.OnServerEvent:Connect(function(player, endpointId, ...)
                    receive("Unreliable", player, endpointId, ...)
                end))
            end
            descriptor.Parent = root
            remote.Parent = root
            if unreliableRemote ~= nil then
                unreliableRemote.Parent = root
            end
            root.Parent = storage
            -- Attach after our own non-yielding parenting, so deferred startup
            -- notifications cannot be mistaken for later integrity violations.
            local function observe()
                if state == "Started" then
                    destroy(true)
                end
            end
            Ownership.observeTransport(connections, root, descriptor, remote, unreliableRemote, observe, observe)
            local function observeStorage(child)
                if state == "Started" then
                    trackSibling(child)
                    local checked, unique = pcall(uniqueRoot)
                    if not checked or not unique then
                        destroy(true)
                    else
                        checkIntegrity()
                    end
                end
            end
            Ownership.observeStorage(storage, connections, trackSibling, observeStorage)
            if not intact() or not uniqueRoot() then
                startupError = "RemoteOwnershipConflict"
                return
            end
            state = "Started"
        end)
        if not ok or state ~= "Started" then
            destroy()
            return false, failure(if ok then startupError else "TransportFailure")
        end
        return true, nil
    end

    local function connect(event, validate, handler, once)
        local eventId = event.id
        if state == "Destroyed" then
            return nil, failure("Destroyed")
        end
        if type(handler) ~= "function" then
            return nil, failure("InvalidHandler")
        end
        if listeners[eventId] ~= nil then
            return nil, failure("AlreadyConnected")
        end
        local listener = { active = true, handler = handler, validate = validate, once = once }
        listeners[eventId] = listener
        return table.freeze({ Disconnect = function()
            disconnectListener(eventId, listener)
        end }), nil
    end

    local function fire(event, targeted, player, ...)
        local transport = if event.delivery == "Unreliable" then unreliableRemote else remote
        if targeted then
            transport:FireClient(player, event.id, ...)
        else
            transport:FireAllClients(event.id, ...)
        end
    end

    local function sendValidated(event, targeted, player, trackTraffic, streamTimestamp, valid, ...)
        if not valid then
            return false, failure("InvalidPayload")
        end
        if not checkIntegrity() then
            return false, failure("Destroyed")
        end
        if event.hasReferences
            and not InstanceRefs.scopeArguments(referenceContext, ...) then
            return false, failure("InvalidPayload")
        end
        local diagnosticsEnabled = trackTraffic and diagnostics.active and diagnostics.traffic ~= nil
        local contentBytes
        if diagnosticsEnabled and not event.ordered then
            contentBytes = ByteUnits.exactInbound(event.id, ...)
        end
        local targets
        if outboundBytes ~= nil then
            if targeted then
                targets = player
            else
                local ok, actual = pcall(players.GetPlayers, players)
                if not ok or type(actual) ~= "table" or #actual > MAXIMUM_AUDIENCE then
                    count("outboundByteRejected", nil, event.id, event.delivery)
                    return false, failure("OutboundRateLimited")
                end
                targets = table.create(#actual)
                local seen = {}
                for index = 1, #actual do
                    local recipient = actual[index]
                    if typeof(recipient) ~= "Instance" or recipient.ClassName ~= "Player" then
                        count("outboundByteRejected", nil, event.id, event.delivery)
                        return false, failure("OutboundRateLimited")
                    end
                    if recipient.Parent == players then
                        if seen[recipient] then
                            count("outboundByteRejected", nil, event.id, event.delivery)
                            return false, failure("OutboundRateLimited")
                        end
                        seen[recipient] = true
                        local entry = roster[recipient]
                        if entry == nil or not entry.active or entry.outboundBucket == nil then
                            count("outboundByteRejected", nil, event.id, event.delivery)
                            return false, failure("OutboundRateLimited")
                        end
                        targets[#targets + 1] = recipient
                    end
                end
            end
        end
        local modeledRecipients = if targeted then 1 else if targets ~= nil then #targets else nil
        if diagnosticsEnabled and not targeted and modeledRecipients == nil then
            local audienceOk, audience = pcall(players.GetPlayers, players)
            modeledRecipients = if audienceOk then audienceLength(audience) else nil
        end
        if event.ordered then
            local packet, sequence, references = OrderedFrame.prepare(event, 0,
                orderedSendSequences[event.id], streamTimestamp, ...)
            local referenceCount = if references == nil then 0 else references.n
            if packet == nil then
                return false, failure("InvalidPayload")
            end
            if outboundBytes ~= nil and not reserveOutbound(targets,
                buffer.len(packet) + referenceCount * InstanceRefs.REFERENCE_BYTES, targeted,
                event.id, event.delivery) then
                return false, failure("OutboundRateLimited")
            end
            local endpointBytes = if diagnosticsEnabled then buffer.len(packet) - OrderedFrame.OVERHEAD_BYTES
                + referenceCount * ByteUnits.REFERENCE_BYTES else nil
            if diagnosticsEnabled then
                Diagnostics.recordSubmitted(diagnostics, event.id, event.delivery, endpointBytes)
            end
            orderedSendSequences[event.id] = sequence
            local ok = if references == nil then pcall(fire, event, targeted, player, packet)
                else pcall(fire, event, targeted, player, packet, table.unpack(references, 1, referenceCount))
            if not ok then
                count("transportFailures", diagnostics.byId[event.id], event.id, event.delivery)
                checkIntegrity()
                return false, failure("TransportFailure")
            end
            count(if targeted then "sendHandoffs" else "broadcastHandoffs", diagnostics.byId[event.id])
            if diagnosticsEnabled and diagnostics.active then
                Diagnostics.recordSentSingle(diagnostics, event.id, event.delivery,
                    buffer.len(packet) + referenceCount * ByteUnits.REFERENCE_BYTES,
                    endpointBytes, 1, modeledRecipients)
            end
            return true, nil, modeledRecipients
        end
        if outboundBytes ~= nil and not reserveOutbound(targets,
            ByteUnits.admissionCost(event.id, outboundBytes.capacity, contentBytes, diagnosticsEnabled, ...), targeted,
            event.id, event.delivery) then
            return false, failure("OutboundRateLimited")
        end
        if diagnosticsEnabled then
            Diagnostics.recordSubmitted(diagnostics, event.id, event.delivery, contentBytes)
        end
        local ok = pcall(fire, event, targeted, player, ...)
        if not ok then
            count("transportFailures", diagnostics.byId[event.id], event.id, event.delivery)
            checkIntegrity()
            return false, failure("TransportFailure")
        end
        count(if targeted then "sendHandoffs" else "broadcastHandoffs", diagnostics.byId[event.id])
        if diagnosticsEnabled and diagnostics.active then
            Diagnostics.recordSentSingle(diagnostics, event.id, event.delivery,
                contentBytes, contentBytes, 1, modeledRecipients)
        end
        return true, nil, modeledRecipients
    end

    local function send(event, validate, targeted, player, ...)
        if state == "Destroyed" then
            return false, failure("Destroyed")
        end
        if state ~= "Started" then
            return false, failure("NotStarted")
        end
        if targeted and not currentPlayer(player) then
            return false, failure("InvalidPlayer")
        end
        return sendValidated(event, targeted, player, true, nil, validate(...))
    end

    local function snapshotAudience(value, excluded)
        local count = audienceLength(value)
        if count == nil then
            return nil
        end
        local seen, targets = {}, {}
        local targetCount = 0
        for index = 1, count do
            local player = value[index]
            if not seen[player] then
                seen[player] = true
                if not excluded then
                    local entry = roster[player]
                    if entry ~= nil and entry.active and player.Parent == players then
                        targetCount += 1
                        targets[targetCount] = player
                    end
                end
            end
        end
        if excluded then
            for player, entry in roster do
                if not seen[player] and entry.active and player.Parent == players then
                    targetCount += 1
                    if targetCount > MAXIMUM_AUDIENCE then
                        return nil
                    end
                    targets[targetCount] = player
                end
            end
        end
        return targets
    end

    local function sendAudienceValidated(event, targets, valid, ...)
        if not valid then
            return false, failure("InvalidPayload"), 0
        end
        if not checkIntegrity() then
            return false, failure("Destroyed"), 0
        end
        local diagnosticsEnabled = diagnostics.active and diagnostics.traffic ~= nil
        local endpointBytes
        if diagnosticsEnabled then endpointBytes = ByteUnits.exactInbound(event.id, ...) end
        if #targets == 0 then
            if diagnosticsEnabled then
                Diagnostics.recordSubmitted(diagnostics, event.id, event.delivery, endpointBytes)
            end
            return true, nil, 0
        end
        local eventCounters = diagnostics.byId[event.id]
        local orderedPacket, sequence, references
        if event.ordered then
            orderedPacket, sequence, references = OrderedFrame.prepare(event, 0,
                orderedSendSequences[event.id], nil, ...)
            if orderedPacket == nil then
                return false, failure("InvalidPayload"), 0
            end
        end
        local referenceCount = if references == nil then 0 else references.n
        if outboundBytes ~= nil then
            if event.hasReferences and not InstanceRefs.scopeArguments(referenceContext, ...) then
                return false, failure("InvalidPayload"), 0
            end
            local bytes = if event.ordered
                then buffer.len(orderedPacket) + referenceCount * InstanceRefs.REFERENCE_BYTES
                else ByteUnits.admissionCost(event.id, outboundBytes.capacity, endpointBytes, diagnosticsEnabled, ...)
            if not reserveOutbound(targets, bytes, false, event.id, event.delivery) then
                return false, failure("OutboundRateLimited"), 0
            end
        end
        if diagnosticsEnabled then
            Diagnostics.recordSubmitted(diagnostics, event.id, event.delivery, endpointBytes)
        end
        if sequence ~= nil then orderedSendSequences[event.id] = sequence end
        local sentCount = 0
        local function recordHandoffs()
            if diagnosticsEnabled and diagnostics.active and sentCount > 0 then
                local packetBytes = if event.ordered
                    then buffer.len(orderedPacket) + referenceCount * ByteUnits.REFERENCE_BYTES
                    else endpointBytes
                Diagnostics.recordSentSingle(diagnostics, event.id, event.delivery,
                    packetBytes, endpointBytes, sentCount, sentCount)
            end
        end
        for _, player in targets do
            local entry = roster[player]
            if entry ~= nil and entry.active and player.Parent == players then
                if event.hasReferences and not InstanceRefs.scopeArguments(referenceContext, ...) then
                    recordHandoffs()
                    return false, failure("InvalidPayload"), sentCount
                end
                local ok = if event.ordered
                    then if references == nil then pcall(fire, event, true, player, orderedPacket)
                        else pcall(fire, event, true, player, orderedPacket, table.unpack(references, 1, referenceCount))
                    else pcall(fire, event, true, player, ...)
                if not ok then
                    count("transportFailures", eventCounters, event.id, event.delivery)
                    checkIntegrity()
                    recordHandoffs()
                    return false, failure("TransportFailure"), sentCount
                end
                sentCount += 1
                count("sendHandoffs", eventCounters)
                if not checkIntegrity() then
                    return false, failure("Destroyed"), sentCount
                end
            end
        end
        recordHandoffs()
        return true, nil, sentCount
    end

    local function sendAudience(event, validate, excluded, value, ...)
        if state == "Destroyed" then
            return false, failure("Destroyed"), 0
        end
        if state ~= "Started" then
            return false, failure("NotStarted"), 0
        end
        local targets = snapshotAudience(value, excluded)
        if targets == nil then
            return false, failure("InvalidAudience"), 0
        end
        return sendAudienceValidated(event, targets, validate(...))
    end

    batchOwner = {
        alive = true,
        terminalError = nil,
        diagnostics = diagnostics,
        streams = {},
        events = codecs.encoders,
        batch = nil,
        flushOwner = nil,
        check = function()
            if state == "Destroyed" then
                return false, batchOwner.terminalError or failure("Destroyed")
            end
            if state ~= "Started" then
                return false, failure("NotStarted")
            end
            if not checkIntegrity() then
                return false, failure("Destroyed")
            end
            return true, nil
        end,
        now = Timestamps.monotonic(os.clock),
        serverNow = Timestamps.sample,
        playerActive = function(player)
            if not currentPlayer(player) then return false end
            local entry = roster[player]
            return entry ~= nil and entry.active
        end,
        streamHandoff = function(stream, packet, references, streamTimestamp)
            local targeted = stream.target ~= nil
            if targeted and not batchOwner.playerActive(stream.target) then
                return false, failure("InvalidPlayer")
            end
            local modeledRecipients = if targeted then 1 else nil
            if not targeted and diagnostics.active and diagnostics.traffic ~= nil then
                local audienceOk, audience = pcall(players.GetPlayers, players)
                modeledRecipients = if audienceOk then audienceLength(audience) else nil
            end
            local ok, issue
            if references == nil then
                ok, issue = sendValidated(stream.event, targeted, stream.target, false,
                    streamTimestamp, true, packet)
            else
                ok, issue = sendValidated(stream.event, targeted, stream.target, false,
                    streamTimestamp, true, packet,
                    table.unpack(references, 1, references.n))
            end
            return ok, issue, if ok then 1 else 0, if ok then modeledRecipients else nil
        end,
        admit = if outboundBytes == nil then nil else function(bytes, targets, requireActiveAudience)
            if requireActiveAudience then
                if type(targets) ~= "table" or #targets < 1 or #targets > MAXIMUM_AUDIENCE then
                    count("outboundByteRejected")
                    return false
                end
                for _, player in targets do
                    local entry = roster[player]
                    if not currentPlayer(player) or entry == nil or not entry.active or entry.outboundBucket == nil then
                        count("outboundByteRejected")
                        return false
                    end
                end
            end
            return reserveOutbound(targets, bytes)
        end,
        resolveBroadcastAudience = function()
            local ok, actual = pcall(players.GetPlayers, players)
            if state ~= "Started" or not batchOwner.alive then
                return nil, batchOwner.terminalError or failure("Destroyed")
            end
            if not ok then return nil, failure("InvalidAudience") end
            local actualCount = audienceLength(actual)
            if actualCount == nil then return nil, failure("InvalidAudience") end

            local targets = table.create(actualCount)
            local seen = {}
            for index = 1, actualCount do
                local player = actual[index]
                if not currentPlayer(player) or seen[player] then
                    return nil, failure("InvalidAudience")
                end
                seen[player] = true
                local entry = roster[player]
                if entry == nil or not entry.active or (outboundBytes ~= nil and entry.outboundBucket == nil) then
                    if outboundBytes ~= nil then
                        count("outboundByteRejected")
                        return nil, failure("OutboundRateLimited")
                    end
                    return nil, failure("InvalidAudience")
                end
                targets[index] = player
            end
            return targets, nil
        end,
        retryAfter = if outboundBytes == nil then nil else function(bytes, targets)
            local singlePlayer = typeof(targets) == "Instance"
            if not singlePlayer and (type(targets) ~= "table" or #targets == 0) then return nil end
            local targetCount = if singlePlayer then 1 else #targets
            local timestamp = os.clock()
            local latest = 0
            for index = 1, targetCount do
                local player = if singlePlayer then targets else targets[index]
                if not currentPlayer(player) then return nil end
                local entry = roster[player]
                local bucket = if entry ~= nil and entry.active then entry.outboundBucket else nil
                if bucket == nil then return nil end
                local wait = bucket:retryAfter(timestamp, bytes)
                if wait == nil then return nil end
                if wait > latest then latest = wait end
            end
            return latest
        end,
        handoff = function(delivery, packet, targets, references)
            local flush = batchOwner.flushOwner
            if state ~= "Started" or not batchOwner.alive then
                return false, batchOwner.terminalError or failure("Destroyed"), 0
            end
            if not checkIntegrity() then
                return false, failure("Destroyed"), 0
            end
            local transport = if delivery == "Unreliable" then unreliableRemote else remote
            local handoffs = 0
            for _, player in targets do
                local entry = roster[player]
                if entry ~= nil and entry.active and player.Parent == players then
                    if references ~= nil and not InstanceRefs.scopeArguments(referenceContext, packet,
                        table.unpack(references, 1, references.n)) then
                        return false, failure("InvalidPayload"), handoffs
                    end
                    local ok = if references == nil then pcall(transport.FireClient, transport, player, 0, packet)
                        else pcall(transport.FireClient, transport, player, 0, packet,
                            table.unpack(references, 1, references.n))
                    if not ok then
                        count("transportFailures", nil, nil, delivery)
                        checkIntegrity()
                        return false, failure("TransportFailure"), handoffs
                    end
                    handoffs += 1
                    count("sendHandoffs")
                    if not checkIntegrity() then
                        return false, failure("Destroyed"), handoffs
                    end
                    if batchOwner.flushOwner ~= flush then
                        return false, failure("QueueClosed"), handoffs
                    end
                end
            end
            return true, nil, handoffs
        end,
        broadcastHandoff = function(delivery, packet, references)
            if state ~= "Started" or not batchOwner.alive then
                return false, batchOwner.terminalError or failure("Destroyed"), 0
            end
            if not checkIntegrity() then
                return false, failure("Destroyed"), 0
            end
            if references ~= nil and not InstanceRefs.scopeArguments(referenceContext, packet,
                table.unpack(references, 1, references.n)) then
                return false, failure("InvalidPayload"), 0
            end
            local transport = if delivery == "Unreliable" then unreliableRemote else remote
            local ok = if references == nil then pcall(transport.FireAllClients, transport, 0, packet)
                else pcall(transport.FireAllClients, transport, 0, packet,
                    table.unpack(references, 1, references.n))
            if not ok then
                count("transportFailures", nil, nil, delivery)
                checkIntegrity()
                return false, failure("TransportFailure"), 0
            end
            count("broadcastHandoffs")
            if not checkIntegrity() then
                return false, failure("Destroyed"), 1
            end
            return true, nil, 1
        end,
    }

    local function createBatch(recipients, flushAfter, reusable, broadcast)
        local problem = Queue.creationError(state, flushAfter)
        if problem then return nil, problem end
        local targets = if broadcast then nil else snapshotAudience(recipients, false)
        if not broadcast and targets == nil then return nil, failure("InvalidAudience") end
        return Batch.create(batchOwner, targets, flushAfter, reusable, broadcast)
    end

    local function createState(recipients, flushAfter, options, broadcast)
        local problem = Queue.creationError(state, flushAfter)
        if problem then return nil, problem end
        local valid, deferOutbound, independent = stateQueueOptions(options)
        if not valid or (deferOutbound and outboundBytes == nil) then
            return nil, failure("InvalidOptions")
        end
        local targets = if broadcast then nil else snapshotAudience(recipients, false)
        if not broadcast and targets == nil then return nil, failure("InvalidAudience") end
        return StateQueue.create(batchOwner, targets, flushAfter, deferOutbound, broadcast, independent)
    end

    local events = {}
    local requests = {}
    for name, method in compiled.requests do
        local requestRuntime = requestRuntimes[method.id]
        if requestRuntime.decodeRequest ~= nil then
            local function connectRequest(handler, timeoutSeconds, withContext)
                if state == "Destroyed" then return nil, failure("Destroyed") end
                if withContext and (type(timeoutSeconds) ~= "number"
                    or not (timeoutSeconds > 0 and timeoutSeconds <= 60)) then
                    return nil, failure("InvalidOptions")
                end
                return RequestReceiver.connect(requestListeners, method.id, handler, timeoutSeconds)
            end
            requests[name] = table.freeze({
                Connect = function(_, handler)
                    return connectRequest(handler, nil, false)
                end,
                ConnectWithContext = function(_, timeoutSeconds, handler)
                    return connectRequest(handler, timeoutSeconds, true)
                end,
            })
        else
            requests[name] = table.freeze({
                Request = function(_, player, timeoutSeconds, ...)
                    if state == "Destroyed" then return nil, failure("Destroyed") end
                    if state ~= "Started" then return nil, failure("NotStarted") end
                    if not currentPlayer(player) then return nil, failure("InvalidPlayer") end
                    local entry = roster[player]
                    if entry == nil or not entry.active then return nil, failure("InvalidPlayer") end
                    local callId, issue = PendingRequests.nextId(entry.pending, method, timeoutSeconds, serverRpcCallIdCounter)
                    if callId == nil then return nil, issue end
                    if not checkIntegrity() then return nil, failure("Destroyed") end
                    local packet, encoded, endpointBytes = PendingRequests.encode(method,
                        requestRuntime.encodeRequest, callId, serverRpcGuid, referenceContext, ...)
                    if packet == nil then return nil, failure("InvalidPayload") end
                    local admissionBytes = RpcFrame.ENVELOPE_BYTES + endpointBytes
                    if outboundBytes ~= nil and not reserveOutbound(player, admissionBytes, true,
                        method.id, "Reliable") then
                        return nil, failure("OutboundRateLimited")
                    end
                    if not checkIntegrity() or not InstanceRefs.scopeArguments(referenceContext,
                        table.unpack(encoded, 2, encoded.n)) then
                        return nil, failure(if state == "Started" then "InvalidPayload" else "Destroyed")
                    end

                    serverRpcCallIdCounter = callId
                    local record = PendingRequests.register(entry.pending, callId, method.id, serverRpcGuid,
                        timeoutSeconds, requestRuntime.decodeResponse)
                    if state ~= "Started" or not checkIntegrity() then
                        PendingRequests.fail(record, "Destroyed")
                        return nil, failure("Destroyed")
                    end
                    if encoded.n > 2 and not InstanceRefs.scopeArguments(referenceContext,
                        table.unpack(encoded, 2, encoded.n)) then
                        PendingRequests.fail(record, "InvalidPayload")
                        return nil, failure("InvalidPayload")
                    end
                    local submittedBytes = Diagnostics.submitRpc(diagnostics, method.id, packet, encoded.n - 2)

                    local ok = pcall(remote.FireClient, remote, player, 0, packet,
                        table.unpack(encoded, 3, encoded.n))
                    if not ok then
                        count("transportFailures", nil, method.id, "Reliable")
                        PendingRequests.fail(record, "TransportFailure")
                        if state == "Started" then checkIntegrity() end
                        return nil, failure("TransportFailure")
                    end
                    sentControl(packet, method.id, submittedBytes)
                    return PendingRequests.handle(record), nil
                end,
            })
        end
    end
    for name, event in compiled.events do
        local validate = codecs.validators[name]
        if event.direction == "ClientToServer" then
            events[name] = table.freeze({
                Connect = function(_, handler)
                    return connect(event, validate, handler, false)
                end,
                Once = function(_, handler)
                    return connect(event, validate, handler, true)
                end,
            })
        else
            local readinessByteIndex, readinessBitValue
            if compiled.readiness ~= nil then
                local bit = compiled.readiness.byId[event.id]
                readinessByteIndex = math.floor(bit / 8) + 1
                readinessBitValue = 2 ^ (bit % 8)
            end
            local sendToPlayer
            if not event.usesCodec and #event.fields == 5 and diagnostics.traffic == nil and outboundBytes == nil
                and not event.hasReferences and not event.ordered and event.delivery == "Reliable" then
                local id, row, totals = event.id, diagnostics.byId[event.id], diagnostics.counters
                local function fireFive(player, first, second, third, fourth, fifth)
                    remote:FireClient(player, id, first, second, third, fourth, fifth)
                end
                sendToPlayer = function(_, player, ...)
                    if state ~= "Started" then
                        return false, failure(if state == "Destroyed" then "Destroyed" else "NotStarted")
                    end
                    if not (roster[player] ~= nil and player.Parent == players) and not currentPlayer(player) then
                        return false, failure("InvalidPlayer")
                    end
                    local valid, first, second, third, fourth, fifth = validate(...)
                    if not valid then return false, failure("InvalidPayload") end
                    if not checkIntegrity() then return false, failure("Destroyed") end
                    if not pcall(fireFive, player, first, second, third, fourth, fifth) then
                        count("transportFailures", row, id, "Reliable")
                        checkIntegrity()
                        return false, failure("TransportFailure")
                    end
                    if diagnostics.active then
                        if totals.sendHandoffs < 4_294_967_295 then totals.sendHandoffs += 1 end
                        if row.sendHandoffs < 4_294_967_295 then row.sendHandoffs += 1 end
                    end
                    return true, nil, 1
                end
            else
                sendToPlayer = function(_, player, ...)
                    return send(event, validate, true, player, ...)
                end
            end
            local eventHandle = {
                Send = sendToPlayer,
                Broadcast = function(_, ...)
                    return send(event, validate, false, nil, ...)
                end,
                SendTo = function(_, recipients, ...)
                    return sendAudience(event, validate, false, recipients, ...)
                end,
                SendExcept = function(_, excluded, ...)
                    return sendAudience(event, validate, true, excluded, ...)
                end,
                GetReadyPlayers = function()
                    if state == "Destroyed" then
                        return nil, failure("Destroyed")
                    end
                    if state ~= "Started" then
                        return nil, failure("NotStarted")
                    end
                    if compiled.readiness == nil then
                        return nil, failure("ReadinessDisabled")
                    end
                    if not checkIntegrity() then
                        return nil, failure("Destroyed")
                    end
                    local targets = {}
                    for player, entry in roster do
                        local record = entry.readiness
                        local byte = if record ~= nil and record.phase == "Bound" and record.mask ~= nil
                            then string.byte(record.mask, readinessByteIndex) else 0
                        if player.Parent == players and byte ~= nil
                            and math.floor(byte / readinessBitValue) % 2 == 1 then
                            local count = #targets + 1
                            if count > MAXIMUM_AUDIENCE then
                                return nil, failure("InvalidAudience")
                            end
                            targets[count] = player
                        end
                    end
                    return targets, nil
                end,
            }
            if Streams.eligible(event) then
                local decode = Frame.compile(OrderedFrame.codecEvent(event), "decode", referenceContext)
                eventHandle.CreateStream = function(_, player, streamOptions)
                    return Streams.create(batchOwner, event, player, false, streamOptions, validate, decode)
                end
                eventHandle.CreateBroadcastStream = function(_, streamOptions)
                    return Streams.create(batchOwner, event, nil, true, streamOptions, validate, decode)
                end
            end
            events[name] = table.freeze(eventHandle)
        end
    end
    return table.freeze({
        events = table.freeze(events),
        requests = table.freeze(requests),
        Start = start,
        CreateBatch = function(_, recipients, flushAfter)
            return createBatch(recipients, flushAfter)
        end,
        CreateBatcher = function(_, recipients, flushAfter)
            return createBatch(recipients, flushAfter, true)
        end,
        CreateBroadcastBatcher = function(_, flushAfter)
            return createBatch(nil, flushAfter, true, true)
        end,
        CreateState = function(_, recipients, flushAfter, options)
            return createState(recipients, flushAfter, options)
        end,
        CreateBroadcastState = function(_, flushAfter)
            return createState(nil, flushAfter, nil, true)
        end,
        Destroy = function()
            destroy()
        end,
        GetDiagnostics = function()
            return Diagnostics.snapshot(diagnostics, state, inFlight)
        end,
    }), nil
end

return table.freeze({ create = create })
