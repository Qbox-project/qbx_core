local enable = GetConvar('qbx:enableVehiclePersistence', 'false') == 'true'
local full = GetConvar('qbx:vehiclePersistenceType', 'semi') == 'full'

---@class VehicleServerValues
---@field persisted? boolean
---@field vehicleid? integer
---@field plate? string

---Values set by the server. The client that owns a vehicle can also change its states and its plate.
---@type table<string, VehicleServerValues> by the name of the vehicle's state bag
local serverValues = {}

---@param bagName string
---@param key 'persisted' | 'vehicleid' | 'plate'
---@param value any
local function setServerValue(bagName, key, value)
    serverValues[bagName] = serverValues[bagName] or {}
    serverValues[bagName][key] = value
end

---@param vehicle number
---@return string
local function getBagName(vehicle)
    return ('entity:%d'):format(NetworkGetNetworkIdFromEntity(vehicle))
end

---A persisted vehicle will respawn when deleted. Only works for player owned vehicles.
---Vehicles spawned using lib are automatically persisted
---@param vehicle number
---@param plate? string stored plate, by default the plate the vehicle has at this moment
local function enablePersistence(vehicle, plate)
    Entity(vehicle).state:set('persisted', true, true)
    if enable then setServerValue(getBagName(vehicle), 'plate', plate or GetVehicleNumberPlateText(vehicle)) end
end

exports('EnablePersistence', enablePersistence)

---A vehicle without persistence will not respawn when deleted.
---@param vehicle number
function DisablePersistence(vehicle)
    Entity(vehicle).state:set('persisted', nil, true)
end

exports('DisablePersistence', DisablePersistence)

if not enable then return end

assert(lib.checkDependency('qbx_vehicles', '1.4.1', true))

for _, key in ipairs({ 'persisted', 'vehicleid' }) do
    AddStateBagChangeHandler(key, '', function(bagName, _, value, writer)
        if writer == 0 then setServerValue(bagName, key, value) end
    end)
end

---@param vehicle number
---@return VehicleServerValues
local function getServerValues(vehicle)
    return serverValues[getBagName(vehicle)] or {}
end

---@param values VehicleServerValues
---@return integer?
local function getVehicleId(values)
    return values.vehicleid or values.plate and exports.qbx_vehicles:GetVehicleIdByPlate(values.plate)
end

---@param vehicle number
---@param vehicleId integer
---@param options { props?: table, coords?: vector4 }
local function storeVehicle(vehicle, vehicleId, options)
    -- older versions of qbx_vehicles only look at the state, which the client can change
    if DoesEntityExist(vehicle) and Entity(vehicle).state.vehicleid ~= vehicleId then
        Entity(vehicle).state:set('vehicleid', vehicleId, false)
    end

    options.vehicleId = vehicleId
    exports.qbx_vehicles:SaveVehicle(vehicle, options)
end

local maxReportDistance <const> = 10.0

---The final update arrives after leaving the seat, when the ped can already be far from the vehicle's centre.
---@param src number
---@param vehicle number
---@return boolean
local function canReportVehicle(src, vehicle)
    local ped = GetPlayerPed(src)
    if ped == 0 or not DoesEntityExist(vehicle) then return false end
    return GetVehiclePedIsIn(ped, true) == vehicle
        or GetLastPedInVehicleSeat(vehicle, -1) == ped
        or #(GetEntityCoords(ped) - GetEntityCoords(vehicle)) <= maxReportDistance
end

---@param value unknown
---@return boolean
local function isValidLevel(value)
    return value == 'deleted' or (type(value) == 'number' and value == value and value >= 0 and value <= 1000)
end

---Damage tables (broken windows/doors, burst tyres) only hold small integer indexes and states.
---@param value unknown
---@return boolean
local function isValidDamageTable(value)
    if value == 'deleted' then return true end
    if type(value) ~= 'table' then return false end
    local count = 0
    for k, v in pairs(value) do
        count += 1
        if count > 64 or math.type(k) ~= 'integer' or math.type(v) ~= 'integer' or k < 0 or k > 64 or v < 0 or v > 64 then
            return false
        end
    end
    return true
end

---Reports that wait for the second check. Newer values for the same vehicle are added to them.
---@type table<number, { netId: number, diff: table }>
local waitingReports = {}

RegisterNetEvent('qbx_core:server:vehiclePropsChanged', function(netId, diff)
    local src = source
    if type(diff) ~= 'table' then return end

    local waiting = waitingReports[src]
    if waiting and waiting.netId == netId then
        for key, value in pairs(diff) do waiting.diff[key] = value end
        return
    end

    local vehicle = NetworkGetEntityFromNetworkId(netId)
    if not canReportVehicle(src, vehicle) then
        waiting = { netId = netId, diff = diff }
        waitingReports[src] = waiting
        Wait(200) -- the first report after getting in can arrive before the seat is synced
        if waitingReports[src] == waiting then waitingReports[src] = nil end
        if not canReportVehicle(src, vehicle) then return end
    end

    local vehicleId = getVehicleId(getServerValues(vehicle))
    if not vehicleId then return end

    local props = exports.qbx_vehicles:GetPlayerVehicle(vehicleId)?.props
    if not props then return end

    for _, key in ipairs({ 'fuelLevel', 'oilLevel' }) do
        if diff[key] ~= nil and not isValidLevel(diff[key]) then diff[key] = nil end
    end

    for _, key in ipairs({ 'windows', 'doors', 'tyres' }) do
        if diff[key] ~= nil and not isValidDamageTable(diff[key]) then diff[key] = nil end
    end

    if diff.bodyHealth then
        props.bodyHealth = GetVehicleBodyHealth(vehicle)
    end

    if diff.engineHealth then
        props.engineHealth = GetVehicleEngineHealth(vehicle)
    end

    if diff.tankHealth then
        props.tankHealth = GetVehiclePetrolTankHealth(vehicle)
    end

    if diff.fuelLevel then
        props.fuelLevel = diff.fuelLevel ~= 'deleted' and diff.fuelLevel or nil
    end

    if diff.oilLevel then
        props.oilLevel = diff.oilLevel ~= 'deleted' and diff.oilLevel or nil
    end

    if diff.dirtLevel then
        props.dirtLevel = GetVehicleDirtLevel(vehicle)
    end

    if diff.windows then
        props.windows = diff.windows ~= 'deleted' and diff.windows or nil
    end

    if diff.doors then
        props.doors = diff.doors ~= 'deleted' and diff.doors or nil
    end

    if diff.tyres then
        props.tyres = diff.tyres ~= 'deleted' and diff.tyres or nil
    end

    storeVehicle(vehicle, vehicleId, { props = props })
end)

local function getPedsInVehicleSeats(vehicle)
    local occupants = {}
    local occupantsI = 1
    for i = -1, 7 do
        local ped = GetPedInVehicleSeat(vehicle, i)
        if ped ~= 0 then
            occupants[occupantsI] = {
                ped = ped,
                seat = i,
            }
            occupantsI += 1
        end
    end
    return occupants
end

AddEventHandler('entityRemoved', function(entity)
    local values = getServerValues(entity)
    serverValues[getBagName(entity)] = nil
    if not values.persisted then return end

    local sessionId = Entity(entity).state.sessionId
    local coords = GetEntityCoords(entity)
    local heading = GetEntityHeading(entity)
    local bucket = GetEntityRoutingBucket(entity)
    local passengers = getPedsInVehicleSeats(entity)

    local vehicleId = getVehicleId(values)
    local playerVehicle = vehicleId and exports.qbx_vehicles:GetPlayerVehicle(vehicleId)
    if not playerVehicle then return end

    if DoesEntityExist(entity) then
        Entity(entity).state:set('persisted', nil, true)
        DeleteVehicle(entity)
    end

    local _, veh = qbx.spawnVehicle({
        model = playerVehicle.modelName or playerVehicle.props.model,
        spawnSource = vec4(coords.x, coords.y, coords.z, heading),
        bucket = bucket,
        props = playerVehicle.props
    })

    Entity(veh).state:set('sessionId', sessionId, true)
    Entity(veh).state:set('vehicleid', vehicleId, false)

    for i = 1, #passengers do
        local passenger = passengers[i]
        SetPedIntoVehicle(passenger.ped, veh, passenger.seat)
    end
end)

if not full then return end

local cachedVehicles = {}
local vehicleSpawnQueue = {}
local isProcessingQueue = false
local config = require 'config.server'

---@param id number
---@return boolean
local function isVehicleSpawned(id)
    local vehicles = GetGamePool('CVehicle')

    for i = 1, #vehicles do
        local vehicle = vehicles[i]
        -- only the state is left of a vehicle that was spawned before this resource restarted
        if getServerValues(vehicle).vehicleid == id or Entity(vehicle).state.vehicleid == id then
            return true
        end
    end

    return false
end

---Aircraft spawn a bit higher than they stood.
---@param vehicle number
---@return vector4
local function getSpawnCoords(vehicle)
    local coords, vehicleType = GetEntityCoords(vehicle), GetVehicleType(vehicle)
    local height = (vehicleType == 'heli' or vehicleType == 'plane') and 1.0 or 0.0
    return vec4(coords.x, coords.y, coords.z + height, GetEntityHeading(vehicle))
end

---@param vehicle number
local function saveVehicle(vehicle)
    local vehicleId = getVehicleId(getServerValues(vehicle))
    if not vehicleId then return end

    local props = exports.qbx_vehicles:GetPlayerVehicle(vehicleId)?.props
    if not props or not DoesEntityExist(vehicle) then return end

    props.bodyHealth = GetVehicleBodyHealth(vehicle)
    props.engineHealth = GetVehicleEngineHealth(vehicle)
    props.tankHealth = GetVehiclePetrolTankHealth(vehicle)
    props.dirtLevel = GetVehicleDirtLevel(vehicle)

    storeVehicle(vehicle, vehicleId, { props = props, coords = getSpawnCoords(vehicle) })
end

--- Save all vehicle positions to the database
local function saveAllVehicle()
    local vehicles = GetGamePool('CVehicle')
    for i = 1, #vehicles do
        local vehicle = vehicles[i]
        if DoesEntityExist(vehicle) and getServerValues(vehicle).persisted then
            saveVehicle(vehicle)
        end
    end
end

---@param request { coords: vector4, id: number, model: string, props: table }
local function processSpawnRequest(request)
    if isVehicleSpawned(request.id) then return end

    local _, veh = qbx.spawnVehicle({
        spawnSource = vec4(request.coords.x, request.coords.y, request.coords.z, request.coords.w),
        model = request.model,
        props = request.props
    })

    TriggerClientEvent('qbx_core:client:removeVehZone', -1, request.id)
    cachedVehicles[request.id] = nil
    Entity(veh).state:set('vehicleid', request.id, false)
    config.setVehicleLock(veh, config.persistence.lockState)
end

---@param coords vector4
---@param id number
---@param model string
---@param props table
local function spawnVehicle(coords, id, model, props)
    if not coords or not id or not model or not props then return end

    vehicleSpawnQueue[#vehicleSpawnQueue+1] = {
        coords = coords,
        id = id,
        model = model,
        props = props
    }

    if not isProcessingQueue then
        isProcessingQueue = true

        CreateThread(function()
            while #vehicleSpawnQueue > 0 do
                local request = table.remove(vehicleSpawnQueue, 1)
                local success, err = pcall(processSpawnRequest, request)
                if not success then
                    lib.print.error(('could not spawn vehicle %s: %s'):format(request.id, err))
                end
            end

            isProcessingQueue = false
        end)
    end
end

lib.callback.register('qbx_core:server:getVehiclesToSpawn', function()
    return cachedVehicles
end)

-- Clients call the callback above with every version of qbx_vehicles
assert(lib.checkDependency('qbx_vehicles', '1.5.0', true))

AddEventHandler('onResourceStart', function(resourceName)
    if resourceName ~= 'qbx_vehicles' then return end

    local vehicles = exports.qbx_vehicles:GetPlayerVehicles({ states = 0 })
    if not vehicles then return end

    for i = 1, #vehicles do
        local vehicle = vehicles[i]
        if vehicle.coords and vehicle.props and vehicle.props.plate and not isVehicleSpawned(vehicle.id) then
            cachedVehicles[vehicle.id] = vehicle.coords
        end
    end
end)

AddEventHandler('onResourceStop', function(resourceName)
    if resourceName ~= cache.resource then return end

    saveAllVehicle()
end)

AddEventHandler('txAdmin:events:scheduledRestart', function(eventData)
    if eventData.secondsRemaining ~= 60 then return end

    saveAllVehicle()
end)

RegisterNetEvent('qbx_core:server:spawnVehicle', function(id, coords)
    if not id or not coords then return end

    local cachedCoords = cachedVehicles[id]
    if not cachedCoords or
        cachedCoords.x ~= coords.x or
        cachedCoords.y ~= coords.y or
        cachedCoords.z ~= coords.z or
        cachedCoords.w ~= coords.w then
        return
    end

    local vehicle = exports.qbx_vehicles:GetPlayerVehicle(id, { states = 0 })
    if not vehicle or not vehicle.modelName or not vehicle.props then return end

    spawnVehicle(coords, id, vehicle.modelName, vehicle.props)
end)

RegisterNetEvent('qbx_core:server:vehiclePositionChanged', function(netId)
    local vehicle = NetworkGetEntityFromNetworkId(netId)
    if not canReportVehicle(source, vehicle) then return end

    local vehicleId = getVehicleId(getServerValues(vehicle))
    if not vehicleId then return end

    storeVehicle(vehicle, vehicleId, { coords = getSpawnCoords(vehicle) })
end)