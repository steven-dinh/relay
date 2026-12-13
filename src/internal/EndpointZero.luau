--!strict

local Limits = if script then require(script.Parent.ProtocolLimits) else require("./ProtocolLimits")
local RpcFrame = if script then require(script.Parent.RpcFrame) else require("./RpcFrame")

local MAXIMUM_CONTROL_BYTES = 90

type Receiver = "Client" | "Server" | "Starting"
type Features = { read hasOrderedClientToServer: boolean?, read readiness: unknown }
type Route = "rpc" | "request" | "response" | "batch" | "ordered" | "readiness"
    | "invalidPayload" | "invalidEndpoint" | "wrongChannel"

local function classify(receiver: Receiver, compiled: Features, delivery: string, packet: unknown,
    extra: number): (Route, number?)
    if typeof(packet) ~= "buffer" then return "invalidPayload", nil end
    local length = buffer.len(packet)
    if length < 2 or length > Limits.RELIABLE_BYTES then return "invalidPayload", nil end
    local format = buffer.readu8(packet, 0)
    local kind = buffer.readu8(packet, 1)

    if receiver == "Starting" then
        if extra ~= 0 or length > MAXIMUM_CONTROL_BYTES then return "invalidPayload", nil end
        if format ~= 2 or kind ~= 33 then return "invalidEndpoint", nil end
        if delivery ~= "Reliable" then return "wrongChannel", nil end
        return "ordered", nil
    end

    -- V2 request admission and matching malformed replies both need the original arguments.
    if format == RpcFrame.LEGACY_WIRE_TAG or format == RpcFrame.V2_WIRE_TAG then
        if receiver == "Client" then return "rpc", nil end
        if format == RpcFrame.LEGACY_WIRE_TAG then
            if extra ~= 0 then return "invalidPayload", nil end
            return "request", nil
        end
        return if kind == 1 then "request" else "response", nil
    end

    if format ~= 2 and format ~= 5 then return "invalidPayload", nil end
    if kind == 1 or kind == 2 then
        -- The server charges the declared record count before the channel-specific size check.
        if extra > Limits.MAXIMUM_REFERENCES then return "invalidPayload", nil end
        return "batch", kind
    end
    if extra ~= 0 or format ~= 2 then return "invalidPayload", nil end

    local ordered = kind == 32 or kind == 33
    if not ordered and (kind < 16 or kind > 19) then return "invalidEndpoint", nil end
    if length > MAXIMUM_CONTROL_BYTES then return "invalidPayload", nil end
    if delivery ~= "Reliable" then return "wrongChannel", nil end
    if ordered then
        local expected = if receiver == "Server" then 32 else 33
        if not compiled.hasOrderedClientToServer or kind ~= expected then return "invalidEndpoint", nil end
        return "ordered", nil
    end
    if compiled.readiness == nil then return "invalidEndpoint", nil end
    return "readiness", nil
end

return table.freeze({ classify = classify })
