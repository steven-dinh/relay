local Limits = require(if script then script.Parent.internal.ProtocolLimits else "./internal/ProtocolLimits")
local Descriptor = require(if script then script.Parent.internal.Descriptor else "./internal/Descriptor")
local SchemaKeys = require(if script then script.Parent.internal.SchemaKeys else "./internal/SchemaKeys")
local InstanceRefs = require(if script then script.Parent.internal.InstanceRefs else "./internal/InstanceRefs")
local NativeSchema = require(if script then script.Parent.internal.NativeSchema else "./internal/NativeSchema")
local Quantized = require(if script then script.Parent.internal.Quantized else "./internal/Quantized")
local CompactValues = require(if script then script.Parent.internal.CompactValues else "./internal/CompactValues")
local BitPacking = require(if script then script.Parent.internal.BitPacking else "./internal/BitPacking")
local LengthBounds = require(if script then script.Parent.internal.LengthBounds else "./internal/LengthBounds")
local NumericFormats = require(if script then script.Parent.internal.NumericFormats else "./internal/NumericFormats")

local MAXIMUM_NAME_BYTES = 32
local MAXIMUM_VERSION = 2_147_483_647
local MAXIMUM_ENDPOINTS = 64
local MAXIMUM_EVENT_ID = 65_535
local MAXIMUM_FIELDS = 8
local MINIMUM_TIMESTAMP_MAXIMUM = 1_099_511_627_776
local MAXIMUM_DEFINITION_ERROR_BYTES = 256
local MAXIMUM_STRING_BYTES = 1_024
local MAXIMUM_SCHEMA_DEPTH = 4
local MAXIMUM_SCHEMA_ELEMENTS = 256
local MAXIMUM_AUTHORED_NODES = 256
local MAXIMUM_COMPOSITE_LENGTH = 64
local MAXIMUM_STRUCT_FIELDS = 8
local MAXIMUM_ENUM_VALUES = 32
local MAXIMUM_ENUM_VALUE_BYTES = 32
local MAXIMUM_TAGGED_UNION_VARIANTS = 32
local MAXIMUM_CODEC_BYTES = Limits.RELIABLE_BYTES
local MAXIMUM_BUFFER_BYTES = MAXIMUM_CODEC_BYTES - 3 - 2
local MAXIMUM_RPC_ENVELOPE_BYTES = Limits.RPC_ENVELOPE_BYTES
local MAXIMUM_RPC_BODY_BYTES = MAXIMUM_CODEC_BYTES - MAXIMUM_RPC_ENVELOPE_BYTES
local UNRELIABLE_CODEC_BYTES = Limits.UNRELIABLE_BYTES
local CODEC_HEADER_BYTES = 3
local ORDERED_FRAME_OVERHEAD_BYTES = Limits.ORDERED_OVERHEAD_BYTES
local ORDERED_CODEC_BYTES = UNRELIABLE_CODEC_BYTES - ORDERED_FRAME_OVERHEAD_BYTES
local QUEUED_RECORD_OVERHEAD_BYTES = 5
local MAXIMUM_QUEUED_RELIABLE_BODY_BYTES = MAXIMUM_CODEC_BYTES - QUEUED_RECORD_OVERHEAD_BYTES
local MAXIMUM_QUEUED_UNRELIABLE_BODY_BYTES = UNRELIABLE_CODEC_BYTES - QUEUED_RECORD_OVERHEAD_BYTES

local INSPECT_LIMITS = table.freeze({
    events = MAXIMUM_ENDPOINTS,
    endpoints = MAXIMUM_ENDPOINTS,
    tupleFields = MAXIMUM_FIELDS,
    descriptorBytes = Descriptor.MAXIMUM_BYTES,
    compositeDepth = MAXIMUM_SCHEMA_DEPTH,
    expandedNodesPerEvent = MAXIMUM_SCHEMA_ELEMENTS,
    authoredNodesPerEvent = MAXIMUM_AUTHORED_NODES,
    arraySetCapacity = MAXIMUM_COMPOSITE_LENGTH,
    mapCapacity = MAXIMUM_COMPOSITE_LENGTH,
    quantizedLevels = Quantized.MAXIMUM_LEVELS,
    compactRotationErrorRadians = CompactValues.ROTATION_ERROR,
    instanceReferences = InstanceRefs.MAXIMUM_REFERENCES,
    instanceReferenceAdmissionBytes = InstanceRefs.REFERENCE_BYTES,
    nativeAllowlistValues = 32,
    sequenceKeypoints = 20,
    fontFamilyBytes = 256,
    stringContentBytesPerField = MAXIMUM_STRING_BYTES,
    reliableRelayBufferBytes = MAXIMUM_CODEC_BYTES,
    unreliableRelayBufferBytes = UNRELIABLE_CODEC_BYTES,
    rpcEnvelopeBytes = MAXIMUM_RPC_ENVELOPE_BYTES,
    rpcBodyBytes = MAXIMUM_RPC_BODY_BYTES,
    rpcBufferBytes = MAXIMUM_CODEC_BYTES,
    queuedLogicalRecords = Limits.MAXIMUM_BATCH_RECORDS,
})

local INTEGERS = NumericFormats.integers
local COMPONENT_WIDTHS = table.freeze({ f32 = 4, Vector2F32 = 8, Vector3F32 = 12, CFrame = 96 })
local OTHER_SET_TYPES = table.freeze({ boolean = true, string = true, enum = true, robloxEnum = true })

local INVALID_DEFINITION = table.freeze({
    code = "InvalidDefinition",
    message = "definition does not satisfy the Relay contract",
})

local errors = { InvalidDefinition = INVALID_DEFINITION }
for code, message in {
    InvalidOptions = "Invalid Relay options.",
    OutboundRateLimited = "The player's outbound Relay byte budget is exhausted.",
    Busy = "The request handler capacity is exhausted.",
    NoListener = "The request has no connected handler.",
    EndpointRateLimited = "The request's inbound rate budget is exhausted.",
    WrongRuntimeSide = "Operation is unavailable on this runtime side.",
    AlreadyStarted = "A Relay session is already starting or started.",
    NotStarted = "Relay session has not started.",
    Destroyed = "Relay session is destroyed.",
    AlreadyConnected = "An event listener is already connected.",
    InvalidHandler = "Event handler must be a function.",
    InvalidPayload = "Payload does not match the event definition.",
    InvalidPlayer = "Target must be a current Player.",
    InvalidAudience = "Audience must be a dense Player array with at most 1024 entries.",
    StartupTimeout = "Relay startup timed out.",
    RemoteOwnershipConflict = "Relay transport ownership conflicts.",
    DefinitionMismatch = "Relay definitions do not match.",
    Disconnected = "Relay transport is disconnected.",
    TransportFailure = "Relay transport operation failed.",
    RequestLimit = "Pending request limit reached.",
    RequestIdExhausted = "Request ID space exhausted.",
    RequestTimeout = "Request timed out.",
    Cancelled = "Request cancelled.",
    AlreadyAwaiting = "A request already has an active waiter.",
    NotYieldable = "Await requires a yieldable context.",
    HandlerFailure = "Request handler failed.",
    InvalidResponse = "Request handler returned an invalid response.",
    ReadinessDisabled = "Listener readiness is disabled for this definition.",
    ReadinessExhausted = "Listener readiness identity space exhausted.",
    QueueLimit = "Relay queue ownership limit reached.",
    QueueFull = "Relay queue count or byte limit reached.",
    QueueClosed = "Relay queue is closed.",
    QueueBusy = "A Relay queue flush is already in progress.",
    InvalidStateKey = "State key must be an exact u32.",
    InvalidPriority = "State priority must be High, Normal, or Low.",
} do
    errors[code] = table.freeze({ code = code, message = message })
end
table.freeze(errors)

local FLOAT32_BUFFER = buffer.create(4)

-- Values deliberately never refer back to their keys, so registry membership
-- does not extend the lifetime of an otherwise unreachable public token.
local registry = setmetatable({}, table.freeze({ __mode = "k" }))

local function isFinite(value)
    return value == value and value > -math.huge and value < math.huge
end

local function isIntegerInRange(value, minimum, maximum)
    return type(value) == "number"
        and isFinite(value)
        and value % 1 == 0
        and value >= minimum
        and value <= maximum
end

local function isName(value)
    return type(value) == "string"
        and #value >= 1
        and #value <= MAXIMUM_NAME_BYTES
        and string.match(value, "^[A-Za-z][A-Za-z0-9_]*$") ~= nil
end

local function reject(state, path, reason)
    if state.message == nil then
        local pathBytes = MAXIMUM_DEFINITION_ERROR_BYTES - #reason - 2
        if #path > pathBytes then
            local prefixBytes = math.floor((pathBytes - 3) / 2)
            path = string.sub(path, 1, prefixBytes) .. "..." .. string.sub(path, -(pathBytes - prefixBytes - 3))
        end
        state.message = path .. ": " .. reason
    end

    return nil
end

local function scanAllowedKeys(value, rule, state, path, named)
    if type(value) ~= "table" or getmetatable(value) ~= nil then
        return reject(state, path, "must be a plain table without a metatable")
    end

    local allowed = rule.allowed
    local maximumCount = rule.maximumCount + (if named then 1 else 0)
    local count = 0
    local key = next(value)

    while key ~= nil do
        count += 1

        if allowed[key] ~= true and not (named and key == "name") then
            return reject(state, if isName(key) then path .. "." .. key else path, "unknown key")
        elseif count > maximumCount then
            return reject(state, path, "too many keys")
        end

        key = next(value, key)
    end

    return count
end

local function normalizeInteger(value)
    if value == 0 then
        return 0
    end

    return value
end

local function normalizeFloat32Bound(value)
    if type(value) ~= "number" or not isFinite(value) then
        return nil
    end

    if value == 0 then
        value = 0
    end

    buffer.writef32(FLOAT32_BUFFER, 0, value)
    local normalized = buffer.readf32(FLOAT32_BUFFER, 0)

    if not isFinite(normalized) or normalized ~= value then
        return nil
    end

    if normalized == 0 then
        return 0
    end

    return normalized
end

local function scanDenseArray(value, maximumCount, state, path)
    if type(value) ~= "table" or getmetatable(value) ~= nil then
        return reject(state, path, "must be a dense array without a metatable")
    end

    local count, maximumIndex = 0, 0
    local key = next(value)

    while key ~= nil do
        count += 1

        if count > maximumCount
            or type(key) ~= "number"
            or not isFinite(key)
            or key % 1 ~= 0
            or key < 1
            or key > maximumCount
        then
            return reject(state, path, string.format("must be a dense array with at most %d entries", maximumCount))
        end

        if key > maximumIndex then maximumIndex = key end
        key = next(value, key)
    end

    if count ~= maximumIndex then return reject(state, path, "must be a dense array without holes") end

    return count
end

local function lengthBounds(value, minimumKey, maximumKey, limit, state, path)
    local maximum = rawget(value, maximumKey)
    if not isIntegerInRange(maximum, 0, limit) then
        return reject(state, path .. "." .. maximumKey, "must be an integer from 0 to " .. tostring(limit))
    end
    local minimum = rawget(value, minimumKey)
    local specified = minimum ~= nil
    if not specified then minimum = 0 end
    if not isIntegerInRange(minimum, 0, maximum) then
        return reject(state, path .. "." .. minimumKey, "must be an integer from 0 to " .. maximumKey)
    end
    minimum, maximum = normalizeInteger(minimum), normalizeInteger(maximum)
    if specified then state.hasBoundedFormats = true end
    return minimum, maximum, specified, LengthBounds.width(minimum, maximum, specified)
end

local function compileShape(value, named, state, path)
    if type(value) ~= "table" or getmetatable(value) ~= nil then
        return reject(state, path, "must be a plain shape table without a metatable")
    end

    local name = if named then rawget(value, "name") else nil
    if named then
        if not isName(name) then
            return reject(state, path .. ".name", "must be a valid Relay name of at most 32 bytes")
        end
        path ..= "(" .. name .. ")"
    end

    if state.ancestors[value] then
        return reject(state, path, "cyclic shape references are unsupported")
    elseif state.authoredNodes >= MAXIMUM_AUTHORED_NODES then
        return reject(state, path, "authored node count exceeds 256")
    end

    state.authoredNodes += 1
    state.ancestors[value] = true

    local fieldType = rawget(value, "type")

    if type(fieldType) ~= "string" then
        state.ancestors[value] = nil
        return reject(state, path .. ".type", "must be a supported shape type")
    end

    local isComposite = fieldType == "struct"
        or fieldType == "array"
        or fieldType == "optional"
        or fieldType == "set"
        or fieldType == "map"
        or fieldType == "taggedUnion"
    local maximumDepth = 0

    if isComposite then
        if state.compositeDepth >= MAXIMUM_SCHEMA_DEPTH then
            state.ancestors[value] = nil
            return reject(state, path, "composite depth exceeds 4")
        end

        state.compositeDepth += 1
        maximumDepth = 1
    end

    local function finish(shape, containsCodec)
        if shape ~= nil then
            if (shape.maximumReferences or 0) > InstanceRefs.MAXIMUM_REFERENCES then
                shape = reject(state, path, "maximum Instance reference count exceeds 16")
            elseif shape.maximumEncodedBytes > MAXIMUM_CODEC_BYTES then
                shape = reject(state, path, "maximum encoded size exceeds 8192 bytes")
            elseif shape.maximumElements > MAXIMUM_SCHEMA_ELEMENTS then
                shape = reject(state, path, "expanded node count exceeds 256")
            elseif shape.maximumDepth > MAXIMUM_SCHEMA_DEPTH then
                shape = reject(state, path, "composite depth exceeds 4")
            end
        end

        state.ancestors[value] = nil

        if isComposite then
            state.compositeDepth -= 1
        end

        return shape, containsCodec
    end

    local function freezeShape(shape, containsCodec)
        if state.bitPacking then
            shape.minimumEncodedBytes, shape.maximumEncodedBytes = BitPacking.bounds(shape)
        end
        local hasReferences, maximumReferences = shape.type == "Instance", if shape.type == "Instance" then 1 else 0
        local function include(child, multiplier)
            hasReferences = hasReferences or child.containsReferences == true
            maximumReferences += (child.maximumReferences or 0) * multiplier
        end
        if shape.type == "struct" then
            for _, child in shape.fields do include(child, 1) end
        elseif shape.type == "taggedUnion" then
            for _, variant in shape.variants do
                hasReferences = hasReferences or variant.shape.containsReferences == true
                maximumReferences = math.max(maximumReferences, variant.shape.maximumReferences or 0)
            end
        elseif shape.type == "array" or shape.type == "set" then
            include(shape.element, shape.maximumLength or shape.maximumSize)
        elseif shape.type == "map" then
            include(shape.key, shape.maximumSize)
            include(shape.value, shape.maximumSize)
        elseif shape.type == "optional" then
            include(shape.value, 1)
        end
        if hasReferences then
            shape.containsReferences = true
            shape.maximumReferences = maximumReferences
        end
        if named then
            shape.name = name
        end

        return finish(table.freeze(shape), containsCodec == true)
    end

    local nativeRule = SchemaKeys.native[fieldType]
    local rule = nativeRule or SchemaKeys.shapes[fieldType]
    if rule == nil then return finish(reject(state, path .. ".type", "unsupported shape type")) end
    if scanAllowedKeys(value, rule, state, path, named) == nil then return finish(nil) end

    if fieldType == "quantized" or fieldType == "quantizedVector3" or fieldType == "quantizedVector2"
        or fieldType == "compactCFrame" then
        local schema = if fieldType == "quantized" then Quantized.schema else CompactValues.schema
        local shape, suffix, reason = schema(value)
        if shape == nil then return finish(reject(state, path .. suffix, reason)) end
        state.hasQuantized = true
        if (shape.scalarWidth or shape.width) > 2 then
            state.hasBoundedFormats = true
            state.hasWideQuantized = true
        end
        if fieldType == "compactCFrame" then
            state.hasCompactCFrame = true
        elseif fieldType ~= "quantized" then
            state.hasQuantizedVector = true
        end
        return freezeShape(shape, true)
    end

    if fieldType == "Instance" then
        local className = rawget(value, "className")
        if type(className) ~= "string" or not InstanceRefs.CLASSES[className] then
            return finish(reject(state, path .. ".className", "must be a supported Instance class"))
        end
        return freezeShape({ type = fieldType, className = className, maximumDepth = 0,
            maximumElements = 1, minimumEncodedBytes = 1, maximumEncodedBytes = 1 }, true)
    end

    if fieldType == "buffer" or fieldType == "string" then
        local isBuffer = fieldType == "buffer"
        local limit = if isBuffer then MAXIMUM_BUFFER_BYTES else MAXIMUM_STRING_BYTES
        local minimum, maximum, specified, countBytes = lengthBounds(value, "minimumBytes", "maximumBytes", limit, state, path)
        if minimum == nil then return finish(nil) end
        if isBuffer then state.hasBuffers = true end
        return freezeShape({
            type = fieldType,
            maximumBytes = maximum,
            minimumBytes = minimum,
            minimumSpecified = specified,
            countBytes = countBytes,
            maximumDepth = 0,
            maximumElements = 1,
            minimumEncodedBytes = countBytes + minimum,
            maximumEncodedBytes = countBytes + maximum,
        }, isBuffer or specified)
    end

    if nativeRule ~= nil then
        local shape, suffix, reason = NativeSchema.compile(value)
        if shape == nil then return finish(reject(state, path .. suffix, reason)) end
        if state.compositeDepth + shape.maximumDepth > MAXIMUM_SCHEMA_DEPTH then
            return finish(reject(state, path, "composite depth exceeds 4"))
        end
        return freezeShape(shape, true)
    end

    if fieldType == "boolean" then
        return freezeShape({
            type = fieldType,
            maximumDepth = maximumDepth,
            maximumElements = 1,
            minimumEncodedBytes = 1,
            maximumEncodedBytes = 1,
        })
    end

    if fieldType == "Color3" then
        return freezeShape({
            type = fieldType,
            minimum = 0,
            maximum = 1,
            maximumDepth = maximumDepth,
            maximumElements = 1,
            minimumEncodedBytes = 12,
            maximumEncodedBytes = 12,
        })
    end

    local integer = INTEGERS[fieldType]
    if integer ~= nil or COMPONENT_WIDTHS[fieldType] ~= nil or NumericFormats.formats[fieldType] ~= nil then
        local minimum = rawget(value, "minimum")
        local maximum = rawget(value, "maximum")

        if NumericFormats.formats[fieldType] ~= nil then
            local shape, suffix, reason = NumericFormats.schema(fieldType, minimum, maximum)
            if shape == nil then return finish(reject(state, path .. "." .. suffix, reason)) end
            state.hasBoundedFormats = true
            return freezeShape(shape, true)
        end

        if integer ~= nil then
            local baseMinimum, baseMaximum = integer.minimum, integer.maximum
            if minimum == nil then
                minimum = baseMinimum
            elseif not isIntegerInRange(minimum, baseMinimum, baseMaximum) then
                return finish(reject(state, path .. ".minimum", "must be an integer in the primitive type range"))
            end

            if maximum == nil then
                maximum = baseMaximum
            elseif not isIntegerInRange(maximum, baseMinimum, baseMaximum) then
                return finish(reject(state, path .. ".maximum", "must be an integer in the primitive type range"))
            end

            minimum = normalizeInteger(minimum)
            maximum = normalizeInteger(maximum)
        else
            minimum = normalizeFloat32Bound(minimum)
            maximum = normalizeFloat32Bound(maximum)

            if minimum == nil then
                return finish(reject(state, path .. ".minimum", "must be finite and exactly representable as Float32"))
            elseif maximum == nil then
                return finish(reject(state, path .. ".maximum", "must be finite and exactly representable as Float32"))
            end
        end

        if minimum > maximum then
            return finish(reject(state, path .. ".maximum", "must be greater than or equal to minimum"))
        end

        local width = if integer then integer.width else COMPONENT_WIDTHS[fieldType]
        local usesBoundedFormat = fieldType == "u24" or fieldType == "i24"
        if usesBoundedFormat then state.hasBoundedFormats = true end
        return freezeShape({
            type = fieldType,
            minimum = minimum,
            maximum = maximum,
            maximumDepth = maximumDepth,
            maximumElements = 1,
            minimumEncodedBytes = width,
            maximumEncodedBytes = width,
        }, usesBoundedFormat)
    end

    if fieldType == "enum" then
        local sourceValues = rawget(value, "values")
        local count = scanDenseArray(sourceValues, MAXIMUM_ENUM_VALUES, state, path .. ".values")

        if count == nil then return finish(nil) end
        if count == 0 then
            return finish(reject(state, path .. ".values", "must contain at least one enum value"))
        end

        local values = table.create(count)
        local seenValues = {}

        for index = 1, count do
            local enumValue = rawget(sourceValues, index)
            if type(enumValue) ~= "string"
                or #enumValue < 1
                or #enumValue > MAXIMUM_ENUM_VALUE_BYTES
            then
                return finish(reject(state, path .. string.format(".values[%d]", index), "must be a string of 1 to 32 bytes"))
            elseif seenValues[enumValue] then
                return finish(reject(state, path .. string.format(".values[%d]", index), "duplicate enum value"))
            end

            seenValues[enumValue] = true
            values[index] = enumValue
        end

        return freezeShape({
            type = fieldType,
            values = table.freeze(values),
            maximumDepth = 0,
            maximumElements = 1,
            minimumEncodedBytes = 1,
            maximumEncodedBytes = 1,
        }, true)
    end

    if fieldType == "struct" then
        local sourceFields = rawget(value, "fields")
        local count = scanDenseArray(sourceFields, MAXIMUM_STRUCT_FIELDS, state, path .. ".fields")

        if count == nil then
            return finish(nil)
        end

        local fields = table.create(count)
        local names = {}
        local minimumEncodedBytes = 0
        local maximumEncodedBytes = 0
        local maximumElements = 1
        local childDepth = 0

        for index = 1, count do
            local fieldPath = path .. string.format(".fields[%d]", index)
            local field = compileShape(rawget(sourceFields, index), true, state, fieldPath)
            if field == nil then return finish(nil) end
            if names[field.name] then
                return finish(reject(state, fieldPath .. "(" .. field.name .. ").name", "duplicate field name"))
            end

            names[field.name] = true
            fields[index] = field
            minimumEncodedBytes += field.minimumEncodedBytes
            maximumEncodedBytes += field.maximumEncodedBytes
            maximumElements += field.maximumElements
            childDepth = math.max(childDepth, field.maximumDepth)
        end

        return freezeShape({
            type = fieldType,
            fields = table.freeze(fields),
            maximumDepth = 1 + childDepth,
            maximumElements = maximumElements,
            minimumEncodedBytes = minimumEncodedBytes,
            maximumEncodedBytes = maximumEncodedBytes,
        }, true)
    end

    if fieldType == "taggedUnion" then
        local tag = rawget(value, "tag")
        if not isName(tag) then
            return finish(reject(state, path .. ".tag", "must be a valid Relay name of at most 32 bytes"))
        end

        local sourceVariants = rawget(value, "variants")
        if type(sourceVariants) ~= "table" or getmetatable(sourceVariants) ~= nil then
            return finish(reject(state, path .. ".variants", "must be a plain variant table without a metatable"))
        end

        local labels = {}
        local variantCount = 0
        local label = next(sourceVariants)
        while label ~= nil do
            variantCount += 1
            if not isName(label) then
                return finish(reject(state, path .. ".variants", "variant keys must be valid Relay names of at most 32 bytes"))
            elseif variantCount > MAXIMUM_TAGGED_UNION_VARIANTS then
                return finish(reject(state, path .. ".variants", "must contain at most 32 variants"))
            end
            table.insert(labels, label)
            label = next(sourceVariants, label)
        end

        if variantCount == 0 then
            return finish(reject(state, path .. ".variants", "must contain at least one variant"))
        end

        table.sort(labels)
        local variants = table.create(variantCount)
        local minimumBytes = math.huge
        local maximumBytes = 0
        local maximumElements = 0
        local maximumBranchDepth = 0

        for index, variantLabel in labels do
            local variantPath = path .. ".variants." .. variantLabel
            local sourceVariant = rawget(sourceVariants, variantLabel)
            if type(sourceVariant) ~= "table" or getmetatable(sourceVariant) ~= nil
                or rawget(sourceVariant, "type") ~= "struct" then
                return finish(reject(state, variantPath, "must be an anonymous struct shape"))
            end

            local variant = compileShape(sourceVariant, false, state, variantPath)
            if variant == nil then return finish(nil) end
            if #variant.fields > MAXIMUM_STRUCT_FIELDS - 1 then
                return finish(reject(state, variantPath .. ".fields", "tagged union variants allow at most 7 fields"))
            end
            for _, field in variant.fields do
                if field.name == tag then
                    return finish(reject(state, variantPath .. ".fields", "variant field name conflicts with discriminator"))
                end
            end

            variants[index] = table.freeze({ label = variantLabel, shape = variant })
            minimumBytes = math.min(minimumBytes, variant.minimumEncodedBytes)
            maximumBytes = math.max(maximumBytes, variant.maximumEncodedBytes)
            maximumElements = math.max(maximumElements, variant.maximumElements)
            maximumBranchDepth = math.max(maximumBranchDepth, variant.maximumDepth)
        end

        return freezeShape({
            type = fieldType,
            tag = tag,
            variants = table.freeze(variants),
            maximumDepth = 1 + maximumBranchDepth,
            maximumElements = 1 + maximumElements,
            minimumEncodedBytes = 1 + minimumBytes,
            maximumEncodedBytes = 1 + maximumBytes,
        }, true)
    end

    if fieldType == "map" then
        local minimumSize, capacity, minimumSpecified, countBytes = lengthBounds(value,
            "minimumSize", "maximumSize", MAXIMUM_COMPOSITE_LENGTH, state, path)
        if minimumSize == nil then return finish(nil) end

        local key = compileShape(rawget(value, "key"), false, state, path .. ".key")
        if key == nil then return finish(nil) end
        if key.type ~= "string" and key.type ~= "robloxEnum" and INTEGERS[key.type] == nil then
            return finish(reject(state, path .. ".key.type", "map keys must be string or integer"))
        end

        local child = compileShape(rawget(value, "value"), false, state, path .. ".value")
        if child == nil then return finish(nil) end
        if child.type == "optional" then
            return finish(reject(state, path .. ".value.type", "map values cannot be optional"))
        end

        return freezeShape({
            type = fieldType,
            key = key,
            value = child,
            maximumSize = capacity,
            minimumSize = minimumSize,
            minimumSpecified = minimumSpecified,
            countBytes = countBytes,
            maximumDepth = 1 + math.max(key.maximumDepth, child.maximumDepth),
            maximumElements = 1 + capacity * (key.maximumElements + child.maximumElements),
            minimumEncodedBytes = countBytes + minimumSize * (key.minimumEncodedBytes + child.minimumEncodedBytes),
            maximumEncodedBytes = countBytes + capacity * (key.maximumEncodedBytes + child.maximumEncodedBytes),
        }, true)
    end

    if fieldType == "array" or fieldType == "set" then
        local minimumKey = if fieldType == "array" then "minimumLength" else "minimumSize"
        local maximumKey = if fieldType == "array" then "maximumLength" else "maximumSize"
        local minimumCount, capacity, minimumSpecified, countBytes = lengthBounds(value,
            minimumKey, maximumKey, MAXIMUM_COMPOSITE_LENGTH, state, path)
        if minimumCount == nil then return finish(nil) end
        local element = compileShape(rawget(value, "element"), false, state, path .. ".element")
        if element == nil then return finish(nil) end
        if fieldType == "array" and element.type == "optional" then
            return finish(reject(state, path .. ".element.type", "array elements cannot be optional"))
        elseif fieldType == "set" and not (INTEGERS[element.type] or OTHER_SET_TYPES[element.type]) then
            return finish(reject(state, path .. ".element.type", "set elements must be boolean, string, integer, or enum"))
        end

        local maximumElements = 1 + capacity * element.maximumElements
        local minimumEncodedBytes = countBytes + minimumCount * element.minimumEncodedBytes
        local maximumEncodedBytes = countBytes + capacity * element.maximumEncodedBytes

        local shape = {
            type = fieldType,
            element = element,
            maximumDepth = 1 + element.maximumDepth,
            maximumElements = maximumElements,
            minimumEncodedBytes = minimumEncodedBytes,
            maximumEncodedBytes = maximumEncodedBytes,
            minimumCount = minimumCount,
            minimumSpecified = minimumSpecified,
            countBytes = countBytes,
        }

        shape[maximumKey], shape[minimumKey] = capacity, minimumCount
        return freezeShape(shape, true)
    end

    if fieldType == "optional" then
        local child = compileShape(rawget(value, "value"), false, state, path .. ".value")
        if child == nil then return finish(nil) end
        if child.type == "optional" then
            return finish(reject(state, path .. ".value.type", "optional values cannot be optional"))
        end

        local maximumElements = 1 + child.maximumElements

        return freezeShape({
            type = fieldType,
            value = child,
            maximumDepth = 1 + child.maximumDepth,
            maximumElements = maximumElements,
            minimumEncodedBytes = 1,
            maximumEncodedBytes = 1 + child.maximumEncodedBytes,
        }, true)
    end

    return finish(nil)
end

local function compileFields(value, state, path, endpointKind)
    local count = scanDenseArray(value, MAXIMUM_FIELDS, state, path)

    if count == nil then
        return nil
    end

    local fields = table.create(count)
    local names = {}
    local containsCodec = state.bitPacking == true
    local maximumElements = 0
    local minimumEncodedBytes = 0
    local maximumEncodedBytes = 0

    for index = 1, count do
        local fieldPath = path .. string.format("[%d]", index)
        local field, fieldUsesCodec = compileShape(rawget(value, index), true, state, fieldPath)

        if field == nil then return nil end
        if names[field.name] then
            return reject(state, fieldPath .. "(" .. field.name .. ").name", "duplicate field name")
        end

        names[field.name] = true
        fields[index] = field
        containsCodec = containsCodec or fieldUsesCodec
        maximumElements += field.maximumElements
        minimumEncodedBytes += field.minimumEncodedBytes
        maximumEncodedBytes += field.maximumEncodedBytes

        if maximumElements > MAXIMUM_SCHEMA_ELEMENTS then
            return reject(state, fieldPath .. "(" .. field.name .. ")",
                (endpointKind or "event") .. " expanded node count exceeds 256")
        end
    end

    if state.bitPacking then
        minimumEncodedBytes, maximumEncodedBytes = BitPacking.fieldsBounds(fields)
    end
    return table.freeze(fields), containsCodec, maximumElements, minimumEncodedBytes, maximumEncodedBytes
end

local function referenceBounds(fields)
    local present, count = false, 0
    for _, field in fields do
        present = present or field.containsReferences == true
        count += field.maximumReferences or 0
    end
    return present, count
end

local function compileRequest(name, source, state, path)
    if scanAllowedKeys(source, SchemaKeys.request, state, path) == nil then
        return nil
    end

    local id = rawget(source, "id")
    if not isIntegerInRange(id, 1, MAXIMUM_EVENT_ID) then
        return reject(state, path .. ".id", "must be an integer from 1 to 65535")
    end
    local direction = rawget(source, "direction")
    if direction == nil then direction = "ClientToServer" end
    local concurrency = rawget(source, "concurrency")
    local refusals = rawget(source, "refusals")
    if direction ~= "ClientToServer" and direction ~= "ServerToClient" then
        return reject(state, path .. ".direction", "must be ClientToServer or ServerToClient")
    elseif concurrency ~= nil and not isIntegerInRange(concurrency, 1, 8) then
        return reject(state, path .. ".concurrency", "must be an integer from 1 to 8")
    elseif refusals ~= nil and type(refusals) ~= "boolean" then
        return reject(state, path .. ".refusals", "must be boolean")
    end
    concurrency = concurrency or 1
    refusals = refusals == true

    state.ancestors = {}
    state.authoredNodes = 0
    state.compositeDepth = 0
    local requestFields, _, requestElements, requestMinimumBytes, requestMaximumBytes = compileFields(
        rawget(source, "request"), state, path .. ".request", "request"
    )
    if requestFields == nil then
        return nil
    end

    local requestReferences, maximumRequestReferences = referenceBounds(requestFields)
    if maximumRequestReferences > InstanceRefs.MAXIMUM_REFERENCES then
        return reject(state, path .. ".request", "maximum Instance reference count exceeds 16")
    end
    local requestHeaderBytes = if requestReferences then InstanceRefs.HEADER_BYTES else CODEC_HEADER_BYTES
    local requestMinimumEncodedBytes = requestHeaderBytes + requestMinimumBytes
    local requestMaximumEncodedBytes = requestHeaderBytes + requestMaximumBytes
    local requestMaximumAdmissionBytes = requestMaximumEncodedBytes + InstanceRefs.REFERENCE_BYTES * maximumRequestReferences
    if requestMaximumAdmissionBytes > MAXIMUM_RPC_BODY_BYTES then
        return reject(state, path .. ".request", if requestReferences then "maximum admission size exceeds 8148 bytes for Reliable RPC"
            else "maximum encoded size exceeds 8148 bytes for Reliable RPC")
    end

    state.ancestors = {}
    state.authoredNodes = 0
    state.compositeDepth = 0
    local responseShape = compileShape(rawget(source, "response"), false, state, path .. ".response")
    if responseShape == nil then
        return nil
    end

    local responseReferences = responseShape.containsReferences == true
    local maximumResponseReferences = responseShape.maximumReferences or 0
    if maximumResponseReferences > InstanceRefs.MAXIMUM_REFERENCES then
        return reject(state, path .. ".response", "maximum Instance reference count exceeds 16")
    end
    local responseHeaderBytes = if responseReferences then InstanceRefs.HEADER_BYTES else CODEC_HEADER_BYTES
    local responseMinimumEncodedBytes = responseHeaderBytes + responseShape.minimumEncodedBytes
    local responseMaximumEncodedBytes = responseHeaderBytes + responseShape.maximumEncodedBytes
    local responseMaximumAdmissionBytes = responseMaximumEncodedBytes + InstanceRefs.REFERENCE_BYTES * maximumResponseReferences
    if responseMaximumAdmissionBytes > MAXIMUM_RPC_BODY_BYTES then
        return reject(state, path .. ".response", if responseReferences then "maximum admission size exceeds 8148 bytes for Reliable RPC"
            else "maximum encoded size exceeds 8148 bytes for Reliable RPC")
    end

    local responseRoot = table.clone(responseShape)
    responseRoot.name = name
    local responseFields = table.freeze({ table.freeze(responseRoot) })
    local request = {
        id = id,
        name = name,
        direction = direction,
        delivery = "Reliable",
        fields = requestFields,
        usesCodec = true,
        bitPacking = state.bitPacking or nil,
        minimumEncodedBytes = requestMinimumEncodedBytes,
        maximumEncodedBytes = requestMaximumEncodedBytes,
        maximumElements = requestElements,
    }
    local response = {
        id = id,
        name = name,
        direction = if direction == "ClientToServer" then "ServerToClient" else "ClientToServer",
        delivery = "Reliable",
        fields = responseFields,
        usesCodec = true,
        bitPacking = state.bitPacking or nil,
        minimumEncodedBytes = responseMinimumEncodedBytes,
        maximumEncodedBytes = responseMaximumEncodedBytes,
        maximumElements = responseShape.maximumElements,
    }
    if requestReferences then
        request.hasReferences = true
        request.maximumReferences = maximumRequestReferences
        request.maximumAdmissionBytes = requestMaximumAdmissionBytes
    end
    if responseReferences then
        response.hasReferences = true
        response.maximumReferences = maximumResponseReferences
        response.maximumAdmissionBytes = responseMaximumAdmissionBytes
    end
    local method = { id = id, name = name, request = table.freeze(request), response = table.freeze(response) }
    if direction ~= "ClientToServer" or concurrency ~= 1 or refusals or requestReferences or responseReferences then
        method.direction = direction
        method.concurrency = concurrency
        method.refusals = refusals
        method.envelopeVersion = 2
        state.hasExtendedRpc = true
    end
    if requestReferences or responseReferences then state.hasReferences = true end
    return table.freeze(method)
end


local function compileDefinition(spec, state)
    if scanAllowedKeys(spec, SchemaKeys.definition, state, "definition") == nil then
        return nil
    end

    local name = rawget(spec, "name")
    local version = rawget(spec, "version")
    local events = rawget(spec, "events")
    local requests = rawget(spec, "requests")
    local readinessOption = rawget(spec, "readiness")
    local bitPacking = rawget(spec, "bitPacking")
    local outboundBytes = rawget(spec, "outboundBytes")

    if not isName(name) then
        return reject(state, "name", "must be a valid Relay name of at most 32 bytes")
    elseif not isIntegerInRange(version, 1, MAXIMUM_VERSION) then
        return reject(state, "version", "must be an integer from 1 to 2147483647")
    elseif readinessOption ~= nil and type(readinessOption) ~= "boolean" then
        return reject(state, "readiness", "must be a boolean")
    elseif bitPacking ~= nil and type(bitPacking) ~= "boolean" then
        return reject(state, "bitPacking", "must be a boolean")
    end
    state.readinessEnabled = readinessOption == true
    state.bitPacking = bitPacking == true
    if outboundBytes ~= nil then
        if scanAllowedKeys(outboundBytes, SchemaKeys.outboundBytes, state, "outboundBytes") == nil then return nil end
        local capacity, refill = rawget(outboundBytes, "capacity"), rawget(outboundBytes, "refillPerSecond")
        if not isIntegerInRange(capacity, 1, 33_554_432) then
            return reject(state, "outboundBytes.capacity", "must be an integer from 1 to 33554432")
        elseif type(refill) ~= "number" or not (refill > 0 and refill <= 16_777_216) then
            return reject(state, "outboundBytes.refillPerSecond", "must be finite, positive and at most 16777216")
        end
        state.outboundBytes = table.freeze({ capacity = capacity, refillPerSecond = refill })
    end

    if type(events) ~= "table" or getmetatable(events) ~= nil then
        return reject(state, "events", "must be a plain event table without a metatable")
    end

    local eventCount = 0
    local seenIds = {}
    local sortedEvents = {}
    local hasOrderedClientToServer = false
    local queuedById = {}
    local eventName = next(events)

    while eventName ~= nil do
        eventCount += 1

        if eventCount > MAXIMUM_ENDPOINTS then
            return reject(state, "events", "events and requests must contain at most 64 endpoints")
        elseif not isName(eventName) then
            return reject(state, "events", "event keys must be valid Relay names of at most 32 bytes")
        end

        local eventPath = "events." .. eventName
        local sourceEvent = rawget(events, eventName)

        if scanAllowedKeys(sourceEvent, SchemaKeys.event, state, eventPath) == nil then
            return nil
        end

        local id = rawget(sourceEvent, "id")
        local direction = rawget(sourceEvent, "direction")
        local delivery = rawget(sourceEvent, "delivery")
        local queue = rawget(sourceEvent, "queue")
        local timestampWindow = rawget(sourceEvent, "timestampWindow")

        if not isIntegerInRange(id, 1, MAXIMUM_EVENT_ID) then
            return reject(state, eventPath .. ".id", "must be an integer from 1 to 65535")
        elseif seenIds[id] then
            return reject(state, eventPath .. ".id", "duplicate event ID")
        elseif direction ~= "ClientToServer" and direction ~= "ServerToClient" then
            return reject(state, eventPath .. ".direction", "must be ClientToServer or ServerToClient")
        elseif delivery ~= nil and delivery ~= "Reliable" and delivery ~= "Unreliable"
            and delivery ~= "OrderedUnreliable" then
            return reject(state, eventPath .. ".delivery", "must be Reliable, Unreliable, or OrderedUnreliable")
        elseif queue ~= nil and queue ~= "Batch" and queue ~= "State" then
            return reject(state, eventPath .. ".queue", "must be Batch or State")
        elseif delivery == "OrderedUnreliable" and queue ~= nil then
            return reject(state, eventPath .. ".queue", "OrderedUnreliable events cannot be queued")
        elseif timestampWindow ~= nil and (not isFinite(timestampWindow) or timestampWindow <= 0 or timestampWindow > 2) then
            return reject(state, eventPath .. ".timestampWindow", "must be finite, greater than 0, and at most 2")
        elseif timestampWindow ~= nil and direction ~= "ClientToServer" then
            return reject(state, eventPath .. ".timestampWindow", "requires ClientToServer direction")
        end

        local ordered = delivery == "OrderedUnreliable"
        delivery = if ordered then "Unreliable" else delivery or "Reliable"
        state.ancestors = {}
        state.authoredNodes = 0
        state.compositeDepth = 0

        local fields, containsCodec, maximumElements, minimumFieldBytes, maximumFieldBytes = compileFields(
            rawget(sourceEvent, "fields"),
            state,
            eventPath .. ".fields"
        )

        if fields == nil then
            return nil
        end

        if timestampWindow ~= nil then
            local firstField = fields[1]
            if firstField == nil or firstField.name ~= "serverTime" or firstField.type ~= "f64" then
                return reject(state, eventPath .. ".fields[1]", "must be named serverTime with type f64")
            elseif firstField.minimum ~= 0 then
                return reject(state, eventPath .. ".fields[1].minimum", "must be 0")
            elseif firstField.maximum < MINIMUM_TIMESTAMP_MAXIMUM then
                return reject(state, eventPath .. ".fields[1].maximum", "must be at least 2^40")
            end
            state.hasTimestamp = true
        end

        local eventReferences, maximumReferences = referenceBounds(fields)
        if maximumReferences > InstanceRefs.MAXIMUM_REFERENCES then
            return reject(state, eventPath .. ".fields", "maximum Instance reference count exceeds 16")
        end
        local headerBytes = if eventReferences then InstanceRefs.HEADER_BYTES else CODEC_HEADER_BYTES
        local minimumCodecBytes = headerBytes + minimumFieldBytes
        local maximumCodecBytes = headerBytes + maximumFieldBytes
        local maximumAdmissionBytes = maximumCodecBytes + InstanceRefs.REFERENCE_BYTES * maximumReferences
            + (if ordered then ORDERED_FRAME_OVERHEAD_BYTES else 0)
        local admissionLimit = if delivery == "Unreliable" then UNRELIABLE_CODEC_BYTES else MAXIMUM_CODEC_BYTES
        if eventReferences and maximumAdmissionBytes > admissionLimit then
            return reject(state, eventPath .. ".fields",
                string.format("maximum Instance admission size exceeds %d bytes", admissionLimit))
        end
        if eventReferences then state.hasReferences = true end
        if eventReferences and (delivery ~= "Reliable" or queue ~= nil) then
            state.hasExtendedReferences = true
        end
        local minimumEncodedBytes = minimumCodecBytes + (if ordered then ORDERED_FRAME_OVERHEAD_BYTES else 0)
        local maximumEncodedBytes = maximumCodecBytes + (if ordered then ORDERED_FRAME_OVERHEAD_BYTES else 0)
        local maximumAllowedBytes = if ordered then ORDERED_CODEC_BYTES
            elseif delivery == "Unreliable" then UNRELIABLE_CODEC_BYTES else MAXIMUM_CODEC_BYTES
        local usesCodec = containsCodec or delivery == "Unreliable"

        if usesCodec and maximumCodecBytes > maximumAllowedBytes then
            local reason = if ordered
                then "base codec size exceeds 892 bytes (900-byte OrderedUnreliable frame limit)"
                else string.format("maximum encoded size exceeds %d bytes for %s", maximumAllowedBytes, delivery)
            return reject(state, eventPath .. ".fields", reason)
        end
        if queue ~= nil then
            local maximumQueuedBodyBytes = if delivery == "Unreliable"
                then MAXIMUM_QUEUED_UNRELIABLE_BODY_BYTES else MAXIMUM_QUEUED_RELIABLE_BODY_BYTES
            local queuedAdmissionBytes = maximumAdmissionBytes + (if eventReferences then 1 else 0)
            if queuedAdmissionBytes > maximumQueuedBodyBytes then
                return reject(state, eventPath .. ".fields",
                    string.format("maximum queued body size exceeds %d bytes for %s",
                        maximumQueuedBodyBytes, delivery))
            end
        end

        seenIds[id] = true
        if delivery == "Unreliable" then
            state.hasUnreliable = true
            if not ordered and not containsCodec then state.hasNativeUnreliable = true end
        end
        if ordered then
            state.hasOrderedUnreliable = true
            hasOrderedClientToServer = hasOrderedClientToServer or direction == "ClientToServer"
        end
        if containsCodec then state.hasCodecShape = true end
        local event = {
            id = id,
            name = eventName,
            direction = direction,
            delivery = delivery,
            ordered = ordered,
            timestampWindow = timestampWindow,
            fields = fields,
            usesCodec = usesCodec,
            bitPacking = state.bitPacking or nil,
            minimumEncodedBytes = minimumEncodedBytes,
            maximumEncodedBytes = maximumEncodedBytes,
            maximumElements = maximumElements,
        }
        if eventReferences then
            event.hasReferences = true
            event.maximumReferences = maximumReferences
            event.maximumAdmissionBytes = maximumAdmissionBytes
        end
        if queue ~= nil then
            event.queue = queue
            state.hasQueuedEvents = true
            local queued = {
                id = id,
                name = eventName,
                direction = direction,
                delivery = delivery,
                queue = queue,
                timestampWindow = timestampWindow,
                fields = fields,
                usesCodec = true,
                bitPacking = state.bitPacking or nil,
                minimumEncodedBytes = minimumEncodedBytes,
                maximumEncodedBytes = maximumEncodedBytes,
                maximumElements = maximumElements,
            }
            if eventReferences then
                queued.hasReferences = true
                queued.maximumReferences = maximumReferences
                queued.maximumAdmissionBytes = maximumAdmissionBytes
            end
            queuedById[id] = table.freeze(queued)
        end
        table.insert(sortedEvents, {
            id = id,
            event = table.freeze(event),
        })

        eventName = next(events, eventName)
    end

    if requests ~= nil and (type(requests) ~= "table" or getmetatable(requests) ~= nil) then
        return reject(state, "requests", "must be a plain request table without a metatable")
    end

    local requestCount = 0
    local sortedRequests = {}
    local requestName = if requests == nil then nil else next(requests)

    while requestName ~= nil do
        requestCount += 1

        if eventCount + requestCount > MAXIMUM_ENDPOINTS then
            return reject(state, "requests", "events and requests must contain at most 64 endpoints")
        elseif not isName(requestName) then
            return reject(state, "requests", "request keys must be valid Relay names of at most 32 bytes")
        end

        local requestPath = "requests." .. requestName
        local method = compileRequest(requestName, rawget(requests, requestName), state, requestPath)
        if method == nil then
            return nil
        elseif seenIds[method.id] then
            return reject(state, requestPath .. ".id", "duplicate endpoint ID")
        end

        seenIds[method.id] = true
        table.insert(sortedRequests, { id = method.id, method = method })
        requestName = next(requests, requestName)
    end

    if eventCount + requestCount == 0 then
        return reject(state, "events", "events and requests must contain at least one endpoint")
    end

    table.sort(sortedEvents, function(left, right)
        return left.id < right.id
    end)

    table.sort(sortedRequests, function(left, right)
        return left.id < right.id
    end)

    local readiness
    if state.readinessEnabled then
        local byId = {}
        local count = 0
        for _, entry in sortedEvents do
            if entry.event.direction == "ServerToClient" then
                byId[entry.id] = count
                count += 1
            end
        end
        if count == 0 then
            return reject(state, "readiness", "requires at least one ServerToClient event")
        end
        readiness = table.freeze({ byId = table.freeze(byId), count = count, bytes = math.ceil(count / 8) })
    end

    local descriptor = Descriptor.build(name, version, sortedEvents, sortedRequests, state)
    if descriptor == nil then
        return reject(state, "descriptor", "exceeds 4096 bytes")
    end

    local eventsById = {}
    local eventsByName = {}
    local requestsById = {}
    local requestsByName = {}

    for _, entry in sortedEvents do
        eventsById[entry.id] = entry.event
        eventsByName[entry.event.name] = entry.event
    end

    for _, entry in sortedRequests do
        requestsById[entry.id] = entry.method
        requestsByName[entry.method.name] = entry.method
    end

    local compiled = {
        name = name,
        version = version,
        hasUnreliable = state.hasUnreliable == true,
        hasOrderedUnreliable = state.hasOrderedUnreliable == true,
        hasOrderedClientToServer = hasOrderedClientToServer,
        descriptor = descriptor,
        bitPacking = state.bitPacking or nil,
        outboundBytes = state.outboundBytes,
        byId = table.freeze(eventsById),
        events = table.freeze(eventsByName),
        requestsById = table.freeze(requestsById),
        requests = table.freeze(requestsByName),
    }
    if state.hasReferences then compiled.hasReferences = true end
    if state.hasQueuedEvents then
        compiled.queuedById = table.freeze(queuedById)
    end
    if readiness ~= nil then
        compiled.readiness = readiness
    end
    return table.freeze(compiled)
end

local function define(spec)
    local state = {}
    local compiled = compileDefinition(spec, state)

    if compiled == nil then
        return nil, if state.message == nil then INVALID_DEFINITION
            else table.freeze({ code = "InvalidDefinition", message = state.message })
    end

    local token = table.freeze({})
    registry[token] = compiled

    return token, nil
end

local function resolve(value)
    if type(value) ~= "table" then
        return nil
    end

    return registry[value]
end

local function inspect(value)
    local compiled = resolve(value)
    if compiled == nil then
        return nil, INVALID_DEFINITION
    end

    local events = {}
    local requests = {}
    for name, event in compiled.events do
        local maximumDepth, maximumStringContentBytes = 0, 0
        for _, field in event.fields do
            maximumDepth = math.max(maximumDepth, field.maximumDepth)
            if field.type == "string" then
                maximumStringContentBytes += field.maximumBytes
            end
        end

        local bytes
        if event.usesCodec then
            bytes = table.freeze({
                representation = "RelayBuffer",
                minimum = event.minimumEncodedBytes,
                maximum = event.maximumEncodedBytes,
                limit = if event.delivery == "Unreliable"
                    then UNRELIABLE_CODEC_BYTES else MAXIMUM_CODEC_BYTES,
                robloxEncodedBytes = "Unknown",
            })
        else
            bytes = table.freeze({
                representation = "NativeTuple",
                maximumStringContentBytes = maximumStringContentBytes,
                robloxEncodedBytes = "Unknown",
            })
        end

        local eventReport = {
            id = event.id,
            direction = event.direction,
            delivery = if event.ordered then "OrderedUnreliable" else event.delivery,
            fieldCount = #event.fields,
            maximumDepth = maximumDepth,
            maximumExpandedNodes = event.maximumElements,
            bytes = bytes,
        }
        if event.timestampWindow ~= nil then eventReport.timestampWindow = event.timestampWindow end
        if event.hasReferences then
            eventReport.references = table.freeze({ maximumCount = event.maximumReferences,
                perReferenceAdmissionBytes = InstanceRefs.REFERENCE_BYTES,
                maximumAdmissionBytes = event.maximumAdmissionBytes })
        end
        local queued = if compiled.queuedById == nil then nil else compiled.queuedById[event.id]
        if queued ~= nil then
            local queuedBytes = {
                bodyMinimum = queued.minimumEncodedBytes,
                bodyMaximum = queued.maximumEncodedBytes,
                singleRecordMinimum = queued.minimumEncodedBytes + QUEUED_RECORD_OVERHEAD_BYTES
                    + (if queued.hasReferences then 1 else 0),
                singleRecordMaximum = queued.maximumEncodedBytes + QUEUED_RECORD_OVERHEAD_BYTES
                    + (if queued.hasReferences then 1 else 0),
                limit = if queued.delivery == "Unreliable"
                    then UNRELIABLE_CODEC_BYTES else MAXIMUM_CODEC_BYTES,
                robloxEncodedBytes = "Unknown",
            }
            if queued.hasReferences then
                queuedBytes.maximumAdmissionBytes = queued.maximumAdmissionBytes + QUEUED_RECORD_OVERHEAD_BYTES + 1
            end
            eventReport.queuedBytes = table.freeze(queuedBytes)
        end
        events[name] = table.freeze(eventReport)
    end

    local function rpcBytes(endpoint)
        local bytes = {
            representation = "RelayBuffer",
            minimum = endpoint.minimumEncodedBytes,
            maximum = endpoint.maximumEncodedBytes,
            limit = MAXIMUM_RPC_BODY_BYTES,
            robloxEncodedBytes = "Unknown",
        }
        if endpoint.hasReferences then
            bytes.references = table.freeze({ maximumCount = endpoint.maximumReferences,
                perReferenceAdmissionBytes = InstanceRefs.REFERENCE_BYTES,
                maximumAdmissionBytes = endpoint.maximumAdmissionBytes })
        end
        return table.freeze(bytes)
    end

    for name, method in compiled.requests do
        local requestDepth = 0
        for _, field in method.request.fields do
            requestDepth = math.max(requestDepth, field.maximumDepth)
        end

        local responseShape = method.response.fields[1]
        requests[name] = table.freeze({
            id = method.id,
            direction = method.request.direction,
            concurrency = method.concurrency or 1,
            refusals = method.refusals == true,
            envelopeVersion = method.envelopeVersion or 1,
            request = table.freeze({
                fieldCount = #method.request.fields,
                maximumDepth = requestDepth,
                maximumExpandedNodes = method.request.maximumElements,
                bytes = rpcBytes(method.request),
            }),
            response = table.freeze({
                maximumDepth = responseShape.maximumDepth,
                maximumExpandedNodes = method.response.maximumElements,
                bytes = rpcBytes(method.response),
            }),
        })
    end

    return table.freeze({
        name = compiled.name,
        version = compiled.version,
        protocol = string.match(compiled.descriptor, "^(RR%d+)|"),
        readiness = compiled.readiness ~= nil,
        bitPacking = compiled.bitPacking == true,
        outboundBytes = compiled.outboundBytes,
        descriptorBytes = #compiled.descriptor,
        limits = INSPECT_LIMITS,
        events = table.freeze(events),
        requests = table.freeze(requests),
    }), nil
end

return table.freeze({
    define = define,
    get = resolve,
    inspect = inspect,
    error = function(code)
        return errors[code]
    end,
})
