--!strict

-- Keep each message below the line limit observed in Studio's client logs.
local CHUNK_BYTES = 256
local MAX_BYTES = 16 * 1024 * 1024
local MAX_LOG_BYTES = 48 * 1024 * 1024

local function emitterSource(marker: string): string
	return string.format([[
local function emit(body)
	assert(#body > 0 and #body <= %d, "Quick archive body exceeds limit")
	local marker, chunkBytes = %q, %d
	local count = math.ceil(#body / chunkBytes)
	print(marker .. " BEGIN " .. #body .. " " .. count)
	for index = 1, count do
		local first = (index - 1) * chunkBytes + 1
		local chunk = string.sub(body, first, first + chunkBytes - 1)
		local hex = string.gsub(chunk, ".", function(byte) return string.format("%%02x", string.byte(byte)) end)
		print(marker .. " CHUNK " .. index .. " " .. hex)
	end
	print(marker .. " END " .. #body .. " " .. count)
end
]], MAX_BYTES, marker, CHUNK_BYTES)
end

local function collect(log: string, marker: string): string?
	assert(#log <= MAX_LOG_BYTES, "Quick archive log exceeds limit")
	local bytes, count
	local chunks: { string } = {}
	local finished = false
	for line in string.gmatch(log, "[^\r\n]+") do
		local start = string.find(line, marker .. " ", 1, true)
		if start == nil then continue end
		local frame = string.sub(line, start + #marker + 1)
		local sizeText, countText = string.match(frame, "^BEGIN (%d+) (%d+)%s*$")
		if sizeText ~= nil then
			assert(bytes == nil, "repeated Quick archive header")
			bytes, count = tonumber(sizeText), tonumber(countText)
			assert(bytes and bytes > 0 and bytes <= MAX_BYTES and count == math.ceil(bytes / CHUNK_BYTES),
				"invalid Quick archive size")
		elseif string.sub(frame, 1, 6) == "CHUNK " then
			local index, hex = string.match(frame, "^CHUNK (%d+) ([0-9a-f]+)%s*$")
			assert(bytes and count and not finished and #chunks < count and tonumber(index) == #chunks + 1,
				"invalid Quick archive chunk order")
			local expected = math.min(CHUNK_BYTES, bytes - #chunks * CHUNK_BYTES)
			assert(hex and #hex == expected * 2, "truncated Quick archive chunk")
			chunks[#chunks + 1] = string.gsub(hex, "..", function(pair) return string.char(assert(tonumber(pair, 16))) end)
		elseif string.sub(frame, 1, 4) == "END " then
			assert(bytes and count and not finished and #chunks == count
				and frame == `END {bytes} {count}`, "incomplete Quick archive")
			finished = true
		end
	end
	if bytes == nil then return nil end
	assert(finished, "missing Quick archive end marker")
	return table.concat(chunks)
end

local function sessionLogStatus(log: string, marker: string): (boolean, boolean)
	return string.find(log, marker .. " SERVER", 1, true) ~= nil,
		string.find(log, "[Relay quick] FAILED; all results from this Play session are invalid.", 1, true) ~= nil
end

return table.freeze({
	emitterSource = emitterSource, collect = collect, sessionLogStatus = sessionLogStatus, MAX_LOG_BYTES = MAX_LOG_BYTES,
})
