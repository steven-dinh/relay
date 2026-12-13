local luau = require("@lune/luau")
local Source = require("./Source")

local shared = table.freeze({
    ["./Definition"] = require("../../src/Definition"),
    ["./internal/BatchFrame"] = require("../../src/internal/BatchFrame"),
    ["./internal/BatchReceiver"] = require("../../src/internal/BatchReceiver"),
    ["./internal/ByteUnits"] = require("../../src/internal/ByteUnits"),
    ["./internal/Diagnostics"] = require("../../src/internal/Diagnostics"),
    ["./internal/EndpointZero"] = require("../../src/internal/EndpointZero"),
    ["./internal/InstanceRefs"] = require("./NativeCodec").InstanceRefs,
    ["./internal/OrderedFrame"] = require("../../src/internal/OrderedFrame"),
    ["./internal/ProtocolLimits"] = require("../../src/internal/ProtocolLimits"),
    ["./internal/QueueLifecycle"] = require("../../src/internal/QueueLifecycle"),
    ["./internal/ReadinessFrame"] = require("../../src/internal/ReadinessFrame"),
    ["./internal/RequestReceiver"] = require("../../src/internal/RequestReceiver"),
    ["./internal/RpcFrame"] = require("../../src/internal/RpcFrame"),
    ["./internal/SessionCodecs"] = require("../../src/internal/SessionCodecs"),
    ["./internal/SessionGuid"] = require("../../src/internal/SessionGuid"),
    ["./internal/TransportOwnership"] = require("../../src/internal/TransportOwnership"),
})

local function resolve(path)
    local dependency = shared[path]
    assert(dependency, `unexpected session dependency: {path}`)
    return dependency
end

local function resolveInternal(path)
    if path == "../Definition" then return shared["./Definition"] end
    local name = string.match(path, "^%./(%w+)$")
    assert(name, `unexpected internal dependency: {path}`)
    return resolve("./internal/" .. name)
end

-- Only modules that capture a scheduler, clock or game need a fresh environment per runtime.
local function load(name, environment, source)
    local globals = table.clone(environment)
    globals.require = resolveInternal
    return luau.load(source or Source.read(`src/internal/{name}.luau`), {
        debugName = name, injectGlobals = true, environment = globals,
    })()
end

return table.freeze({ resolve = resolve, load = load })
