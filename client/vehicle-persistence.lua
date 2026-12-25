local enable = GetConvar('qbx:enableVehiclePersistence', 'false') == 'true'
local full = GetConvar('qbx:vehiclePersistenceType', 'semi') == 'full'

if not enable then return end

local cachedProps
local netId
local vehicle
local seat
local drives = 0

local zones = {}
local watchedKeys = {
    'bodyHealth',
    'engineHealth',
    'tankHealth',
    'fuelLevel',
    'oilLevel',
    'dirtLevel',
    'windows',
    'doors',
    'tyres',
}

---Calculates the difference in values of two tables for the watched keys.
---If the second table does not have a value that the first table has, it will be marked 'deleted'.
---Without a first table, every key counts as changed.
---@param tbl1? table
---@param tbl2 table
---@return table diff
---@return boolean hasChanged if diff table is not empty
local function calculateDiff(tbl1, tbl2)
    local diff = {}
    local hasChanged = false

    for i = 1, #watchedKeys do
        local key = watchedKeys[i]
        local val1 = tbl1?[key]
        local val2 = tbl2[key]

        local bothTables = type(val1) == "table" and type(val2) == "table"
        local equal = tbl1 and ((bothTables and lib.table.matches(val1, val2)) or (val1 == val2))

        if not equal then
            diff[key] = val2 == nil and 'deleted' or val2
            hasChanged = true
        end
    end

    return diff, hasChanged
end

local function sendPropsDiff()
    if not Entity(vehicle).state.persisted then return end

    if full then TriggerServerEvent('qbx_core:server:vehiclePositionChanged', netId) end

    local newProps = lib.getVehicleProperties(vehicle)
    if not newProps then return end

    local diff, hasChanged = calculateDiff(cachedProps, newProps)
    cachedProps = newProps
    if not hasChanged then return end

    TriggerServerEvent('qbx_core:server:vehiclePropsChanged', netId, diff)
end

---@param vehicles table
local function createVehicleZones(vehicles)
    for id, coords in pairs(vehicles) do
        if not zones[id] then
            zones[id] = lib.points.new({
                distance = 75.0,
                coords = coords,
                onEnter = function()
                    TriggerServerEvent('qbx_core:server:spawnVehicle', id, coords)
                end
            })
        end
    end
end

lib.onCache('seat', function(newSeat)
    if newSeat == -1 then
        seat = -1
        vehicle = cache.vehicle
        netId = NetworkGetNetworkIdFromEntity(vehicle)
        cachedProps = nil
        drives += 1
        local drive = drives
        CreateThread(function()
            Wait(1000) -- fuel scripts set the level just after getting in
            while seat == -1 and drive == drives do
                sendPropsDiff()
                Wait(10000)
            end
        end)
    elseif seat == -1 then
        seat = nil
        sendPropsDiff()
        vehicle = nil
        netId = nil
    end
end)

if not full then return end

AddEventHandler('QBCore:Client:OnPlayerLoaded', function()
    local vehicles = lib.callback.await('qbx_core:server:getVehiclesToSpawn', 2500)
    if not vehicles then return end

    createVehicleZones(vehicles)
end)

RegisterNetEvent('qbx_core:client:removeVehZone', function(id)
    if not zones[id] then return end

    zones[id]:remove()
    zones[id] = nil
end)