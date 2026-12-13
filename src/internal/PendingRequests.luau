local Definition = require(if script then script.Parent.Parent.Definition else "../Definition")
local InstanceRefs = require(if script then script.Parent.InstanceRefs else "./InstanceRefs")
local RpcFrame = require(if script then script.Parent.RpcFrame else "./RpcFrame")

local RESPONSE_ERRORS = table.freeze({
	[3] = "HandlerFailure",
	[4] = "InvalidResponse",
	[5] = "OutboundRateLimited",
	[6] = "Busy",
	[7] = "NoListener",
	[8] = "EndpointRateLimited",
})

local function refusalKind(code)
	for kind = 6, 8 do
		if RESPONSE_ERRORS[kind] == code then return kind end
	end
	return nil
end

local function failure(code)
	return table.freeze({ ok = false, error = Definition.error(code) })
end

local function new(readClock, aggregate)
	return { byId = {}, byMethod = {}, count = 0, readClock = readClock, aggregate = aggregate }
end

-- Only the session commits this ID, after encoding and any outbound reservation succeed.
local function nextId(owner, method, timeoutSeconds, lastId)
	if type(timeoutSeconds) ~= "number" or not (timeoutSeconds > 0 and timeoutSeconds <= 60) then
		return nil, Definition.error("InvalidOptions")
	end
	if owner.count >= 8 or (owner.aggregate ~= nil and owner.aggregate.count >= 64)
		or (owner.byMethod[method.id] or 0) >= (method.concurrency or 1) then
		return nil, Definition.error("RequestLimit")
	end
	if lastId >= 4_294_967_295 then return nil, Definition.error("RequestIdExhausted") end
	return lastId + 1
end

local function encode(method, encodeRequest: (...any) -> (boolean?, buffer?, ...Instance), callId, sessionGuid, referenceContext, ...)
	local encoded = table.pack(encodeRequest(...))
	local body = encoded[2]
	if encoded[1] ~= true or typeof(body) ~= "buffer" then return nil end
	local referenceCount = encoded.n - 2
	local bytes = buffer.len(body) + referenceCount * RpcFrame.REFERENCE_BYTES
	if bytes > (method.request.maximumAdmissionBytes or RpcFrame.MAXIMUM_FRAME_BYTES - RpcFrame.ENVELOPE_BYTES)
		or not InstanceRefs.scopeArguments(referenceContext, table.unpack(encoded, 2, encoded.n)) then
		return nil
	end
	local packet = RpcFrame.wrap(1, method.id, callId, sessionGuid, body, false,
		method.envelopeVersion or 1, referenceCount)
	return packet, encoded, bytes
end

local function match(owner, header)
	local record = if owner ~= nil then owner.byId[header.callId] else nil
	if record ~= nil and record.methodId == header.methodId and record.sessionGuid == header.sessionGuid then
		return record
	end
	return nil
end

local function settle(record, result)
	local owner = record.owner
	if owner == nil or owner.byId[record.callId] ~= record then return false end
	owner.byId[record.callId] = nil
	owner.count -= 1
	if owner.aggregate ~= nil then owner.aggregate.count -= 1 end
	local remaining = owner.byMethod[record.methodId] - 1
	owner.byMethod[record.methodId] = if remaining > 0 then remaining else nil
	record.owner = nil
	record.result = result
	record.decodeResponse = nil
	local timer = record.timer
	record.timer = nil
	if timer ~= nil then pcall(task.cancel, timer) end
	local waiterToken, waiterThread = record.waiterToken, record.waiterThread
	if waiterToken ~= nil and waiterThread ~= nil then
		if coroutine.status(waiterThread) == "dead" then
			if record.waiterToken == waiterToken and record.waiterThread == waiterThread then
				record.waiterToken = nil
				record.waiterThread = nil
			end
		else
			task.defer(function()
				if record.waiterToken ~= waiterToken or record.waiterThread ~= waiterThread then return end
				local function clearWaiter()
					if record.waiterToken == waiterToken and record.waiterThread == waiterThread then
						record.waiterToken = nil
						record.waiterThread = nil
					end
				end
				local status = coroutine.status(waiterThread)
				if status == "dead" then
					clearWaiter()
				elseif status == "suspended" then
					task.spawn(waiterThread)
					if coroutine.status(waiterThread) == "dead" then clearWaiter() end
				end
			end)
		end
	end
	return true
end

local function fail(record, code)
	if record.result == nil then settle(record, failure(code)) end
end

local function rejectMalformed(owner, identity)
	if identity == nil then return end
	local record = match(owner, identity)
	if record == nil then return end
	fail(record, if owner.readClock() >= record.deadline then "RequestTimeout" else "InvalidResponse")
end

local function settleAll(owner, code)
	if owner == nil then return end
	for _, record in owner.byId do fail(record, code) end
end

local function decodeResponse(record, response, packet, header, referenceContext, ...)
	local referenceCount = select("#", ...)
	if referenceCount > 0 and not InstanceRefs.scopeArguments(referenceContext, packet, ...) then return false end
	local body = RpcFrame.readBody(packet, header, response.minimumEncodedBytes, response.maximumEncodedBytes,
		response.maximumAdmissionBytes, response.maximumReferences, referenceCount)
	if body == nil then return false end
	return record.decodeResponse(body, ...)
end

-- The session has verified the channel, method, version and pending identity.
local function receiveResponse(record, method, header, packet, referenceContext, count, validatedTraffic, ...)
	if record.owner.readClock() >= record.deadline then
		settle(record, failure("RequestTimeout"))
		return
	end
	if header.referencesValid ~= false then
		if header.kind == 2 then
			local valid, value = decodeResponse(record, method.response, packet, header, referenceContext, ...)
			if valid == true then
				validatedTraffic(method.id, "Reliable", header.admissionBytes or header.bodyBytes)
				if record.owner.readClock() >= record.deadline then
					settle(record, failure("RequestTimeout"))
				else
					settle(record, table.freeze({ ok = true, value = value }))
				end
				return
			end
		elseif header.kind <= 5 or method.refusals == true then
			validatedTraffic(method.id, "Reliable", 0)
			settle(record, failure(RESPONSE_ERRORS[header.kind]))
			return
		elseif method.direction ~= "ServerToClient" then
			-- Client callers ignore unsolicited refusals even on version 2.
			count("invalidPayload", nil, method.id, "Reliable")
			return
		end
	end
	count("invalidPayload", nil, method.id, "Reliable")
	if header.envelopeVersion == 2 then settle(record, failure("InvalidResponse")) end
end

local function await(record)
	if record.result ~= nil then return record.result end
	if record.waiterToken ~= nil then
		if record.waiterThread ~= nil and coroutine.status(record.waiterThread) ~= "dead" then
			return failure("AlreadyAwaiting")
		end
		record.waiterToken = nil
		record.waiterThread = nil
	end
	if not coroutine.isyieldable() then return failure("NotYieldable") end
	local token = {}
	local thread = coroutine.running()
	record.waiterToken = token
	record.waiterThread = thread
	while record.result == nil do
		if record.owner.readClock() >= record.deadline then
			settle(record, failure("RequestTimeout"))
			break
		end
		coroutine.yield()
	end
	if record.waiterToken == token then
		record.waiterToken = nil
		record.waiterThread = nil
	end
	return record.result
end

local function arm(record)
	record.timer = task.delay(record.deadline - record.owner.readClock(), function()
		if record.result ~= nil then return end
		record.timer = nil
		if record.owner.readClock() >= record.deadline then
			settle(record, failure("RequestTimeout"))
		else
			arm(record)
		end
	end)
end

local function register(owner, callId, methodId, sessionGuid, timeoutSeconds, decoder)
	local record = {
		owner = owner, callId = callId, methodId = methodId, sessionGuid = sessionGuid,
		deadline = owner.readClock() + timeoutSeconds, decodeResponse = decoder,
	}
	owner.byId[callId] = record
	owner.count += 1
	if owner.aggregate ~= nil then owner.aggregate.count += 1 end
	owner.byMethod[methodId] = (owner.byMethod[methodId] or 0) + 1
	arm(record)
	return record
end

local function handle(record)
	return table.freeze({
		Await = function() return await(record) end,
		Cancel = function() fail(record, "Cancelled") end,
	})
end

return table.freeze({
	new = new, nextId = nextId, encode = encode, register = register, match = match,
	fail = fail, settleAll = settleAll, handle = handle,
	refusalKind = refusalKind, receiveResponse = receiveResponse, rejectMalformed = rejectMalformed,
})
