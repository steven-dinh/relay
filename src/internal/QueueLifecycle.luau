local Definition = require(if script then script.Parent.Parent.Definition else "../Definition")

local MAXIMUM_INTERVAL = 0.1

local function creationError(state, interval)
	if state == "Destroyed" or state == "Disconnected" then return Definition.error(state) end
	if state ~= "Started" then return Definition.error("NotStarted") end
	if type(interval) ~= "number" or not (interval > 0 and interval <= MAXIMUM_INTERVAL) then
		return Definition.error("InvalidOptions")
	end
	return nil
end

local function cancelTimer(record, cancel)
	local timer = record.timer
	if timer == nil then return end
	record.timer = nil
	-- Callbacks already scheduled by the engine can outlive cancellation.
	record.timerGeneration += 1
	pcall(cancel, timer)
end

local function report(reliable, unreliable, logical, selected, remaining, expired, recipients)
	return table.freeze({
		reliableHandoffs = reliable,
		unreliableHandoffs = unreliable,
		logicalHandoffs = logical,
		selected = selected,
		remaining = remaining,
		expired = expired or 0,
		recipients = recipients,
	})
end

local function result(ok, problem, finalReport)
	return table.freeze({ ok = ok, error = problem, report = finalReport })
end

return table.freeze({
	MAXIMUM_INTERVAL = MAXIMUM_INTERVAL,
	ZERO_REPORT = report(0, 0, 0, 0, 0),
	creationError = creationError,
	cancelTimer = cancelTimer,
	report = report,
	result = result,
})
