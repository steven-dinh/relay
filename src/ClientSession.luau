local Definition = require(if script then script.Parent.Definition else "./Definition")
local Ownership = require(if script then script.Parent.internal.TransportOwnership else "./internal/TransportOwnership")
local EndpointZero = require(if script then script.Parent.internal.EndpointZero else "./internal/EndpointZero")
local SessionGuid = require(if script then script.Parent.internal.SessionGuid else "./internal/SessionGuid")
local RequestReceiver = require(if script then script.Parent.internal.RequestReceiver else "./internal/RequestReceiver")
local PendingRequests = require(if script then script.Parent.internal.PendingRequests else "./internal/PendingRequests")
local Frame = require(if script then script.Parent.internal.Frame else "./internal/Frame")
local Diagnostics = require(if script then script.Parent.internal.Diagnostics else "./internal/Diagnostics")
local ByteUnits = require(if script then script.Parent.internal.ByteUnits else "./internal/ByteUnits")
local RpcFrame = require(if script then script.Parent.internal.RpcFrame else "./internal/RpcFrame")
local TokenBucket = require(if script then script.Parent.internal.TokenBucket else "./internal/TokenBucket")
local ReadinessFrame = require(if script then script.Parent.internal.ReadinessFrame else "./internal/ReadinessFrame")
local OrderedFrame = require(if script then script.Parent.internal.OrderedFrame else "./internal/OrderedFrame")
local InstanceRefs = require(if script then script.Parent.internal.InstanceRefs else "./internal/InstanceRefs")
local Queue = require(if script then script.Parent.internal.QueueLifecycle else "./internal/QueueLifecycle")
local Batch = require(if script then script.Parent.internal.Batch else "./internal/Batch")
local SessionCodecs = require(if script then script.Parent.internal.SessionCodecs else "./internal/SessionCodecs")
local BatchReceiver = require(if script then script.Parent.internal.BatchReceiver else "./internal/BatchReceiver")
local PacedBatcher = require(if script then script.Parent.internal.PacedBatcher else "./internal/PacedBatcher")
local StateQueue = require(if script then script.Parent.internal.StateQueue else "./internal/StateQueue")
local Timestamps = require(if script then script.Parent.internal.Timestamps else "./internal/Timestamps")

type StartFailure = typeof(require(script.Parent.internal.Diagnostics).startFailure("Root", "TransportFailure", nil))

local activeSessions = {}
local MAXIMUM_READINESS_COUNTER = 4_294_967_295

local function validOptions(options)
    if type(options) ~= "table" or getmetatable(options) ~= nil then
        return false
    end

    for key in options do
        if key ~= "startupTimeoutSeconds" and key ~= "diagnostics" and key ~= "namespace" then
            return false
        end
    end

    local timeout = options.startupTimeoutSeconds
    return type(timeout) == "number" and timeout > 0 and timeout <= 60
        and Diagnostics.validOptions(options.diagnostics) and Ownership.validNamespace(options.namespace)
end

local function create(definition, options)
    if game == nil or not game:GetService("RunService"):IsClient() then
        return nil, Definition.error("WrongRuntimeSide")
    end

    local compiled = Definition.get(definition)
    if compiled == nil then
        return nil, Definition.error("InvalidDefinition")
    end
    if not validOptions(options) then
        return nil, Definition.error("InvalidOptions")
    end

    local timeout = options.startupTimeoutSeconds
    local rootName, markerName = Ownership.names(options.namespace)
    local state = "Created"
    local explicitlyDestroyed = false
    local identity = {}
    local attempt = nil
    local cancelWait = nil
    local storage, root, descriptor, remote, unreliableRemote, marker = nil, nil, nil, nil, nil, nil
    local connections, storageSiblingWatchers = {}, {}
    local receivers = {}
    local inboundRequestListeners = {}
    local codecs = SessionCodecs.compile(compiled, "ClientToServer", Frame.compile, nil, Timestamps.sample)
    local requestRuntimes = codecs.requests
    local inboundRequests = if codecs.hasIncomingRequests then RequestReceiver.new() else nil
    local inboundRequestCount = 0
    local inboundRefusalBucket = if codecs.hasRefusalMethods then TokenBucket.new(8, 8) else nil
    local receiveRpc
    local callIdCounter, rpcSessionGuid = 0, nil
    local readinessServerGuid, readinessGenerationHighWater, readinessHeldGeneration = nil, nil, nil
    local readinessRevision, readinessExhausted = 0, false
    local readinessMask: string? = nil
    local readinessCompiled = compiled.readiness
    local orderedSendSequences, orderedReceiveHighWater = {}, {}
    local orderedGeneration = 0
    local orderedInitAttempt = nil
    local rpcNow = Timestamps.monotonic(os.clock)
    local batchOwner = nil
    local diagnostics = Diagnostics.create(compiled.events, "Client", nil, { perEndpoint = 1 }, nil,
        compiled.requests, options.diagnostics)
    local count, validatedTraffic, validatedRows, sentControl = Diagnostics.recorders(diagnostics)
    local batchReceiver = BatchReceiver.compile(compiled, codecs.decoders, diagnostics, count)
    local fixedTrafficBytes = if diagnostics.traffic ~= nil then {} else nil

    local pendingCalls = PendingRequests.new(rpcNow)

    local function markerValid()
        return marker ~= nil and (storage:FindFirstChild(markerName) == marker
            or (marker.Name == markerName and marker.Parent == storage))
            and marker:FindFirstChildWhichIsA("Instance") == nil
    end

    local function uniqueRoot()
        return Ownership.unique(storage, rootName, root)
    end

    local function uniqueMarker()
        return Ownership.unique(storage, markerName, marker)
    end

    local function stop(nextState)
        if state == "Started" and nextState == "Disconnected" then
            count("transportLosses")
        end
        state = nextState
        diagnostics.lastStartFailure = nil
        diagnostics.active = false
        if batchOwner ~= nil then
            batchOwner.alive = false
            batchOwner.terminalError = Definition.error(nextState)
            Batch.destroy(batchOwner)
            PacedBatcher.destroy(batchOwner)
            StateQueue.destroy(batchOwner)
        end
        attempt = nil
        orderedInitAttempt = nil
        PendingRequests.settleAll(pendingCalls, nextState)
        RequestReceiver.clearListeners(inboundRequestListeners)
        inboundRequests, inboundRequestCount = nil, 0
        inboundRefusalBucket = nil
        Ownership.release(activeSessions, rootName, identity)
        for _, receiver in receivers do
            receiver.handler = nil
            receiver.connection = nil
            receiver.once = false
            receiver.validate = nil
            receiver.busy = false
            receiver.batchLease = nil
        end
        Ownership.disconnectAll(connections)
        Ownership.disconnectAll(storageSiblingWatchers)
        local ownedMarker = marker
        marker = nil
        if ownedMarker ~= nil then
            pcall(function()
                if ownedMarker.ClassName == "Folder" and #ownedMarker:GetChildren() == 0 then
                    ownedMarker:Destroy()
                end
            end)
        end
        storage, root, descriptor, remote, unreliableRemote = nil, nil, nil, nil, nil
        rpcSessionGuid = nil
        readinessServerGuid, readinessGenerationHighWater, readinessHeldGeneration = nil, nil, nil
        readinessRevision, readinessMask, readinessExhausted = 0, nil, false
        orderedGeneration = 0
        table.clear(orderedSendSequences)
        table.clear(orderedReceiveHighWater)
        if cancelWait then
            cancelWait()
        end
    end

    local function transportValid(checkDefinition)
        if root == nil or descriptor == nil or remote == nil then
            return false
        end
        -- Discovery establishes immutable classes; cached references are never rebound.
        if activeSessions[rootName] ~= identity
            or (storage:FindFirstChild(rootName) ~= root and (root.Name ~= rootName or root.Parent ~= storage))
            or not markerValid()
            or descriptor.Name ~= "Definition" or remote.Name ~= "Reliable"
            or (checkDefinition ~= false and descriptor.Value ~= compiled.descriptor)
        then
            return false
        end
        local children = root:GetChildren()
        if compiled.hasUnreliable then
            if unreliableRemote == nil or unreliableRemote.Name ~= "Unreliable"
                or #children ~= 3 then
                return false
            end
            for _, child in children do
                if child ~= descriptor and child ~= remote and child ~= unreliableRemote then
                    return false
                end
            end
            return true
        end
        return unreliableRemote == nil and #children == 2
            and ((children[1] == descriptor and children[2] == remote)
                or (children[1] == remote and children[2] == descriptor))
    end

    local function siblingRenamed(name)
        if state ~= "Starting" and state ~= "Started" then return end
        if (name == rootName and not uniqueRoot()) or (name == markerName and not uniqueMarker()) then
            stop("Disconnected")
        end
    end

    local function trackSibling(child)
        Ownership.trackSibling(storageSiblingWatchers, storage, child, child == root or child == marker, siblingRenamed)
    end

    local function checkTransport()
        local ok, valid = pcall(transportValid)
        if not ok or not valid then
            stop("Disconnected")
            return false
        end
        return true
    end

    local function storageChanged(child)
        if state ~= "Starting" and state ~= "Started" then return end
        trackSibling(child)
        if not uniqueMarker() or not uniqueRoot() then
            stop("Disconnected")
        elseif state == "Started" then
            if child == root then
                stop("Disconnected")
            else
                checkTransport()
            end
        end
    end

    local function claimMarker()
        if not uniqueRoot() then
            return "RemoteOwnershipConflict"
        end
        local conflict = Ownership.conflict(storage, rootName, markerName)
        if conflict ~= nil then return conflict end
        marker = Instance.new("Folder")
        marker.Name = markerName
        local function loseMarker()
            if state == "Starting" or state == "Started" then
                stop("Disconnected")
            end
        end
        table.insert(connections, marker:GetPropertyChangedSignal("Name"):Connect(loseMarker))
        table.insert(connections, marker.AncestryChanged:Connect(function(_, parent)
            if parent ~= storage then loseMarker() end
        end))
        table.insert(connections, marker.Destroying:Connect(loseMarker))
        table.insert(connections, marker.ChildAdded:Connect(loseMarker))
        table.insert(connections, marker.ChildRemoved:Connect(loseMarker))
        Ownership.observeStorage(storage, connections, trackSibling, storageChanged)
        marker.Parent = storage
        if state ~= "Starting" then
            return "RemoteOwnershipConflict"
        end
        if not markerValid() or not uniqueMarker() then
            return "RemoteOwnershipConflict"
        end
        return nil
    end

    local function buildReadinessMask()
        local bytes = table.create(readinessCompiled.bytes, 0)
        for eventId, bit in readinessCompiled.byId do
            local receiver = receivers[eventId]
            if receiver ~= nil and receiver.handler ~= nil then
                local index = math.floor(bit / 8) + 1
                bytes[index] += 2 ^ (bit % 8)
            end
        end
        local parts = table.create(readinessCompiled.bytes)
        for index = 1, readinessCompiled.bytes do
            parts[index] = string.char(bytes[index])
        end
        return table.concat(parts)
    end

    local function handoffReadiness(packet)
        if not checkTransport() then
            return false, Definition.error(state)
        end
        local ok = pcall(remote.FireServer, remote, 0, packet)
        if not ok then
            if state == "Started" then
                count("transportFailures", nil, nil, "Reliable")
                checkTransport()
            end
            return false, Definition.error("TransportFailure")
        end
        if state ~= "Started" then
            return false, Definition.error(state)
        end
        sentControl(packet)
        return true, nil
    end

    local function closeReadinessForExhaustion()
        local packet = if readinessHeldGeneration ~= nil and readinessServerGuid ~= nil and rpcSessionGuid ~= nil
            then ReadinessFrame.close(readinessServerGuid, readinessHeldGeneration, rpcSessionGuid) else nil
        readinessExhausted = true
        readinessHeldGeneration = nil
        readinessMask = nil
        if packet ~= nil then
            handoffReadiness(packet)
        end
    end

    local function updateReadinessListener(eventId, connected)
        if readinessCompiled == nil or state ~= "Started" or readinessExhausted then
            return
        end
        local bit = readinessCompiled.byId[eventId]
        if bit == nil or readinessMask == nil then
            return
        end
        local index = math.floor(bit / 8) + 1
        local bitValue = 2 ^ (bit % 8)
        local byte = string.byte(readinessMask, index)
        local installed = math.floor(byte / bitValue) % 2 == 1
        if installed == connected then
            return
        end
        if readinessRevision >= MAXIMUM_READINESS_COUNTER then
            closeReadinessForExhaustion()
            return
        end
        readinessRevision += 1
        local updatedByte = if connected then byte + bitValue else byte - bitValue
        readinessMask = string.sub(readinessMask, 1, index - 1) .. string.char(updatedByte)
            .. string.sub(readinessMask, index + 1)
        if readinessHeldGeneration ~= nil then
            local packet = ReadinessFrame.ack(readinessServerGuid, readinessHeldGeneration,
                rpcSessionGuid, readinessRevision, readinessMask, readinessCompiled.count)
            if packet ~= nil then
                handoffReadiness(packet)
            end
        end
    end

    local function receiveReadiness(packet)
        local header = ReadinessFrame.peek(packet, false, readinessCompiled.count)
        if header == nil then
            count("invalidPayload", nil, nil, "Reliable")
            return
        end
        if readinessExhausted then
            return
        end
        if (readinessServerGuid ~= nil and header.serverGuid ~= readinessServerGuid)
            or (readinessGenerationHighWater ~= nil and header.generation <= readinessGenerationHighWater) then
            count("invalidEndpoint", nil, nil, "Reliable")
            return
        end
        readinessServerGuid = header.serverGuid
        readinessGenerationHighWater = header.generation
        readinessHeldGeneration = header.generation
        local acknowledgement = ReadinessFrame.ack(readinessServerGuid, readinessHeldGeneration,
            rpcSessionGuid, readinessRevision, readinessMask, readinessCompiled.count)
        if acknowledgement ~= nil then
            handoffReadiness(acknowledgement)
        end
    end

    local function dispatchBatch(rows, tuples)
        for index, row in rows do
            local event = row.event
            local eventId = event.id
            local values = tuples[index]
            tuples[index] = nil
            if state ~= "Started" then
                break
            end
            local eventCounters = diagnostics.byId[eventId]
            local receiver = receivers[eventId]
            if receiver == nil or receiver.handler == nil then
                count("noListener", eventCounters, eventId, row.event.delivery)
            elseif receiver.busy then
                count("busy", eventCounters, eventId, row.event.delivery)
            else
                local lease = {}
                local handler = receiver.handler
                receiver.busy = true
                receiver.batchLease = lease
                if receiver.once then
                    receiver.handler = nil
                    receiver.connection = nil
                    receiver.once = false
                    updateReadinessListener(receiver.id, false)
                end
                if state == "Started" and receiver.batchLease == lease then
                    task.spawn(coroutine.create(function()
                        if state ~= "Started" or receiver.batchLease ~= lease then
                            return
                        end
                        count("dispatched", eventCounters)
                        local ok = pcall(handler, table.unpack(values, 2, values.n))
                        if not ok and state == "Started" then
                            count("handlerErrors", eventCounters, eventId, row.event.delivery)
                        end
                        if state == "Started" and receiver.batchLease == lease then
                            receiver.busy = false
                            receiver.batchLease = nil
                        end
                    end))
                end
            end
        end
        table.clear(tuples)
    end

    local function receiveBatch(delivery, packet, kind, references)
        local rows, readBody = batchReceiver.scan(delivery, packet, kind, references)
        if rows == nil then return end
        local tuples = batchReceiver.decode(rows, readBody)
        if tuples == nil then return end
        validatedRows(delivery, rows)
        dispatchBatch(rows, tuples)
    end

    local function receiveEndpointZero(delivery, packet, ...)
        local extra = select("#", ...)
        local route, kind = EndpointZero.classify(if state == "Starting" then "Starting" else "Client",
            compiled, delivery, packet, extra)
        if route == "rpc" then
            receiveRpc(delivery, packet, ...)
        elseif route == "batch" then
            receiveBatch(delivery, packet, kind, if extra > 0 then table.pack(...) else nil)
        elseif route == "readiness" then
            receiveReadiness(packet)
        elseif route == "ordered" then
            local header = OrderedFrame.readInitialization(packet)
            if header == nil then
                count("invalidPayload", nil, nil, delivery)
                return
            end
            local pending = orderedInitAttempt
            if state ~= "Starting" or pending == nil or pending.attempt ~= attempt
                or not pending.helloSent or pending.generation ~= nil or header.clientGuid ~= pending.clientGuid then
                count("stale", nil, nil, delivery)
                return
            end
            pending.generation = header.generation
            if pending.finish ~= nil then
                pending.finish(header.generation)
            end
        else
            count(route, nil, nil, delivery)
        end
    end

    local function fire(event, ...)
        local transport = if event.delivery == "Unreliable" then unreliableRemote else remote
        transport:FireServer(event.id, ...)
    end

    local function sendValidated(event, valid, ...)
        if not valid then
            return false, Definition.error("InvalidPayload")
        end
        if not checkTransport() then
            return false, Definition.error("Disconnected")
        end
        local contentBytes
        if diagnostics.active and diagnostics.traffic ~= nil and not event.ordered then
            contentBytes = fixedTrafficBytes[event.id] or ByteUnits.exactInbound(event.id, ...)
        end
        if event.ordered then
            if event.hasReferences and not InstanceRefs.scopeArguments(nil, ...) then
                return false, Definition.error("InvalidPayload")
            end
            local packet, sequence, references = OrderedFrame.prepare(event, orderedGeneration,
                orderedSendSequences[event.id], nil, ...)
            if packet == nil then
                return false, Definition.error("InvalidPayload")
            end
            local packetBytes
            if diagnostics.active and diagnostics.traffic ~= nil then
                local referenceCount = if references == nil then 0 else references.n
                packetBytes = buffer.len(packet) + referenceCount * ByteUnits.REFERENCE_BYTES
                contentBytes = packetBytes - OrderedFrame.OVERHEAD_BYTES
                Diagnostics.recordSubmitted(diagnostics, event.id, event.delivery, contentBytes)
            end
            orderedSendSequences[event.id] = sequence
            local ok = if references == nil then pcall(fire, event, packet)
                else pcall(fire, event, packet, table.unpack(references, 1, references.n))
            if not ok then
                count("transportFailures", diagnostics.byId[event.id], event.id, event.delivery)
                if state == "Started" then
                    checkTransport()
                end
                return false, Definition.error("TransportFailure")
            end
            count("sendHandoffs", diagnostics.byId[event.id])
            if packetBytes ~= nil and diagnostics.active then
                Diagnostics.recordSentSingle(diagnostics, event.id, event.delivery, packetBytes, contentBytes, 1, 1)
            end
            return true, nil
        end
        if diagnostics.active and diagnostics.traffic ~= nil then
            Diagnostics.recordSubmitted(diagnostics, event.id, event.delivery, contentBytes)
        end
        local ok = pcall(fire, event, ...)
        if not ok then
            count("transportFailures", diagnostics.byId[event.id], event.id, event.delivery)
            if state == "Started" then
                checkTransport()
            end
            return false, Definition.error("TransportFailure")
        end
        count("sendHandoffs", diagnostics.byId[event.id])
        if diagnostics.active and diagnostics.traffic ~= nil then
            Diagnostics.recordSentSingle(diagnostics, event.id, event.delivery,
                contentBytes, contentBytes, 1, 1)
        end
        return true, nil
    end

    local function connect(receiver, handler, once)
        if state == "Destroyed" or state == "Disconnected" then
            return nil, Definition.error(state)
        end
        if type(handler) ~= "function" then
            return nil, Definition.error("InvalidHandler")
        end
        if receiver.handler ~= nil then
            return nil, Definition.error("AlreadyConnected")
        end
        local connection
        connection = table.freeze({
            Disconnect = function()
                if receiver.connection == connection then
                    receiver.handler = nil
                    receiver.connection = nil
                    receiver.once = false
                    updateReadinessListener(receiver.id, false)
                end
            end,
        })
        receiver.handler = handler
        receiver.connection = connection
        receiver.once = once
        updateReadinessListener(receiver.id, true)
        return connection, nil
    end

    local function handoffAfterCheck(delivery, packet, _, references)
        if state ~= "Started" or not batchOwner.alive then
            return false, batchOwner.terminalError or Definition.error(state), 0
        end
        local transport = if delivery == "Unreliable" then unreliableRemote else remote
        if references ~= nil and not InstanceRefs.scopeArguments(nil, packet,
            table.unpack(references, 1, references.n)) then
            return false, Definition.error("InvalidPayload"), 0
        end
        local ok = if references == nil then pcall(transport.FireServer, transport, 0, packet)
            else pcall(transport.FireServer, transport, 0, packet, table.unpack(references, 1, references.n))
        if ok then
            count("sendHandoffs")
        else
            count("transportFailures", nil, nil, delivery)
            if state == "Started" then
                checkTransport()
            end
            return false, Definition.error("TransportFailure"), 0
        end
        if state ~= "Started" then
            return false, Definition.error(state), 1
        end
        if not checkTransport() then
            return false, Definition.error(state), 1
        end
        return true, nil, 1
    end

    batchOwner = {
        alive = true,
        terminalError = nil,
        diagnostics = diagnostics,
        events = codecs.encoders,
        batch = nil,
        pacedBatcher = nil,
        flushOwner = nil,
        check = function()
            if state == "Destroyed" or state == "Disconnected" then
                return false, batchOwner.terminalError or Definition.error(state)
            end
            if state ~= "Started" then
                return false, Definition.error("NotStarted")
            end
            if not checkTransport() then
                return false, Definition.error(state)
            end
            return true, nil
        end,
        now = rpcNow,
        handoffFirstFifoChannel = handoffAfterCheck,
        handoff = function(delivery, packet, audience, references)
            local alive, problem = batchOwner.check()
            if not alive then return false, problem, 0 end
            return handoffAfterCheck(delivery, packet, audience, references)
        end,
    }

    local function createBatch(flushAfter, reusable)
        local problem = Queue.creationError(state, flushAfter)
        if problem then return nil, problem end
        return Batch.create(batchOwner, nil, flushAfter, reusable)
    end

    local function createPacedBatcher(interval, options)
        local problem = Queue.creationError(state, interval)
        if problem then return nil, problem end
        return PacedBatcher.create(batchOwner, interval, options)
    end

    local function createState(flushAfter)
        local problem = Queue.creationError(state, flushAfter)
        if problem then return nil, problem end
        return StateQueue.create(batchOwner, nil, flushAfter)
    end

    local events = {}
    local requests = {}
    for name, event in compiled.events do
        local validate = codecs.validators[name]
        if event.direction == "ClientToServer" then
            if fixedTrafficBytes ~= nil then
                fixedTrafficBytes[event.id] = ByteUnits.fixedNativeBytes(event)
            end
            events[name] = table.freeze({
                Send = function(_, ...)
                    if state == "Destroyed" or state == "Disconnected" then
                        return false, Definition.error(state)
                    end
                    if state ~= "Started" then
                        return false, Definition.error("NotStarted")
                    end
                    return sendValidated(event, validate(...))
                end,
            })
        else
            local receiver = { id = event.id, handler = nil, connection = nil, once = false, busy = false,
                validate = validate }
            receivers[event.id] = receiver
            events[name] = table.freeze({
                Connect = function(_, handler)
                    return connect(receiver, handler, false)
                end,
                Once = function(_, handler)
                    return connect(receiver, handler, true)
                end,
            })
        end
    end

    local function sendInboundResponse(method, header, kind, body, ...)
        if kind == 3 or kind == 4 then count("handlerErrors", nil, method.id, "Reliable") end
        if state ~= "Started" or not checkTransport() then return end
        local referenceCount = select("#", ...)
        if body ~= nil and (typeof(body) ~= "buffer" or (referenceCount > 0
            and not InstanceRefs.scopeArguments(nil, body, ...))) then
            count("invalidPayload", nil, method.id, "Reliable")
            return
        end
        local version = method.envelopeVersion or 1
        local packet = RpcFrame.wrap(kind, method.id, header.callId, header.sessionGuid, body,
            kind == 5, version, referenceCount)
        if packet == nil then
            count("invalidPayload", nil, method.id, "Reliable")
            return
        end
        local submittedBytes = Diagnostics.submitRpc(diagnostics, method.id, packet, referenceCount)
        local ok = pcall(remote.FireServer, remote, 0, packet, ...)
        if ok then
            sentControl(packet, method.id, submittedBytes)
        else
            count("transportFailures", nil, method.id, "Reliable")
            if state == "Started" then checkTransport() end
        end
    end

    local function handleInboundRequest(method, header, packet, ...)
        local replayed, concurrent = RequestReceiver.inspect(inboundRequests, header)
        if replayed then
            count("busy", nil, method.id, "Reliable")
            return
        end
        local listener = inboundRequestListeners[method.id]
        local refusalCode
        if listener == nil or not listener.active then
            refusalCode = "NoListener"
            count("noListener", nil, method.id, "Reliable")
        elseif concurrent >= (method.concurrency or 1) or inboundRequestCount >= 8 then
            refusalCode = "Busy"
            count("busy", nil, method.id, "Reliable")
        end
        if refusalCode ~= nil and (method.refusals ~= true or not inboundRefusalBucket:take(rpcNow())) then return end
        if select("#", ...) > 0 and not InstanceRefs.scopeArguments(nil, packet, ...) then
            count("invalidPayload", nil, method.id, "Reliable", refusalCode == nil)
            return
        end
        local request = requestRuntimes[method.id]
        local decoded = RequestReceiver.decode(method.request, request.decodeRequest, packet, header, ...)
        if decoded == nil then
            count("invalidPayload", nil, method.id, "Reliable", refusalCode == nil)
            return
        end
        validatedTraffic(method.id, "Reliable", header.admissionBytes or header.bodyBytes)
        RequestReceiver.remember(inboundRequests, header, refusalCode == nil)
        if refusalCode ~= nil then
            sendInboundResponse(method, header, PendingRequests.refusalKind(refusalCode))
            return
        end

        inboundRequestCount += 1
        count("dispatched")
        local invocation = table.pack(pcall(listener.handler, table.unpack(decoded, 2, decoded.n)))
        if state == "Started" then
            sendInboundResponse(method, header, RequestReceiver.response(request.encodeResponse, invocation))
        end
        if RequestReceiver.release(inboundRequests, header) then inboundRequestCount -= 1 end
    end

    for name, method in compiled.requests do
        local requestRuntime = requestRuntimes[method.id]
        if requestRuntime.decodeRequest ~= nil then
            requests[name] = table.freeze({
                Connect = function(_, handler)
                    if state == "Destroyed" or state == "Disconnected" then
                        return nil, Definition.error(state)
                    end
                    return RequestReceiver.connect(inboundRequestListeners, method.id, handler)
                end,
            })
        else
            requests[name] = table.freeze({
                Request = function(_, timeoutSeconds, ...)
                    if state == "Destroyed" or state == "Disconnected" then
                        return nil, Definition.error(state)
                    end
                    if state ~= "Started" then return nil, Definition.error("NotStarted") end
                    local callId, issue = PendingRequests.nextId(pendingCalls, method, timeoutSeconds, callIdCounter)
                    if callId == nil then return nil, issue end
                    if not checkTransport() then return nil, Definition.error("Disconnected") end
                    local packet, encoded = PendingRequests.encode(method,
                        requestRuntime.encodeRequest, callId, rpcSessionGuid, nil, ...)
                    if packet == nil then return nil, Definition.error("InvalidPayload") end
                    callIdCounter = callId
                    local record = PendingRequests.register(pendingCalls, callId, method.id, rpcSessionGuid,
                        timeoutSeconds, requestRuntime.decodeResponse)
                    if state ~= "Started" or not checkTransport() then
                        PendingRequests.fail(record, "Disconnected")
                        return nil, Definition.error("Disconnected")
                    end
                    if encoded.n > 2 and not InstanceRefs.scopeArguments(nil, table.unpack(encoded, 2, encoded.n)) then
                        PendingRequests.fail(record, "InvalidPayload")
                        return nil, Definition.error("InvalidPayload")
                    end
                    local submittedBytes = Diagnostics.submitRpc(diagnostics, method.id, packet, encoded.n - 2)
                    local ok = pcall(remote.FireServer, remote, 0, packet,
                        table.unpack(encoded, 3, encoded.n))
                    if not ok then
                        count("transportFailures", nil, method.id, "Reliable")
                        PendingRequests.fail(record, "TransportFailure")
                        if state == "Started" then checkTransport() end
                        return nil, Definition.error("TransportFailure")
                    end
                    sentControl(packet, method.id, submittedBytes)
                    return PendingRequests.handle(record), nil
                end,
            })
        end
    end

    receiveRpc = function(delivery, packet, ...)
        local sidecarCount = select("#", ...)
        local header = RpcFrame.peek(packet, false, compiled.outboundBytes ~= nil, sidecarCount)
        if header == nil then
            count("invalidPayload", nil, nil, delivery)
            return
        end
        local method = compiled.requestsById[header.methodId]
        if delivery ~= "Reliable" then
            count("wrongChannel", nil, if method == nil then nil else method.id, delivery)
            return
        end
        if method == nil then
            count("invalidEndpoint", nil, nil, delivery)
            return
        end
        Diagnostics.observeMethod(diagnostics, method.id, delivery, header)
        if (header.envelopeVersion or 1) ~= (method.envelopeVersion or 1) then
            count("invalidPayload", nil, method.id, delivery)
            return
        end
        local direction = method.direction or "ClientToServer"
        if header.kind == 1 then
            if direction ~= "ServerToClient" then
                count("invalidEndpoint", nil, method.id, delivery)
                return
            end
            if header.referencesValid == false or sidecarCount > RpcFrame.MAXIMUM_REFERENCES then
                count("invalidPayload", nil, method.id, delivery)
                return
            end
            handleInboundRequest(method, header, packet, ...)
            return
        end
        if direction ~= "ClientToServer" then
            count("invalidEndpoint", nil, method.id, delivery)
            return
        end
        local record = PendingRequests.match(pendingCalls, header)
        if record == nil then
            count("invalidEndpoint", nil, method.id, delivery)
            return
        end
        PendingRequests.receiveResponse(record, method, header, packet, nil, count, validatedTraffic, ...)
    end

    local function dispatch(receiver, eventCounters, endpointId, delivery, contentBytes, valid, ...)
        if not valid then
            count("invalidPayload", eventCounters, endpointId, delivery)
            return
        end
        validatedTraffic(endpointId, delivery, contentBytes)
        local handler = receiver.handler
        receiver.busy = true
        if receiver.once then
            receiver.handler = nil
            receiver.connection = nil
            receiver.once = false
            updateReadinessListener(receiver.id, false)
            if state ~= "Started" then return end
        end
        count("dispatched", eventCounters)
        local ok = pcall(handler, ...)
        if not ok and state == "Started" then
            count("handlerErrors", eventCounters, endpointId, delivery)
        end
        receiver.busy = false
    end

    local function receive(delivery, endpointId, ...)
        if state == "Starting" then
            if endpointId == 0 then
                Diagnostics.observePacket(diagnostics, compiled, delivery, endpointId, ...)
            end
            if endpointId == 0 and compiled.hasOrderedClientToServer and transportValid() then
                receiveEndpointZero(delivery, ...)
            end
            return
        end
        if state ~= "Started" or not checkTransport() then
            return
        end
        count("received")
        local observedBytes = Diagnostics.observePacket(diagnostics, compiled, delivery, endpointId, ...)
        if endpointId == 0 then
            receiveEndpointZero(delivery, ...)
            return
        end
        local event = Frame.resolve(compiled, "ServerToClient", endpointId)
        if event == nil then
            count("invalidEndpoint", nil, Diagnostics.knownEndpointId(compiled, endpointId), delivery)
            return
        end
        local eventCounters = diagnostics.byId[event.id]
        if event.delivery ~= delivery then
            count("wrongChannel", eventCounters, event.id, delivery)
            return
        end
        local receiver = receivers[event.id]
        if receiver.handler == nil then
            count("noListener", eventCounters, event.id, delivery)
            return
        end
        if receiver.busy then
            count("busy", eventCounters, event.id, delivery)
            return
        end
        if event.ordered then
            local values, sequence, reason = OrderedFrame.read(event, endpointId, 0,
                orderedReceiveHighWater[event.id], receiver.validate, ...)
            if values == nil then
                count(reason, eventCounters, event.id, delivery)
                return
            end
            orderedReceiveHighWater[event.id] = sequence
            dispatch(receiver, eventCounters, event.id, delivery,
                if observedBytes == nil then nil else observedBytes - OrderedFrame.OVERHEAD_BYTES,
                table.unpack(values, 1, values.n))
            return
        end
        dispatch(receiver, eventCounters, event.id, delivery, observedBytes, receiver.validate(...))
    end

    local function start()
        if state == "Destroyed" or state == "Disconnected" then
            return false, Definition.error(state)
        end
        if state == "Starting" or state == "Started" then
            return false, Definition.error("AlreadyStarted")
        end
        local conflict = Ownership.claim(activeSessions, rootName, identity)
        if conflict ~= nil then
            stop("Destroyed")
            if not explicitlyDestroyed then
                diagnostics.lastStartFailure = Diagnostics.startFailure("Root", conflict, nil)
            end
            return false, Definition.error(conflict)
        end
        state = "Starting"
        diagnostics.lastStartFailure = nil
        local token = {}
        attempt = token
        local deadline = os.clock() + timeout
        local failureStage: index<StartFailure, "stage"> = "Root"
        local mismatch: index<StartFailure, "descriptorMismatch"> = nil

        local function waitForStartup(subscribe)
            if attempt ~= token then return nil, "Destroyed" end
            local remaining = deadline - os.clock()
            if remaining <= 0 then return nil, "StartupTimeout" end
            local thread = coroutine.running()
            local unsubscribe, timer, result
            local finished, waiting = false, false
            local function finish(value)
                if finished then return end
                finished, result = true, value
                cancelWait = nil
                if unsubscribe then unsubscribe() end
                if timer then task.cancel(timer) end
                if waiting then task.defer(thread) end
            end
            cancelWait = finish
            local current
            unsubscribe, current = subscribe(finish)
            if finished then
                unsubscribe()
            elseif current ~= nil then
                finish(current)
            else
                timer = task.delay(remaining, function()
                    timer = nil
                    finish(nil)
                end)
                waiting = true
                coroutine.yield()
            end
            if attempt ~= token then return nil, "Destroyed" end
            if result == nil then return nil, "StartupTimeout" end
            return result, nil
        end

        local function discover(parent, name, className)
            if attempt ~= token then return nil, "Destroyed" end
            local child = parent:FindFirstChild(name)
            if child == nil then
                local code
                child, code = waitForStartup(function(finish)
                    local connection = parent.ChildAdded:Connect(function(added)
                        if added.Name == name then finish(added) end
                    end)
                    -- Subscribe before rechecking so an arriving child cannot be missed.
                    return function() connection:Disconnect() end, parent:FindFirstChild(name)
                end)
                if code then return nil, code end
            end
            if child.ClassName ~= className or child.Name ~= name or child.Parent ~= parent then
                return nil, "RemoteOwnershipConflict"
            end
            return child, nil
        end

        local ok, failure = pcall(function()
            storage = game:GetService("ReplicatedStorage")
            local code
            code = claimMarker()
            if code then return code end
            root, code = discover(storage, rootName, "Folder")
            if code then return code end
            failureStage = "Definition"
            descriptor, code = discover(root, "Definition", "StringValue")
            if code then return code end
            failureStage = "Reliable"
            remote, code = discover(root, "Reliable", "RemoteEvent")
            if code then return code end
            if compiled.hasUnreliable then
                failureStage = "Unreliable"
                unreliableRemote, code = discover(root, "Unreliable", "UnreliableRemoteEvent")
                if code then return code end
            end
            failureStage = "DescriptorVerification"
            if not transportValid(false) or not uniqueRoot() or not uniqueMarker() then
                return "RemoteOwnershipConflict"
            end
            do
                local observedDescriptor = descriptor.Value
                if observedDescriptor ~= compiled.descriptor then
                    local expectedBytes = #compiled.descriptor
                    local observedBytes, observedBytesCapped, firstDifferenceByte = nil, false, nil
                    if type(observedDescriptor) == "string" then
                        local actualBytes = #observedDescriptor
                        observedBytes = math.min(actualBytes, expectedBytes + 1)
                        observedBytesCapped = actualBytes > expectedBytes + 1
                        local commonBytes = math.min(expectedBytes, actualBytes)
                        for index = 1, commonBytes do
                            if string.byte(compiled.descriptor, index) ~= string.byte(observedDescriptor, index) then
                                firstDifferenceByte = index
                                break
                            end
                        end
                        if firstDifferenceByte == nil then
                            firstDifferenceByte = commonBytes + 1
                        end
                    end
                    mismatch = {
                        expectedBytes = expectedBytes,
                        observedBytes = observedBytes,
                        observedBytesCapped = observedBytesCapped,
                        firstDifferenceByte = firstDifferenceByte,
                    }
                    return "DefinitionMismatch"
                end
            end
            if attempt ~= token then
                return "Destroyed"
            end

            failureStage = "Activation"
            local function observe(signal, callback)
                table.insert(connections, signal:Connect(callback))
            end
            local function lost()
                if state == "Started" then
                    stop("Disconnected")
                end
            end
            observe(remote.OnClientEvent, function(endpointId, ...)
                receive("Reliable", endpointId, ...)
            end)
            if unreliableRemote ~= nil then
                observe(unreliableRemote.OnClientEvent, function(endpointId, ...)
                    receive("Unreliable", endpointId, ...)
                end)
            end
            local function ancestryChanged(child, parent)
                if (child == root and parent ~= storage)
                    or ((child == descriptor or child == remote or child == unreliableRemote) and parent ~= root) then
                    lost()
                end
            end
            Ownership.observeTransport(connections, root, descriptor, remote, unreliableRemote, lost, ancestryChanged)
            if attempt ~= token then
                return "Destroyed"
            end
            if not transportValid() or not uniqueRoot() or not uniqueMarker() then
                return "RemoteOwnershipConflict"
            end
            if os.clock() >= deadline then
                return "StartupTimeout"
            end
            if next(compiled.requests) ~= nil or readinessCompiled ~= nil then
                rpcSessionGuid = SessionGuid.generate(game)
                if rpcSessionGuid == nil then
                    return "TransportFailure"
                end
            end
            if readinessCompiled ~= nil then
                readinessServerGuid, readinessGenerationHighWater, readinessHeldGeneration = nil, nil, nil
                readinessRevision = 1
                readinessMask = buildReadinessMask()
                readinessExhausted = false
            end
            if compiled.hasOrderedClientToServer then
                failureStage = "OrderedInitialization"
                local clientGuid = SessionGuid.generate(game)
                if clientGuid == nil then
                    return "TransportFailure"
                end
                local hello = OrderedFrame.hello(clientGuid)
                if hello == nil then
                    return "TransportFailure"
                end
                local pending = { attempt = token, clientGuid = clientGuid, generation = nil, helloSent = false }
                orderedInitAttempt = pending
                pending.helloSent = true
                local helloOk = pcall(remote.FireServer, remote, 0, hello)
                if not helloOk then
                    count("transportFailures", nil, nil, "Reliable")
                    return "TransportFailure"
                end
                sentControl(hello)
                local generation
                generation, code = waitForStartup(function(finish)
                    pending.finish = finish
                    return function() pending.finish = nil end, pending.generation
                end)
                if code then return code end
                orderedGeneration = generation
                orderedInitAttempt = nil
                if not transportValid() or not uniqueRoot() or not uniqueMarker() then
                    return "RemoteOwnershipConflict"
                end
                if os.clock() >= deadline then
                    return "StartupTimeout"
                end
            end
            state = "Started"
            attempt = nil
            diagnostics.lastStartFailure = nil
            return nil
        end)

        if not ok or failure ~= nil then
            local failedCurrentAttempt = attempt == token
            local code = if ok then failure else "TransportFailure"
            local record = if failedCurrentAttempt
                then Diagnostics.startFailure(failureStage, code, mismatch) else nil
            stop("Destroyed")
            if record ~= nil and not explicitlyDestroyed then diagnostics.lastStartFailure = record end
            return false, Definition.error(code)
        end
        if readinessCompiled ~= nil then
            local handedOff, handoffError = handoffReadiness(ReadinessFrame.hello())
            if not handedOff then
                if handoffError.code == "TransportFailure" and state == "Started" then
                    stop("Destroyed")
                    if not explicitlyDestroyed then
                        diagnostics.lastStartFailure = Diagnostics.startFailure("Activation", "TransportFailure", nil)
                    end
                end
                return false, handoffError
            end
            if state ~= "Started" then
                return false, Definition.error(state)
            end
        end
        return true, nil
    end

    local function inFlight()
        if state ~= "Started" then
            return 0
        end
        local count = inboundRequestCount
        for _, receiver in receivers do
            if receiver.busy then
                count += 1
            end
        end
        return count
    end

    local function refreshReadiness(_, forceChallenge)
        if state == "Destroyed" or state == "Disconnected" then
            return false, Definition.error(state)
        end
        if state ~= "Started" then
            return false, Definition.error("NotStarted")
        end
        if forceChallenge ~= nil and type(forceChallenge) ~= "boolean" then
            return false, Definition.error("InvalidOptions")
        end
        if readinessCompiled == nil then
            return false, Definition.error("ReadinessDisabled")
        end
        if readinessExhausted then
            return false, Definition.error("ReadinessExhausted")
        end
        if forceChallenge == true or readinessHeldGeneration == nil then
            readinessHeldGeneration = nil
            return handoffReadiness(ReadinessFrame.hello())
        end
        local packet = ReadinessFrame.ack(readinessServerGuid, readinessHeldGeneration,
            rpcSessionGuid, readinessRevision, readinessMask, readinessCompiled.count)
        if packet == nil then
            return false, Definition.error("InvalidPayload")
        end
        return handoffReadiness(packet)
    end

    local function destroyClient()
        explicitlyDestroyed = true
        if state == "Destroyed" then
            diagnostics.lastStartFailure = nil
            return
        end
        local packet, transport
        if state == "Started" and readinessCompiled ~= nil and not readinessExhausted
            and readinessHeldGeneration ~= nil and readinessServerGuid ~= nil and rpcSessionGuid ~= nil then
            local ok, valid = pcall(function()
                return transportValid() and uniqueRoot() and uniqueMarker()
            end)
            if ok and valid then
                packet = ReadinessFrame.close(readinessServerGuid, readinessHeldGeneration, rpcSessionGuid)
                transport = remote
            end
        end
        stop("Destroyed")
        if packet ~= nil and transport ~= nil then
            pcall(transport.FireServer, transport, 0, packet)
        end
    end

    return table.freeze({
        events = table.freeze(events),
        requests = table.freeze(requests),
        Start = start,
        CreateBatch = function(_, flushAfter)
            return createBatch(flushAfter)
        end,
        CreateBatcher = function(_, flushAfter)
            return createBatch(flushAfter, true)
        end,
        CreatePacedBatcher = function(_, interval, options)
            return createPacedBatcher(interval, options)
        end,
        CreateState = function(_, flushAfter)
            return createState(flushAfter)
        end,
        Destroy = function()
            destroyClient()
        end,
        RefreshReadiness = refreshReadiness,
        GetDiagnostics = function()
            return Diagnostics.snapshot(diagnostics, state, inFlight())
        end,
    }), nil
end

return table.freeze({ create = create })
