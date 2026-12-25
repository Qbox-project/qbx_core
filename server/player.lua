local config = require 'config.server'
local defaultSpawn = require 'config.shared'.defaultSpawn
local logger = require 'modules.logger'
local storage = require 'server.storage.main'
local triggerEventHooks = require 'modules.hooks'
local maxJobsPerPlayer = GetConvarInt('qbx:max_jobs_per_player', 1)
local maxGangsPerPlayer = GetConvarInt('qbx:max_gangs_per_player', 1)
local setJobReplaces = GetConvar('qbx:setjob_replaces', 'true') == 'true'
local setGangReplaces = GetConvar('qbx:setgang_replaces', 'true') == 'true'
local allowMethodOverrides = GetConvar('qbx:allowmethodoverrides', 'true') == 'true'
local disableMethodOverrideWarning = GetConvar('qbx:disableoverridewarning', 'false') == 'true'
local accounts = json.decode(GetConvar('inventory:accounts', '["money"]'))
local accountsAsItems = table.create(0, #accounts)

for i = 1, #accounts do
    accountsAsItems[accounts[i]] = 0
end

-- Numeric metadata mirrored from client statebags. Values are validated and
-- clamped before being persisted, so a spoofed statebag can't corrupt or crash
-- these stats. Add new bounded stats here rather than special-casing them below.
local numericMetadata = {
    hunger = { min = 0, max = 100 },
    thirst = { min = 0, max = 100 },
    stress = { min = 0, max = 100 },
}

---Offline characters that are being loaded or changed. Others have to wait, calls under one lock share the same copy.
---@type table<string, { since: integer, thread: thread, player: Player? }>
local characterLocks = {}

---@param citizenid string
---@return Player?
local function getLoadedOrOfflinePlayer(citizenid)
    local player = GetPlayerByCitizenId(citizenid)
    if player then return player end

    local lock = characterLocks[citizenid]
    if lock?.player then return lock.player end

    player = GetOfflinePlayer(citizenid)
    -- a login that takes longer than its lock can finish meanwhile
    local onlinePlayer = GetPlayerByCitizenId(citizenid)
    if onlinePlayer then return onlinePlayer end
    if not lock then return player end

    lock.player = lock.player or player
    return lock.player
end

---@param identifier Source | string
---@return Player?
local function resolvePlayer(identifier)
    return type(identifier) == 'string' and getLoadedOrOfflinePlayer(identifier) or GetPlayer(identifier)
end

---Stored memberships whose job, gang or grade is not registered, for as long as the player exists.
---@type table<PlayerData, table<GroupType, table<string, integer>>>
local unregisteredMemberships = setmetatable({}, { __mode = 'k' })

---@param player Player
---@param groupType GroupType
---@return table<string, integer>
local function getUnregisteredMemberships(player, groupType)
    return unregisteredMemberships[player.PlayerData]?[groupType] or {}
end

---@param group PlayerJob | PlayerGang
---@return string name also of a main job or gang that can't be used at the moment
local function getMainGroupName(group)
    return (group.unregistered or group).name
end

---@param storedGroup? PlayerJob | PlayerGang
---@return integer
local function getStoredGrade(storedGroup)
    local grade = storedGroup?.grade
    return type(grade) == 'table' and tonumber(grade.level) or 0
end

local defaultGroups = { job = 'unemployed', gang = 'none' }

---A resource can set another job or gang by editing a copy that still contains the unregistered one.
---@param playerData PlayerEntity
local function dropReplacedGroups(playerData)
    for key, defaultGroup in pairs(defaultGroups) do
        local group = playerData[key]
        local unregistered = type(group) == 'table' and group.unregistered
        if unregistered and group.name ~= defaultGroup and (group.name ~= unregistered.name or getStoredGrade(group) ~= 0) then
            group.unregistered = nil
        end
    end
end

---@param player Player
local function savePlayer(player)
    if player.Offline then
        SaveOffline(player.PlayerData)
    else
        Save(player.PlayerData.source)
    end
end

---@param methodName string
---@param existing unknown
---@return boolean
local function canOverrideMethod(methodName, existing)
    if type(existing) ~= 'function' then return true end
    if not disableMethodOverrideWarning then
        local message = allowMethodOverrides and 'A resource is overriding method %s in player class. This can cause unexpected behavior. Disable this warning by setting convar qbx:disableoverridewarning to true' or 'A resource attempted to override method %s in player object and was blocked. Disable this warning by setting convar qbx:disableoverridewarning to true'
        lib.print.warn(message:format(methodName))
    end
    return allowMethodOverrides
end

---@param citizenid string
---@return false
---@return ErrorResult
local function playerNotFound(citizenid)
    return false, {
        code = 'player_not_found',
        message = ('player not found with citizenid %s'):format(citizenid)
    }
end

---@param code 'job_not_found' | 'gang_not_found'
---@param name string
---@return false
---@return ErrorResult
local function groupNotFound(code, name)
    return false, {
        code = code,
        message = ('%s does not exist in core memory'):format(name)
    }
end

---@param memberships table<string, integer>
---@param limit integer
---@param groupName string
---@param replacedGroup? string membership that ends before the new one is added
---@return boolean
local function isLimitReached(memberships, limit, groupName, replacedGroup)
    if groupName ~= replacedGroup and memberships[groupName] then return false end

    local count = qbx.table.size(memberships)
    return (replacedGroup and memberships[replacedGroup] and count - 1 or count) >= limit
end

---@param code 'max_jobs' | 'max_gangs'
---@param groups 'jobs' | 'gangs'
---@return false
---@return ErrorResult
local function limitReached(code, groups)
    return false, {
        code = code,
        message = ('player already has maximum amount of %s allowed'):format(groups)
    }
end

---@param name string
---@return string
local function toOxAccountName(name)
    return name == 'cash' and 'money' or name
end

---@param source Source
---@param message string
local function dropForExploit(source, message)
    DropPlayer(tostring(source), locale('info.exploit_dropped'))
    logger.log({
        source = GetInvokingResource() or cache.resource,
        webhook = config.logging.webhook.anticheat,
        event = 'Anti-Cheat',
        color = 'white',
        tags = config.logging.role,
        message = message
    })
end

---@class PendingSave
---@field playerData PlayerEntity
---@field position vector4
---@field sentAt? integer
---@field done? true

---The newest save of each citizen id that has not reached the database yet.
---@type table<string, PendingSave>
local pendingSaves = {}

---The database may never answer, so a save that was sent holds others up for 10 seconds at most.
---@param save? PendingSave
---@return boolean
local function isPending(save)
    return save ~= nil and not save.done and (not save.sentAt or GetGameTimer() - save.sentAt < 10000)
end

---Waits for the previous save of the character, so an older one can't arrive last. A save that still waits is reused.
---@param playerData PlayerEntity
---@param position vector4
---@param startThread fun(fn: function)
local function saveInBackground(playerData, position, startThread)
    local citizenid = playerData.citizenid
    local previous = pendingSaves[citizenid]
    if previous and not previous.sentAt and previous.playerData == playerData then
        previous.position = position
        return
    end

    local save = { playerData = playerData, position = position }
    pendingSaves[citizenid] = save

    startThread(function()
        while isPending(previous) do Wait(10) end

        save.sentAt = GetGameTimer()
        local success, err = pcall(storage.upsertPlayerEntity, {
            playerEntity = playerData,
            position = save.position,
        })
        save.done = true
        if pendingSaves[citizenid] == save then pendingSaves[citizenid] = nil end
        if not success then lib.print.error(('could not save player %s: %s'):format(citizenid, err)) end
    end)
end

---Starts at once and does not wait, because resources also save characters while they stop.
---@param playerData? PlayerEntity
---@return boolean started
local function saveOfflineInBackground(playerData)
    if not playerData?.citizenid then
        lib.print.error('SaveOffline - PLAYERDATA IS EMPTY!')
        return false
    end

    dropReplacedGroups(playerData)
    saveInBackground(playerData, playerData.position, Citizen.CreateThreadNow)
    return true
end

---@param citizenid string
local function waitForPendingSaves(citizenid)
    while isPending(pendingSaves[citizenid]) do Wait(10) end
end

---@param citizenid string
---@return PlayerEntity?
local function fetchSavedPlayer(citizenid)
    waitForPendingSaves(citizenid)
    return storage.fetchPlayerEntity(citizenid)
end

---A loaded character or a save that is still pending would insert the character again.
---@param citizenid string
---@return boolean success
local function deleteSavedPlayer(citizenid)
    if GetPlayerByCitizenId(citizenid) then return false end

    waitForPendingSaves(citizenid)
    return storage.deletePlayer(citizenid)
end

---Runs `fn` under a lock of the offline character. Others take it over after 10 seconds, so it can't block forever.
---@param citizenid string
---@param fn function
---@return ...
local function withCharacterLock(citizenid, fn, ...)
    local thread = coroutine.running()
    if characterLocks[citizenid]?.thread == thread then return fn(...) end

    -- A save the database never answers would use up the time of the lock
    waitForPendingSaves(citizenid)
    while characterLocks[citizenid] and GetGameTimer() - characterLocks[citizenid].since < 10000 do Wait(10) end

    local lock = { since = GetGameTimer(), thread = thread }
    characterLocks[citizenid] = lock
    local result = table.pack(pcall(fn, ...))
    if characterLocks[citizenid] == lock then characterLocks[citizenid] = nil end

    if not result[1] then error(result[2], 0) end
    return table.unpack(result, 2, result.n)
end

---Makes changes to the same offline character wait for each other. Online players are changed at once.
---@param fn function
---@return function
local function lockIfOffline(fn)
    return function(identifier, ...)
        if type(identifier) ~= 'string' or GetPlayerByCitizenId(identifier) then return fn(identifier, ...) end
        return withCharacterLock(identifier, fn, identifier, ...)
    end
end

---Sources with a login in progress. Login yields on database calls before the
---player is added to QBX.Players, so without this two concurrent requests could
---both pass the "already logged in" check and create two Player objects.
---@type table<Source, true>
local loginsInProgress = {}

---@type table<Source, true>
local logoutsInProgress = {}

---@param source Source
---@param citizenid string
---@param userId integer
---@param license? string
---@param license2? string
---@return boolean success
local function loadCharacter(source, citizenid, userId, license, license2)
    local playerData = fetchSavedPlayer(citizenid)
    if not playerData or (playerData.license ~= license2 and playerData.license ~= license) then
        dropForExploit(source, ('%s has been dropped for character joining exploit'):format(GetPlayerName(source)))
        return false
    end

    playerData.userId = userId
    return CheckPlayerData(source, playerData) ~= nil
end

---@param source Source
---@param citizenid? string
---@param newData? PlayerEntity
---@return boolean success
local function login(source, citizenid, newData)
    local license, license2 = GetPlayerIdentifierByType(source --[[@as string]], 'license'), GetPlayerIdentifierByType(source --[[@as string]], 'license2')
    local userId = license2 and storage.fetchUserByIdentifier(license2) or storage.fetchUserByIdentifier(license)
    if not userId then
        lib.print.error('User does not exist. Licenses checked:', license2, license)
        return false
    end
    if citizenid then
        -- changes made while the character loads wait, so they reach the online player
        return withCharacterLock(citizenid, loadCharacter, source, citizenid, userId, license, license2)
    end

    newData.userId = userId

    if not CheckPlayerData(source, newData) then return false end

    Save(source)
    return true
end

---@param source Source
---@param citizenid? string
---@param newData? PlayerEntity
---@return boolean success
function Login(source, citizenid, newData)
    source = tonumber(source) --[[@as Source]]
    if not source then
        lib.print.error('No source given at login stage')
        return false
    end

    while logoutsInProgress[source] do Wait(10) end
    if not DoesPlayerExist(source --[[@as string]]) then return false end

    if QBX.Players[source] then
        dropForExploit(source, ('%s [%s] Dropped for attempting to login twice'):format(GetPlayerName(tostring(source)), tostring(source)))
        return false
    end

    if loginsInProgress[source] then return false end

    loginsInProgress[source] = true
    local ok, result = pcall(login, source, citizenid, newData)
    loginsInProgress[source] = nil

    if not ok then error(result, 0) end
    return result
end

exports('Login', Login)

---@param citizenid string
---@return Player? player if found in storage
function GetOfflinePlayer(citizenid)
    if not citizenid then return end
    local playerData = fetchSavedPlayer(citizenid)
    if not playerData then return end
    return CheckPlayerData(nil, playerData, true)
end

exports('GetOfflinePlayer', GetOfflinePlayer)

---Overwrites current primary job with a new job. Removing the player from their current primary job
---@param identifier Source | string
---@param jobName string name
---@param grade? integer defaults to 0
---@return boolean success if job was set
---@return ErrorResult? errorResult
function SetJob(identifier, jobName, grade)
    jobName = jobName:lower()
    grade = tonumber(grade) or 0

    local job = GetJob(jobName)

    if not job then
        lib.print.error(('cannot set job. Job %s does not exist'):format(jobName))

        return false
    end

    if not job.grades[grade] then
        lib.print.error(('cannot set job. Job %s does not have grade %s'):format(jobName, grade))

        return false
    end

    local player = resolvePlayer(identifier)

    if not player then
        lib.print.error(('cannot set job. no player found for identifier %s'):format(identifier))

        return false
    end

    local currentJob = getMainGroupName(player.PlayerData.job)
    if setJobReplaces and currentJob ~= 'unemployed' then
        if jobName ~= 'unemployed' and isLimitReached(player.PlayerData.jobs, maxJobsPerPlayer, jobName, currentJob) then
            return limitReached('max_jobs', 'jobs')
        end

        local success, errorResult = RemovePlayerFromJob(player.PlayerData.citizenid, currentJob, true)

        if not success then
            return false, errorResult
        end
    end

    if jobName ~= 'unemployed' then
        local success, errorResult = lockIfOffline(AddPlayerToJob)(player.PlayerData.citizenid, jobName, grade)

        if not success then
            return false, errorResult
        end
    end

    return lockIfOffline(SetPlayerPrimaryJob)(player.PlayerData.citizenid, jobName)
end

exports('SetJob', lockIfOffline(SetJob))

---@param identifier Source | string
---@param onDuty boolean
function SetJobDuty(identifier, onDuty)
    local player = resolvePlayer(identifier)

    if not player then return end

    local job = player.PlayerData.job
    job.onduty = not not onDuty
    if job.unregistered?.name == job.name then job.unregistered.onduty = job.onduty end

    if player.Offline then
        SaveOffline(player.PlayerData)
        return
    end

    TriggerEvent('QBCore:Server:SetDuty', player.PlayerData.source, job.onduty)
    TriggerClientEvent('QBCore:Client:SetDuty', player.PlayerData.source, job.onduty)

    UpdatePlayerData(identifier)
end

exports('SetJobDuty', lockIfOffline(SetJobDuty))

---@param jobName string
---@param job Job
---@param grade integer
---@return PlayerJob
local function toPlayerJob(jobName, job, grade)
    return {
        name = jobName,
        label = job.label,
        isboss = job.grades[grade].isboss or false,
        bankAuth = job.grades[grade].bankAuth or false,
        onduty = job.defaultDuty or false,
        payment = job.grades[grade].payment or 0,
        type = job.type,
        grade = {
            name = job.grades[grade].name,
            level = grade
        }
    }
end

---Sets a player's job to be primary only if they already have it.
---@param citizenid string
---@param jobName string
---@return boolean success
---@return ErrorResult? errorResult
function SetPlayerPrimaryJob(citizenid, jobName)
    local player = getLoadedOrOfflinePlayer(citizenid)
    if not player then
        return playerNotFound(citizenid)
    end

    local grade = jobName == 'unemployed' and 0 or player.PlayerData.jobs[jobName]
    if not grade then
        return false, {
            code = 'player_not_in_job',
            message = ('player %s does not have job %s'):format(citizenid, jobName)
        }
    end

    local job = GetJob(jobName)
    if not job then
        return groupNotFound('job_not_found', jobName)
    end

    assert(job.grades[grade] ~= nil, ('job %s does not have grade %s'):format(jobName, grade))

    player.PlayerData.job = toPlayerJob(jobName, job, grade)

    if player.Offline then
        SaveOffline(player.PlayerData)
    else
        Save(player.PlayerData.source)
        UpdatePlayerData(player.PlayerData.source)
        TriggerEvent('QBCore:Server:OnJobUpdate', player.PlayerData.source, player.PlayerData.job)
        TriggerClientEvent('QBCore:Client:OnJobUpdate', player.PlayerData.source, player.PlayerData.job)
    end

    return true
end

exports('SetPlayerPrimaryJob', lockIfOffline(SetPlayerPrimaryJob))

---Adds a player to the job or overwrites their grade for a job already held
---@param citizenid string
---@param jobName string
---@param grade? integer
---@return boolean success
---@return ErrorResult? errorResult
function AddPlayerToJob(citizenid, jobName, grade)
    jobName = jobName:lower()
    grade = tonumber(grade) or 0

    -- unemployed job is the default, so players cannot be added to it
    if jobName == 'unemployed' then
        return false, {
            code = 'unemployed',
            message = 'players cannot be added to the unemployed job'
        }
    end

    local job = GetJob(jobName)
    if not job then
        return groupNotFound('job_not_found', jobName)
    end

    if not job.grades[grade] then
        return false, {
            code = 'job_missing_grade',
            message = ('job %s does not have grade %s'):format(jobName, grade),
        }
    end

    local player = getLoadedOrOfflinePlayer(citizenid)
    if not player then
        return playerNotFound(citizenid)
    end

    if player.PlayerData.jobs[jobName] == grade then
        return true
    end

    if isLimitReached(player.PlayerData.jobs, maxJobsPerPlayer, jobName) then
        return limitReached('max_jobs', 'jobs')
    end

    storage.addPlayerToJob(citizenid, jobName, grade)

    -- the player can have left, changed the character or come back by now
    player = lockIfOffline(getLoadedOrOfflinePlayer)(citizenid)
    if not player then
        return playerNotFound(citizenid)
    end

    player.PlayerData.jobs[jobName] = grade

    if not player.Offline then
        SetPlayerData(player.PlayerData.source, 'jobs', player.PlayerData.jobs)
        TriggerEvent('qbx_core:server:onGroupUpdate', player.PlayerData.source, jobName, grade)
        TriggerClientEvent('qbx_core:client:onGroupUpdate', player.PlayerData.source, jobName, grade)
    end

    if getMainGroupName(player.PlayerData.job) == jobName then
        lockIfOffline(SetPlayerPrimaryJob)(citizenid, jobName)
    end

    return true
end

exports('AddPlayerToJob', lockIfOffline(AddPlayerToJob))

---If the job removed from is primary, sets the primary job to unemployed.
---@param citizenid string
---@param jobName string
---@param isReplaced? boolean true if the player gets another primary job right after this
---@return boolean success
---@return ErrorResult? errorResult
function RemovePlayerFromJob(citizenid, jobName, isReplaced)
    if jobName == 'unemployed' then
        return false, {
            code = 'unemployed',
            message = 'players cannot be removed from the unemployed job'
        }
    end

    local player = getLoadedOrOfflinePlayer(citizenid)
    if not player then
        return playerNotFound(citizenid)
    end

    local unregisteredJobs = getUnregisteredMemberships(player, GroupType.JOB)
    if not player.PlayerData.jobs[jobName] and not unregisteredJobs[jobName] and getMainGroupName(player.PlayerData.job) ~= jobName then
        return true
    end

    storage.removePlayerFromJob(citizenid, jobName)

    if not player.Offline and GetPlayerByCitizenId(citizenid) ~= player then
        return lockIfOffline(RemovePlayerFromJob)(citizenid, jobName, isReplaced)
    end

    player.PlayerData.jobs[jobName] = nil
    unregisteredJobs[jobName] = nil

    local isPrimary = getMainGroupName(player.PlayerData.job) == jobName
    if isPrimary then
        local job = GetJob('unemployed')
        assert(job ~= nil, 'cannot find unemployed job. Does it exist in shared/jobs.lua?')
        player.PlayerData.job = toPlayerJob('unemployed', job, 0)
        savePlayer(player)
    end

    if not player.Offline then
        SetPlayerData(player.PlayerData.source, 'jobs', player.PlayerData.jobs)
        TriggerEvent('qbx_core:server:onGroupUpdate', player.PlayerData.source, jobName)
        TriggerClientEvent('qbx_core:client:onGroupUpdate', player.PlayerData.source, jobName)
        if isPrimary and not isReplaced then
            TriggerEvent('QBCore:Server:OnJobUpdate', player.PlayerData.source, player.PlayerData.job)
            TriggerClientEvent('QBCore:Client:OnJobUpdate', player.PlayerData.source, player.PlayerData.job)
        end
    end

    return true
end

exports('RemovePlayerFromJob', lockIfOffline(RemovePlayerFromJob))

---Removes the player from their current primary gang and adds the player to the new gang
---@param identifier Source | string
---@param gangName string name
---@param grade? integer defaults to 0
---@return boolean success if gang was set
---@return ErrorResult? errorResult
function SetGang(identifier, gangName, grade)
    gangName = gangName:lower()
    grade = tonumber(grade) or 0

    local gang = GetGang(gangName)

    if not gang then
        lib.print.error(('cannot set gang. Gang %s does not exist'):format(gangName))

        return false
    end

    if not gang.grades[grade] then
        lib.print.error(('cannot set gang. Gang %s does not have grade %s'):format(gangName, grade))

        return false
    end

    local player = resolvePlayer(identifier)

    if not player then
        lib.print.error(('cannot set gang. no player found for identifier %s'):format(identifier))

        return false
    end

    local currentGang = getMainGroupName(player.PlayerData.gang)
    if setGangReplaces and currentGang ~= 'none' then
        if gangName ~= 'none' and isLimitReached(player.PlayerData.gangs, maxGangsPerPlayer, gangName, currentGang) then
            return limitReached('max_gangs', 'gangs')
        end

        local success, errorResult = RemovePlayerFromGang(player.PlayerData.citizenid, currentGang, true)

        if not success then
            return false, errorResult
        end
    end

    if gangName ~= 'none' then
        local success, errorResult = lockIfOffline(AddPlayerToGang)(player.PlayerData.citizenid, gangName, grade)

        if not success then
            return false, errorResult
        end
    end

    return lockIfOffline(SetPlayerPrimaryGang)(player.PlayerData.citizenid, gangName)
end

exports('SetGang', lockIfOffline(SetGang))

---Sets a player's gang to be primary only if they already have it.
---@param citizenid string
---@param gangName string
---@return boolean success
---@return ErrorResult? errorResult
function SetPlayerPrimaryGang(citizenid, gangName)
    local player = getLoadedOrOfflinePlayer(citizenid)
    if not player then
        return playerNotFound(citizenid)
    end

    local grade = gangName == 'none' and 0 or player.PlayerData.gangs[gangName]
    if not grade then
        return false, {
            code = 'player_not_in_gang',
            message = ('player %s does not have gang %s'):format(citizenid, gangName)
        }
    end

    local gang = GetGang(gangName)
    if not gang then
        return groupNotFound('gang_not_found', gangName)
    end

    assert(gang.grades[grade] ~= nil, ('gang %s does not have grade %s'):format(gangName, grade))

    player.PlayerData.gang = {
        name = gangName,
        label = gang.label,
        isboss = gang.grades[grade].isboss,
        bankAuth = gang.grades[grade].bankAuth,
        grade = {
            name = gang.grades[grade].name,
            level = grade
        }
    }

    if player.Offline then
        SaveOffline(player.PlayerData)
    else
        Save(player.PlayerData.source)
        UpdatePlayerData(player.PlayerData.source)
        TriggerEvent('QBCore:Server:OnGangUpdate', player.PlayerData.source, player.PlayerData.gang)
        TriggerClientEvent('QBCore:Client:OnGangUpdate', player.PlayerData.source, player.PlayerData.gang)
    end

    return true
end

exports('SetPlayerPrimaryGang', lockIfOffline(SetPlayerPrimaryGang))

---Adds a player to the gang or overwrites their grade if already in the gang
---@param citizenid string
---@param gangName string
---@param grade? integer
---@return boolean success
---@return ErrorResult? errorResult
function AddPlayerToGang(citizenid, gangName, grade)
    gangName = gangName:lower()
    grade = tonumber(grade) or 0

    if gangName == 'none' then
        return false, {
            code = 'none',
            message = 'none is the default gang, so players cannot be added to it',
        }
    end

    local gang = GetGang(gangName)
    if not gang then
        return groupNotFound('gang_not_found', gangName)
    end

    if not gang.grades[grade] then
        return false, {
            code = 'gang_missing_grade',
            message = ('gang %s does not have grade %s'):format(gangName, grade)
        }
    end

    local player = getLoadedOrOfflinePlayer(citizenid)
    if not player then
        return playerNotFound(citizenid)
    end

    if player.PlayerData.gangs[gangName] == grade then
        return true
    end

    if isLimitReached(player.PlayerData.gangs, maxGangsPerPlayer, gangName) then
        return limitReached('max_gangs', 'gangs')
    end

    storage.addPlayerToGang(citizenid, gangName, grade)

    -- the player can have left, changed the character or come back by now
    player = lockIfOffline(getLoadedOrOfflinePlayer)(citizenid)
    if not player then
        return playerNotFound(citizenid)
    end

    player.PlayerData.gangs[gangName] = grade

    if not player.Offline then
        SetPlayerData(player.PlayerData.source, 'gangs', player.PlayerData.gangs)
        TriggerEvent('qbx_core:server:onGroupUpdate', player.PlayerData.source, gangName, grade)
        TriggerClientEvent('qbx_core:client:onGroupUpdate', player.PlayerData.source, gangName, grade)
    end

    if getMainGroupName(player.PlayerData.gang) == gangName then
        lockIfOffline(SetPlayerPrimaryGang)(citizenid, gangName)
    end

    return true
end

exports('AddPlayerToGang', lockIfOffline(AddPlayerToGang))

---Remove a player from a gang, setting them to the default no gang.
---@param citizenid string
---@param gangName string
---@param isReplaced? boolean true if the player gets another primary gang right after this
---@return boolean success
---@return ErrorResult? errorResult
function RemovePlayerFromGang(citizenid, gangName, isReplaced)
    if gangName == 'none' then
        return false, {
            code = 'none',
            message = 'none is the default gang, so players cannot be removed from it',
        }
    end

    local player = getLoadedOrOfflinePlayer(citizenid)
    if not player then
        return playerNotFound(citizenid)
    end

    local unregisteredGangs = getUnregisteredMemberships(player, GroupType.GANG)
    if not player.PlayerData.gangs[gangName] and not unregisteredGangs[gangName] and getMainGroupName(player.PlayerData.gang) ~= gangName then
        return true
    end

    storage.removePlayerFromGang(citizenid, gangName)

    if not player.Offline and GetPlayerByCitizenId(citizenid) ~= player then
        return lockIfOffline(RemovePlayerFromGang)(citizenid, gangName, isReplaced)
    end

    player.PlayerData.gangs[gangName] = nil
    unregisteredGangs[gangName] = nil

    local isPrimary = getMainGroupName(player.PlayerData.gang) == gangName
    if isPrimary then
        local gang = GetGang('none')
        assert(gang ~= nil, 'cannot find none gang. Does it exist in shared/gangs.lua?')
        player.PlayerData.gang = {
            name = 'none',
            label = gang.label,
            isboss = false,
            bankAuth = false,
            grade = {
                name = gang.grades[0].name,
                level = 0
            }
        }
        savePlayer(player)
    end

    if not player.Offline then
        SetPlayerData(player.PlayerData.source, 'gangs', player.PlayerData.gangs)
        TriggerEvent('qbx_core:server:onGroupUpdate', player.PlayerData.source, gangName)
        TriggerClientEvent('qbx_core:client:onGroupUpdate', player.PlayerData.source, gangName)
        if isPrimary and not isReplaced then
            TriggerEvent('QBCore:Server:OnGangUpdate', player.PlayerData.source, player.PlayerData.gang)
            TriggerClientEvent('QBCore:Client:OnGangUpdate', player.PlayerData.source, player.PlayerData.gang)
        end
    end

    return true
end

exports('RemovePlayerFromGang', lockIfOffline(RemovePlayerFromGang))

---@param storedGroup? PlayerJob | PlayerGang
---@param group? Job | Gang
---@return integer? grade nil if the group has neither the stored grade nor grade 0
local function getUsableGrade(storedGroup, group)
    if not storedGroup or not group then return end

    local grade = getStoredGrade(storedGroup)
    return group.grades[grade] and grade or group.grades[0] and 0 or nil
end

---The stored group or its grade may only be registered later, so it is kept until the player gets another one.
---@param storedGroup? PlayerJob | PlayerGang
---@param groupName string
---@param grade integer
---@return PlayerJob | PlayerGang | nil
local function getUnregisteredGroup(storedGroup, groupName, grade)
    if not storedGroup?.name then return end

    local storedGrade = getStoredGrade(storedGroup)
    if storedGroup.name == groupName and storedGrade == grade then return end

    storedGroup.grade = { name = type(storedGroup.grade) == 'table' and storedGroup.grade.name or nil, level = storedGrade }
    return storedGroup
end

---@param source? integer if player is online
---@param playerData? PlayerEntity|PlayerData
---@param isStored? boolean true if the data comes from the database
---@return Player? player nil if the player left meanwhile
function CheckPlayerData(source, playerData, isStored)
    playerData = playerData or {}
    ---@diagnostic disable-next-line: param-type-mismatch
    local playerState = Player(source)?.state
    local Offline = true
    if source then
        playerData.source = source
        playerData.license = playerData.license or GetPlayerIdentifierByType(source --[[@as string]], 'license2') or GetPlayerIdentifierByType(source --[[@as string]], 'license')
        playerData.name = GetPlayerName(source)
        Offline = false
    end

    playerData.userId = playerData.userId or nil
    playerData.citizenid = playerData.citizenid or GenerateUniqueIdentifier('citizenid')
    playerData.cid = playerData.charinfo?.cid or playerData.cid or 1
    playerData.money = playerData.money or {}
    for moneytype, startamount in pairs(config.money.moneyTypes) do
        playerData.money[moneytype] = playerData.money[moneytype] or startamount
    end

    -- Charinfo
    playerData.charinfo = playerData.charinfo or {}
    playerData.charinfo.firstname = playerData.charinfo.firstname or 'Firstname'
    playerData.charinfo.lastname = playerData.charinfo.lastname or 'Lastname'
    playerData.charinfo.birthdate = playerData.charinfo.birthdate or '00-00-0000'
    playerData.charinfo.gender = playerData.charinfo.gender or 0
    playerData.charinfo.backstory = playerData.charinfo.backstory or 'placeholder backstory'
    playerData.charinfo.nationality = playerData.charinfo.nationality or 'USA'
    playerData.charinfo.phone = playerData.charinfo.phone or GenerateUniqueIdentifier('PhoneNumber')
    playerData.charinfo.account = playerData.charinfo.account or GenerateUniqueIdentifier('AccountNumber')
    playerData.charinfo.cid = playerData.charinfo.cid or playerData.cid
    -- Metadata
    playerData.metadata = playerData.metadata or {}
    playerData.metadata.optin = playerData.metadata.optin and true or false
    playerData.metadata.health = playerData.metadata.health or 200
    playerData.metadata.hunger = tonumber(playerData.metadata.hunger) or 100
    playerData.metadata.thirst = tonumber(playerData.metadata.thirst) or 100
    playerData.metadata.stress = tonumber(playerData.metadata.stress) or 0
    if playerState then
        playerState:set('hunger', playerData.metadata.hunger, true)
        playerState:set('thirst', playerData.metadata.thirst, true)
        playerState:set('stress', playerData.metadata.stress, true)
    end

    playerData.metadata.isdead = playerData.metadata.isdead or false
    playerData.metadata.inlaststand = playerData.metadata.inlaststand or false
    playerData.metadata.armor = playerData.metadata.armor or 0
    playerData.metadata.ishandcuffed = playerData.metadata.ishandcuffed or false
    playerData.metadata.tracker = playerData.metadata.tracker or false
    playerData.metadata.injail = playerData.metadata.injail or 0
    playerData.metadata.jailitems = playerData.metadata.jailitems or {}
    playerData.metadata.status = playerData.metadata.status or {}
    playerData.metadata.phone = playerData.metadata.phone or {}
    playerData.metadata.bloodtype = playerData.metadata.bloodtype or config.player.bloodTypes[math.random(1, #config.player.bloodTypes)]
    playerData.metadata.dealerrep = playerData.metadata.dealerrep or 0
    playerData.metadata.craftingrep = playerData.metadata.craftingrep or 0
    playerData.metadata.attachmentcraftingrep = playerData.metadata.attachmentcraftingrep or 0
    playerData.metadata.currentapartment = playerData.metadata.currentapartment or nil
    playerData.metadata.jobrep = playerData.metadata.jobrep or {}
    playerData.metadata.jobrep.tow = playerData.metadata.jobrep.tow or 0
    playerData.metadata.jobrep.trucker = playerData.metadata.jobrep.trucker or 0
    playerData.metadata.jobrep.taxi = playerData.metadata.jobrep.taxi or 0
    playerData.metadata.jobrep.hotdog = playerData.metadata.jobrep.hotdog or 0
    playerData.metadata.rep = playerData.metadata.rep or {}
    playerData.metadata.callsign = playerData.metadata.callsign or 'NO CALLSIGN'
    playerData.metadata.fingerprint = playerData.metadata.fingerprint or GenerateUniqueIdentifier('FingerId')
    playerData.metadata.walletid = playerData.metadata.walletid or GenerateUniqueIdentifier('WalletId')
    playerData.metadata.criminalrecord = playerData.metadata.criminalrecord or {
        hasRecord = false,
        date = nil
    }
    playerData.metadata.licences = playerData.metadata.licences or {
        id = true,
        driver = true,
        weapon = false,
    }
    playerData.metadata.inside = playerData.metadata.inside or {
        house = nil,
        apartment = {
            apartmentType = nil,
            apartmentId = nil,
        }
    }
    playerData.metadata.phonedata = playerData.metadata.phonedata or {
        SerialNumber = GenerateUniqueIdentifier('SerialNumber'),
        InstalledApps = {},
    }
    local jobs, gangs, unregistered = storage.fetchPlayerGroups(playerData.citizenid)
    unregisteredMemberships[playerData] = unregistered

    local jobName = playerData.job?.name
    local jobGrade = getUsableGrade(playerData.job, GetJob(jobName))
    if not jobGrade then
        jobName, jobGrade = 'unemployed', 0
    end
    local job = GetJob(jobName)
    assert(job ~= nil, 'Unemployed job not found. Does it exist in shared/jobs.lua?')

    playerData.job = {
        name = jobName,
        label = job.label,
        payment = job.grades[jobGrade].payment or 0,
        type = job.type,
        onduty = playerData.job?.onduty or false,
        isboss = job.grades[jobGrade].isboss or false,
        bankAuth = job.grades[jobGrade].bankAuth or false,
        grade = {
            name = job.grades[jobGrade].name,
            level = jobGrade,
        },
        unregistered = getUnregisteredGroup(playerData.job, jobName, jobGrade),
    }
    if QBX.Shared.ForceJobDefaultDutyAtLogin and (job.defaultDuty ~= nil) then
        playerData.job.onduty = job.defaultDuty
    end

    playerData.jobs = jobs or {}
    local gangName = playerData.gang?.name
    local gangGrade = getUsableGrade(playerData.gang, GetGang(gangName))
    if not gangGrade then
        gangName, gangGrade = 'none', 0
    end
    local gang = GetGang(gangName)
    assert(gang ~= nil, 'none gang not found. Does it exist in shared/gangs.lua?')

    playerData.gang = {
        name = gangName,
        label = gang.label,
        isboss = gang.grades[gangGrade].isboss or false,
        bankAuth = gang.grades[gangGrade].bankAuth or false,
        grade = {
            name = gang.grades[gangGrade].name,
            level = gangGrade
        },
        unregistered = getUnregisteredGroup(playerData.gang, gangName, gangGrade),
    }
    playerData.gangs = gangs or {}
    playerData.position = playerData.position or defaultSpawn
    playerData.items = {}

    if source and not DoesPlayerExist(source --[[@as string]]) then return end

    return CreatePlayer(playerData --[[@as PlayerData]], Offline, isStored)
end

---On player logout
---@param source Source
function Logout(source)
    local player = GetPlayer(source)
    if not player then return end
    source = player.PlayerData.source

    if logoutsInProgress[source] then
        while logoutsInProgress[source] do Wait(10) end
        waitForPendingSaves(player.PlayerData.citizenid)
        return
    end

    player.PlayerData.lastLoggedOut = os.time()
    Save(source)

    logoutsInProgress[source] = true
    TriggerClientEvent('QBCore:Client:OnPlayerUnload', source)
    TriggerEvent('QBCore:Server:OnPlayerUnload', source)

    Wait(200)
    logoutsInProgress[source] = nil

    if QBX.Players[source] == player then
        saveInBackground(player.PlayerData, player.PlayerData.position, CreateThread)
        QBX.UnregisterPlayer(source)
        TriggerClientEvent('qbx_core:client:playerLoggedOut', source)
        TriggerEvent('qbx_core:server:playerLoggedOut', source)
    end

    -- Resources write to the stored character right after the logout
    waitForPendingSaves(player.PlayerData.citizenid)
end

exports('Logout', Logout)

---Create a new character
---Don't touch any of this unless you know what you are doing
---Will cause major issues!
---@param playerData PlayerData
---@param Offline boolean
---@param isStored? boolean true if the data comes from the database
---@return Player player
function CreatePlayer(playerData, Offline, isStored)
    local self = {}
    self.Functions = {}
    self.PlayerData = playerData
    self.Offline = Offline

    ---Calls `fn` for this player. A resource can keep an offline player for long, so its latest data is loaded first.
    ---@param fn function
    ---@return ...
    local function call(fn, ...)
        if not self.Offline then return fn(self.PlayerData.source, ...) end

        local citizenid = self.PlayerData.citizenid
        return withCharacterLock(citizenid, function(...)
            local latest = getLoadedOrOfflinePlayer(citizenid)
            if latest then self.PlayerData, isStored = latest.PlayerData, true end
            return fn(citizenid, ...)
        end, ...)
    end

    ---@deprecated use UpdatePlayerData instead
    function self.Functions.UpdatePlayerData()
        if self.Offline then
            lib.print.warn('UpdatePlayerData is unsupported for offline players')
            return
        end

        UpdatePlayerData(self.PlayerData.source)
    end

    ---@deprecated use SetJob instead
    ---Overwrites current primary job with a new job. Removing the player from their current primary job
    ---@param jobName string name
    ---@param grade? integer defaults to 0
    ---@return boolean success if job was set
    ---@return ErrorResult? errorResult
    function self.Functions.SetJob(jobName, grade)
        return call(SetJob, jobName, grade)
    end

    ---@deprecated use SetGang instead
    ---Removes the player from their current primary gang and adds the player to the new gang
    ---@param gangName string name
    ---@param grade? integer defaults to 0
    ---@return boolean success if gang was set
    ---@return ErrorResult? errorResult
    function self.Functions.SetGang(gangName, grade)
        return call(SetGang, gangName, grade)
    end

    ---@deprecated use SetJobDuty instead
    ---@param onDuty boolean
    function self.Functions.SetJobDuty(onDuty)
        call(SetJobDuty, onDuty)
    end

    ---@deprecated use SetPlayerData instead
    ---@param key string
    ---@param val any
    function self.Functions.SetPlayerData(key, val)
        call(SetPlayerData, key, val)
    end

    ---@deprecated use SetMetadata instead
    ---@param meta string
    ---@param val any
    function self.Functions.SetMetaData(meta, val)
        call(SetMetadata, meta, val)
    end

    ---@deprecated use GetMetadata instead
    ---@param meta string
    ---@return any
    function self.Functions.GetMetaData(meta)
        return call(GetMetadata, meta)
    end

    ---@deprecated use SetMetadata instead
    ---@param amount number
    function self.Functions.AddJobReputation(amount)
        amount = tonumber(amount)
        if not amount then return end

        call(function(identifier)
            local jobrep = self.PlayerData.metadata.jobrep
            jobrep[self.PlayerData.job.name] = (jobrep[self.PlayerData.job.name] or 0) + amount

            if self.Offline then
                SetMetadata(identifier, 'jobrep', jobrep)
            else
                UpdatePlayerData(identifier)
            end
        end)
    end

    ---@param moneytype MoneyType
    ---@param amount number
    ---@param reason? string
    ---@return boolean success if money was added
    function self.Functions.AddMoney(moneytype, amount, reason)
        return call(AddMoney, moneytype, amount, reason)
    end

    ---@param moneytype MoneyType
    ---@param amount number
    ---@param reason? string
    ---@return boolean success if money was removed
    function self.Functions.RemoveMoney(moneytype, amount, reason)
        return call(RemoveMoney, moneytype, amount, reason)
    end

    ---@param moneytype MoneyType
    ---@param amount number
    ---@param reason? string
    ---@return boolean success if money was set
    function self.Functions.SetMoney(moneytype, amount, reason)
        return call(SetMoney, moneytype, amount, reason)
    end

    ---@param moneytype MoneyType
    ---@return boolean | number amount or false if moneytype does not exist
    function self.Functions.GetMoney(moneytype)
        return call(GetMoney, moneytype)
    end

    local function qbItemCompat(item)
        if not item then return end

        item.info = item.metadata
        item.amount = item.count

        return item
    end

    ---@param item string
    ---@return string
    local function oxItemCompat(item)
        return toOxAccountName(item)
    end

    ---@deprecated use ox_inventory exports directly
    ---@param item string
    ---@param amount number
    ---@param metadata? table
    ---@param slot? number
    ---@return boolean success
    function self.Functions.AddItem(item, amount, slot, metadata)
        assert(not self.Offline, 'unsupported for offline players')
        return exports.ox_inventory:AddItem(self.PlayerData.source, oxItemCompat(item), amount, metadata, slot)
    end

    ---@deprecated use ox_inventory exports directly
    ---@param item string
    ---@param amount number
    ---@param slot? number
    ---@return boolean success
    function self.Functions.RemoveItem(item, amount, slot)
        assert(not self.Offline, 'unsupported for offline players')
        return exports.ox_inventory:RemoveItem(self.PlayerData.source, oxItemCompat(item), amount, nil, slot)
    end

    ---@deprecated use ox_inventory exports directly
    ---@param slot number
    ---@return any table
    function self.Functions.GetItemBySlot(slot)
        assert(not self.Offline, 'unsupported for offline players')
        return qbItemCompat(exports.ox_inventory:GetSlot(self.PlayerData.source, slot))
    end

    ---@deprecated use ox_inventory exports directly
    ---@param itemName string
    ---@return any table
    function self.Functions.GetItemByName(itemName)
        assert(not self.Offline, 'unsupported for offline players')
        return qbItemCompat(exports.ox_inventory:GetSlotWithItem(self.PlayerData.source, oxItemCompat(itemName)))
    end

    ---@deprecated use ox_inventory exports directly
    ---@param itemName string
    ---@return any table
    function self.Functions.GetItemsByName(itemName)
        assert(not self.Offline, 'unsupported for offline players')
        return qbItemCompat(exports.ox_inventory:GetSlotsWithItem(self.PlayerData.source, oxItemCompat(itemName)))
    end

    ---@deprecated use ox_inventory exports directly
    function self.Functions.ClearInventory()
        assert(not self.Offline, 'unsupported for offline players')
        return exports.ox_inventory:ClearInventory(self.PlayerData.source)
    end

    ---@deprecated use ox_inventory exports directly
    function self.Functions.SetInventory()
        error('Player.Functions.SetInventory is unsupported for ox_inventory. Try ClearInventory, then add the desired items.')
    end

    ---@deprecated use SetCharInfo instead
    ---@param cardNumber number
    function self.Functions.SetCreditCard(cardNumber)
        call(SetCharInfo, 'card', cardNumber)
    end

    ---@deprecated use Save or SaveOffline instead
    function self.Functions.Save()
        if not self.Offline then
            Save(self.PlayerData.source)
        elseif not isStored then
            -- Changes of a stored character are saved at once, and its data here can be older than the database
            saveOfflineInBackground(self.PlayerData)
        end
    end

    ---@deprecated call exports.qbx_core:Logout(source)
    function self.Functions.Logout()
        assert(not self.Offline, 'unsupported for offline players')
        Logout(self.PlayerData.source)
    end

    ---@deprecated use Notify instead
    ---@param text string | table
    ---@param notifyType? string
    ---@param duration? integer
    function self.Functions.Notify(text, notifyType, duration)
        if self.Offline then return end
        Notify(self.PlayerData.source, text, notifyType, duration)
    end

    ---@deprecated use ox_inventory exports directly
    ---@param items string | string[] | table<string, number> item name, list of names, or map of name to required amount
    ---@param amount? number
    ---@return boolean
    function self.Functions.HasItem(items, amount)
        if self.Offline then return false end
        local source = self.PlayerData.source

        if type(items) ~= 'table' then
            return exports.ox_inventory:GetItemCount(source, oxItemCompat(items)) >= (amount or 1)
        end

        if not next(items) then return false end

        local isArray = table.type(items) == 'array'
        for key, value in pairs(items) do
            local itemName = isArray and value or key
            local required = tonumber(amount) or (isArray and 1 or tonumber(value) or 1)
            if exports.ox_inventory:GetItemCount(source, oxItemCompat(itemName)) < required then
                return false
            end
        end

        return true
    end

    ---@deprecated read PlayerData.charinfo instead
    ---@return string
    function self.Functions.GetName()
        local charinfo = self.PlayerData.charinfo
        return ('%s %s'):format(charinfo.firstname, charinfo.lastname)
    end

    ---@param rep string
    ---@param getValue fun(value: number): number
    local function changeRep(rep, getValue)
        call(function(identifier)
            local reps = self.PlayerData.metadata.rep or {}
            reps[rep] = getValue(self.Functions.GetRep(rep))
            SetMetadata(identifier, 'rep', reps)
        end)
    end

    ---@deprecated use SetMetadata instead
    ---@param rep string
    ---@param amount number
    function self.Functions.AddRep(rep, amount)
        amount = tonumber(amount)
        if not rep or not amount then return end
        changeRep(rep, function(value) return value + amount end)
    end

    ---@deprecated use SetMetadata instead
    ---@param rep string
    ---@param amount number
    function self.Functions.RemoveRep(rep, amount)
        amount = tonumber(amount)
        if not rep or not amount then return end
        changeRep(rep, function(value) return math.max(value - amount, 0) end)
    end

    ---@deprecated use GetMetadata instead
    ---@param rep string
    ---@return number
    function self.Functions.GetRep(rep)
        local reps = self.PlayerData.metadata.rep
        return rep and reps and reps[rep] or 0
    end

    ---@deprecated
    ---@param methodName string
    ---@param handler function
    function self.Functions.AddMethod(methodName, handler)
        if type(methodName) ~= 'string' or not canOverrideMethod(methodName, self.Functions[methodName]) then return end
        self.Functions[methodName] = handler
    end

    ---@deprecated
    ---@param fieldName string
    ---@param data any
    function self.Functions.AddField(fieldName, data)
        if type(fieldName) ~= 'string' then return end
        self[fieldName] = data
    end

    if not self.Offline then
        QBX.RegisterPlayer(self)
        local ped = GetPlayerPed(self.PlayerData.source)
        SetPedArmour(ped, self.PlayerData.metadata.armor)
        -- At this point we are safe to emit new instance to third party resource for load handling
        UpdatePlayerData(self.PlayerData.source)
        Player(self.PlayerData.source).state:set('loadInventory', true, true)
        TriggerEvent('QBCore:Server:PlayerLoaded', self)
    end

    return self
end

exports('CreatePlayer', CreatePlayer)

---@param player Player
---@param groupType GroupType
---@param groupName string
---@param group? Job | Gang
local function addReturningMembership(player, groupType, groupName, group)
    local unregistered = getUnregisteredMemberships(player, groupType)
    local grade = unregistered[groupName]
    if not grade or not group or not group.grades[grade] then return end

    unregistered[groupName] = nil
    local key = groupType == GroupType.JOB and 'jobs' or 'gangs'
    local memberships = player.PlayerData[key]
    if type(memberships) ~= 'table' then memberships = {} end
    if memberships[groupName] then return end

    memberships[groupName] = grade

    local source = player.PlayerData.source
    SetPlayerData(source, key, memberships)
    TriggerEvent('qbx_core:server:onGroupUpdate', source, groupName, grade)
    TriggerClientEvent('qbx_core:client:onGroupUpdate', source, groupName, grade)
end

AddEventHandler('qbx_core:server:onJobUpdate', function(jobName, job)
    for src, player in pairs(QBX.Players) do
        addReturningMembership(player, GroupType.JOB, jobName, job)

        local playerData = player.PlayerData
        local storedJob = playerData.job.unregistered or playerData.job
        local isStored, hasJob = storedJob.name == jobName, playerData.job.name == jobName
        local jobGrade, lowestGrade = isStored and job?.grades[storedJob.grade.level], job?.grades[0]

        if hasJob or isStored and (jobGrade or lowestGrade) then
            local onduty = playerData.job.onduty
            if not hasJob then
                onduty = storedJob.onduty or false
                if QBX.Shared.ForceJobDefaultDutyAtLogin and job.defaultDuty ~= nil then onduty = job.defaultDuty end
            end

            if not job then
                playerData.job = {
                    name = 'unemployed',
                    label = 'Civilian',
                    isboss = false,
                    bankAuth = false,
                    onduty = true,
                    payment = 10,
                    grade = {
                        name = 'Freelancer',
                        level = 0,
                    },
                    unregistered = storedJob,
                }
            elseif jobGrade then
                storedJob.onduty = onduty
                storedJob.label = job.label
                storedJob.type = job.type or 'none'
                storedJob.grade.name = jobGrade.name
                storedJob.payment = jobGrade.payment or 0
                storedJob.isboss = jobGrade.isboss or false
                storedJob.bankAuth = jobGrade.bankAuth or false
                playerData.job = storedJob
            else
                playerData.job = {
                    name = jobName,
                    label = job.label,
                    type = job.type or 'none',
                    isboss = lowestGrade?.isboss or false,
                    bankAuth = lowestGrade?.bankAuth or false,
                    onduty = onduty,
                    payment = lowestGrade and (lowestGrade.payment or 0) or 30,
                    grade = {
                        name = lowestGrade?.name or 'No Grades',
                        level = 0,
                    },
                    unregistered = storedJob,
                }
            end

            UpdatePlayerData(src)
            TriggerEvent('QBCore:Server:OnJobUpdate', src, playerData.job)
            TriggerClientEvent('QBCore:Client:OnJobUpdate', src, playerData.job)
        end
    end
end)

AddEventHandler('qbx_core:server:onGangUpdate', function(gangName, gang)
    for src, player in pairs(QBX.Players) do
        addReturningMembership(player, GroupType.GANG, gangName, gang)

        local playerData = player.PlayerData
        local storedGang = playerData.gang.unregistered or playerData.gang
        local isStored = storedGang.name == gangName
        local gangGrade, lowestGrade = isStored and gang?.grades[storedGang.grade.level], gang?.grades[0]

        if playerData.gang.name == gangName or isStored and (gangGrade or lowestGrade) then
            if not gang then
                playerData.gang = {
                    name = 'none',
                    label = 'No Gang Affiliation',
                    isboss = false,
                    bankAuth = false,
                    grade = {
                        name = 'none',
                        level = 0
                    },
                    unregistered = storedGang,
                }
            elseif gangGrade then
                storedGang.label = gang.label
                storedGang.grade.name = gangGrade.name
                storedGang.isboss = gangGrade.isboss or false
                storedGang.bankAuth = gangGrade.bankAuth or false
                playerData.gang = storedGang
            else
                playerData.gang = {
                    name = gangName,
                    label = gang.label,
                    isboss = lowestGrade?.isboss or false,
                    bankAuth = lowestGrade?.bankAuth or false,
                    grade = {
                        name = lowestGrade?.name or 'No Grades',
                        level = 0,
                    },
                    unregistered = storedGang,
                }
            end

            UpdatePlayerData(src)
            TriggerEvent('QBCore:Server:OnGangUpdate', src, playerData.gang)
            TriggerClientEvent('QBCore:Client:OnGangUpdate', src, playerData.gang)
        end
    end
end)

---Save player info to database (make sure citizenid is the primary key in your database)
---@param source Source
function Save(source)
    local playerData = QBX.Players[source]?.PlayerData
    if not playerData then
        lib.print.error('QBX.PLAYER.SAVE - PLAYERDATA IS EMPTY!')
        return
    end

    local ped = GetPlayerPed(source)
    local playerState = Player(source)?.state

    if playerState.isLoggedIn then
        -- Before spawning, the ped is only a preview, so the stored position and health stay
        if not playerState.inApartment and not playerState.inProperty then
            local coords = GetEntityCoords(ped)
            playerData.position = vec4(coords.x, coords.y, coords.z, GetEntityHeading(ped))
        end

        playerData.metadata.health = GetEntityHealth(ped)
        playerData.metadata.armor = GetPedArmour(ped)
    end

    saveInBackground(playerData, playerData.position, CreateThread)
    assert(GetResourceState('qb-inventory') ~= 'started', 'qb-inventory is not compatible with qbx_core. use ox_inventory instead')
    lib.print.verbose(('%s PLAYER SAVED!'):format(playerData.name))
end

exports('Save', Save)

---@param playerData PlayerEntity
---@return boolean success
function SaveOffline(playerData)
    if not playerData then
        lib.print.error('SaveOffline - PLAYERDATA IS EMPTY!')
        return false
    end

    local success, err = pcall(storage.upsertPlayerEntity, {
        playerEntity = playerData,
        position = playerData.position
    })
    assert(GetResourceState('qb-inventory') ~= 'started', 'qb-inventory is not compatible with qbx_core. use ox_inventory instead')
    if not success then
        lib.print.error(('could not save offline player %s: %s'):format(playerData.citizenid, err))
        return false
    end

    lib.print.verbose(('%s OFFLINE PLAYER SAVED!'):format(playerData.name))
    return true
end

exports('SaveOffline', saveOfflineInBackground)

---@param identifier Source | string
---@param key string
---@param value any
function SetPlayerData(identifier, key, value)
    if type(key) ~= 'string' then return end

    local player = resolvePlayer(identifier)

    if not player then return end

    player.PlayerData[key] = value
    dropReplacedGroups(player.PlayerData)

    if player.Offline then
        SaveOffline(player.PlayerData)
    else
        UpdatePlayerData(identifier)
    end
end

exports('SetPlayerData', lockIfOffline(SetPlayerData))

---@param identifier Source | string
function UpdatePlayerData(identifier)
    local player = resolvePlayer(identifier)

    if not player or player.Offline then return end

    TriggerEvent('QBCore:Player:SetPlayerData', player.PlayerData)
    TriggerClientEvent('QBCore:Player:SetPlayerData', player.PlayerData.source, player.PlayerData)
end

exports('UpdatePlayerData', UpdatePlayerData)

---@param identifier Source | string
---@param metadata string
---@param value any
function SetMetadata(identifier, metadata, value)
    if type(metadata) ~= 'string' then return end

    local player = resolvePlayer(identifier)

    if not player then return end

    local numeric = numericMetadata[metadata]
    if numeric then
        value = tonumber(value)
        -- Defined in modules/lib.lua but not yet included in the external qbox_lib lint standard.
        if not qbx.math.isFinite(value) then -- luacheck: ignore
            lib.print.warn(('rejected non-finite value for metadata "%s"'):format(metadata))
            return
        end
        value = lib.math.clamp(value, numeric.min, numeric.max)
    end

    local oldValue

    if metadata:match('%.') then
        local metaTable, metaKey = metadata:match('([^%.]+)%.(.+)')

        if metaKey:match('%.') then
            lib.print.error('cannot set nested metadata more than 1 level deep')
            return
        end

        local nested = player.PlayerData.metadata[metaTable]
        if type(nested) ~= 'table' then
            lib.print.error(('cannot set nested metadata, %s is not a table'):format(metaTable))
            return
        end

        oldValue = nested[metaKey]
        nested[metaKey] = value

        metadata = metaTable
    else
        oldValue = player.PlayerData.metadata[metadata]

        player.PlayerData.metadata[metadata] = value
    end

    UpdatePlayerData(identifier)

    if not player.Offline then
        local playerState = Player(player.PlayerData.source).state

        TriggerClientEvent('qbx_core:client:onSetMetaData', player.PlayerData.source, metadata, oldValue, value)
        TriggerEvent('qbx_core:server:onSetMetaData', metadata,  oldValue, value, player.PlayerData.source)

        if numericMetadata[metadata] then
            if playerState[metadata] ~= value then
                playerState:set(metadata, value, true)
            end
        end

        if (metadata == 'isdead' or metadata == 'inlaststand') then
            -- some medical scripts never reset inlaststand, so it does not count while isdead changes
            local isStillDead = metadata == 'inlaststand' and player.PlayerData.metadata.isdead
            playerState:set('canUseWeapons', not (value or isStillDead), true)
        end
    end

    savePlayer(player)
end

exports('SetMetadata', lockIfOffline(SetMetadata))

---@param identifier Source | string
---@param metadata string
---@return any
function GetMetadata(identifier, metadata)
    if type(metadata) ~= 'string' then return end

    local player = resolvePlayer(identifier)

    if not player then return end

    if metadata:match('%.') then
        local metaTable, metaKey = metadata:match('([^%.]+)%.(.+)')

        if metaKey:match('%.') then
            lib.print.error('cannot get nested metadata more than 1 level deep')
            return
        end

        local nested = player.PlayerData.metadata[metaTable]
        if type(nested) ~= 'table' then return end

        return nested[metaKey]
    else
        return player.PlayerData.metadata[metadata]
    end
end

exports('GetMetadata', GetMetadata)

---@param identifier Source | string
---@param charInfo string
---@param value any
function SetCharInfo(identifier, charInfo, value)
    if type(charInfo) ~= 'string' then return end

    local player = resolvePlayer(identifier)

    if not player then return end

    --local oldCharInfo = player.PlayerData.charinfo[charInfo]

    player.PlayerData.charinfo[charInfo] = value

    if player.Offline then
        SaveOffline(player.PlayerData)
    else
        UpdatePlayerData(identifier)
    end
end

exports('SetCharInfo', lockIfOffline(SetCharInfo))

---@param source Source
---@param playerMoney table
---@param moneyType MoneyType
---@param amount number
---@param actionType 'add' | 'remove' | 'set'
---@param reason? string
---@param difference? number
local function emitMoneyEvents(source, playerMoney, moneyType, amount, actionType, reason, difference)
    local isSet = actionType == 'set'
    local isRemove = actionType == 'remove'

    TriggerClientEvent('hud:client:OnMoneyChange', source, moneyType, isSet and math.abs(difference) or amount, isSet and difference < 0 or isRemove, reason)
    TriggerClientEvent('QBCore:Client:OnMoneyChange', source, moneyType, amount, actionType, reason)
    TriggerEvent('QBCore:Server:OnMoneyChange', source, moneyType, amount, actionType, reason)

    if moneyType == 'bank' and isRemove then
        TriggerClientEvent('qb-phone:client:RemoveBankMoney', source, amount)
    end

    local oxMoneyType = toOxAccountName(moneyType)

    if accountsAsItems[oxMoneyType] then
        exports.ox_inventory:SetItem(source, oxMoneyType, playerMoney[moneyType])
    end
end

---@param value unknown
---@return number?
local function validateMoneyAmount(value)
    value = tonumber(value)
    -- Defined in modules/lib.lua but not yet included in the external qbox_lib lint standard.
    if not qbx.math.isFinite(value) then return end -- luacheck: ignore
    value = qbx.math.round(value)
    if value < 0 then return end
    return value
end

---@param event 'addMoney' | 'removeMoney' | 'setMoney'
---@param player Player
---@param moneyType MoneyType
---@param amount number
---@return boolean allowed false too if the player left while a hook waited
local function runMoneyHooks(event, player, moneyType, amount)
    local source = player.PlayerData.source
    local allowed = triggerEventHooks(event, { source = source, moneyType = moneyType, amount = amount })
    return allowed and (player.Offline or QBX.Players[source] == player)
end

---@param identifier Source | string
---@param moneyType MoneyType
---@param amount number
---@param reason? string
---@return boolean success if money was added
function AddMoney(identifier, moneyType, amount, reason)
    local player = resolvePlayer(identifier)

    if not player then return false end

    reason = reason or 'unknown'
    local validAmount = validateMoneyAmount(amount)

    if not validAmount or not player.PlayerData.money[moneyType] then return false end

    amount = validAmount

    if not runMoneyHooks('addMoney', player, moneyType, amount) then return false end

    player.PlayerData.money[moneyType] += amount

    if player.Offline then
        if not SaveOffline(player.PlayerData) then return false end
    else
        UpdatePlayerData(identifier)

        local tags = amount > 100000 and config.logging.role or nil
        local resource = GetInvokingResource() or cache.resource

        logger.log({
            source = resource,
            webhook = config.logging.webhook['playermoney'],
            event = 'AddMoney',
            color = 'lightgreen',
            tags = tags,
            message = ('**%s (citizenid: %s | id: %s)** $%s (%s) added, new %s balance: $%s reason: %s'):format(GetPlayerName(player.PlayerData.source), player.PlayerData.citizenid, player.PlayerData.source, amount, moneyType, moneyType, player.PlayerData.money[moneyType], reason),
            --oxLibTags = ('script:%s,playerName:%s,citizenId:%s,playerSource:%s,amount:%s,moneyType:%s,newBalance:%s,reason:%s'):format(resource, GetPlayerName(player.PlayerData.source), player.PlayerData.citizenid, player.PlayerData.source, amount, moneyType, player.PlayerData.money[moneyType], reason)
        })

        emitMoneyEvents(player.PlayerData.source, player.PlayerData.money, moneyType, amount, 'add', reason)
    end

    return true
end

exports('AddMoney', lockIfOffline(AddMoney))

---@param identifier Source | string
---@param moneyType MoneyType
---@param amount number
---@param reason? string
---@return boolean success if money was removed
function RemoveMoney(identifier, moneyType, amount, reason)
    local player = resolvePlayer(identifier)

    if not player then return false end

    reason = reason or 'unknown'
    local validAmount = validateMoneyAmount(amount)

    if not validAmount or not player.PlayerData.money[moneyType] then return false end

    amount = validAmount

    if not runMoneyHooks('removeMoney', player, moneyType, amount) then return false end

    for _, mType in pairs(config.money.dontAllowMinus) do
        if mType == moneyType then
            if (player.PlayerData.money[moneyType] - amount) < 0 then
                return false
            end
        end
    end

    player.PlayerData.money[moneyType] -= amount

    if player.Offline then
        if not SaveOffline(player.PlayerData) then return false end
    else
        UpdatePlayerData(identifier)

        local tags = amount > 100000 and config.logging.role or nil
        local resource = GetInvokingResource() or cache.resource

        logger.log({
            source = resource,
            webhook = config.logging.webhook['playermoney'],
            event = 'RemoveMoney',
            color = 'red',
            tags = tags,
            message = ('** %s (citizenid: %s | id: %s)** $%s (%s) removed, new %s balance: $%s reason: %s'):format(GetPlayerName(player.PlayerData.source), player.PlayerData.citizenid, player.PlayerData.source, amount, moneyType, moneyType, player.PlayerData.money[moneyType], reason),
            --oxLibTags = ('script:%s,playerName:%s,citizenId:%s,playerSource:%s,amount:%s,moneyType:%s,newBalance:%s,reason:%s'):format(resource, GetPlayerName(player.PlayerData.source), player.PlayerData.citizenid, player.PlayerData.source, amount, moneyType, player.PlayerData.money[moneyType], reason)
        })

        emitMoneyEvents(player.PlayerData.source, player.PlayerData.money, moneyType, amount, 'remove', reason)
    end

    return true
end

exports('RemoveMoney', lockIfOffline(RemoveMoney))

---@param identifier Source | string
---@param moneyType MoneyType
---@param amount number
---@param reason? string
---@return boolean success if money was set
function SetMoney(identifier, moneyType, amount, reason)
    local player = resolvePlayer(identifier)

    if not player then return false end

    reason = reason or 'unknown'
    local validAmount = validateMoneyAmount(amount)
    local oldAmount = player.PlayerData.money[moneyType]

    if not validAmount or not oldAmount then return false end

    amount = validAmount

    if not runMoneyHooks('setMoney', player, moneyType, amount) then return false end

    player.PlayerData.money[moneyType] = amount

    if player.Offline then
        if not SaveOffline(player.PlayerData) then return false end
    else
        UpdatePlayerData(identifier)

        local difference = amount - oldAmount
        local dirChange = difference < 0 and 'removed' or 'added'
        local absDifference = math.abs(difference)
        local tags = absDifference > 50000 and config.logging.role or {}
        local resource = GetInvokingResource() or cache.resource

        logger.log({
            source = resource,
            webhook = config.logging.webhook['playermoney'],
            event = 'SetMoney',
            color = difference < 0 and 'red' or 'green',
            tags = tags,
            message = ('**%s (citizenid: %s | id: %s)** $%s (%s) %s, new %s balance: $%s reason: %s'):format(GetPlayerName(player.PlayerData.source), player.PlayerData.citizenid, player.PlayerData.source, absDifference, moneyType, dirChange, moneyType, player.PlayerData.money[moneyType], reason),
        })

        emitMoneyEvents(player.PlayerData.source, player.PlayerData.money, moneyType, amount, 'set', reason, difference)
    end

    return true
end

exports('SetMoney', lockIfOffline(SetMoney))

---@param identifier Source | string
---@param moneyType MoneyType
---@return boolean | number amount or false if moneytype does not exist
function GetMoney(identifier, moneyType)
    if not moneyType then return false end

    local player = resolvePlayer(identifier)

    if not player then return false end

    return player.PlayerData.money[moneyType]
end

exports('GetMoney', GetMoney)

---@param source Source
---@param citizenid string
---@return boolean success
function DeleteCharacter(source, citizenid)
    if type(citizenid) ~= 'string' then return false end

    while logoutsInProgress[source] do Wait(10) end

    local license, license2 = GetPlayerIdentifierByType(source --[[@as string]], 'license'), GetPlayerIdentifierByType(source --[[@as string]], 'license2')
    local result, success = storage.fetchPlayerEntity(citizenid)?.license, false

    if not result then return false end

    if license == result or license2 == result then
        success = withCharacterLock(citizenid, deleteSavedPlayer, citizenid)
        if success then
            logger.log({
                source = 'qbx_core',
                webhook = config.logging.webhook['joinleave'],
                event = 'Character Deleted',
                color = 'red',
                message = ('**%s** deleted **%s**...'):format(GetPlayerName(source), citizenid, source),
            })
        end
    else
        DropPlayer(tostring(source), locale('info.exploit_dropped'))
        logger.log({
            source = 'qbx_core',
            webhook = config.logging.webhook['anticheat'],
            event = 'Anti-Cheat',
            color = 'white',
            tags = config.logging.role,
            message = ('%s has been dropped for character deleting exploit'):format(GetPlayerName(source)),
        })
    end

    return success
end

lib.callback.register('qbx_core:server:deleteCharacter', DeleteCharacter)

---@param citizenid string
function ForceDeleteCharacter(citizenid)
    local playerEntity = storage.fetchPlayerEntity(citizenid)
    if playerEntity and playerEntity.license then
        CreateThread(function()
            local success = withCharacterLock(citizenid, function()
                local player = GetPlayerByCitizenId(citizenid)
                if player then
                    DropPlayer(player.PlayerData.source --[[@as string]], 'An admin deleted the character which you are currently using')
                end

                return deleteSavedPlayer(citizenid)
            end)
            if success then
                logger.log({
                    source = 'qbx_core',
                    webhook = config.logging.webhook['joinleave'],
                    event = 'Character Force Deleted',
                    color = 'red',
                    message = ('Character **%s** got deleted'):format(citizenid),
                })
            end
        end)
    end
end

exports('DeleteCharacter', ForceDeleteCharacter)

---Generate unique values for player identifiers
---@param type UniqueIdType The type of unique value to generate
---@return string | number UniqueVal unique value generated
function GenerateUniqueIdentifier(type)
    local isUnique, uniqueId
    local table = config.player.identifierTypes[type]
    repeat
        uniqueId = table.valueFunction()
        isUnique = storage.fetchIsUnique(type, uniqueId)
    until isUnique
    return uniqueId
end

exports('GenerateUniqueIdentifier', GenerateUniqueIdentifier)
