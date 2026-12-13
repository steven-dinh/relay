local Source = require("./Source")
local luau = require("@lune/luau")
local roblox = require("@lune/roblox")
local Limits = require("../../src/internal/ProtocolLimits")
local Quantized = require("../../src/internal/Quantized")
local BitPacking = require("../../src/internal/BitPacking")
local LengthBounds = require("../../src/internal/LengthBounds")
local NumericFormats = require("../../src/internal/NumericFormats")

local nativeEnvironment = {}
for name, value in roblox do nativeEnvironment[name] = value end
nativeEnvironment.Enum = roblox.Enum
local World = roblox.Instance.new("DataModel")

local function loadNative(overrides)
	local environment = table.clone(nativeEnvironment)
	if overrides then
		for name, value in overrides do environment[name] = value end
	end
	environment.require = function(path)
		assert(path == "./NativeLayout")
		return require("../../src/internal/NativeLayout")
	end
	return luau.load(Source.read("src/internal/NativeCodec.luau"), {
		environment = environment,
		injectGlobals = true,
	})()
end

local NativeCodec = loadNative()

local InstanceRefs = luau.load(Source.read("src/internal/InstanceRefs.luau"), {
	environment = { game = World, require = function(path)
		assert(path == "./ProtocolLimits")
		return Limits
	end },
	injectGlobals = true,
})()

local compactEnvironment = table.clone(nativeEnvironment)
compactEnvironment.require = function(path)
	if path == "./Descriptor" then return require("../../src/internal/Descriptor") end
	assert(path == "./Quantized")
	return Quantized
end
local CompactValues = luau.load(Source.read("src/internal/CompactValues.luau"), {
	environment = compactEnvironment,
	injectGlobals = true,
})()

local CompositeCodec = luau.load(Source.read("src/internal/CompositeCodec.luau"), {
	environment = {
		require = function(path)
			if path == "./ProtocolLimits" then return Limits end
			if path == "./NativeCodec" then return NativeCodec end
			if path == "./InstanceRefs" then return InstanceRefs end
			if path == "./Quantized" then return Quantized end
			if path == "./CompactValues" then return CompactValues end
			if path == "./BitPacking" then return BitPacking end
			if path == "./LengthBounds" then return LengthBounds end
			if path == "./NumericFormats" then return NumericFormats end
			assert(false, `unexpected composite codec dependency: {path}`)
		end,
	},
	injectGlobals = true,
})()

local function loadFrame(overrides, codec)
	local environment = {
		Vector2 = roblox.Vector2,
		Vector3 = roblox.Vector3,
		CFrame = roblox.CFrame,
		Color3 = roblox.Color3,
		require = function(path)
			if path == "./NumericFormats" then return NumericFormats end
			assert(path == "./CompositeCodec", `unexpected frame dependency: {path}`)
			return codec or CompositeCodec
		end,
	}
	if overrides then
		for name, value in overrides do environment[name] = value end
	end
	return luau.load(Source.read("src/internal/Frame.luau"), {
		environment = environment,
		injectGlobals = true,
	})()
end

return table.freeze({ NativeCodec = NativeCodec, loadNative = loadNative, InstanceRefs = InstanceRefs, World = World,
	CompactValues = CompactValues, CompositeCodec = CompositeCodec, loadFrame = loadFrame })
