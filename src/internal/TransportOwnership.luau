--!strict

local DEFAULT_ROOT = "RelayRemotes"
local ROOT_PREFIX = DEFAULT_ROOT .. "_"
local MARKER_PREFIX = "RelayClientSession_"
local MAXIMUM_NAMED_SESSIONS = 8

type Owners = { [string]: {} }
type Conflict = "AlreadyStarted" | "RemoteOwnershipConflict"
type Connections = { RBXScriptConnection }
type Watchers = { [Instance]: RBXScriptConnection }

local function validNamespace(value: unknown): boolean
    if value == nil then return true end
    return type(value) == "string" and #value >= 1 and #value <= 32
        and string.match(value, "^[a-z][a-z0-9_%-]*$") ~= nil
end

local function names(namespace: string?): (string, string)
    local root = if namespace == nil then DEFAULT_ROOT else ROOT_PREFIX .. namespace
    return root, MARKER_PREFIX .. root
end

-- Each session module owns its own registry. Other package copies see only storage.
local function claim(owners: Owners, rootName: string, identity: {}): Conflict?
    if owners[rootName] ~= nil then return "AlreadyStarted" end
    if rootName ~= DEFAULT_ROOT then
        local count = 0
        for name in owners do
            if name ~= DEFAULT_ROOT then count += 1 end
        end
        if count >= MAXIMUM_NAMED_SESSIONS then return "RemoteOwnershipConflict" end
    end
    owners[rootName] = identity
    return nil
end

local function release(owners: Owners, rootName: string, identity: {})
    if owners[rootName] == identity then owners[rootName] = nil end
end

local function conflict(storage: Instance, rootName: string, markerName: string?): Conflict?
    if storage:FindFirstChild(markerName or rootName) ~= nil then
        return if markerName then "AlreadyStarted" else "RemoteOwnershipConflict"
    end
    if rootName ~= DEFAULT_ROOT then
        local prefix = if markerName then MARKER_PREFIX .. ROOT_PREFIX else ROOT_PREFIX
        local count = 0
        for _, child in storage:GetChildren() do
            if string.sub(child.Name, 1, #prefix) == prefix then
                count += 1
                if count >= MAXIMUM_NAMED_SESSIONS then return "RemoteOwnershipConflict" end
            end
        end
    end
    return nil
end

local function unique(storage: Instance?, name: string, owned: Instance?): boolean
    if storage == nil then return false end
    local found = false
    for _, child in storage:GetChildren() do
        if child.Name == name then
            if found or (owned ~= nil and child ~= owned) then return false end
            found = true
        end
    end
    -- A client may still be waiting for the first root to replicate.
    return found or owned == nil
end

local function disconnect(connection: RBXScriptConnection)
    connection:Disconnect()
end

local function disconnectAll<K>(connections: { [K]: RBXScriptConnection })
    for _, connection in connections do
        pcall(disconnect, connection)
    end
    table.clear(connections)
end

local function trackSibling(watchers: Watchers, storage: Instance, child: Instance, owned: boolean,
    renamed: (string) -> ())
    local connection = watchers[child]
    if child.Parent ~= storage then
        if connection ~= nil then
            watchers[child] = nil
            pcall(disconnect, connection)
        end
    elseif not owned and connection == nil then
        watchers[child] = child:GetPropertyChangedSignal("Name"):Connect(function()
            if child.Parent == storage then renamed(child.Name) end
        end)
    end
end

local function observeStorage(storage: Instance, connections: Connections,
    track: (Instance) -> (), changed: (Instance) -> ())
    table.insert(connections, storage.ChildAdded:Connect(changed))
    table.insert(connections, storage.ChildRemoved:Connect(changed))
    for _, child in storage:GetChildren() do
        track(child)
    end
end

local function observeTransport(connections: Connections, root: Instance, descriptor: StringValue,
    remote: RemoteEvent, unreliable: UnreliableRemoteEvent?, lost: (...Instance) -> (),
    ancestryChanged: (Instance, Instance?) -> ())
    local owned: { Instance } = { root, descriptor, remote }
    if unreliable ~= nil then table.insert(owned, unreliable) end
    for _, instance in owned do
        table.insert(connections, instance.AncestryChanged:Connect(ancestryChanged))
        table.insert(connections, instance:GetPropertyChangedSignal("Name"):Connect(lost))
        table.insert(connections, instance.Destroying:Connect(lost))
    end
    table.insert(connections, descriptor:GetPropertyChangedSignal("Value"):Connect(lost))
    table.insert(connections, root.ChildAdded:Connect(lost))
    table.insert(connections, root.ChildRemoved:Connect(lost))
end

return table.freeze({
    validNamespace = validNamespace,
    names = names,
    claim = claim,
    release = release,
    conflict = conflict,
    unique = unique,
    disconnectAll = disconnectAll,
    trackSibling = trackSibling,
    observeStorage = observeStorage,
    observeTransport = observeTransport,
})
