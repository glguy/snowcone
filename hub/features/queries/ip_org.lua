-- The organization and AS number of an address: MaxMind's
-- GeoLite2-ASN.mmdb in the configuration directory through the optional
-- mmdb library, which reads the file in Lua, else the legacy GeoIP
-- databases (runtime/geoip.lua), else nothing.

local path   <const> = require 'pl.path'
local config <const> = require 'hub.runtime.config'
local geoip  <const> = require 'hub.runtime.geoip'
local log    <const> = require 'hub.runtime.log'

local M = {}

-- Opened once per generation, when first needed
local lookup_impl

local function open()
    local has_mmdb, mmdb = pcall(require, 'mmdb')
    if has_mmdb then
        local filename = path.join(config.config_dir(), 'GeoLite2-ASN.mmdb')
        local ok, db = pcall(mmdb.open, filename)
        if ok then
            return function(addr)
                local result
                if addr:find '%.' then
                    result = db:search_ipv4(addr)
                elseif addr:find ':' then
                    result = db:search_ipv6(addr)
                end
                if result then
                    return result.autonomous_system_organization, result.autonomous_system_number
                end
            end
        elseif path.exists(filename) then
            log.add('error', '%s: %s', filename, tostring(db))
        end
    end

    if mygeoip then
        local isp, asn6 = mygeoip.GEOIP_ISP_EDITION, mygeoip.GEOIP_ASNUM_EDITION_V6
        -- through runtime/geoip each time: a reload closes the databases
        return function(addr)
            if addr:find '%.' then
                local db = geoip.open(isp)
                return db and db:get_name_by_addr(addr)
            elseif addr:find ':' then
                local db = geoip.open(asn6)
                return db and db:get_name_by_addr_v6(addr)
            end
        end
    end

    return function() end
end

--- Replace the lookup, for tests; nil goes back to the databases.
function M.set_impl(f)
    lookup_impl = f
end

--- Organization and AS number of an address, when known. An address the
--- database can't read, as a server may send one, is unknown.
---@param addr string
---@return string|nil org
---@return integer|nil asn
function M.lookup(addr)
    if lookup_impl == nil then
        lookup_impl = open()
    end
    local ok, org, asn = pcall(lookup_impl, addr)
    if ok then
        return org, asn
    end
end

return M
