--!strict

-- Keep each message below the line limit observed in Studio's client logs.
local CHUNK_BYTES = 256
local MAX_BYTES = 16 * 1024 * 1024
local MAX_LOG_BYTES = 48 * 1024 * 1024
local MAX_CAPTURE_REPORTS = 256
local SEND_STAGES = { "send.validate-encode", "send.check-transport", "send.fire-server", "send.handoff" }
local RECEIVE_STAGES = { "receive.total", "receive.validate-decode", "receive.dispatch" }

-- A frame may contain only a prefix of the burst, or have its markers on different threads.
local function matchedTransport(report: any, stages: {string}, probe: string, sendsPerFrame: number): any
	local matched, childMs, parentMs = 0, 0, 0
	if report.status == "observed" and sendsPerFrame > 0 and sendsPerFrame % 1 == 0 then
		for _, frame in report.frames or {} do
			for thread, roots in (frame.rootCoverage and frame.rootCoverage.threads) or {} do
				local expected = roots * sendsPerFrame
				if expected <= 0 then continue end
				local complete = true
				for _, name in stages do
					local totals = frame.stageTotals and frame.stageTotals[name]
					local entry = totals and totals.threadTotals and totals.threadTotals[thread]
					if not entry or entry.pairCount ~= expected then
						complete = false
						break
					end
				end
				if not complete then continue end
				local child = frame.stageTotals[probe].threadTotals[thread].totalDurationMs
				local parent = frame.stageTotals["send.check-transport"].threadTotals[thread].totalDurationMs
				if not (type(child) == "number" and type(parent) == "number"
					and child >= 0 and parent >= 0 and parent < math.huge and child <= parent + 1e-7) then
					return { stage = probe, status = "inconsistent-durations", scopeNestingVerified = false }
				end
				matched += expected
				childMs += child
				parentMs += parent
			end
		end
	end
	return {
		stage = probe, matchedSends = matched, scopeNestingVerified = false,
		status = if matched > 0 then "observed" else "no-matched-sends",
		meanDurationMs = if matched > 0 then childMs / matched else nil,
		parentMeanDurationMs = if matched > 0 then parentMs / matched else nil,
		durationRatio = if parentMs > 0 then childMs / parentMs else nil,
	}
end

local function captureQuality(rows: any, captureRequested: boolean?, transportProbe: string?): any
	local result = { status = "not-requested", requested = captureRequested == true, truncated = false,
		transportProbe = transportProbe, captures = {} }
	if type(rows) ~= "table" then
		if captureRequested == true then
			result.status = "incomplete"
			for _, side in { "client", "server" } do
				result.captures[#result.captures + 1] = { side = side, status = "unavailable", scanState = "unavailable" }
			end
		end
		return result
	end
	local requested, incomplete, partial = captureRequested == true, false, false
	local function append(capture: any)
		if #result.captures < MAX_CAPTURE_REPORTS then
			result.captures[#result.captures + 1] = capture
		else
			result.truncated = true
		end
	end
	for _, row in rows do
		if type(row) ~= "table" or row.profile ~= "receive-callback+libmp-cpu"
			or type(row.rounds) ~= "table" then continue end
		requested = true
		for roundIndex, round in row.rounds do
			if type(round) ~= "table" then continue end
			for _, side in { "client", "server" } do
				local field = if side == "client" then "cpuCapture" else "receiverCpuCapture"
				local report = round[field]
				if type(report) ~= "table" then
					incomplete = true
					append({ caseId = row.caseId, adapterId = row.adapterId, round = roundIndex,
						side = side, status = "missing", scanState = "unavailable" })
					continue
				end
				local expectedStagePairs = if type(round.sent) == "number" then round.sent else 0
				local expectedRootPairs = if side == "client" and type(round.frameSamples) == "table"
					then #round.frameSamples else expectedStagePairs
				local capture = {
					caseId = row.caseId, adapterId = row.adapterId, round = roundIndex,
					side = report.side or side, status = report.status or "unknown",
					reason = report.reason or "", scanState = if type(report.scan) == "table"
						then report.scan.state or "unknown" else "unavailable",
					scanSteps = if type(report.scan) == "table" then report.scan.stepCalls or 0 else 0,
					rootPairCount = report.pairCount or 0, expectedRootPairCount = expectedRootPairs,
					rootPairsCapped = type(report.scan) == "table" and report.scan.pairsCapped == true,
					stages = {},
				}
				local expectedStages = if row.adapterId == "relay-reliable"
					then if side == "client" then SEND_STAGES else RECEIVE_STAGES else {}
				local overCount = capture.rootPairCount > expectedRootPairs
				if overCount then
					capture.rootCountStatus = "over-count"
				elseif capture.rootPairCount < expectedRootPairs then
					partial = true
				end
				local probeStage = if transportProbe and expectedStages == SEND_STAGES
					then "transport." .. transportProbe else nil
				if probeStage then
					expectedStages = table.clone(SEND_STAGES)
					table.insert(expectedStages, probeStage)
				end
				local byName = {}
				for _, stage in report.stages or {} do
					if type(stage) == "table" then byName[stage.name] = stage end
				end
				for _, name in expectedStages do
					local stage = byName[name]
					local pairs = if stage then stage.pairCount or 0 else 0
					local stageStatus = if stage == nil then "unreported"
						elseif pairs > expectedStagePairs then "over-count"
						elseif pairs == 0 then "zero-observed"
						elseif pairs < expectedStagePairs then "partial" else "observed"
					if stage == nil then incomplete = true end
					if stageStatus == "over-count" then overCount = true end
					if stageStatus == "zero-observed" or stageStatus == "partial" then partial = true end
					capture.stages[#capture.stages + 1] = {
						name = name, pairCount = pairs, expectedPairCount = expectedStagePairs,
						coverage = if expectedStagePairs > 0 then pairs / expectedStagePairs else nil,
						meanDurationMs = if stage and pairs > 0 then (stage.totalDurationMs or 0) / pairs else nil,
						maxDurationMs = if stage then stage.maxDurationMs else nil,
						status = stageStatus,
					}
				end
				if overCount then incomplete = true end
				if probeStage then
					local perFrame = if type(round.frameSamples) == "table" and expectedRootPairs > 0
						then expectedStagePairs / expectedRootPairs else 0
					local matched = if overCount then { stage = probeStage, status = "over-count", scopeNestingVerified = false }
						else matchedTransport(report, expectedStages, probeStage, perFrame)
					capture.matchedTransport = matched
					if matched.status == "inconsistent-durations" then incomplete = true end
					if matched.status == "no-matched-sends" then partial = true end
				end
				if capture.status ~= "observed" then incomplete = true end
				if capture.scanState ~= "complete" then partial = true end
				append(capture)
			end
		end
	end
	if requested and #result.captures == 0 then
		incomplete = true
		for _, side in { "client", "server" } do
			append({ side = side, status = "unavailable", scanState = "unavailable" })
		end
	end
	result.requested = requested
	if requested then
		result.status = if incomplete or result.truncated then "incomplete" else if partial then "partial" else "observed"
	end
	return result
end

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
	emitterSource = emitterSource, collect = collect, sessionLogStatus = sessionLogStatus,
	captureQuality = captureQuality, MAX_LOG_BYTES = MAX_LOG_BYTES,
})
