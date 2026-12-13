local Limits = require(if script then script.Parent.ProtocolLimits else "./ProtocolLimits")
local MAXIMUM_NATIVE_ARGUMENTS = 8
local MAXIMUM_REFERENCES = Limits.MAXIMUM_REFERENCES
local REFERENCE_BYTES = Limits.REFERENCE_BYTES
local BATCH_REFERENCE_FORMAT = 5
local ORDERED_REFERENCE_FORMAT = 6
local RPC_V2_FORMAT = 7
local RPC_ENVELOPE_BYTES = Limits.RPC_ENVELOPE_BYTES
local NATIVE_TUPLE_PREFIX = 3

-- Native numeric fields travel as Luau numbers regardless of their declared precision.
local NATIVE_FIELD_UNITS = table.freeze({
    boolean = 1, u8 = 8, u16 = 8, u32 = 8, i8 = 8, i16 = 8, i32 = 8, f32 = 8,
    Vector2F32 = 8, Vector3F32 = 12, Color3 = 12, CFrame = 96,
})

local function fixedNativeBytes(event)
    if event.usesCodec then return nil end
    local bytes = NATIVE_TUPLE_PREFIX
    for _, field in event.fields do
        local units = NATIVE_FIELD_UNITS[field.type]
        if units == nil then return nil end
        bytes += units
    end
    return bytes
end

local function validEndpointId(endpointId)
    return type(endpointId) == "number" and endpointId % 1 == 0
        and endpointId >= 0 and endpointId <= 65_535
end

local function measure(endpointId, capacity, ...)
    if not validEndpointId(endpointId) then return nil end

    local argumentCount = select("#", ...)
    if argumentCount > 0 then
        local payload = select(1, ...)
        if typeof(payload) == "buffer" then
            local length = buffer.len(payload)
            local format = if length > 0 then buffer.readu8(payload, 0) else nil
            local referenceCount

            if format == 4 or endpointId == 0 and format == BATCH_REFERENCE_FORMAT then
                if length < 4 then return nil end
                referenceCount = buffer.readu8(payload, 3)
            elseif endpointId ~= 0 and format == ORDERED_REFERENCE_FORMAT then
                if length < 12 then return nil end
                referenceCount = buffer.readu8(payload, 11)
            elseif endpointId == 0 and format == RPC_V2_FORMAT and length >= RPC_ENVELOPE_BYTES + 4
                and buffer.readu8(payload, RPC_ENVELOPE_BYTES) == 4 then
                referenceCount = buffer.readu8(payload, RPC_ENVELOPE_BYTES + 3)
            end

            if referenceCount ~= nil then
                if referenceCount > MAXIMUM_REFERENCES or argumentCount ~= referenceCount + 1 then
                    return nil
                end
                for index = 2, argumentCount do
                    local reference = select(index, ...)
                    if reference ~= nil and typeof(reference) ~= "Instance" then
                        return nil
                    end
                end
                return length + referenceCount * REFERENCE_BYTES
            end

            if argumentCount == 1 then
                return length
            end
        end
    end

    if argumentCount > MAXIMUM_NATIVE_ARGUMENTS then return nil end

    local bytes = NATIVE_TUPLE_PREFIX
    for index = 1, argumentCount do
        local value = select(index, ...)
        local kind = typeof(value)
        if kind == "boolean" then
            bytes += 1
        elseif kind == "number" then
            bytes += 8
        elseif kind == "Vector2" then
            bytes += 8
        elseif kind == "Vector3" then
            bytes += 12
        elseif kind == "Color3" then
            bytes += 12
        elseif kind == "CFrame" then
            bytes += 96
        elseif kind == "string" then
            bytes += 2 + #value
        elseif kind == "buffer" then
            bytes += buffer.len(value)
        else
            return nil
        end
        if capacity ~= nil and bytes > capacity then return nil end
    end
    return bytes
end

local function exactInbound(endpointId, ...)
    return measure(endpointId, nil, ...)
end

local function admissionCost(endpointId, capacity, observed, measured, ...)
    -- A measured nil is an unmeasurable packet, not a reason to scan the arguments again.
    local bytes = if measured then observed else measure(endpointId, capacity, ...)
    if bytes == nil or bytes > capacity then return capacity + 1 end
    return math.max(1, bytes)
end

return table.freeze({
	REFERENCE_BYTES = REFERENCE_BYTES,
	fixedNativeBytes = fixedNativeBytes,
	exactInbound = exactInbound,
	admissionCost = admissionCost,
})
