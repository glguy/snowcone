-- The replies to our INVITE that name the nick but not the channel, so
-- chat places them in the channel's buffer by the INVITE's label
-- (chat.invite); a reply naming the channel is placed by it, as
-- RPL_INVITING or a channel error (chat/channel_errors.lua). The hide
-- rules' check knows them as commands a buffer can hold (chat/hide.lua).
--
-- A nick on another server is checked for +R and +g by its own server,
-- after our labeled reply has ended, so that refusal comes unlabeled and
-- stays in the console.

local N <const> = require 'hub.lib.numerics'

return {
    [N.ERR_NOSUCHNICK] = true,      -- <nick> :reason
    [N.RPL_AWAY] = true,            -- <nick> :message, after RPL_INVITING
    [N.ERR_NONONREG] = true,        -- they hear only from accounts (+R)
    [N.ERR_USERNOTONSERV] = true,   -- a &channel, and they are on another server
    [N.ERR_TARGCHANGE] = true,      -- we have changed targets too fast
    [N.ERR_TARGUMODEG] = true,      -- they hear only from those they accept (+g)
}
