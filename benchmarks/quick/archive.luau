local fs = require("@lune/fs")
local process = require("@lune/process")
local roblox = require("@lune/roblox")
local serde = require("@lune/serde")
local task = require("@lune/task")
local Host = require("../host/HostRuntime")
local Frames = require("./ArchiveFrames")
local Model = require("./Model")
local createExclusive = require("../host/BroadcastStudy").atomicCreateFile

local studio, source, directory, overrideCase = table.unpack(process.args)
assert(studio and source and directory, "expected Studio executable, built place, output directory and optional case override")
local function absolute(path)
	return if string.match(path, "^%a:[/\\]") or string.match(path, "^[/\\][/\\]")
		then path else process.cwd .. "/" .. path
end
studio, source, directory = absolute(studio), absolute(source), absolute(directory)
local stageOnly = process.env.RELAY_QUICK_STAGE_ONLY == "1"
assert(stageOnly or fs.isFile(studio), "Studio executable does not exist: " .. studio)
assert(fs.isDir(directory), "Quick archive output directory must already exist")
local function output(name, value) createExclusive(directory .. "/" .. name, value) end
local function json(value) return serde.encode("json", value, true) .. "\n" end
local token = Host.randomHex(16, process.os, process.exec)
local marker = "RELAY_QUICK_ARCHIVE_" .. token
local original = fs.readFile(source)
local model = roblox.deserializePlace(original)
local replicated = model:GetService("ReplicatedStorage")
local benchmark = replicated.RelayBenchmark
local transportProbe = benchmark.Quick:GetAttribute("TransportProbe")
if overrideCase then
	assert(transportProbe == nil or overrideCase == "state-burst-c2s",
		"a transport probe requires the State burst workload")
	local coreCases = Model.coreCases(benchmark.Quick.QuickCoreCases.Value)
	if #coreCases > 0 then
		assert(table.find(coreCases, overrideCase) ~= nil,
			"Quick archive case override is not included in the built category")
		benchmark.Quick.QuickCoreCases.Value = overrideCase
	end
	local config = benchmark.Quick.Config
	config.Source = "local config = table.clone((function()\n" .. config.Source .. "\nend)())\nconfig.caseId = "
		.. string.format("%q", overrideCase) .. "\nreturn table.freeze(config)\n"
end
local remote = roblox.Instance.new("RemoteEvent")
remote.Name = "QuickArchiveComplete"
remote.Parent = benchmark
local client = model:GetService("StarterPlayer").StarterPlayerScripts.RelayQuickClient
client.Source = Frames.emitterSource(marker) .. [[
local benchmark = game:GetService("ReplicatedStorage"):WaitForChild("RelayBenchmark")
local quick = benchmark:WaitForChild("Quick")
local remote = benchmark:WaitForChild("QuickArchiveComplete")
local ok, result = pcall(function()
	return require(quick.Session).run()
end)
local encoded = game:GetService("HttpService"):JSONEncode({studio=version(), ok=ok, result=if ok then result else tostring(result)})
emit(encoded)
remote:FireServer(ok)
]]
local server = roblox.Instance.new("Script")
server.Name = "QuickArchiveFinish"
server.Source = string.format([[
print(%q)
local benchmark = game:GetService("ReplicatedStorage"):WaitForChild("RelayBenchmark")
local remote = benchmark:WaitForChild("QuickArchiveComplete")
remote.OnServerEvent:Once(function(_, success)
	local complete = success == true and benchmark:GetAttribute("QuickStatus") == "Complete"
		and benchmark:GetAttribute("QuickFailure") == nil
	game:GetService("StudioTestService"):EndTest(if complete then "QuickArchiveComplete" else "QuickArchiveFailed")
end)
]], marker .. " SERVER")
server.Parent = model:GetService("ServerScriptService")
local launchPlace = directory .. "/launch.rbxlx"
local bootstrap = directory .. "/launch.luau"
local studioOutput = directory .. "/studio-output.log"
local solo = benchmark.Quick.ProfileCpu.Value
local mode = if solo then "StudioSoloPlay" else "StudioMultiplayerOneClient"
local execution = if solo then 'ExecutePlayModeAsync("RelayQuickArchive")'
	else 'ExecuteMultiplayerTestAsync(1, "RelayQuickArchive")'
local placed = roblox.serializePlace(model, true)
output("launch.rbxlx", placed)
-- On cold RunScript startup, Solo Play can return nil before the client starts.
-- The settling time is in the edit process, outside all benchmark windows.
output("launch.luau", string.format([[
%s
local result = game:GetService("StudioTestService"):%s
print(%q .. " FINISH " .. tostring(result) .. " " .. version())
]], if solo then "task.wait(8)" else "", execution, marker))
output("inputs.json", json({ mode=mode, sourcePlace=source, sourceSha256=serde.hash("sha256", original),
	launchSha256=serde.hash("sha256", placed), studioPath=studio, overrideCase=overrideCase, marker=marker }))

if stageOnly then return end
local studioLogs = process.env.LOCALAPPDATA .. "/Roblox/logs"
local oldLogs = {}

local lease = Host.openStudioLease()
local launched, child, status
local killRequested = false
local ok, why = pcall(function()
	Host.assertStudioIdle(process.os, process.exec)
	for _, name in fs.readDir(studioLogs) do oldLogs[name] = true end
	lease.beginLaunch()
	launched = true
	child = process.create(studio, Host.studioArguments(launchPlace, bootstrap, studioOutput))
	task.spawn(function() status = Host.childStatus(child) end)
	task.spawn(function() while child.stdout:read() do end end)
	task.spawn(function() while child.stderr:read() do end end)
	if not Host.confirmExit(function() return status end, os.clock, task.wait, 900) then
		killRequested = true
		Host.killChild(child)
		Host.confirmExit(function() return status end, os.clock, task.wait, 10)
		error("Quick diagnostic timed out")
	end
end)
if launched then
	assert(not killRequested and status ~= nil, "Studio ownership uncertain. Retained shared lease.")
	Host.assertStudioIdle(process.os, process.exec)
	lease.confirmTeardown(true, true, true)
end
if not ok or not status or not status.ok then
	lease.release()
	error(if ok then "Studio Quick archive child failed" else tostring(why), 0)
end

local raw, finish, studioVersion, frameError
local sawServerLog, sessionInvalidated = false, false
local collected, collectError = pcall(function()
	local logFiles = {}
	if fs.isFile(studioOutput) then logFiles["stdio"] = studioOutput end
	for _, name in fs.readDir(studioLogs) do
		if not oldLogs[name] and string.find(name, "_Studio_", 1, true) and string.match(name, "%.log$") then
			logFiles[name] = studioLogs .. "/" .. name
		end
	end
	for name, path in logFiles do
		local size = Host.outputFileSize(path, process.os, process.exec)
		if size > Frames.MAX_LOG_BYTES then continue end
		local body = fs.readFile(path)
		if string.find(body, marker, 1, true) then
			assert(#body == size, "Quick archive log changed while reading")
			local serverLog, invalidated = Frames.sessionLogStatus(body, marker)
			sawServerLog = sawServerLog or serverLog
			sessionInvalidated = sessionInvalidated or invalidated
			if name ~= "stdio" then output(name, body) end
			local parsed, result = pcall(Frames.collect, body, marker)
			if parsed and result ~= nil then
				assert(raw == nil or raw == result, "conflicting Quick archives")
				raw = result
			elseif not parsed then
				frameError = result
			end
			local terminal, version = string.match(body, marker .. " FINISH ([%w]+) ([%d%.]+)")
			if terminal ~= nil then
				assert(finish == nil or (finish == terminal and studioVersion == version), "conflicting Quick finish markers")
				finish, studioVersion = terminal, version
			end
		end
	end
end)
lease.release()
assert(collected, collectError)
assert(raw ~= nil, frameError or mode .. " emitted no Quick result")
output("quick-result.json", raw)
local result = serde.decode("json", raw)
local rowCount = if result.ok == true and type(result.result) == "table" then #result.result else 0
local captureQuality = Frames.captureQuality(if result.ok == true then result.result else nil, solo, transportProbe)
local successful = sawServerLog and not sessionInvalidated and finish == "QuickArchiveComplete"
	and result.studio == studioVersion and rowCount > 0
if successful then
	for _, row in result.result do
		if type(row) ~= "table" or type(row.validity) ~= "table" or row.validity.valid ~= true
			or type(row.rounds) ~= "table" or #row.rounds == 0 or (overrideCase and row.caseId ~= overrideCase)
		then
			successful = false
			break
		end
	end
end
output("receipt.json", json({ sha256=serde.hash("sha256", raw), bytes=#raw, studioVersion=result.studio,
	finish=finish, sessionInvalidated=sessionInvalidated, diagnosticOnly=true, successful=successful,
	deliverySuccessful=successful, captureQuality=captureQuality, rowCount=rowCount }))
assert(successful, if result.ok == true then "incomplete Quick archive receipt" else tostring(result.result))
print("PASS archived Quick diagnostic: " .. directory)
