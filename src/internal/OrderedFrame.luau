local Limits = require(if script then script.Parent.ProtocolLimits else "./ProtocolLimits")
local SessionGuid = require(if script then script.Parent.SessionGuid else "./SessionGuid")
local FORMAT_VERSION = 3
local REFERENCE_FORMAT_VERSION = 6
local CONTROL_FORMAT_VERSION = 2
local OVERHEAD_BYTES = Limits.ORDERED_OVERHEAD_BYTES
local HEADER_BYTES = 3 + OVERHEAD_BYTES
local REFERENCE_HEADER_BYTES = 4 + OVERHEAD_BYTES
local MAXIMUM_BYTES = Limits.UNRELIABLE_BYTES
local MAXIMUM_COUNTER = 4_294_967_295
local SERIAL_MODULUS = MAXIMUM_COUNTER + 1
local MAXIMUM_REFERENCES = Limits.MAXIMUM_REFERENCES
local REFERENCE_BYTES = Limits.REFERENCE_BYTES
local InstanceRefs = require(if script then script.Parent.InstanceRefs else "./InstanceRefs")
local validSidecars = InstanceRefs.validSidecars

local function codecEvent(event)
    return table.freeze({
        id = event.id,
        delivery = "Unreliable",
        fields = event.fields,
        usesCodec = true,
        bitPacking = event.bitPacking,
        hasReferences = event.hasReferences,
        maximumReferences = event.maximumReferences,
        maximumAdmissionBytes = event.maximumAdmissionBytes,
        minimumEncodedBytes = event.minimumEncodedBytes - OVERHEAD_BYTES,
        maximumEncodedBytes = event.maximumEncodedBytes - OVERHEAD_BYTES,
    })
end

local function wrap(event, codecPacket, generation, sequence, sidecars, streamTimestamp)
    if typeof(codecPacket) ~= "buffer" or type(generation) ~= "number" or generation % 1 ~= 0
        or generation < 0 or generation > MAXIMUM_COUNTER or type(sequence) ~= "number"
        or sequence % 1 ~= 0 or sequence < 0 or sequence > MAXIMUM_COUNTER then
        return nil
    end
    if streamTimestamp ~= nil and (type(streamTimestamp) ~= "number"
        or streamTimestamp ~= streamTimestamp or math.abs(streamTimestamp) == math.huge) then
        return nil
    end
    local codecLength = buffer.len(codecPacket)
    local hasReferences = event.hasReferences == true
    local codecHeaderBytes = if hasReferences then 4 else 3
    if streamTimestamp ~= nil and codecLength < codecHeaderBytes + 8 then return nil end
    if codecLength < event.minimumEncodedBytes - OVERHEAD_BYTES
        or codecLength > event.maximumEncodedBytes - OVERHEAD_BYTES
        or codecLength < codecHeaderBytes
        or buffer.readu8(codecPacket, 0) ~= (if hasReferences then 4 else 1)
        or buffer.readu16(codecPacket, 1) ~= event.id then
        return nil
    end

    local referenceCount = if hasReferences then buffer.readu8(codecPacket, 3) else 0
    if referenceCount > MAXIMUM_REFERENCES
        or (hasReferences and (type(event.maximumReferences) ~= "number"
            or referenceCount > event.maximumReferences))
        or not validSidecars(sidecars, referenceCount) then
        return nil
    end

    local length = codecLength - codecHeaderBytes
        + (if hasReferences then REFERENCE_HEADER_BYTES else HEADER_BYTES)
    if length + referenceCount * REFERENCE_BYTES > MAXIMUM_BYTES then return nil end
    local packet = buffer.create(length)
    buffer.writeu8(packet, 0, if hasReferences then REFERENCE_FORMAT_VERSION else FORMAT_VERSION)
    buffer.writeu16(packet, 1, event.id)
    buffer.writeu32(packet, 3, generation)
    buffer.writeu32(packet, 7, sequence)
    if hasReferences then buffer.writeu8(packet, 11, referenceCount) end
    buffer.copy(packet, if hasReferences then REFERENCE_HEADER_BYTES else HEADER_BYTES,
        codecPacket, codecHeaderBytes, codecLength - codecHeaderBytes)
    if streamTimestamp ~= nil then
        buffer.writef64(packet, if hasReferences then REFERENCE_HEADER_BYTES else HEADER_BYTES, streamTimestamp)
    end
    if hasReferences and referenceCount > 0 then return packet, sidecars end
    return packet
end

local function prepare(event, generation, previous, streamTimestamp, codecPacket, ...)
    local references = if event.hasReferences then table.pack(...) else nil
    local sequence = ((previous or 0) + 1) % SERIAL_MODULUS
    local packet = wrap(event, codecPacket, generation, sequence, references, streamTimestamp)
    return packet, sequence, references
end

local function peek(event, outerEndpointId, packet, sidecars)
    if typeof(packet) ~= "buffer" then return nil end
    local length = buffer.len(packet)
    if length < HEADER_BYTES or length > MAXIMUM_BYTES or outerEndpointId ~= event.id then
        return nil
    end
    local format = buffer.readu8(packet, 0)
    local headerBytes, referenceCount
    if format == FORMAT_VERSION and event.hasReferences ~= true then
        headerBytes, referenceCount = HEADER_BYTES, 0
    elseif format == REFERENCE_FORMAT_VERSION and event.hasReferences == true then
        if length < REFERENCE_HEADER_BYTES then return nil end
        headerBytes = REFERENCE_HEADER_BYTES
        referenceCount = buffer.readu8(packet, 11)
        if referenceCount > MAXIMUM_REFERENCES or type(event.maximumReferences) ~= "number"
            or referenceCount > event.maximumReferences or not validSidecars(sidecars, referenceCount) then return nil end
    else
        return nil
    end
    if length < headerBytes or length < event.minimumEncodedBytes or length > event.maximumEncodedBytes
        or length + referenceCount * REFERENCE_BYTES > MAXIMUM_BYTES then return nil end
    local endpointId = buffer.readu16(packet, 1)
    if endpointId ~= outerEndpointId then return nil end
    return table.freeze({
        format = format,
        endpointId = endpointId,
        generation = buffer.readu32(packet, 3),
        sequence = buffer.readu32(packet, 7),
        referenceCount = referenceCount,
    })
end

local function decode(event, packet, header, decodeCodec, sidecars)
    if header == nil or header.endpointId ~= event.id or typeof(packet) ~= "buffer" then return nil end
    local length = buffer.len(packet)
    if length < HEADER_BYTES or length > MAXIMUM_BYTES or buffer.readu8(packet, 0) ~= header.format
        or buffer.readu16(packet, 1) ~= event.id
        or buffer.readu32(packet, 3) ~= header.generation or buffer.readu32(packet, 7) ~= header.sequence then return nil end
    if header.format == FORMAT_VERSION and event.hasReferences ~= true then
        if length < HEADER_BYTES or length < event.minimumEncodedBytes or length > event.maximumEncodedBytes
            or not validSidecars(sidecars, 0) then return nil end
        local codecPacket = buffer.create(length - OVERHEAD_BYTES)
        buffer.writeu8(codecPacket, 0, 1)
        buffer.writeu16(codecPacket, 1, event.id)
        buffer.copy(codecPacket, 3, packet, HEADER_BYTES, length - HEADER_BYTES)
        return decodeCodec(codecPacket)
    elseif header.format == REFERENCE_FORMAT_VERSION and event.hasReferences == true then
        if length < REFERENCE_HEADER_BYTES or buffer.readu8(packet, 0) ~= REFERENCE_FORMAT_VERSION
            or length < event.minimumEncodedBytes or length > event.maximumEncodedBytes then return nil end
        local referenceCount = buffer.readu8(packet, 11)
        if referenceCount ~= header.referenceCount or referenceCount > MAXIMUM_REFERENCES
            or type(event.maximumReferences) ~= "number" or referenceCount > event.maximumReferences
            or length + referenceCount * REFERENCE_BYTES > MAXIMUM_BYTES
            or not validSidecars(sidecars, referenceCount) then return nil end
        local codecPacket = buffer.create(length - OVERHEAD_BYTES)
        buffer.writeu8(codecPacket, 0, 4)
        buffer.writeu16(codecPacket, 1, event.id)
        buffer.writeu8(codecPacket, 3, referenceCount)
        buffer.copy(codecPacket, 4, packet, REFERENCE_HEADER_BYTES, length - REFERENCE_HEADER_BYTES)
        return decodeCodec(codecPacket, table.unpack(sidecars or {}, 1, referenceCount))
    end
    return nil
end

-- The caller commits the serial only after any endpoint-specific validation, including timestamps.
local function read(event, endpointId, generation, previous, decodeCodec, packet, ...)
    local extra = select("#", ...)
    if extra > MAXIMUM_REFERENCES then return nil, nil, "invalidPayload" end
    local references = if extra > 0 then table.pack(...) else nil
    local header = peek(event, endpointId, packet, references)
    if header == nil then return nil, nil, "invalidPayload" end
    if header.generation ~= generation or (generation == 0 and event.direction == "ClientToServer") then
        return nil, nil, "stale"
    end
    if previous ~= nil then
        local difference = (header.sequence - previous) % SERIAL_MODULUS
        if difference == 0 or difference >= SERIAL_MODULUS / 2 then return nil, nil, "stale" end
    end
    local values = table.pack(decode(event, packet, header, decodeCodec, references))
    if values[1] ~= true then return nil, nil, "invalidPayload" end
    return values, header.sequence
end

local function hello(clientGuid)
    if not SessionGuid.valid(clientGuid) then return nil end
    local packet = buffer.create(38)
    buffer.writeu8(packet, 0, CONTROL_FORMAT_VERSION)
    buffer.writeu8(packet, 1, 32)
    buffer.writestring(packet, 2, clientGuid)
    return packet
end

local function readHello(packet)
    if typeof(packet) ~= "buffer" then return nil end
    local length = buffer.len(packet)
    if length ~= 38 or buffer.readu8(packet, 0) ~= CONTROL_FORMAT_VERSION
        or buffer.readu8(packet, 1) ~= 32 or not SessionGuid.validAt(packet, 2) then
        return nil
    end
    return buffer.readstring(packet, 2, SessionGuid.BYTES)
end

local function initialization(clientGuid, generation)
    if not SessionGuid.valid(clientGuid) or type(generation) ~= "number" or generation % 1 ~= 0
        or generation < 1 or generation > MAXIMUM_COUNTER then
        return nil
    end
    local packet = buffer.create(42)
    buffer.writeu8(packet, 0, CONTROL_FORMAT_VERSION)
    buffer.writeu8(packet, 1, 33)
    buffer.writestring(packet, 2, clientGuid)
    buffer.writeu32(packet, 38, generation)
    return packet
end

local function readInitialization(packet)
    if typeof(packet) ~= "buffer" then return nil end
    local length = buffer.len(packet)
    if length ~= 42 or buffer.readu8(packet, 0) ~= CONTROL_FORMAT_VERSION
        or buffer.readu8(packet, 1) ~= 33 or not SessionGuid.validAt(packet, 2) then
        return nil
    end
    local generation = buffer.readu32(packet, 38)
    if generation == 0 then return nil end
    return table.freeze({ clientGuid = buffer.readstring(packet, 2, SessionGuid.BYTES), generation = generation })
end

return table.freeze({
    MAXIMUM_GENERATION = MAXIMUM_COUNTER,
    OVERHEAD_BYTES = OVERHEAD_BYTES,
    codecEvent = codecEvent,
    prepare = prepare,
    read = read,
    wrap = wrap,
    peek = peek,
    decode = decode,
    hello = hello,
    readHello = readHello,
    initialization = initialization,
    readInitialization = readInitialization,
})
