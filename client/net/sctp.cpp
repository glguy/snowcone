#include "net/sctp.hpp"

#ifdef SNOWCONE_HAVE_KERNEL_SCTP

namespace net {

auto set_irc_options(sctp::socket& socket, boost::system::error_code& ec) -> void
{
    socket.set_option(sctp::nodelay{1}, ec);
    if (ec) return;

    sctp_initmsg init{};
    init.sinit_num_ostreams = 1;
    init.sinit_max_instreams = 1;
    socket.set_option(sctp::initmsg{init}, ec);
    if (ec) return;

    sctp_rtoinfo rto{};
    rto.srto_initial = 3000;
    rto.srto_min = 1000;
    rto.srto_max = 10000;
    socket.set_option(sctp::rtoinfo{rto}, ec);
    if (ec) return;

    // The wildcard address and SCTP_FUTURE_ASSOC (0): every path of the
    // association to come. Fields left 0 keep the kernel's values.
    sctp_paddrparams paths{};
    paths.spp_assoc_id = SCTP_FUTURE_ASSOC;
    paths.spp_hbinterval = 5000;
    paths.spp_pathmaxrxt = 50;
    paths.spp_flags = SPP_HB_ENABLE;
    socket.set_option(sctp::peer_addr_params{paths}, ec);
    if (ec) return;

    sctp_assocparams assoc{};
    assoc.sasoc_assoc_id = SCTP_FUTURE_ASSOC;
    assoc.sasoc_asocmaxrxt = 50;
    socket.set_option(sctp::assocparams{assoc}, ec);
    if (ec) return;

    for (int type = SCTP_SN_TYPE_BASE; type <= SCTP_SN_TYPE_MAX; type++)
    {
        sctp_event off{};
        off.se_assoc_id = SCTP_FUTURE_ASSOC;
        off.se_type = static_cast<decltype(off.se_type)>(type);
        off.se_on = 0;
        socket.set_option(sctp::event{off}, ec);
        // A kernel older than these headers refuses a type it doesn't
        // have, and so can't deliver. One older than Linux 5.0 has no
        // SCTP_EVENT, and delivers no notification it isn't asked for.
        if (ec == boost::system::errc::no_protocol_option)
        {
            ec.clear();
            return;
        }
        if (ec == boost::system::errc::invalid_argument)
        {
            ec.clear();
        }
        if (ec) return;
    }
}

} // namespace net

#endif
