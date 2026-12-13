--!strict

local fs = require("@lune/fs")
local serde = require("@lune/serde")

local ProfileSource = require("./ProfileSource")

local M = {}

local PROFILE_REQUIRE = 'local CallbackTiming = require(game:GetService("ReplicatedStorage"):WaitForChild("RelayBenchmark"):WaitForChild("Quick"):WaitForChild("CallbackTiming"))\n'
local TRANSPORT_PROBES = { descriptor = true, names = true, identity = true, empty = true }

local function slash(path: string): string
	return (string.gsub(path, "\\", "/"))
end

local function join(left: string, right: string): string
	if left == "" then return right end
	left = string.gsub(left, "[\\/]+$", "")
	local separator = if string.find(left, "\\", 1, true) ~= nil then "\\" else "/"
	right = string.gsub(right, "[\\/]", separator)
	return left .. separator .. right
end

local function fileRecord(original: string, generated: string): any
	local sourceSha256 = serde.hash("sha256", original)
	return {
		sourceSha256 = sourceSha256,
		sourceSize = #original,
		generatedSha256 = if original == generated then sourceSha256 else serde.hash("sha256", generated),
		generatedSize = #generated,
	}
end

type Source = typeof(ProfileSource.open(""))

local function wrapCallback(code: Source, owner: string, selector: string, adapter: string, target: string?): string
	local first, last = code.find(selector)
	local open = if code.tokens[last].text == "," then first + 1 else last
	local close = code.tokens[open].pair
	local start, finish = code.functionRange("local function " .. owner .. "(")
	assert(first > start and close < finish, `callback outside {owner}`)
	local callback = last + 1
	if target then
		assert(callback == close - 1 and code.tokens[callback].text == target, "unexpected native callback")
	else
		assert(code.tokens[callback].text == "function", "expected an inline Relay callback")
		local _, callbackEnd = code.functionRange(callback)
		assert(callbackEnd == close - 1, "Relay callback must be the final argument")
		code.find('receive("Reliable",', callback, close - 1)
	end
	code.replace(callback, close - 1, `CallbackTiming.wrap("{adapter}", {code.read(callback, close - 1)})`)
	return code.read(first, close)
end

-- Replace only the callee and opening parenthesis. The actual argument list stays in the snapshot.
local function scope(code: Source, stage: string, first: number, open: number)
	code.replace(first, open, `CallbackTiming.scope("{stage}", {code.read(first, open - 1)}, `)
end

local function scopeValidated(code: Source, owner: string, callee: string, validation: string, outer: string, inner: string)
	local first, last = code.functionRange(owner)
	local comma, open = code.find(", " .. validation .. "(", first, last)
	local close = code.tokens[open].pair + 1
	assert(code.tokens[close].text == ")", `{inner} must supply the final arguments`)
	local parent = code.tokens[close].pair
	assert(parent > first + 1 and code.tokens[parent - 1].text == callee
		and code.tokens[parent - 2].text ~= "." and code.tokens[parent - 2].text ~= ":", `unexpected {outer} call`)
	scope(code, inner, comma + 1, open)
	scope(code, outer, parent - 1, parent)
end

local function instrumentTransportProbe(code: Source, probe: string)
	assert(TRANSPORT_PROBES[probe] == true, "unsupported transport probe")
	local first, last = code.functionRange("local function transportValid(checkDefinition)")
	local signature = code.tokens[first + 3].pair
	local checkStart, checkEnd = code.functionRange("local function checkTransport()")
	local check = code.tokens[checkStart + 3].pair
	local _, call = code.find("pcall(transportValid)", checkStart, checkEnd)
	code.replace(signature, signature, ", transportProbe)")
	code.replace(check, check, "transportProbe)")
	code.replace(call, call, ", nil, transportProbe)")

	local helper = "transportProbe" .. string.upper(string.sub(probe, 1, 1)) .. string.sub(probe, 2)
	local argument = if probe == "identity" then "children" else ""
	local invocation = `CallbackTiming.scope("transport.{probe}", {helper}{if argument == "" then "" else ", children"})`
	local body = ""
	if probe == "empty" then
		local _, after = code.find("root:GetChildren()", first, last)
		code.replace(after, after, `)\n        if transportProbe then {invocation} end`)
	else
		local start, finish
		if probe == "descriptor" then
			local _, condition = code.find("(checkDefinition ~= false and", first, last)
			start, finish = code.find("descriptor.Value ~= compiled.descriptor", condition, last)
			assert(start == condition + 1 and code.tokens[finish + 1].text == ")", "unexpected descriptor guard")
		elseif probe == "names" then
			start, finish = code.find('descriptor.Name ~= "Definition" or remote.Name ~= "Reliable"', first, last)
			assert(code.tokens[start - 1].text == "or" and code.tokens[finish + 1].text == "or", "unexpected name guard")
		else
			local _, group = code.find("#children == 2 and (", first, last)
			start, finish = group, code.tokens[group].pair
			local operands = { children = true, remote = true, descriptor = true, ["and"] = true, ["or"] = true }
			for index = start, finish do
				local token = code.tokens[index].text
				assert(operands[token] or string.match(token, "^[12%[%]=()]$"), "unexpected identity operand")
			end
		end
		local expression = code.read(start, finish)
		body = `        return {expression}\n`
		code.replace(start, finish, `(if transportProbe then {invocation} else {expression})`)
	end
	code.replace(first, first, `local function {helper}({argument})\n{body}    end\n\n    local`)
end

function M.instrumentRelaySource(source: string, stageMarkers: boolean?, transportProbe: string?): (string, string)
	assert(transportProbe == nil or stageMarkers == true, "transport probes require CPU stage markers")
	local code = ProfileSource.open(source)
	local binding = wrapCallback(code, "start", "observe(remote.OnClientEvent,", "relay-reliable")
	if stageMarkers then
		scopeValidated(code, "Send = function(", "sendValidated", "validate", "send.handoff", "send.validate-encode")
		local first, last = code.functionRange("local function sendValidated(")
		local assignment = code.find("local ok = pcall(fire, event, ...)", first, last)
		local check, close = code.find("if not checkTransport() then", first, assignment - 1)
		code.replace(check + 2, close - 1, 'CallbackTiming.scope("send.check-transport", checkTransport'
			.. (if transportProbe then ", true)" else ")"))
		scope(code, "send.fire-server", assignment + 3, assignment + 4)
	end
	if transportProbe then instrumentTransportProbe(code, transportProbe) end
	return code.render(PROFILE_REQUIRE), binding
end

function M.instrumentNativeSource(source: string): (string, string, string)
	local code = ProfileSource.open(source)
	local client = wrapCallback(code, "observeChild", "child.OnClientEvent:Connect(", "native-reliable", "deliverClient")
	local server = wrapCallback(code, "setup", "remote.OnServerEvent:Connect(", "native-reliable", "deliverServer")
	return code.render(PROFILE_REQUIRE), client, server
end

function M.instrumentRelayServerSource(source: string, stageMarkers: boolean?): (string, string)
	local code = ProfileSource.open(source)
	local binding = wrapCallback(code, "start", "remote.OnServerEvent:Connect(", "relay-reliable")
	if stageMarkers then
		scopeValidated(code, "local function receive(", "dispatch", "listener.validate", "receive.dispatch", "receive.validate-decode")
	end
	return code.render(PROFILE_REQUIRE), binding
end

local function copyTree(source: string, destination: string, transform: ((string, string) -> string)?, records: any, prefix: string)
	assert(fs.isDir(source), `missing source directory: {source}`)
	assert(not fs.isDir(destination) and not fs.isFile(destination), `profile output already exists: {destination}`)
	fs.writeDir(destination)
	local names: { string } = fs.readDir(source)
	for _, name in names do
		local sourcePath = join(source, name)
		local destinationPath = join(destination, name)
		local relative = if prefix == "" then name else prefix .. "/" .. name
		if fs.isDir(sourcePath) then
			copyTree(sourcePath, destinationPath, transform, records, relative)
		else
			assert(fs.isFile(sourcePath), `unsupported source entry: {sourcePath}`)
			local original = fs.readFile(sourcePath)
			local generated = if transform == nil then original else transform(relative, original)
			fs.writeFile(destinationPath, generated, { overwrite = false })
			records[slash(join(prefix, name))] = fileRecord(original, generated)
		end
	end
end

function M.copyTree(source: string, destination: string, transform: ((string, string) -> string)?, records: any?, prefix: string?): any
	local output = records or {}
	copyTree(source, destination, transform, output, prefix or "")
	return output
end

local function copyFile(source: string, destination: string, generated: string?, records: any, key: string)
	assert(fs.isFile(source), `missing source file: {source}`)
	local original = fs.readFile(source)
	local output = if generated == nil then original else generated
	fs.writeFile(destination, output, { overwrite = false })
	records[slash(key)] = fileRecord(original, output)
end

-- Create the complete source island consumed by a profiled quick place. The
-- caller owns the unique destination directory; this function never touches
-- the source tree or a prior generated build.
function M.copyProfileSources(root: string, destination: string, stageMarkers: boolean?, transportProbe: string?): (any, any)
	assert(transportProbe == nil or stageMarkers == true,
		"transport probes require CPU stage markers")
	assert(not fs.isDir(destination) and not fs.isFile(destination),
		`profile output already exists: {destination}`)
	fs.writeDir(destination)
	local records = {}
	local sourceRoot = join(destination, "source")
	fs.writeDir(sourceRoot)

	local bindings = {}
	local function transform(path: string, source: string): string
		local generated
		if path == "source/Relay/ClientSession.luau" then
			generated, bindings.relay = M.instrumentRelaySource(source, stageMarkers, transportProbe)
		elseif path == "source/Relay/ServerSession.luau" then
			generated, bindings.relayServer = M.instrumentRelayServerSource(source, stageMarkers)
		elseif path == "source/NativeReliable/init.luau" then
			generated, bindings.native, bindings.nativeServer = M.instrumentNativeSource(source)
		else
			return source
		end
		return generated
	end
	M.copyTree(join(root, "src"), join(sourceRoot, "Relay"), transform, records, "source/Relay")
	M.copyTree(join(root, "benchmarks/adapters/native-reliable"), join(sourceRoot, "NativeReliable"),
		transform, records, "source/NativeReliable")
	for _, name in { "relay", "relayServer", "native", "nativeServer" } do
		assert(bindings[name], `missing profile source for {name}`)
	end
	M.copyTree(join(root, "benchmarks/adapters/relay-reliable"), join(sourceRoot, "RelayReliable"), nil,
		records, "source/RelayReliable")
	M.copyTree(join(root, "benchmarks/contracts"), join(sourceRoot, "contracts"), nil,
		records, "source/contracts")
	M.copyTree(join(root, "benchmarks/correctness"), join(sourceRoot, "correctness"), nil,
		records, "source/correctness")
	M.copyTree(join(root, "benchmarks/fixtures"), join(sourceRoot, "fixtures"), nil,
		records, "source/fixtures")
	local adapterDestination = join(sourceRoot, "adapters")
	local runnerDestination = join(sourceRoot, "runner")
	fs.writeDir(adapterDestination)
	fs.writeDir(runnerDestination)
	copyFile(join(join(root, "benchmarks/adapters"), "AdapterContract.luau"),
		join(adapterDestination, "AdapterContract.luau"), nil, records, "source/adapters/AdapterContract.luau")
	copyFile(join(join(root, "benchmarks/adapters"), "ExternalAdapter.luau"),
		join(adapterDestination, "ExternalAdapter.luau"), nil, records, "source/adapters/ExternalAdapter.luau")
	copyFile(join(join(root, "benchmarks/runner"), "ExternalReadiness.luau"),
		join(runnerDestination, "ExternalReadiness.luau"), nil, records, "source/runner/ExternalReadiness.luau")

	local quickDestination = join(sourceRoot, "Quick")
	fs.writeDir(quickDestination)
	for _, name in { "Client.client.luau", "Config.luau", "Model.luau", "CoreAdapters.luau", "SchemaFixtures.luau", "SchemaRelay.luau", "Server.server.luau", "Session.luau", "CallbackTiming.luau", "CpuProfile.luau" } do
		copyFile(join(join(root, "benchmarks/quick"), name), join(quickDestination, name), nil, records, "source/Quick/" .. name)
	end
	return records, table.freeze(bindings)
end

function M.configureProfileProject(project: any, ids: { string }, transportProbe: string?): any
	local benchmark = project.tree.ReplicatedStorage.RelayBenchmark
	local quick = benchmark.Quick
	benchmark.QuickAdapters["$properties"].Value = table.concat(ids, ",")
	if transportProbe ~= nil then
		local attributes = quick["$attributes"] or {}
		attributes.TransportProbe = transportProbe
		quick["$attributes"] = attributes
	end
	project.name = "relay-quick-receive-profile"

	project.tree.ReplicatedStorage.Relay["$path"] = "source/Relay"
	benchmark.contracts["$path"] = "source/contracts"
	benchmark.correctness["$path"] = "source/correctness"
	benchmark.fixtures["$path"] = "source/fixtures"
	benchmark.adapters.AdapterContract["$path"] = "source/adapters/AdapterContract.luau"
	benchmark.adapters.ExternalAdapter["$path"] = "source/adapters/ExternalAdapter.luau"
	benchmark.adapters.NativeReliable["$path"] = "source/NativeReliable"
	benchmark.adapters.RelayReliable["$path"] = "source/RelayReliable"
	benchmark.Runner.ExternalReadiness["$path"] = "source/runner/ExternalReadiness.luau"
	for _, name in { "Config", "Model", "CoreAdapters", "SchemaFixtures", "SchemaRelay", "Session", "CallbackTiming", "CpuProfile" } do
		quick[name]["$path"] = "source/Quick/" .. name .. ".luau"
	end
	project.tree.ServerScriptService.RelayQuickServer["$path"] = "source/Quick/Server.server.luau"
	project.tree.StarterPlayer.StarterPlayerScripts.RelayQuickClient["$path"] = "source/Quick/Client.client.luau"
	quick.ProfileReceive["$properties"].Value = true
	return project
end

function M.assertProfileMappings(project: any)
	local function visit(node: any)
		if type(node) ~= "table" then return end
		for key, value in node do
			if key == "$path" then
				assert(type(value) == "string" and string.sub(value, 1, 7) == "source/",
					`profile project path escapes its source snapshot: {tostring(value)}`)
			else
				visit(value)
			end
		end
	end
	visit(project)
end

function M.artifact(path: string): any
	local bytes = fs.readFile(path)
	return { sha256 = serde.hash("sha256", bytes), size = #bytes }
end

return table.freeze(M)
