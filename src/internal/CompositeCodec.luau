local NativeCodec = require(if script then script.Parent.NativeCodec else "./NativeCodec")
local InstanceRefs = require(if script then script.Parent.InstanceRefs else "./InstanceRefs")
local Quantized = require(if script then script.Parent.Quantized else "./Quantized")
local CompactValues = require(if script then script.Parent.CompactValues else "./CompactValues")
local BitPacking = require(if script then script.Parent.BitPacking else "./BitPacking")
local LengthBounds = require(if script then script.Parent.LengthBounds else "./LengthBounds")
local NumericFormats = require(if script then script.Parent.NumericFormats else "./NumericFormats")

local FORMAT_VERSION = 1
local RELIABLE_MAXIMUM_BYTES = 8_192
local UNRELIABLE_MAXIMUM_BYTES = 900
local function rejectNative() return false end
local UNAVAILABLE_NATIVE = table.freeze({ normalize = rejectNative, read = rejectNative })

local function readu24(value, offset)
	return buffer.readu8(value, offset) + buffer.readu8(value, offset + 1) * 256
		+ buffer.readu8(value, offset + 2) * 65_536
end

local function readi24(value, offset)
	local raw = readu24(value, offset)
	return if raw >= 8_388_608 then raw - 16_777_216 else raw
end

local function writeu24(output, offset, value)
	buffer.writeu8(output, offset, value % 256)
	buffer.writeu8(output, offset + 1, math.floor(value / 256) % 256)
	buffer.writeu8(output, offset + 2, math.floor(value / 65_536) % 256)
end

local function writei24(output, offset, value)
	writeu24(output, offset, if value < 0 then value + 16_777_216 else value)
end

local INTEGER_WIDTHS = table.freeze({ u8 = 1, i8 = 1, u16 = 2, i16 = 2, u24 = 3, i24 = 3, u32 = 4, i32 = 4 })
local READERS = table.freeze({
    u8 = buffer.readu8, i8 = buffer.readi8, u16 = buffer.readu16, i16 = buffer.readi16,
    u24 = readu24, i24 = readi24, u32 = buffer.readu32, i32 = buffer.readi32,
})
local WRITERS = table.freeze({
    u8 = buffer.writeu8, i8 = buffer.writei8, u16 = buffer.writeu16, i16 = buffer.writei16,
    u24 = writeu24, i24 = writei24, u32 = buffer.writeu32, i32 = buffer.writei32,
})

local function finish(ok, valid, ...)
    if not ok or valid ~= true then return nil end
    return true, ...
end

local function isInteger(value)
    return type(value) == "number" and value % 1 == 0
end

local function compileNode(shape, mode, compileScalar)
    local shapeType = shape.type
    if shapeType == "buffer" then
        return { type = shapeType, maximumBytes = shape.maximumBytes, minimumBytes = shape.minimumBytes or 0,
            countBytes = shape.countBytes or 2, borrow = mode == "encode", minimum = shape.minimumEncodedBytes }
    elseif shapeType == "quantizedVector2" or shapeType == "quantizedVector3" or shapeType == "compactCFrame" then
        return { type = shapeType, native = CompactValues.compile(shape, mode) or UNAVAILABLE_NATIVE,
            fixedBytes = if mode == "encode" and shape.minimumEncodedBytes == shape.maximumEncodedBytes
                then shape.minimumEncodedBytes else nil,
            minimum = shape.minimumEncodedBytes }
    elseif shape.native then
        return { type = shapeType, native = NativeCodec.compile(shape) or UNAVAILABLE_NATIVE,
            fixedBytes = if mode == "encode" and shape.minimumEncodedBytes == shape.maximumEncodedBytes
                then shape.minimumEncodedBytes else nil,
            minimum = shape.minimumEncodedBytes }
    elseif shapeType == "Instance" then
        return { type = shapeType, className = shape.className,
            containsReferences = true, minimum = shape.minimumEncodedBytes }
    elseif shapeType == "quantized" then
        return { type = shapeType, native = Quantized.compile(shape) or UNAVAILABLE_NATIVE,
            fixedBytes = if mode == "encode" and shape.minimumEncodedBytes == shape.maximumEncodedBytes
                then shape.minimumEncodedBytes else nil,
            minimum = shape.minimumEncodedBytes }
    elseif shapeType == "taggedUnion" then
        local variants = table.create(#shape.variants)
        local byTag = if mode == "decode" then nil else {}
        for index, variant in shape.variants do
            local child = compileNode(variant.shape, mode, compileScalar)
            if byTag ~= nil then
                child.maximumFields += 1
                child.byName[shape.tag] = true
            end
            local compiledVariant = { label = variant.label, ordinal = index - 1, node = child }
            variants[index] = compiledVariant
            if byTag ~= nil then byTag[variant.label] = compiledVariant end
        end
        return { type = shapeType, tag = shape.tag, variants = variants, byTag = byTag,
            containsReferences = if shape.containsReferences then true else nil,
            minimum = shape.minimumEncodedBytes }
    elseif shapeType == "struct" then
        local fields = table.create(#shape.fields)
        local byName = if mode == "decode" then nil else {}
        for index, field in shape.fields do
            local child = compileNode(field, mode, compileScalar)
            fields[index] = { name = field.name, child = child }
            if byName ~= nil then byName[field.name] = child end
        end
        return { type = shapeType, fields = fields, byName = byName,
            maximumFields = #fields, containsReferences = if shape.containsReferences then true else nil,
            minimum = shape.minimumEncodedBytes }
    elseif shapeType == "array" or shapeType == "set" then
        return { type = shapeType, element = compileNode(shape.element, mode, compileScalar),
            maximumLength = if shapeType == "array" then shape.maximumLength else shape.maximumSize,
            minimumLength = (if shapeType == "array" then shape.minimumLength else shape.minimumSize) or 0,
            countBytes = shape.countBytes or 2,
            containsReferences = if shape.containsReferences then true else nil,
            minimum = shape.minimumEncodedBytes }
    elseif shapeType == "map" then
        return { type = shapeType, key = compileNode(shape.key, mode, compileScalar),
            value = compileNode(shape.value, mode, compileScalar), maximumLength = shape.maximumSize,
            minimumLength = shape.minimumSize or 0, countBytes = shape.countBytes or 2,
            containsReferences = if shape.containsReferences then true else nil,
            minimum = shape.minimumEncodedBytes }
    elseif shapeType == "optional" then
        return { type = shapeType, value = compileNode(shape.value, mode, compileScalar),
            containsReferences = if shape.containsReferences then true else nil,
            minimum = shape.minimumEncodedBytes }
    elseif shapeType == "enum" then
        local ordinals = if mode == "decode" then nil else {}
        if ordinals ~= nil then
            for index, value in shape.values do
                ordinals[value] = index - 1
            end
        end
        return { type = shapeType, values = shape.values, ordinals = ordinals,
            containsReferences = if shape.containsReferences then true else nil,
            minimum = shape.minimumEncodedBytes }
    end

    if shapeType == "f16" or shapeType == "f24" or shapeType == "f64" then
        return { type = shapeType, numeric = NumericFormats.compile(shape, mode), minimum = shape.minimumEncodedBytes }
    end
    local normalize, rawComponentCheck, construct = compileScalar(shape)
    return { type = shapeType, normalize = normalize, rawComponentCheck = rawComponentCheck,
        construct = construct,
        integerWidth = INTEGER_WIDTHS[shapeType],
        readInteger = READERS[shapeType], writeInteger = WRITERS[shapeType],
        maximumStringBytes = shape.maximumBytes,
        minimumStringBytes = shape.minimumBytes or 0,
        countBytes = shape.countBytes or 2,
        containsReferences = if shape.containsReferences then true else nil,
        minimum = shape.minimumEncodedBytes }
end

local function normalizeBuffer(node, value)
    if typeof(value) ~= "buffer" then return false end
    local length = buffer.len(value)
    if length < node.minimumBytes or length > node.maximumBytes then return false end
    if node.borrow then
        -- Encoding writes synchronously into its owned frame before returning.
        return true, value, node.countBytes + length
    end
    local normalized = buffer.create(length)
    if length > 0 then buffer.copy(normalized, 0, value, 0, length) end
    return true, normalized, node.countBytes + length
end

local function denseArrayCount(node, value)
    if type(value) ~= "table" or getmetatable(value) ~= nil then return nil end
    local count, maximumIndex = 0, 0
    for key in value do
        count += 1
        if count > node.maximumLength or not isInteger(key) or key < 1 or key > node.maximumLength then
            return nil
        end
        if key > maximumIndex then maximumIndex = key end
    end
    if count ~= maximumIndex or count < node.minimumLength then return nil end
    return count
end

local function normalizeNode(node, value)
    local shapeType = node.type
    if node.native then
        return node.native.normalize(value)
    elseif node.numeric then
        return node.numeric.normalize(value)
    elseif shapeType == "buffer" then
        return normalizeBuffer(node, value)
    elseif shapeType == "optional" then
        if value == nil then return true, nil, 1 end
        local valid, normalized, bytes = normalizeNode(node.value, value)
        return valid, normalized, if valid then bytes + 1 else nil
    elseif shapeType == "taggedUnion" then
        if type(value) ~= "table" or getmetatable(value) ~= nil then return false end
        local label = rawget(value, node.tag)
        if type(label) ~= "string" then return false end
        local variant = node.byTag[label]
        if variant == nil then return false end
        local valid, normalized, bytes = normalizeNode(variant.node, value)
        if not valid then return false end
        normalized[node.tag] = label
        return true, normalized, bytes + 1
    elseif shapeType == "struct" then
        if type(value) ~= "table" or getmetatable(value) ~= nil then return false end
        local count = 0
        for key in value do
            count += 1
            if count > node.maximumFields or type(key) ~= "string" or node.byName[key] == nil then
                return false
            end
        end

        local normalized = {}
        local bytes = 0
        for _, field in node.fields do
            local fieldValue = rawget(value, field.name)
            if fieldValue == nil and field.child.type ~= "optional" then return false end
            local valid, childValue, childBytes = normalizeNode(field.child, fieldValue)
            if not valid then return false end
            if childValue ~= nil then normalized[field.name] = childValue end
            bytes += childBytes
        end
        return true, normalized, bytes
    elseif shapeType == "array" then
        local count = denseArrayCount(node, value)
        if count == nil then return false end
        local normalized = table.create(count)
        if node.element.type == "boolean" then
            local normalize = node.element.normalize
            for index = 1, count do
                local flag = normalize(value[index])
                if flag == nil then return false end
                normalized[index] = flag
            end
            return true, normalized, node.countBytes + count * node.element.minimum
        end
        local bytes = node.countBytes
        for index = 1, count do
            local valid, childValue, childBytes = normalizeNode(node.element, rawget(value, index))
            if not valid then return false end
            normalized[index] = childValue
            bytes += childBytes
        end
        return true, normalized, bytes
    elseif shapeType == "set" then
        if type(value) ~= "table" or getmetatable(value) ~= nil then return false end
        local normalized = {}
        local count, bytes = 0, node.countBytes
        for key, entry in value do
            count += 1
            if count > node.maximumLength or entry ~= true then return false end
            local valid, element, childBytes = normalizeNode(node.element, key)
            if not valid then return false end
            normalized[element] = true
            bytes += childBytes
        end
        if count < node.minimumLength then return false end
        return true, normalized, bytes
    elseif shapeType == "map" then
        if type(value) ~= "table" or getmetatable(value) ~= nil then return false end
        local count = 0
        for _ in value do
            count += 1
            if count > node.maximumLength then return false end
        end

        local normalized = {}
        if count < node.minimumLength then return false end
        local bytes = node.countBytes
        for key, entry in value do
            local validKey, normalizedKey, keyBytes = normalizeNode(node.key, key)
            if not validKey or rawget(normalized, normalizedKey) ~= nil then return false end
            local validValue, normalizedValue, valueBytes = normalizeNode(node.value, entry)
            if not validValue then return false end
            normalized[normalizedKey] = normalizedValue
            bytes += keyBytes + valueBytes
        end
        return true, normalized, bytes
    elseif shapeType == "enum" then
        if type(value) ~= "string" then return false end
        if node.ordinals[value] == nil then return false end
        return true, value, 1
    end

    local normalized = node.normalize(value)
    if normalized == nil then return false end
    if shapeType == "string" then
        local length = #normalized
        if length < node.minimumStringBytes then return false end
        return true, normalized, node.countBytes + length
    end
    return true, normalized, node.minimum
end

local function normalizeReferenceNode(node, value, state)
    if not node.containsReferences then return normalizeNode(node, value) end
    local shapeType = node.type
    if shapeType == "Instance" then
        if not InstanceRefs.valid(value, node.className, state.context) then return false end
        state.referenceCount += 1
        if state.referenceCount > state.maximumReferences then return false end
        return true, value, 1
    elseif shapeType == "optional" then
        if value == nil then return true, nil, 1 end
        local valid, normalized, bytes = normalizeReferenceNode(node.value, value, state)
        return valid, normalized, if valid then bytes + 1 else nil
    elseif shapeType == "taggedUnion" then
        if type(value) ~= "table" or getmetatable(value) ~= nil then return false end
        local label = rawget(value, node.tag)
        if type(label) ~= "string" then return false end
        local variant = node.byTag[label]
        if variant == nil then return false end
        local valid, normalized, bytes = normalizeReferenceNode(variant.node, value, state)
        if not valid then return false end
        normalized[node.tag] = label
        return true, normalized, bytes + 1
    elseif shapeType == "struct" then
        if type(value) ~= "table" or getmetatable(value) ~= nil then return false end
        local count = 0
        for key in value do
            count += 1
            if count > node.maximumFields or type(key) ~= "string" or node.byName[key] == nil then
                return false
            end
        end

        local normalized = {}
        local bytes = 0
        for _, field in node.fields do
            local fieldValue = rawget(value, field.name)
            if fieldValue == nil and field.child.type ~= "optional" then return false end
            local valid, childValue, childBytes = normalizeReferenceNode(field.child, fieldValue, state)
            if not valid then return false end
            if childValue ~= nil then normalized[field.name] = childValue end
            bytes += childBytes
        end
        return true, normalized, bytes
    elseif shapeType == "array" then
        if type(value) ~= "table" or getmetatable(value) ~= nil then return false end
        local count, maximumIndex = 0, 0
        for key in value do
            count += 1
            if count > node.maximumLength or not isInteger(key) or key < 1 or key > node.maximumLength then
                return false
            end
            if key > maximumIndex then maximumIndex = key end
        end
        if count ~= maximumIndex then return false end

        if count < node.minimumLength then return false end
        local normalized = table.create(count)
        local bytes = node.countBytes
        for index = 1, count do
            local valid, childValue, childBytes = normalizeReferenceNode(node.element, rawget(value, index), state)
            if not valid then return false end
            normalized[index] = childValue
            bytes += childBytes
        end
        return true, normalized, bytes
    elseif shapeType == "map" then
        if type(value) ~= "table" or getmetatable(value) ~= nil then return false end
        local count = 0
        local key = next(value)
        while key ~= nil do
            count += 1
            if count > node.maximumLength then return false end
            key = next(value, key)
        end

        if count < node.minimumLength then return false end
        local normalized = {}
        local bytes = node.countBytes
        key = next(value)
        while key ~= nil do
            local validKey, normalizedKey, keyBytes = normalizeReferenceNode(node.key, key, state)
            if not validKey or rawget(normalized, normalizedKey) ~= nil then return false end
            local validValue, normalizedValue, valueBytes = normalizeReferenceNode(node.value, rawget(value, key), state)
            if not validValue then return false end
            normalized[normalizedKey] = normalizedValue
            bytes += keyBytes + valueBytes
            key = next(value, key)
        end
        return true, normalized, bytes
    end
    return false
end

local function hasBytes(state, count)
    return count >= 0 and state.offset <= state.length - count
end

local function readBuffer(node, state)
    local length = LengthBounds.read(state, node.minimumBytes, node.maximumBytes, node.countBytes)
    if length == nil or length > state.length - state.offset then return false end
    local contentOffset = state.offset
    local value = buffer.create(length)
    if length > 0 then buffer.copy(value, 0, state.value, contentOffset, length) end
    state.offset = contentOffset + length
    return true, value
end

local function decodeNode(node, state)
    if not hasBytes(state, node.minimum) then return false end
    local shapeType = node.type
    if node.native then
        return node.native.read(state)
    elseif node.numeric then
        return node.numeric.read(state)
    elseif shapeType == "buffer" then
        return readBuffer(node, state)
    elseif shapeType == "optional" then
        local tag = buffer.readu8(state.value, state.offset)
        state.offset += 1
        if tag == 0 then return true, nil end
        if tag ~= 1 then return false end
        return decodeNode(node.value, state)
    elseif shapeType == "taggedUnion" then
        local ordinal = buffer.readu8(state.value, state.offset)
        state.offset += 1
        local variant = node.variants[ordinal + 1]
        if variant == nil then return false end
        local valid, value = decodeNode(variant.node, state)
        if not valid then return false end
        value[node.tag] = variant.label
        return true, value
    elseif shapeType == "struct" then
        local value = {}
        for _, field in node.fields do
            local valid, child = decodeNode(field.child, state)
            if not valid then return false end
            if child ~= nil then value[field.name] = child end
        end
        return true, value
    elseif shapeType == "array" or shapeType == "set" then
        local count = LengthBounds.read(state, node.minimumLength, node.maximumLength, node.countBytes)
        if count == nil or count * node.element.minimum > state.length - state.offset then
            return false
        end
        if shapeType == "array" then
            local value = table.create(count)
            for index = 1, count do
                local valid, child = decodeNode(node.element, state)
                if not valid then return false end
                value[index] = child
            end
            return true, value
        end

        local value = {}
        for _ = 1, count do
            local valid, child = decodeNode(node.element, state)
            if not valid or rawget(value, child) ~= nil then return false end
            value[child] = true
        end
        return true, value
    elseif shapeType == "map" then
        local count = LengthBounds.read(state, node.minimumLength, node.maximumLength, node.countBytes)
        if count == nil
            or count * (node.key.minimum + node.value.minimum) > state.length - state.offset then
            return false
        end

        local value = {}
        for _ = 1, count do
            local validKey, key = decodeNode(node.key, state)
            if not validKey or rawget(value, key) ~= nil then return false end
            local validValue, child = decodeNode(node.value, state)
            if not validValue then return false end
            value[key] = child
        end
        return true, value
    elseif shapeType == "enum" then
        local ordinal = buffer.readu8(state.value, state.offset)
        state.offset += 1
        local value = node.values[ordinal + 1]
        if value == nil then return false end
        return true, value
    elseif shapeType == "string" then
        local length = LengthBounds.read(state, node.minimumStringBytes, node.maximumStringBytes, node.countBytes)
        if length == nil or not hasBytes(state, length) then return false end
        local value = buffer.readstring(state.value, state.offset, length)
        state.offset += length
        return true, value
    elseif shapeType == "boolean" then
        local value = buffer.readu8(state.value, state.offset)
        state.offset += 1
        if value > 1 then return false end
        return true, value == 1
    elseif shapeType == "f32" then
        local value = buffer.readf32(state.value, state.offset)
        state.offset += 4
        if not node.rawComponentCheck(value) then return false end
        return true, if value == 0 then 0 else value
    elseif shapeType == "Color3" then
        local red = buffer.readf32(state.value, state.offset)
        local green = buffer.readf32(state.value, state.offset + 4)
        local blue = buffer.readf32(state.value, state.offset + 8)
        state.offset += 12
        if not node.rawComponentCheck(red, green, blue) then return false end
        red = if red == 0 then 0 else red
        green = if green == 0 then 0 else green
        blue = if blue == 0 then 0 else blue
        local value = node.construct(red, green, blue)
        value = node.normalize(value)
        if value == nil then return false end
        local nativeRed, nativeGreen, nativeBlue = value.R, value.G, value.B
        if nativeRed ~= red or nativeGreen ~= green or nativeBlue ~= blue
            or not node.rawComponentCheck(nativeRed, nativeGreen, nativeBlue) then
            return false
        end
        return true, value
    elseif shapeType == "Vector2F32" then
        local x = buffer.readf32(state.value, state.offset)
        local y = buffer.readf32(state.value, state.offset + 4)
        state.offset += 8
        if not node.rawComponentCheck(x, y) then return false end
        local value = node.construct(x, y)
        local nativeX, nativeY = value.X, value.Y
        if not node.rawComponentCheck(nativeX, nativeY) then return false end
        if (nativeX == 0 and 1 / nativeX == -math.huge)
            or (nativeY == 0 and 1 / nativeY == -math.huge) then
            value = node.normalize(value)
            if value == nil then return false end
        end
        return true, value
    elseif shapeType == "Vector3F32" then
        local x = buffer.readf32(state.value, state.offset)
        local y = buffer.readf32(state.value, state.offset + 4)
        local z = buffer.readf32(state.value, state.offset + 8)
        state.offset += 12
        if not node.rawComponentCheck(x, y, z) then return false end
        local value = node.construct(x, y, z)
        local nativeX, nativeY, nativeZ = value.X, value.Y, value.Z
        if not node.rawComponentCheck(nativeX, nativeY, nativeZ) then return false end
        if (nativeX == 0 and 1 / nativeX == -math.huge)
            or (nativeY == 0 and 1 / nativeY == -math.huge)
            or (nativeZ == 0 and 1 / nativeZ == -math.huge) then
            value = node.normalize(value)
            if value == nil then return false end
        end
        return true, value
    elseif shapeType == "CFrame" then
        local x = buffer.readf64(state.value, state.offset)
        local y = buffer.readf64(state.value, state.offset + 8)
        local z = buffer.readf64(state.value, state.offset + 16)
        local r00 = buffer.readf64(state.value, state.offset + 24)
        local r01 = buffer.readf64(state.value, state.offset + 32)
        local r02 = buffer.readf64(state.value, state.offset + 40)
        local r10 = buffer.readf64(state.value, state.offset + 48)
        local r11 = buffer.readf64(state.value, state.offset + 56)
        local r12 = buffer.readf64(state.value, state.offset + 64)
        local r20 = buffer.readf64(state.value, state.offset + 72)
        local r21 = buffer.readf64(state.value, state.offset + 80)
        local r22 = buffer.readf64(state.value, state.offset + 88)
        state.offset += 96
        if not node.rawComponentCheck(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22) then
            return false
        end
        local value = node.construct(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
        local rebuiltX, rebuiltY, rebuiltZ, rebuiltR00, rebuiltR01, rebuiltR02,
            rebuiltR10, rebuiltR11, rebuiltR12, rebuiltR20, rebuiltR21, rebuiltR22 = value:GetComponents()
        if x ~= rebuiltX or y ~= rebuiltY or z ~= rebuiltZ
            or r00 ~= rebuiltR00 or r01 ~= rebuiltR01 or r02 ~= rebuiltR02
            or r10 ~= rebuiltR10 or r11 ~= rebuiltR11 or r12 ~= rebuiltR12
            or r20 ~= rebuiltR20 or r21 ~= rebuiltR21 or r22 ~= rebuiltR22
            or (x == 0 and 1 / x ~= 1 / rebuiltX)
            or (y == 0 and 1 / y ~= 1 / rebuiltY)
            or (z == 0 and 1 / z ~= 1 / rebuiltZ)
            or (r00 == 0 and 1 / r00 ~= 1 / rebuiltR00)
            or (r01 == 0 and 1 / r01 ~= 1 / rebuiltR01)
            or (r02 == 0 and 1 / r02 ~= 1 / rebuiltR02)
            or (r10 == 0 and 1 / r10 ~= 1 / rebuiltR10)
            or (r11 == 0 and 1 / r11 ~= 1 / rebuiltR11)
            or (r12 == 0 and 1 / r12 ~= 1 / rebuiltR12)
            or (r20 == 0 and 1 / r20 ~= 1 / rebuiltR20)
            or (r21 == 0 and 1 / r21 ~= 1 / rebuiltR21)
            or (r22 == 0 and 1 / r22 ~= 1 / rebuiltR22) then
            return false
        end
        return true, value
    end

    local width = node.integerWidth
    if width ~= nil then
        local value = node.readInteger(state.value, state.offset)
        state.offset += width
        local normalized = node.normalize(value)
        if normalized == nil then return false end
        return true, normalized
    end
    return false
end

local function decodeReferenceNode(node, state)
    if not node.containsReferences then return decodeNode(node, state) end
    if not hasBytes(state, node.minimum) then return false end
    local shapeType = node.type
    if shapeType == "Instance" then
        local ordinal = buffer.readu8(state.value, state.offset)
        state.offset += 1
        if ordinal ~= state.nextReference or ordinal > state.referenceCount then return false end
        local value = state.references[ordinal]
        if not InstanceRefs.valid(value, node.className, state.context) then return false end
        state.nextReference += 1
        return true, value
    elseif shapeType == "optional" then
        local tag = buffer.readu8(state.value, state.offset)
        state.offset += 1
        if tag == 0 then return true, nil end
        if tag ~= 1 then return false end
        return decodeReferenceNode(node.value, state)
    elseif shapeType == "taggedUnion" then
        local ordinal = buffer.readu8(state.value, state.offset)
        state.offset += 1
        local variant = node.variants[ordinal + 1]
        if variant == nil then return false end
        local valid, value = decodeReferenceNode(variant.node, state)
        if not valid then return false end
        value[node.tag] = variant.label
        return true, value
    elseif shapeType == "struct" then
        local value = {}
        for _, field in node.fields do
            local valid, child = decodeReferenceNode(field.child, state)
            if not valid then return false end
            if child ~= nil then value[field.name] = child end
        end
        return true, value
    elseif shapeType == "array" then
        local count = LengthBounds.read(state, node.minimumLength, node.maximumLength, node.countBytes)
        if count == nil or count * node.element.minimum > state.length - state.offset then
            return false
        end
        local value = table.create(count)
        for index = 1, count do
            local valid, child = decodeReferenceNode(node.element, state)
            if not valid then return false end
            value[index] = child
        end
        return true, value
    elseif shapeType == "map" then
        local count = LengthBounds.read(state, node.minimumLength, node.maximumLength, node.countBytes)
        if count == nil
            or count * (node.key.minimum + node.value.minimum) > state.length - state.offset then
            return false
        end

        local value = {}
        for _ = 1, count do
            local validKey, key = decodeReferenceNode(node.key, state)
            if not validKey or rawget(value, key) ~= nil then return false end
            local validValue, child = decodeReferenceNode(node.value, state)
            if not validValue then return false end
            value[key] = child
        end
        return true, value
    end
    return false
end

local function writeNode(node, value, output, offset)
    local shapeType = node.type
    if node.native then
        return node.native.write(value, output, offset)
    elseif node.numeric then
        return node.numeric.write(value, output, offset)
    elseif shapeType == "buffer" then
        local length = buffer.len(value)
        local contentOffset = LengthBounds.write(output, offset, length, node.minimumBytes, node.countBytes)
        if length > 0 then buffer.copy(output, contentOffset, value, 0, length) end
        return contentOffset + length
    elseif shapeType == "optional" then
        if value == nil then
            buffer.writeu8(output, offset, 0)
            return offset + 1
        end
        buffer.writeu8(output, offset, 1)
        return writeNode(node.value, value, output, offset + 1)
    elseif shapeType == "taggedUnion" then
        local variant = node.byTag[value[node.tag]]
        buffer.writeu8(output, offset, variant.ordinal)
        return writeNode(variant.node, value, output, offset + 1)
    elseif shapeType == "struct" then
        for _, field in node.fields do
            offset = writeNode(field.child, value[field.name], output, offset)
        end
        return offset
    elseif shapeType == "array" or shapeType == "set" then
        if shapeType == "array" then
            local count = #value
            offset = LengthBounds.write(output, offset, count, node.minimumLength, node.countBytes)
            for index = 1, count do
                offset = writeNode(node.element, value[index], output, offset)
            end
            return offset
        end

        local countOffset = offset
        offset += node.countBytes
        local count = 0
        for element in value do
            count += 1
            offset = writeNode(node.element, element, output, offset)
        end
        LengthBounds.write(output, countOffset, count, node.minimumLength, node.countBytes)
        return offset
    elseif shapeType == "map" then
        local countOffset = offset
        offset += node.countBytes
        local count = 0
        for key, entry in value do
            count += 1
            offset = writeNode(node.key, key, output, offset)
            offset = writeNode(node.value, entry, output, offset)
        end
        LengthBounds.write(output, countOffset, count, node.minimumLength, node.countBytes)
        return offset
    elseif shapeType == "enum" then
        buffer.writeu8(output, offset, node.ordinals[value])
        return offset + 1
    elseif shapeType == "boolean" then
        buffer.writeu8(output, offset, if value then 1 else 0)
        return offset + 1
    elseif shapeType == "string" then
        local length = #value
        local contentOffset = LengthBounds.write(output, offset, length, node.minimumStringBytes, node.countBytes)
        buffer.writestring(output, contentOffset, value, length)
        return contentOffset + length
    elseif shapeType == "f32" then
        buffer.writef32(output, offset, value)
        return offset + 4
    elseif shapeType == "Color3" then
        buffer.writef32(output, offset, value.R)
        buffer.writef32(output, offset + 4, value.G)
        buffer.writef32(output, offset + 8, value.B)
        return offset + 12
    elseif shapeType == "Vector2F32" then
        buffer.writef32(output, offset, value.X)
        buffer.writef32(output, offset + 4, value.Y)
        return offset + 8
    elseif shapeType == "Vector3F32" then
        buffer.writef32(output, offset, value.X)
        buffer.writef32(output, offset + 4, value.Y)
        buffer.writef32(output, offset + 8, value.Z)
        return offset + 12
    elseif shapeType == "CFrame" then
        local x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 = value:GetComponents()
        buffer.writef64(output, offset, x)
        buffer.writef64(output, offset + 8, y)
        buffer.writef64(output, offset + 16, z)
        buffer.writef64(output, offset + 24, r00)
        buffer.writef64(output, offset + 32, r01)
        buffer.writef64(output, offset + 40, r02)
        buffer.writef64(output, offset + 48, r10)
        buffer.writef64(output, offset + 56, r11)
        buffer.writef64(output, offset + 64, r12)
        buffer.writef64(output, offset + 72, r20)
        buffer.writef64(output, offset + 80, r21)
        buffer.writef64(output, offset + 88, r22)
        return offset + 96
    end

    local width = node.integerWidth
    if width ~= nil then
        node.writeInteger(output, offset, value)
        return offset + width
    end
    return offset
end

local function compileFixedRecordLayout(node)
    if node == nil or node.type ~= "array" or node.element.type ~= "struct" or #node.element.fields == 0 then
        return nil
    end
    local fields = table.create(#node.element.fields)
    local recordBytes = 0
    for index, field in node.element.fields do
        local child = field.child
        local width = child.integerWidth or (if child.type == "boolean" then 1 else nil)
        if width == nil then return nil end
        fields[index] = { name = field.name, normalize = child.normalize, offset = recordBytes,
            write = child.writeInteger, read = child.readInteger }
        recordBytes += width
    end
    return fields, recordBytes
end

local function compileFixedRecordArray(node, prefix, eventId, maximumBufferBytes)
    local fields, recordBytes = compileFixedRecordLayout(node)
    if fields == nil then return nil end
    local fieldCount = #fields
    local arity = if prefix then 2 else 1
    return function(...)
        if select("#", ...) ~= arity then return nil end
        local input, items = ...
        local prefixValue, prefixBytes = nil, 0
        if prefix then
            local valid, value, bytes = normalizeNode(prefix, input)
            if not valid then return nil end
            prefixValue, prefixBytes = value, bytes
        else
            items = input
        end
        local count = denseArrayCount(node, items)
        if count == nil then return nil end
        local size = 3 + prefixBytes + node.countBytes + count * recordBytes
        if size > maximumBufferBytes then return nil end

        local output = buffer.create(size)
        buffer.writeu8(output, 0, FORMAT_VERSION)
        buffer.writeu16(output, 1, eventId)
        if prefix and writeNode(prefix, prefixValue, output, 3) ~= 3 + prefixBytes then return nil end
        local offset = LengthBounds.write(output, 3 + prefixBytes, count, node.minimumLength, node.countBytes)
        for index = 1, count do
            local record = rawget(items, index)
            if type(record) ~= "table" or getmetatable(record) ~= nil then return nil end
            -- All fields are required, so a matching key count rules out extras after field validation.
            local keys = 0
            for _ in record do
                keys += 1
                if keys > fieldCount then return nil end
            end
            if keys ~= fieldCount then return nil end
            for _, field in fields do
                local value = field.normalize(rawget(record, field.name))
                if value == nil then return nil end
                local fieldOffset, write = offset + field.offset, field.write
                if write then
                    write(output, fieldOffset, value)
                else
                    buffer.writeu8(output, fieldOffset, if value then 1 else 0)
                end
            end
            offset += recordBytes
        end
        return true, output
    end
end

local function compileFixedRecordReader(node)
    local fields, recordBytes = compileFixedRecordLayout(node)
    if fields == nil then return decodeNode end

    return function(array, state)
        local count = LengthBounds.read(state, array.minimumLength, array.maximumLength, array.countBytes)
        local offset = state.offset
        -- This array is the last field, so its proven span bounds every read below.
        if count == nil or count * recordBytes ~= state.length - offset then return false end
        if count == 0 then return true, {} end

        local input = state.value
        local records = table.create(count)
        for index = 1, count do
            local record = {}
            for _, field in fields do
                local fieldOffset, read = offset + field.offset, field.read
                if read then
                    local value = field.normalize(read(input, fieldOffset))
                    if value == nil then return false end
                    record[field.name] = value
                else
                    local flag = buffer.readu8(input, fieldOffset)
                    if flag > 1 then return false end
                    record[field.name] = flag == 1
                end
            end
            records[index] = record
            offset += recordBytes
        end
        state.offset = offset
        return true, records
    end
end

local function writeReferenceNode(node, value, output, offset, state)
    if not node.containsReferences then return writeNode(node, value, output, offset) end
    local shapeType = node.type
    if shapeType == "Instance" then
        state.referenceCount += 1
        buffer.writeu8(output, offset, state.referenceCount)
        state.references[state.referenceCount] = value
        return offset + 1
    elseif shapeType == "optional" then
        if value == nil then
            buffer.writeu8(output, offset, 0)
            return offset + 1
        end
        buffer.writeu8(output, offset, 1)
        return writeReferenceNode(node.value, value, output, offset + 1, state)
    elseif shapeType == "taggedUnion" then
        local variant = node.byTag[value[node.tag]]
        buffer.writeu8(output, offset, variant.ordinal)
        return writeReferenceNode(variant.node, value, output, offset + 1, state)
    elseif shapeType == "struct" then
        for _, field in node.fields do
            offset = writeReferenceNode(field.child, value[field.name], output, offset, state)
        end
        return offset
    elseif shapeType == "array" then
        local count = #value
        offset = LengthBounds.write(output, offset, count, node.minimumLength, node.countBytes)
        for index = 1, count do
            offset = writeReferenceNode(node.element, value[index], output, offset, state)
        end
        return offset
    elseif shapeType == "map" then
        local countOffset = offset
        offset += node.countBytes
        local count, key = 0, next(value)
        while key ~= nil do
            count += 1
            offset = writeReferenceNode(node.key, key, output, offset, state)
            offset = writeReferenceNode(node.value, rawget(value, key), output, offset, state)
            key = next(value, key)
        end
        LengthBounds.write(output, countOffset, count, node.minimumLength, node.countBytes)
        return offset
    end
    return offset
end

local function compileReferences(event, mode, compileScalar, context)
    if event.delivery ~= "Reliable" and event.delivery ~= "Unreliable"
        or type(event.maximumReferences) ~= "number"
        or event.maximumReferences % 1 ~= 0
        or event.maximumReferences < 0
        or event.maximumReferences > InstanceRefs.MAXIMUM_REFERENCES then
        return function(...) return nil end
    end

    local fields = event.fields
    local nodes = table.create(#fields)
    for index, field in fields do nodes[index] = compileNode(field, mode, compileScalar) end
    local eventId = event.id
    local maximumTotalBytes = if event.delivery == "Unreliable"
        then UNRELIABLE_MAXIMUM_BYTES else RELIABLE_MAXIMUM_BYTES
    local maximumBufferBytes = math.min(maximumTotalBytes, event.maximumEncodedBytes)
    local maximumReferences = event.maximumReferences

    if mode == "encode" or mode == "validate" then
        return function(...)
            if select("#", ...) ~= #nodes then return nil end
            local inputs = table.pack(...)
            local state = { context = context, maximumReferences = maximumReferences, referenceCount = 0 }
            local size = InstanceRefs.HEADER_BYTES
            for index, node in nodes do
                local valid, value, bytes = normalizeReferenceNode(node, inputs[index], state)
                if not valid then return nil end
                inputs[index] = value
                size += bytes
            end

            local referenceCount = state.referenceCount
            if referenceCount > maximumReferences
                or size > maximumBufferBytes
                or size + referenceCount * InstanceRefs.REFERENCE_BYTES > maximumTotalBytes then
                return nil
            end
            if mode == "validate" then return true, table.unpack(inputs, 1, #nodes) end

            local output = buffer.create(size)
            buffer.writeu8(output, 0, InstanceRefs.FORMAT)
            buffer.writeu16(output, 1, eventId)
            buffer.writeu8(output, 3, referenceCount)
            local writeState = { referenceCount = 0, references = table.create(referenceCount) }
            local offset = InstanceRefs.HEADER_BYTES
            for index, node in nodes do
                offset = writeReferenceNode(node, inputs[index], output, offset, writeState)
            end
            if offset ~= size or writeState.referenceCount ~= referenceCount then return nil end
            return true, output, table.unpack(writeState.references, 1, referenceCount)
        end
    elseif mode == "decode" then
        local minimumEncodedBytes = event.minimumEncodedBytes

        local function decode(...)
            local argumentCount = select("#", ...)
            if argumentCount < 1 or argumentCount > InstanceRefs.MAXIMUM_REFERENCES + 1 then return nil end
            local value = ...
            if typeof(value) ~= "buffer" then return nil end
            local length = buffer.len(value)
            if length < minimumEncodedBytes or length > maximumBufferBytes
                or length < InstanceRefs.HEADER_BYTES then return nil end
            if buffer.readu8(value, 0) ~= InstanceRefs.FORMAT or buffer.readu16(value, 1) ~= eventId then
                return nil
            end
            local referenceCount = buffer.readu8(value, 3)
            if referenceCount > maximumReferences or referenceCount > InstanceRefs.MAXIMUM_REFERENCES
                or argumentCount ~= referenceCount + 1
                or length + referenceCount * InstanceRefs.REFERENCE_BYTES > maximumTotalBytes then return nil end

            for index = 1, referenceCount do
                if not InstanceRefs.valid(select(index + 1, ...), "Instance", context) then return nil end
            end
            local references = table.create(referenceCount)
            for index = 1, referenceCount do references[index] = select(index + 1, ...) end

            local state = { value = value, length = length, offset = InstanceRefs.HEADER_BYTES,
                context = context, references = references, referenceCount = referenceCount, nextReference = 1 }
            local outputs = table.create(#nodes)
            for index, node in nodes do
                local valid, decoded = decodeReferenceNode(node, state)
                if not valid then return nil end
                outputs[index] = decoded
            end
            if state.offset ~= length or state.nextReference ~= referenceCount + 1 then return nil end
            return true, table.unpack(outputs, 1, #nodes)
        end

        return function(...)
            return finish(pcall(decode, ...))
        end
    end
    return function(...) return nil end
end

local function compile(event, mode, compileScalar, context)
    if event.bitPacking == true then
        return BitPacking.compile(event, mode, compileScalar, context, {
            finish = finish,
            compileNode = function(shape) return compileNode(shape, mode, compileScalar) end,
            normalizeNode = normalizeNode,
            normalizeReferenceNode = normalizeReferenceNode,
            decodeNode = decodeNode,
            decodeReferenceNode = decodeReferenceNode,
            writeNode = writeNode,
            writeReferenceNode = writeReferenceNode,
            validReference = InstanceRefs.valid,
            referenceFormat = InstanceRefs.FORMAT,
            referenceHeaderBytes = InstanceRefs.HEADER_BYTES,
            referenceBytes = InstanceRefs.REFERENCE_BYTES,
            maximumReferences = InstanceRefs.MAXIMUM_REFERENCES,
        })
    end
    if event.hasReferences then
        if mode == nil then mode = "validate" end
        return compileReferences(event, mode, compileScalar, context)
    end
    if mode == "encode" or mode == "validate" then
        local fields = event.fields
        local nodes = table.create(#fields)
        for index, field in fields do nodes[index] = compileNode(field, mode, compileScalar) end
        local twoNodes = #nodes == 2
        local singleNode = if #nodes == 1 then nodes[1] else nil
        local firstNode, secondNode = nodes[1], nodes[2]
        local eventId, maximumBufferBytes
        if mode == "encode" then
            eventId = event.id
            maximumBufferBytes = math.min(
                if event.delivery == "Unreliable" then UNRELIABLE_MAXIMUM_BYTES else RELIABLE_MAXIMUM_BYTES,
                event.maximumEncodedBytes)
            local encode = compileFixedRecordArray(if twoNodes then secondNode else singleNode,
                if twoNodes then firstNode else nil, eventId, maximumBufferBytes)
            if encode ~= nil then return encode end
        end
        if singleNode ~= nil then
            return function(...)
                if select("#", ...) ~= 1 then return nil end
                local input = ...
                local valid, value, bytes = normalizeNode(singleNode, input)
                if not valid then return nil end
                if mode == "validate" then return true, value end
                local size = 3 + bytes
                if size > maximumBufferBytes then return nil end

                local output = buffer.create(size)
                buffer.writeu8(output, 0, FORMAT_VERSION)
                buffer.writeu16(output, 1, eventId)
                local offset = writeNode(singleNode, value, output, 3)
                if offset ~= size then return nil end
                return true, output
            end
        end
        if twoNodes then
            return function(...)
                if select("#", ...) ~= 2 then return nil end
                local input1, input2 = ...
                local valid1, value1, bytes1 = normalizeNode(firstNode, input1)
                if not valid1 then return nil end
                local valid2, value2, bytes2 = normalizeNode(secondNode, input2)
                if not valid2 then return nil end
                if mode == "validate" then return true, value1, value2 end

                local size = 3 + bytes1 + bytes2
                if size > maximumBufferBytes then return nil end
                local output = buffer.create(size)
                buffer.writeu8(output, 0, FORMAT_VERSION)
                buffer.writeu16(output, 1, eventId)
                local offset = writeNode(firstNode, value1, output, 3)
                offset = writeNode(secondNode, value2, output, offset)
                if offset ~= size then return nil end
                return true, output
            end
        end

        return function(...)
            if select("#", ...) ~= #nodes then return nil end
            local inputs = table.pack(...)
            local size = 3
            for index, node in nodes do
                local valid, value, bytes = normalizeNode(node, inputs[index])
                if not valid then return nil end
                inputs[index] = value
                size += bytes
            end
            if mode == "validate" then
                return true, table.unpack(inputs, 1, #nodes)
            end
            if size > maximumBufferBytes then return nil end

            local output = buffer.create(size)
            buffer.writeu8(output, 0, FORMAT_VERSION)
            buffer.writeu16(output, 1, eventId)
            local offset = 3
            for index, node in nodes do
                offset = writeNode(node, inputs[index], output, offset)
            end
            if offset ~= size then return nil end
            return true, output
        end
    elseif mode == "decode" then
        local fields = event.fields
        local nodes = table.create(#fields)
        for index, field in fields do nodes[index] = compileNode(field, mode, compileScalar) end
        local twoNodes = #nodes == 2
        local singleNode = if #nodes == 1 then nodes[1] else nil
        local firstNode, secondNode = nodes[1], nodes[2]
        local readLast = compileFixedRecordReader(if twoNodes then secondNode else singleNode)
        local eventId = event.id
        local minimumEncodedBytes = event.minimumEncodedBytes
        local maximumBufferBytes = math.min(
            if event.delivery == "Unreliable" then UNRELIABLE_MAXIMUM_BYTES else RELIABLE_MAXIMUM_BYTES,
            event.maximumEncodedBytes)

        local function decode(value)
            if typeof(value) ~= "buffer" then return nil end
            local length = buffer.len(value)
            if length < minimumEncodedBytes or length > maximumBufferBytes or length < 3 then return nil end
            if buffer.readu8(value, 0) ~= FORMAT_VERSION or buffer.readu16(value, 1) ~= eventId then
                return nil
            end

            local state = { value = value, length = length, offset = 3 }
            if singleNode ~= nil then
                local valid, decoded = readLast(singleNode, state)
                if not valid or state.offset ~= length then return nil end
                return true, decoded
            end
            if twoNodes then
                local valid1, decoded1 = decodeNode(firstNode, state)
                if not valid1 then return nil end
                local valid2, decoded2 = readLast(secondNode, state)
                if not valid2 or state.offset ~= length then return nil end
                return true, decoded1, decoded2
            end

            local outputs = table.create(#nodes)
            for index, node in nodes do
                local valid, decoded = decodeNode(node, state)
                if not valid then return nil end
                outputs[index] = decoded
            end
            if state.offset ~= length then return nil end
            return true, table.unpack(outputs, 1, #nodes)
        end

        return function(...)
            if select("#", ...) ~= 1 then return nil end
            return finish(pcall(decode, ...))
        end
    end
    return function(...) return nil end
end

return table.freeze({ compile = compile })
