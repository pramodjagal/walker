--!strict
-- CoastalRace/RaceProtocol. Shared wire names and display/data identity policy; the server owns official results.
local Protocol = {
    Version = 1,
    RemotesFolder = "Remotes",
    Remotes = { Request = "RaceRequest", State = "RaceState", HUD = "RaceHUD" },
    Actions = {
        RequestLeave = "RequestLeave",
        RequestReturn = "RequestReturn",
        RequestRecovery = "RequestRecovery",
        RequestChangeCar = "RequestChangeCar",
        RequestCancel = "RequestCancel",
        RequestSnapshot = "RequestSnapshot",
    },
    ServerMessages = {
        StateSnapshot = "StateSnapshot",
        QueueSnapshot = "QueueSnapshot",
        ResultSnapshot = "ResultSnapshot",
        ErrorNotice = "ErrorNotice",
        Countdown = "Countdown",
        Progress = "Progress",
        RewardConfirmed = "RewardConfirmed",
    },
    MaxClientActionBytes = 256,
    MaxDisplayNameLength = 32,
}
-- Shared identity policy. Account aliases are presentation-only; never use
-- them to form result IDs, DataStore keys, progression awards or rank keys.
-- Synthetic non-positive IDs are accepted only in Studio, never live servers.
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local UserService = game:GetService("UserService")

local function integer(value: any): boolean
    return type(value) == "number" and value == value
        and math.abs(value) < math.huge and value % 1 == 0
end

function Protocol.IsStoredUserId(value: any): boolean
    return integer(value) and (value > 0 or (value <= 0 and RunService:IsStudio()))
end

function Protocol.IsLiveUserId(value: any): boolean
    return Protocol.IsStoredUserId(value) and (value > 0 or RunService:IsStudio())
end

function Protocol.DisplayAliasId(value: any): number?
    if not Protocol.IsStoredUserId(value) or value >= 0 then return nil end
    -- Only the three approved global account IDs. Stable for every test slot.
    return ((-value - 1) % 3) + 1
end

function Protocol.ResolveDisplayUser(userId: number): User?
    if not Protocol.IsStoredUserId(userId) then return nil end
    local alias = Protocol.DisplayAliasId(userId)
    if alias then
        -- Alias IDs are GLOBAL IDs, not this universe's scoped effective IDs.
        local ok, user = pcall(function()
            return UserService:GetUserFromGlobalUserIdAsync(alias)
        end)
        if ok and user then return user end
        return nil
    end
    local scopedOk, scopedUser = pcall(function() return User.fromId(userId) end)
    if scopedOk and scopedUser then return scopedUser end
    local globalOk, globalUser = pcall(function()
        return UserService:GetUserFromGlobalUserIdAsync(userId)
    end)
    if globalOk then return globalUser end
    return nil
end

function Protocol.ResolveDisplayName(userId: number): string
    local alias = Protocol.DisplayAliasId(userId)
    local fallback = alias and ("Player" .. tostring(-userId) .. " [QA]") or ("Driver #" .. tostring(userId))
    local ok, name = pcall(function()
        local user = Protocol.ResolveDisplayUser(userId)
        if not user then return nil end
        return Players:GetNameFromUserIdAsync(user)
    end)
    if ok and type(name) == "string" and #name > 0 then
        if alias then return name .. " [QA " .. tostring(-userId) .. "]" end
        return name
    end
    return fallback
end

table.freeze(Protocol.Remotes)
table.freeze(Protocol.Actions)
table.freeze(Protocol.ServerMessages)
return table.freeze(Protocol)
