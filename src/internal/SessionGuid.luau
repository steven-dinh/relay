--!strict

local BYTES = 36

local function canonical(value: string | buffer, offset: number): boolean
	for index = 0, BYTES - 1 do
		local byte = if type(value) == "string" then string.byte(value, index + 1)
			else buffer.readu8(value, offset + index)
		if index == 8 or index == 13 or index == 18 or index == 23 then
			if byte ~= 45 then return false end
		elseif not ((byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)) then
			return false
		end
	end
	return true
end

local function valid(value: unknown): boolean
	return type(value) == "string" and #value == BYTES and canonical(value, 0)
end

local function validAt(packet: buffer, offset: number): boolean
	return offset >= 0 and offset + BYTES <= buffer.len(packet) and canonical(packet, offset)
end

-- Normalize only IDs produced by the engine. Received bytes must already be canonical.
local function generate(dataModel: DataModel): string?
	local ok, value = pcall(function()
		return dataModel:GetService("HttpService"):GenerateGUID(false)
	end)
	if not ok or type(value) ~= "string" or #value ~= BYTES then return nil end
	local guid = string.lower(value)
	return if canonical(guid, 0) then guid else nil
end

return table.freeze({ BYTES = BYTES, generate = generate, valid = valid, validAt = validAt })
