local MAXIMUM_BYTES = 4_096
local tokenBuffer = buffer.create(8)

local TYPE_CODES = table.freeze({
    boolean = "b",
    string = "str",
    u8 = "u8",
    u16 = "u16",
    u24 = "u24",
    u32 = "u32",
    i8 = "i8",
    i16 = "i16",
    i24 = "i24",
    i32 = "i32",
    f32 = "f32",
    f16 = "f16",
    f24 = "f24",
    f64 = "f64",
    Vector3F32 = "v3f32",
    Vector2F32 = "v2f32",
    CFrame = "cf1",
    Color3 = "c3f32",
})

local function formatInteger(value)
    return string.format("%.0f", if value == 0 then 0 else value)
end

local function float32Token(value)
    buffer.writef32(tokenBuffer, 0, if value == 0 then 0 else value)
    return string.format("%08x", buffer.readu32(tokenBuffer, 0))
end

local function numberToken(value)
    buffer.writef64(tokenBuffer, 0, if value == 0 then 0 else value)
    return string.format("%08x%08x", buffer.readu32(tokenBuffer, 4), buffer.readu32(tokenBuffer, 0))
end

local function primitiveBounds(shape)
    local kind = shape.type
    if kind == "boolean" then return "-", "-" end
    if kind == "string" then
        local maximum = formatInteger(shape.maximumBytes)
        if shape.minimumSpecified then maximum ..= "," .. formatInteger(shape.minimumBytes) end
        return "-", maximum
    end
    if kind == "f32" or kind == "Vector3F32" or kind == "Vector2F32" or kind == "CFrame" or kind == "Color3" then
        return float32Token(shape.minimum), float32Token(shape.maximum)
    end
    if kind == "f16" or kind == "f24" or kind == "f64" then
        return numberToken(shape.minimum), numberToken(shape.maximum)
    end
    return formatInteger(shape.minimum), formatInteger(shape.maximum)
end

local function encodeField(field)
    local minimum, maximum = primitiveBounds(field)
    return "|F" .. formatInteger(#field.name) .. ":" .. field.name .. "," .. TYPE_CODES[field.type]
        .. "," .. minimum .. "," .. maximum
end

local encodeShapeField

local function encodeShape(shape)
    if shape.type == "quantized" or shape.type == "quantizedVector3"
        or shape.type == "quantizedVector2" or shape.type == "compactCFrame" then
        return shape.descriptorToken
    elseif shape.type == "buffer" then
        return "B" .. formatInteger(shape.maximumBytes)
            .. (if shape.minimumSpecified then "," .. formatInteger(shape.minimumBytes) else "") .. ";"
    elseif shape.type == "Instance" then
        return "I" .. formatInteger(#shape.className) .. ":" .. shape.className
    elseif shape.native then
        return shape.descriptorToken
    elseif shape.type == "taggedUnion" then
        local pieces = { "U", formatInteger(#shape.tag), ":", shape.tag,
            formatInteger(#shape.variants), "[" }
        for _, variant in shape.variants do
            table.insert(pieces, formatInteger(#variant.label))
            table.insert(pieces, ":")
            table.insert(pieces, variant.label)
            table.insert(pieces, "=")
            table.insert(pieces, encodeShape(variant.shape))
        end
        table.insert(pieces, "]")
        return table.concat(pieces)
    elseif shape.type == "struct" then
        local pieces = { "T", formatInteger(#shape.fields), "[" }
        for _, field in shape.fields do
            table.insert(pieces, encodeShapeField(field))
        end
        table.insert(pieces, "]")
        return table.concat(pieces)
    elseif shape.type == "array" then
        return "A" .. formatInteger(shape.maximumLength)
            .. (if shape.minimumSpecified then "," .. formatInteger(shape.minimumLength) else "")
            .. "[" .. encodeShape(shape.element) .. "]"
    elseif shape.type == "set" then
        return "S" .. formatInteger(shape.maximumSize)
            .. (if shape.minimumSpecified then "," .. formatInteger(shape.minimumSize) else "")
            .. "[" .. encodeShape(shape.element) .. "]"
    elseif shape.type == "map" then
        return "M" .. formatInteger(shape.maximumSize)
            .. (if shape.minimumSpecified then "," .. formatInteger(shape.minimumSize) else "")
            .. "[" .. encodeShape(shape.key)
            .. "][" .. encodeShape(shape.value) .. "]"
    elseif shape.type == "optional" then
        return "O[" .. encodeShape(shape.value) .. "]"
    elseif shape.type == "enum" then
        local pieces = { "E", formatInteger(#shape.values), "[" }
        for _, value in shape.values do
            table.insert(pieces, formatInteger(#value))
            table.insert(pieces, ":")
            table.insert(pieces, value)
        end
        table.insert(pieces, "]")
        return table.concat(pieces)
    end

    local minimum, maximum = primitiveBounds(shape)
    local typeCode = TYPE_CODES[shape.type]
    return "P" .. formatInteger(#typeCode) .. ":" .. typeCode .. "[" .. minimum .. "," .. maximum .. "]"
end

encodeShapeField = function(field)
    return "F"
        .. formatInteger(#field.name)
        .. ":"
        .. field.name
        .. "="
        .. encodeShape(field)
end

local function protocolPrefix(state, hasRequests, hasQueueSection)
    if state.hasTimestamp then return "RR17|D" end
    if state.hasBoundedFormats or state.hasExtendedRpc or state.hasExtendedReferences then return "RR16|D" end
    if state.hasBuffers then return "RR15|D" end
    if state.outboundBytes then return "RR14|D" end
    if state.bitPacking then return "RR13|D" end
    if state.hasCompactCFrame then return "RR12|D" end
    if state.hasQuantizedVector then return "RR11|D" end
    if state.hasQuantized then return "RR10|D" end
    if state.hasReferences then return "RR9|D" end
    if state.hasOrderedUnreliable then return "RR8|D" end
    if state.hasNativeUnreliable then return "RR7|D" end
    if hasQueueSection then return "RR6|D" end
    if hasRequests then return "RR5|D" end
    if state.hasCodecShape then return "RR3|D" end
    return if state.hasUnreliable then "RR2|D" else "RR1|D"
end

local function build(name, version, sortedEvents, sortedRequests, state)
    local hasRequests = #sortedRequests > 0
    local hasQueueSection = state.readinessEnabled or state.hasQueuedEvents
    local hasRecursiveShapes = state.hasCodecShape or hasRequests or hasQueueSection or state.hasOrderedUnreliable
    local outboundBytes = state.outboundBytes
    local pieces = {
        protocolPrefix(state, hasRequests, hasQueueSection),
        formatInteger(#name),
        ":",
        name,
        "|V",
        formatInteger(version),
    }

    if state.hasQuantized then table.insert(pieces, "|Q1,65536") end
    if state.hasWideQuantized then table.insert(pieces, "|Q2,4294967296") end
    if state.hasQuantizedVector then table.insert(pieces, "|VQ1") end
    if state.hasCompactCFrame then table.insert(pieces, "|CF1") end
    if state.bitPacking then table.insert(pieces, "|BP1") end
    if state.hasBuffers then table.insert(pieces, "|BUF1,2,8187") end
    if state.hasBoundedFormats then table.insert(pieces, "|BND1") end
    if state.hasExtendedRpc then table.insert(pieces, "|RPC2,7") end
    if state.hasExtendedReferences then table.insert(pieces, "|IR2,5,6") end
    if outboundBytes then
        table.insert(pieces, "|OB1," .. formatInteger(outboundBytes.capacity) .. ","
            .. numberToken(outboundBytes.refillPerSecond))
    end
    if state.hasReferences then table.insert(pieces, "|I4,16,8") end
    if hasQueueSection then
        table.insert(pieces, if state.readinessEnabled then "|R1" else "|R0")
    end
    table.insert(pieces, "|N")
    table.insert(pieces, formatInteger(#sortedEvents))

    for _, entry in sortedEvents do
        local event = entry.event
        local directionCode = if event.direction == "ClientToServer" then "C" else "S"

        table.insert(pieces, "|E")
        table.insert(pieces, formatInteger(entry.id))
        table.insert(pieces, ",")
        table.insert(pieces, directionCode)
        table.insert(pieces, ",")
        if state.hasUnreliable or hasRecursiveShapes then
            table.insert(pieces, if event.ordered then "O" elseif event.delivery == "Unreliable" then "U" else "R")
            table.insert(pieces, ",")
        end
        if hasQueueSection then
            table.insert(pieces, if event.queue == "Batch" then "B"
                elseif event.queue == "State" then "S" else "N")
            table.insert(pieces, ",")
        end
        table.insert(pieces, formatInteger(#event.name))
        table.insert(pieces, ":")
        table.insert(pieces, event.name)
        table.insert(pieces, ",")
        table.insert(pieces, formatInteger(#event.fields))

        for _, field in event.fields do
            table.insert(pieces, if hasRecursiveShapes then encodeShapeField(field) else encodeField(field))
        end
        if event.timestampWindow ~= nil then
            table.insert(pieces, "|TW" .. numberToken(event.timestampWindow))
        end
    end

    if hasRequests or hasQueueSection then
        table.insert(pieces, "|Q")
        table.insert(pieces, formatInteger(#sortedRequests))

        for _, entry in sortedRequests do
            local method = entry.method
            table.insert(pieces, "|R")
            table.insert(pieces, formatInteger(method.id))
            table.insert(pieces, ",")
            table.insert(pieces, formatInteger(#method.name))
            table.insert(pieces, ":")
            table.insert(pieces, method.name)
            if method.envelopeVersion == 2 then
                table.insert(pieces, if method.direction == "ServerToClient" then ",S" else ",C")
                table.insert(pieces, "," .. formatInteger(method.concurrency))
                table.insert(pieces, if method.refusals then ",1" else ",0")
            end
            table.insert(pieces, ",")
            table.insert(pieces, formatInteger(#method.request.fields))
            table.insert(pieces, "[")

            for _, field in method.request.fields do
                table.insert(pieces, encodeShapeField(field))
            end

            table.insert(pieces, "]=")
            table.insert(pieces, encodeShape(method.response.fields[1]))
        end
    end

    local descriptor = table.concat(pieces)

    if #descriptor > MAXIMUM_BYTES then
        return nil
    end

    return descriptor
end

return table.freeze({
    MAXIMUM_BYTES = MAXIMUM_BYTES,
    integerToken = formatInteger,
    numberToken = numberToken,
    build = build,
})
