local Definition = require(if script then script.Parent.Parent.Definition else "../Definition")
local RpcFrame = require(if script then script.Parent.RpcFrame else "./RpcFrame")

local REPLAY_WINDOW = 64

local function disconnect(listeners, methodId, listener)
	if listeners[methodId] ~= listener then return end
	listeners[methodId] = nil
	listener.active = false
	listener.handler = nil
end

local function connect(listeners, methodId, handler, contextTimeoutSeconds)
	if type(handler) ~= "function" then return nil, Definition.error("InvalidHandler") end
	if listeners[methodId] ~= nil then return nil, Definition.error("AlreadyConnected") end
	local listener = { active = true, handler = handler, contextTimeoutSeconds = contextTimeoutSeconds }
	listeners[methodId] = listener
	return table.freeze({ Disconnect = function()
		disconnect(listeners, methodId, listener)
	end }), nil
end

local function clearListeners(listeners)
	for methodId, listener in listeners do
		disconnect(listeners, methodId, listener)
	end
end

local function new()
	return {
		active = {},
		guids = table.create(REPLAY_WINDOW),
		callIds = table.create(REPLAY_WINDOW),
		cursor = 1,
	}
end

local function inspect(receiver, header)
	-- At most eight handlers can be active. Their identities may outlive the recent ring.
	local concurrent = 0
	for active in receiver.active do
		if active.sessionGuid == header.sessionGuid and active.callId == header.callId then return true end
		if active.methodId == header.methodId then concurrent += 1 end
	end
	for index = 1, #receiver.guids do
		if receiver.guids[index] == header.sessionGuid and receiver.callIds[index] == header.callId then
			return true
		end
	end
	return false, concurrent
end

local function remember(receiver, header, dispatched)
	local cursor = receiver.cursor
	receiver.guids[cursor] = header.sessionGuid
	receiver.callIds[cursor] = header.callId
	receiver.cursor = if cursor == REPLAY_WINDOW then 1 else cursor + 1
	if dispatched then receiver.active[header] = true end
end

local function release(receiver, header)
	if receiver == nil or not receiver.active[header] then return false end
	receiver.active[header] = nil
	return true
end

-- Admission and live Instance scope checks precede body allocation on both sides.
local function decode(request, decodeRequest, packet, header, ...)
	local body = RpcFrame.readBody(packet, header, request.minimumEncodedBytes, request.maximumEncodedBytes,
		request.maximumAdmissionBytes, request.maximumReferences, select("#", ...))
	if body == nil then return nil end
	local decoded = table.pack(decodeRequest(body, ...))
	return if decoded[1] == true then decoded else nil
end

local function encodedResponse(valid, ...)
	if valid == true then return 2, ... end
	return 4
end

local function response(encodeResponse, invocation)
	if not invocation[1] then return 3 end
	if invocation.n ~= 2 then return 4 end
	return encodedResponse(encodeResponse(invocation[2]))
end

return table.freeze({
	connect = connect, clearListeners = clearListeners,
	new = new, inspect = inspect, remember = remember, release = release,
	decode = decode, response = response,
})
