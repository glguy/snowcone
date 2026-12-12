-- The legacy GeoIP databases, through mygeoip when snowcone is built with
-- libGeoIP. A database is opened when first asked for, and held in
-- runtime/resources; each generation closes the ones before as it
-- activates, so /reload finds a database installed since, and tries
-- again one that failed to open. HUB.state.geoip keeps their resource
-- ids by edition, and false for one that failed.

local resources <const> = require 'hub.runtime.resources'

local M = {}

function M.init_state(S)
    S.geoip = S.geoip or {}
end

--- Close the databases the generation before opened.
function M.activate()
    for _, id in pairs(HUB.state.geoip) do
        if id then resources.close(id) end
    end
    HUB.state.geoip = {}
end

--- A database of an edition (mygeoip.GEOIP_*), or nil when snowcone has
--- no mygeoip or the database can't be opened.
---@param edition integer
---@return mygeoip.Db|nil
function M.open(edition)
    if not mygeoip then return nil end
    local ids = HUB.state.geoip
    local id = ids[edition]
    if id == false then return nil end
    local db = id and resources.get(id)
    if db then return db end
    local ok, opened = pcall(mygeoip.open_db, edition)
    if not ok then
        ids[edition] = false
        return nil
    end
    ids[edition] = resources.add('geoip', 'geoip', opened, 'close')
    return opened
end

return M
