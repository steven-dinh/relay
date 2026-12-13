local ByteUnits = require(if script then script.Parent.ByteUnits else "./ByteUnits")
local Limits = require(if script then script.Parent.ProtocolLimits else "./ProtocolLimits")
local COUNTER_LIMIT = 4_294_967_295

export type ClientStartFailureStage = "Root" | "Definition" | "Reliable" | "Unreliable"
    | "DescriptorVerification" | "OrderedInitialization" | "Activation"
export type ClientStartFailureCode = "AlreadyStarted" | "RemoteOwnershipConflict" | "StartupTimeout"
    | "DefinitionMismatch" | "TransportFailure"
export type DescriptorMismatch = {
    expectedBytes: number,
    observedBytes: number?,
    observedBytesCapped: boolean,
    firstDifferenceByte: number?,
}
export type ClientStartFailure = {
    stage: ClientStartFailureStage,
    code: ClientStartFailureCode,
    descriptorMismatch: DescriptorMismatch?,
}

local SESSION_COUNTERS = table.freeze({
    "received",
    "ineligible",
    "perPlayerRate",
    "aggregateRate",
    "perPlayerBytes",
    "aggregateBytes",
    "endpointRate",
    "invalidEndpoint",
    "wrongChannel",
    "noListener",
    "busy",
    "invalidPayload",
    "stale",
    "dispatched",
    "handlerErrors",
    "sendHandoffs",
    "broadcastHandoffs",
    "transportFailures",
    "transportLosses",
    "outboundByteRejected",
    "outboundBytesCharged",
})

local EVENT_COUNTERS = table.freeze({
    "noListener",
    "busy",
    "invalidPayload",
    "stale",
    "endpointRate",
    "dispatched",
    "handlerErrors",
    "sendHandoffs",
    "broadcastHandoffs",
    "transportFailures",
})

local EMPTY_TRAFFIC_COUNTERS = table.freeze({
    submittedRecords = 0,
    submittedBytes = 0,
    sentPackets = 0,
    sentRecords = 0,
    sentBytes = 0,
    sentRecipientBytes = 0,
    receivedPackets = 0,
    receivedBytes = 0,
    validatedRecords = 0,
    validatedBytes = 0,
    unmeasuredPackets = 0,
})

local REPORT_CAPACITY = 16
local REFERENCE_BYTES = ByteUnits.REFERENCE_BYTES
local REPORT_BY_COUNTER = table.freeze({
    ineligible = "Ineligible",
    perPlayerRate = "PerPlayerRateLimited",
    aggregateRate = "AggregateRateLimited",
    perPlayerBytes = "PerPlayerByteLimited",
    aggregateBytes = "AggregateByteLimited",
    endpointRate = "EndpointRateLimited",
    invalidEndpoint = "InvalidEndpoint",
    wrongChannel = "WrongChannel",
    noListener = "NoListener",
    busy = "Busy",
    invalidPayload = "InvalidPayload",
    stale = "Stale",
    handlerErrors = "HandlerError",
    transportFailures = "TransportFailure",
    transportLosses = "TransportLoss",
    outboundByteRejected = "OutboundRateLimited",
})
local REPORT_REASONS = {
    QueueFull = true,
    QueueLimit = true,
    QueueBusy = true,
    QueueClosed = true,
}
for _, reason in REPORT_BY_COUNTER do REPORT_REASONS[reason] = true end
table.freeze(REPORT_REASONS)

local function zeroCounters(names)
    local counters = {}
    for _, name in names do
        counters[name] = 0
    end
    return counters
end

local function copyTraffic(traffic)
    local channels = {}
    for channel, row in traffic.channels do
        channels[channel] = table.freeze(table.clone(row))
    end
    table.freeze(channels)

    local endpoints = {}
    for id, row in traffic.endpoints do
        local endpointChannels = {}
        for channel, counters in row.channels do
            endpointChannels[channel] = table.freeze(table.clone(counters))
        end
        endpoints[id] = table.freeze({
            id = row.id,
            name = row.name,
            kind = row.kind,
            channels = table.freeze(endpointChannels),
        })
    end
    table.freeze(endpoints)

    return table.freeze({ channels = channels, endpoints = endpoints })
end

local function copyReports(reports)
    local entries = table.create(reports.size)
    local first = if reports.size == REPORT_CAPACITY then reports.next else 1
    for offset = 0, reports.size - 1 do
        local index = (first + offset - 1) % REPORT_CAPACITY + 1
        local entry = reports.entries[index]
        entries[offset + 1] = table.freeze({
            reason = entry.reason,
            endpointId = entry.endpointId,
            channel = entry.channel,
            count = entry.count,
            sequence = entry.sequence,
        })
    end

    return table.freeze({
        capacity = REPORT_CAPACITY,
        total = reports.total,
        entries = table.freeze(entries),
    })
end

local function copyBucket(rate)
    return table.freeze({
        capacity = rate.capacity,
        refillPerSecond = rate.refillPerSecond,
    })
end

local function copyRate(inboundRate)
    if inboundRate == nil then
        return nil
    end

    local endpoints
    if inboundRate.endpoints ~= nil then
        endpoints = {}
        for id, rate in inboundRate.endpoints do
            endpoints[id] = copyBucket(rate)
        end
        table.freeze(endpoints)
    end

    local bytes
    if inboundRate.bytes ~= nil then
        bytes = table.freeze({
            perPlayer = copyBucket(inboundRate.bytes.perPlayer),
            aggregate = copyBucket(inboundRate.bytes.aggregate),
        })
    end

    local fairness
    if inboundRate.fairness ~= nil then
        fairness = table.freeze({
            maxPeers = inboundRate.fairness.maxPeers,
            reserve = copyBucket(inboundRate.fairness.reserve),
        })
    end

    return table.freeze({
        perPlayer = copyBucket(inboundRate.perPlayer),
        aggregate = copyBucket(inboundRate.aggregate),
        endpoints = endpoints,
        bytes = bytes,
        fairness = fairness,
    })
end

local function copyHandlerLimits(handlerLimits)
    return table.freeze(table.clone(handlerLimits))
end

local function startFailure(stage: ClientStartFailureStage, code: ClientStartFailureCode,
        mismatch: DescriptorMismatch?): ClientStartFailure
    local copiedMismatch = if mismatch == nil then nil else table.freeze({
        expectedBytes = mismatch.expectedBytes,
        observedBytes = mismatch.observedBytes,
        observedBytesCapped = mismatch.observedBytesCapped,
        firstDifferenceByte = mismatch.firstDifferenceByte,
    })
    return table.freeze({ stage = stage, code = code, descriptorMismatch = copiedMismatch })
end

local function validOptions(options)
    if options == nil then return true end
    if type(options) ~= "table" or getmetatable(options) ~= nil then return false end
    for key, value in options do
        if (key ~= "traffic" and key ~= "reports") or type(value) ~= "boolean" then return false end
    end
    return true
end

local function create(events, side, inboundRate, handlerLimits, outboundBytes, requests, options)
    local eventCounters, countersById = {}, {}
    for name, event in events do
        local row = zeroCounters(EVENT_COUNTERS)
        eventCounters[name] = row
        countersById[event.id] = row
    end

    local traffic
    if options ~= nil and options.traffic == true then
        local channels = {
            Reliable = table.clone(EMPTY_TRAFFIC_COUNTERS),
            Unreliable = table.clone(EMPTY_TRAFFIC_COUNTERS),
        }
        local endpoints = {}

        local function addEndpoints(declared, kind)
            if declared == nil then return end
            for name, endpoint in declared do
                local row = {
                    id = endpoint.id,
                    name = name,
                    kind = kind,
                    channels = {
                        Reliable = table.clone(EMPTY_TRAFFIC_COUNTERS),
                        Unreliable = table.clone(EMPTY_TRAFFIC_COUNTERS),
                    },
                }
                endpoints[endpoint.id] = row
            end
        end

        addEndpoints(events, "Event")
        addEndpoints(requests, "Request")
        traffic = { channels = channels, endpoints = endpoints }
    end

    local reports
    if options ~= nil and options.reports == true then
        local entries = table.create(REPORT_CAPACITY)
        for index = 1, REPORT_CAPACITY do
            entries[index] = { reason = nil, endpointId = nil, channel = nil, count = 0, sequence = 0 }
        end
        reports = { total = 0, size = 0, next = 1, sequence = 0, entries = entries }
    end

    return {
        side = side,
        active = true,
        lastStartFailure = nil,
        counters = zeroCounters(SESSION_COUNTERS),
        events = eventCounters,
        byId = countersById,
        inboundRate = copyRate(inboundRate),
        outboundBytes = if outboundBytes == nil then nil else copyBucket(outboundBytes),
        handlerLimits = copyHandlerLimits(handlerLimits),
        traffic = traffic,
        reports = reports,
    }
end

local function increment(counters, name)
    local value = counters[name]
    if value < COUNTER_LIMIT then
        counters[name] = value + 1
    end
end

local function add(counters, name, amount)
    local value = counters[name]
    if amount >= COUNTER_LIMIT - value then
        counters[name] = COUNTER_LIMIT
    else
        counters[name] = value + amount
    end
end

local function addTraffic(diagnostics, endpointId, channel, name, amount)
    local traffic = diagnostics.traffic
    if traffic == nil or EMPTY_TRAFFIC_COUNTERS[name] == nil
        or (channel ~= "Reliable" and channel ~= "Unreliable")
        or type(amount) ~= "number" or amount < 0 or amount % 1 ~= 0 then
        return
    end

    local channelCounters = traffic.channels[channel]
    local endpoint
    if endpointId ~= nil then
        endpoint = traffic.endpoints[endpointId]
    end

    add(channelCounters, name, amount)
    if endpoint ~= nil then
        add(endpoint.channels[channel], name, amount)
    end
end

local function recordSubmitted(diagnostics, endpointId, channel, bytes)
	if diagnostics == nil or diagnostics.traffic == nil then return end
	addTraffic(diagnostics, endpointId, channel, "submittedRecords", 1)
	if bytes ~= nil then addTraffic(diagnostics, endpointId, channel, "submittedBytes", bytes) end
end

local function observeEndpoint(diagnostics, endpointId, channel, bytes)
	local traffic = if diagnostics == nil then nil else diagnostics.traffic
	local endpoint = if traffic == nil then nil else traffic.endpoints[endpointId]
	if endpoint == nil or (channel ~= "Reliable" and channel ~= "Unreliable") then return end
	local counters = endpoint.channels[channel]
	add(counters, "receivedPackets", 1)
	if bytes == nil then
		add(counters, "unmeasuredPackets", 1)
	else
		add(counters, "receivedBytes", bytes)
	end
end

local function knownEndpointId(compiled, endpointId)
    if type(endpointId) ~= "number" or endpointId < 1 or endpointId > 65_535 or endpointId % 1 ~= 0 then
        return nil
    end
    local endpoint = compiled.byId[endpointId] or compiled.requestsById[endpointId]
    return if endpoint == nil then nil else endpoint.id
end

local function observePacket(diagnostics, compiled, channel, endpointId, ...)
    if not diagnostics.active or diagnostics.traffic == nil then return nil end
    local bytes = ByteUnits.exactInbound(endpointId, ...)
    addTraffic(diagnostics, nil, channel, "receivedPackets", 1)
    if bytes == nil then
        addTraffic(diagnostics, nil, channel, "unmeasuredPackets", 1)
    else
        addTraffic(diagnostics, nil, channel, "receivedBytes", bytes)
    end
    if endpointId ~= 0 then
        local endpointBytes = bytes
        local event = compiled.byId[endpointId]
        if event ~= nil and event.ordered and bytes ~= nil then
            endpointBytes = if bytes >= 8 then bytes - 8 else nil
        end
        observeEndpoint(diagnostics, endpointId, channel, endpointBytes)
    end
    return bytes
end

local function observeMethod(diagnostics, methodId, channel, header)
    if not diagnostics.active or diagnostics.traffic == nil then return end
    local bytes = if header.referencesValid == false then nil else header.admissionBytes or header.bodyBytes
    observeEndpoint(diagnostics, methodId, channel, bytes)
end

local function rowBody(row)
	if typeof(row) == "buffer" then return row end
	return row.body
end

local function rowEndpointId(row, body)
	local endpointId = if typeof(row) == "table" then row.endpointId else nil
	return if type(endpointId) == "number" then endpointId else buffer.readu16(body, 1)
end

local function rowUnits(row, body)
	local units = if typeof(row) == "table" then row.units else nil
	if type(units) == "number" then return units end
	local referenceCount = if buffer.readu8(body, 0) == 4 then buffer.readu8(body, 3) else 0
	return buffer.len(body) + referenceCount * REFERENCE_BYTES
end

local function recordSentPacket(owner, channel, packet, references, rows, rowCount, handoffs, recipients)
	local diagnostics = if owner and owner.alive then owner.diagnostics else nil
	local traffic = if diagnostics == nil then nil else diagnostics.traffic
	if traffic == nil or rowCount <= 0 or handoffs <= 0 then return end
	local referenceCount = if references == nil then 0 else references.n
	local packetBytes = buffer.len(packet) + referenceCount * REFERENCE_BYTES
	addTraffic(diagnostics, nil, channel, "sentPackets", handoffs)
	addTraffic(diagnostics, nil, channel, "sentRecords", handoffs * rowCount)
	addTraffic(diagnostics, nil, channel, "sentBytes", handoffs * packetBytes)
	addTraffic(diagnostics, nil, channel, "sentRecipientBytes", recipients * packetBytes)

	for index = 1, rowCount do
		local row = rows[index]
		local body = rowBody(row)
		local endpointId = rowEndpointId(row, body)
		local endpoint = traffic.endpoints[endpointId]
		if endpoint ~= nil then
			local first = true
			for previous = 1, index - 1 do
				local previousRow = rows[previous]
				local previousId = rowEndpointId(previousRow, rowBody(previousRow))
				if previousId == endpointId then first = false; break end
			end
			local counters = endpoint.channels[channel]
			local bytes = rowUnits(row, body)
			if first then add(counters, "sentPackets", handoffs) end
			add(counters, "sentRecords", handoffs)
			add(counters, "sentBytes", handoffs * bytes)
			add(counters, "sentRecipientBytes", recipients * bytes)
		end
	end
end

local function recordSentSingle(diagnostics, endpointId, channel, packetBytes, endpointBytes, handoffs, recipients)
	if diagnostics == nil or diagnostics.traffic == nil or handoffs <= 0 then return end
	addTraffic(diagnostics, nil, channel, "sentPackets", handoffs)
	addTraffic(diagnostics, nil, channel, "sentRecords", handoffs)
	if packetBytes ~= nil then
		addTraffic(diagnostics, nil, channel, "sentBytes", handoffs * packetBytes)
		if recipients ~= nil then
			addTraffic(diagnostics, nil, channel, "sentRecipientBytes", recipients * packetBytes)
		end
	end
	local endpoint = diagnostics.traffic.endpoints[endpointId]
	if endpoint == nil then return end
	local counters = endpoint.channels[channel]
	add(counters, "sentPackets", handoffs)
	add(counters, "sentRecords", handoffs)
	if endpointBytes ~= nil then
		add(counters, "sentBytes", handoffs * endpointBytes)
		if recipients ~= nil then
			add(counters, "sentRecipientBytes", recipients * endpointBytes)
		end
	end
end

-- Only the final RPC packet is submitted. A budget refusal may have discarded its original body.
local function submitRpc(diagnostics, methodId, packet, referenceCount)
    if not diagnostics.active or diagnostics.traffic == nil then return end
    local bytes = buffer.len(packet) + referenceCount * REFERENCE_BYTES
    recordSubmitted(diagnostics, methodId, "Reliable", bytes - Limits.RPC_ENVELOPE_BYTES)
    return bytes
end

local function recordReceivedRows(diagnostics, channel, rows)
	local traffic = if diagnostics and diagnostics.active then diagnostics.traffic else nil
	if traffic == nil then return end
	for index, row in rows do
		local endpoint = traffic.endpoints[row.event.id]
		if endpoint ~= nil then
			local first = true
			for previous = 1, index - 1 do
				if rows[previous].event.id == row.event.id then first = false; break end
			end
			if first then add(endpoint.channels[channel], "receivedPackets", 1) end
			add(endpoint.channels[channel], "receivedBytes", row.length + row.referenceCount * REFERENCE_BYTES)
		end
	end
end

local function report(diagnostics, reason, endpointId, channel)
    local reports = diagnostics.reports
    if reports == nil or REPORT_REASONS[reason] ~= true
        or (channel ~= nil and channel ~= "Reliable" and channel ~= "Unreliable")
        or (endpointId ~= nil and (type(endpointId) ~= "number" or endpointId % 1 ~= 0
            or endpointId < 1 or endpointId > 65_535)) then
        return
    end

    add(reports, "total", 1)
    for index = 1, reports.size do
        local entry = reports.entries[index]
        if entry.reason == reason and entry.endpointId == endpointId and entry.channel == channel then
            add(entry, "count", 1)
            return
        end
    end

    local entry = reports.entries[reports.next]
    add(reports, "sequence", 1)
    entry.reason = reason
    entry.endpointId = endpointId
    entry.channel = channel
    entry.count = 1
    entry.sequence = reports.sequence
    if reports.size < REPORT_CAPACITY then
        reports.size += 1
    end
    reports.next = reports.next % REPORT_CAPACITY + 1
end

local function reportQueued(owner, reason, endpointId, channel)
    if owner and owner.alive and owner.diagnostics then
        report(owner.diagnostics, reason, endpointId, channel)
    end
end

local function submitQueued(owner, endpointId, channel, bytes)
    if owner and owner.alive then recordSubmitted(owner.diagnostics, endpointId, channel, bytes) end
end

local function recorders(diagnostics)
    local function count(name, eventCounters, endpointId, delivery, includeReport)
        if not diagnostics.active then return end
        increment(diagnostics.counters, name)
        if eventCounters ~= nil and eventCounters[name] ~= nil then
            increment(eventCounters, name)
        end
        if includeReport ~= false and diagnostics.reports ~= nil then
            local reason = REPORT_BY_COUNTER[name]
            if reason ~= nil then report(diagnostics, reason, endpointId, delivery) end
        end
    end

    local function validatedTraffic(endpointId, channel, bytes)
        if not diagnostics.active or diagnostics.traffic == nil then return end
        addTraffic(diagnostics, endpointId, channel, "validatedRecords", 1)
        if bytes ~= nil then addTraffic(diagnostics, endpointId, channel, "validatedBytes", bytes) end
    end

    local function validatedRows(delivery, rows)
        if not diagnostics.active or diagnostics.traffic == nil then return end
        for _, row in rows do
            validatedTraffic(row.event.id, delivery, row.length + row.referenceCount * REFERENCE_BYTES)
        end
    end

    local function sentControl(packet, methodId, submittedBytes)
        count("sendHandoffs")
        if not diagnostics.active or diagnostics.traffic == nil then return end
        local bytes = submittedBytes or buffer.len(packet)
        local bodyBytes = if methodId ~= nil then bytes - Limits.RPC_ENVELOPE_BYTES else nil
        recordSentSingle(diagnostics, methodId, "Reliable", bytes, bodyBytes, 1, 1)
    end

    return count, validatedTraffic, validatedRows, sentControl
end

local function snapshot(diagnostics, state, inFlight)
    local events = {}
    for name, row in diagnostics.events do
        events[name] = table.freeze(table.clone(row))
    end

    local result = {
        side = diagnostics.side,
        state = state,
        counterLimit = COUNTER_LIMIT,
        inFlight = inFlight,
        inboundRate = diagnostics.inboundRate,
        outboundBytes = diagnostics.outboundBytes,
        handlerLimits = diagnostics.handlerLimits,
        counters = table.freeze(table.clone(diagnostics.counters)),
        events = table.freeze(events),
    }
    if diagnostics.traffic ~= nil then
        result.traffic = copyTraffic(diagnostics.traffic)
    end
    if diagnostics.reports ~= nil then
        result.reports = copyReports(diagnostics.reports)
    end
    if diagnostics.side == "Client" and diagnostics.lastStartFailure ~= nil then
        result.lastStartFailure = diagnostics.lastStartFailure
    end
    return table.freeze(result)
end

return table.freeze({
    validOptions = validOptions,
    create = create,
    increment = increment,
    add = add,
    addTraffic = addTraffic,
    recordSubmitted = recordSubmitted,
    submitRpc = submitRpc,
    recorders = recorders,
    knownEndpointId = knownEndpointId,
    observePacket = observePacket,
    observeMethod = observeMethod,
    reportQueued = reportQueued,
    submitQueued = submitQueued,
    recordSentPacket = recordSentPacket,
    recordSentSingle = recordSentSingle,
    recordReceivedRows = recordReceivedRows,
    report = report,
    startFailure = startFailure,
    snapshot = snapshot,
})
