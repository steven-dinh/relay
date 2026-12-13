local Limits = require(if script then script.Parent.ProtocolLimits else "./ProtocolLimits")
local BatchFrame = require(if script then script.Parent.BatchFrame else "./BatchFrame")
local Diagnostics = require(if script then script.Parent.Diagnostics else "./Diagnostics")

local function compile(compiled, decoders, diagnostics, count)
	local queued = compiled.queuedById

	-- The server charges the declared count before scanning and each resolved endpoint before decoding.
	local function scan(delivery, packet, kind, references)
		local limit = if delivery == "Reliable" then Limits.RELIABLE_BYTES else Limits.UNRELIABLE_BYTES
		local header, scanRows = BatchFrame.open(packet, limit, references)
		if header == nil or header.kind ~= kind then
			count("invalidPayload", nil, nil, delivery)
			return nil
		end
		if queued == nil then
			count("invalidEndpoint", nil, nil, delivery)
			return nil
		end

		local reason, rejectedId
		local rows, readBody = scanRows(function(id)
			local event = queued[id]
			if decoders[id] == nil then
				reason = "invalidEndpoint"
			elseif event.delivery ~= delivery then
				reason = "wrongChannel"
			elseif kind == 2 and event.queue ~= "State" then
				reason = "invalidEndpoint"
			else
				return event
			end
			rejectedId = id
			return nil
		end)
		if rows == nil then
			local endpointId = if rejectedId and diagnostics.active and diagnostics.reports ~= nil
				then Diagnostics.knownEndpointId(compiled, rejectedId) else nil
			count(reason or "invalidPayload", nil, endpointId, delivery)
			return nil
		end
		Diagnostics.recordReceivedRows(diagnostics, delivery, rows)
		return rows, readBody
	end

	local function decode(rows, readBody)
		local tuples = table.create(#rows)
		local hasTimestamps = false
		for index, row in rows do
			local event = row.event
			local body, references = readBody(index)
			local values
			if body ~= nil then
				local decodeBody = decoders[event.id]
				values = if references == nil then table.pack(decodeBody(body))
					else table.pack(decodeBody(body, table.unpack(references, 1, references.n)))
			end
			if values == nil or values[1] ~= true then
				count("invalidPayload", diagnostics.byId[event.id], event.id, event.delivery)
				return nil
			end
			tuples[index] = values
			if event.timestampWindow ~= nil then hasTimestamps = true end
		end
		return tuples, hasTimestamps
	end

	return { scan = scan, decode = decode }
end

return table.freeze({ compile = compile })
