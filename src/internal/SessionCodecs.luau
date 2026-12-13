local OrderedFrame = require(if script then script.Parent.OrderedFrame else "./OrderedFrame")

local function withTimestamp(encode, sampleTime)
	return function(...)
		local serverTime = sampleTime()
		if serverTime == nil then return nil end
		return encode(serverTime, ...)
	end
end

local function compile(compiled, outgoing, compileFrame, referenceContext, sampleTime)
	local validators, encoders, decoders = {}, {}, {}
	for name, event in compiled.events do
		local sending = event.direction == outgoing
		local mode = if sending then "encode" else "decode"
		local timestamped = sending and event.timestampWindow ~= nil
		local queuedCodec
		if event.queue ~= nil then
			local queued = compiled.queuedById[event.id]
			queuedCodec = compileFrame(queued, mode, referenceContext)
			if sending then
				if timestamped then queuedCodec = withTimestamp(queuedCodec, sampleTime) end
				encoders[name] = {
					id = queued.id,
					delivery = queued.delivery,
					queue = queued.queue,
					hasReferences = queued.hasReferences == true,
					encode = queuedCodec,
				}
			else
				decoders[event.id] = queuedCodec
			end
		end
		-- Native immediate sends keep tuple validation even when their queue uses an encoded body.
		if event.usesCodec and queuedCodec ~= nil then
			validators[name] = queuedCodec
		else
			local schema = if event.ordered then OrderedFrame.codecEvent(event) else event
			local validate = compileFrame(schema, if event.usesCodec then mode else nil, referenceContext)
			validators[name] = if timestamped then withTimestamp(validate, sampleTime) else validate
		end
	end

	local requests = {}
	local hasIncoming, hasOutgoing, hasRefusals = false, false, false
	for _, method in compiled.requests do
		if (method.direction or "ClientToServer") == outgoing then
			hasOutgoing = true
			requests[method.id] = {
				encodeRequest = compileFrame(method.request, "encode", referenceContext),
				decodeResponse = compileFrame(method.response, "decode", referenceContext),
			}
		else
			hasIncoming = true
			if method.refusals == true then hasRefusals = true end
			requests[method.id] = {
				decodeRequest = compileFrame(method.request, "decode", referenceContext),
				encodeResponse = compileFrame(method.response, "encode", referenceContext),
			}
		end
	end
	return {
		validators = validators,
		encoders = encoders,
		decoders = decoders,
		requests = requests,
		hasIncomingRequests = hasIncoming,
		hasOutgoingRequests = hasOutgoing,
		hasRefusalMethods = hasRefusals,
	}
end

return table.freeze({ compile = compile })
