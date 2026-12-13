--!strict

-- Preserve literal properties for typeof while counting the same keys for bounded runtime scans.
local function keys<T>(allowed: T)
    local fields = allowed :: { [string]: boolean }
    local count = 0
    for _ in fields do count += 1 end
    table.freeze(fields)
    return table.freeze({ allowed = allowed, maximumCount = count })
end

local plain = keys({ type = true })
local bounded = keys({ type = true, minimum = true, maximum = true })
local bytes = keys({ type = true, minimumBytes = true, maximumBytes = true })
local quantized = keys({ type = true, minimum = true, maximum = true, step = true })
local values = keys({ type = true, values = true })
local dimension = keys({ type = true, minimumScale = true, maximumScale = true, minimumOffset = true, maximumOffset = true })

return table.freeze({
    definition = keys({ name = true, version = true, events = true, requests = true, readiness = true,
        bitPacking = true, outboundBytes = true }),
    event = keys({ id = true, direction = true, fields = true, delivery = true, queue = true, timestampWindow = true }),
    request = keys({ id = true, request = true, response = true, direction = true, concurrency = true, refusals = true }),
    outboundBytes = keys({ capacity = true, refillPerSecond = true }),
    shapes = table.freeze({
        boolean = plain, Color3 = plain, string = bytes, buffer = bytes,
        u8 = bounded, u16 = bounded, u24 = bounded, u32 = bounded,
        i8 = bounded, i16 = bounded, i24 = bounded, i32 = bounded,
        f16 = bounded, f24 = bounded, f32 = bounded, f64 = bounded,
        Vector2F32 = bounded, Vector3F32 = bounded, CFrame = bounded,
        quantized = quantized, quantizedVector2 = quantized, quantizedVector3 = quantized,
        compactCFrame = keys({ type = true, minimum = true, maximum = true, positionStep = true }),
        Instance = keys({ type = true, className = true }),
        struct = keys({ type = true, fields = true }),
        array = keys({ type = true, element = true, maximumLength = true, minimumLength = true }),
        enum = values,
        optional = keys({ type = true, value = true }),
        set = keys({ type = true, element = true, maximumSize = true, minimumSize = true }),
        map = keys({ type = true, key = true, value = true, maximumSize = true, minimumSize = true }),
        taggedUnion = keys({ type = true, tag = true, variants = true }),
    }),
    native = table.freeze({
        robloxEnum = values, BrickColor = values, UDim = dimension, UDim2 = dimension,
        NumberRange = bounded, Rect = bounded, DateTime = bounded, Region3 = bounded,
        Vector2int16 = bounded, Vector3int16 = bounded, Region3int16 = bounded,
        Color3RGB8 = plain, ColorSequenceKeypoint = plain, Axes = plain, Faces = plain, PhysicalProperties = plain,
        NumberSequence = keys({ type = true, maximumKeypoints = true, minimum = true, maximum = true, maximumEnvelope = true }),
        ColorSequence = keys({ type = true, maximumKeypoints = true }),
        NumberSequenceKeypoint = keys({ type = true, minimum = true, maximum = true, maximumEnvelope = true }),
        TweenInfo = keys({ type = true, maximumTime = true, maximumDelayTime = true, maximumRepeatCount = true,
            allowInfiniteRepeat = true }),
        Ray = keys({ type = true, minimum = true, maximum = true, maximumDirectionMagnitude = true }),
        Font = keys({ type = true, families = true }),
        PathWaypoint = keys({ type = true, minimum = true, maximum = true, maximumLabelBytes = true }),
    }),
})
