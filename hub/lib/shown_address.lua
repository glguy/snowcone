-- An IP address as a server gives it, or nil when the server won't say.
-- Solanum and OFTC hybrid show an address they hide from us as
-- 255.255.255.255, and a spoofed client's, which they don't know, as 0
-- (Solanum's m_whois.c and m_who.c; hybrid's notices); some replies
-- leave the field empty.

--- The address, or nil for one of the values that stand for none.
---@param ip string|nil
---@return string|nil
return function(ip)
    if ip ~= nil and ip ~= '' and ip ~= '0' and ip ~= '255.255.255.255' then return ip end
end
