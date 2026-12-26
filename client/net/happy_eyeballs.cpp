#include "net/happy_eyeballs.hpp"

#include "net/cloexec.hpp"
#include "net/sctp.hpp"

#include <boost/asio/post.hpp>

#include <algorithm>
#include <chrono>
#include <deque>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

namespace {

namespace asio = boost::asio;
using tcp = asio::ip::tcp;

std::chrono::milliseconds constexpr attempt_delay{250};
std::chrono::milliseconds constexpr resolution_delay{50};

// "No records for this family" results, as opposed to real resolver failures.
auto is_name_not_found(boost::system::error_code const& error) -> bool
{
    return error == asio::error::host_not_found ||
           error == asio::error::no_data;
}

// Failures that say more about this host's local network setup than about the
// remote server, e.g. an instant failure from IPv6 on a machine without a
// default IPv6 route. They should not mask a more informative error.
auto is_local_unreachable(boost::system::error_code const& error) -> bool
{
    return error == asio::error::network_unreachable ||
           error == asio::error::network_down ||
           error == asio::error::host_unreachable ||
           error == asio::error::address_family_not_supported;
}

/// The state of one happy_eyeballs::async_connect (RFC 8305), owned by its
/// pending operations. Everything runs on the socket's executor, on the one
/// thread that runs the io_context. Names resolve as for TCP, whatever the
/// protocol: the address and port of each answer are the same.
template <typename Protocol, typename Handler>
struct ConnectOperation : std::enable_shared_from_this<ConnectOperation<Protocol, Handler>>
{
    using Socket = asio::basic_stream_socket<Protocol>;
    using Endpoint = asio::ip::basic_endpoint<Protocol>;

    Socket& socket_;
    happy_eyeballs::Setup<Protocol> setup_;
    std::optional<tcp> family_; ///< the only family to try, if one is
    tcp::resolver ipv4_resolver_;
    tcp::resolver ipv6_resolver_;
    asio::steady_timer timer_;
    asio::steady_timer resolution_timer_;
    Handler handler_;
    asio::cancellation_slot associated_cancellation_;
    std::string host_;
    std::string service_;
    std::deque<Endpoint> ipv4_endpoints_;
    std::deque<Endpoint> ipv6_endpoints_;
    std::vector<std::shared_ptr<Socket>> attempts_;
    boost::system::error_code ipv4_resolve_error_;
    boost::system::error_code ipv6_resolve_error_;
    boost::system::error_code ipv4_connect_error_;
    boost::system::error_code ipv6_connect_error_;
    bool ipv4_resolved_ = false;
    bool ipv6_resolved_ = false;
    bool prefer_ipv6_ = true;
    bool timer_pending_ = false;
    bool stagger_elapsed_ = false;
    bool resolution_timer_pending_ = false;
    bool resolution_delay_elapsed_ = false;
    bool done_ = false;
    std::size_t active_attempts_ = 0;
    std::size_t timer_generation_ = 0;
    std::size_t resolution_timer_generation_ = 0;

    /// Nothing starts until start()
    ConnectOperation(
        Socket& socket,
        happy_eyeballs::Setup<Protocol> setup,
        std::optional<tcp> const family,
        Handler handler,
        asio::cancellation_slot associated_cancellation,
        std::string host,
        std::string service
    )
        : socket_{socket}
        , setup_{std::move(setup)}
        , family_{family}
        , ipv4_resolver_{socket.get_executor()}
        , ipv6_resolver_{socket.get_executor()}
        , timer_{socket.get_executor()}
        , resolution_timer_{socket.get_executor()}
        , handler_{std::move(handler)}
        , associated_cancellation_{associated_cancellation}
        , host_{std::move(host)}
        , service_{std::move(service)}
    {
    }

    /// Hook up the caller's cancellation slot, then start the AAAA and A
    /// queries, or the one for family_. Must be called owned by a shared_ptr.
    auto start() -> void
    {
        // Weak, so an operation that has finished isn't kept alive by a slot
        // the caller hasn't reused yet. The handler runs from the emit, so
        // cancel() must not clear the slot; the posted completion does.
        if (associated_cancellation_.is_connected())
        {
            std::weak_ptr<ConnectOperation> weak = this->shared_from_this();
            associated_cancellation_.assign([weak](asio::cancellation_type const type) {
                if (auto const self = weak.lock(); self && type != asio::cancellation_type::none)
                {
                    self->cancel();
                }
            });
        }

        // A family that isn't to be tried counts as answered, with nothing
        ipv6_resolved_ = family_ == tcp::v4();
        ipv4_resolved_ = family_ == tcp::v6();

        // RFC 8305: send the AAAA query first.
        auto self = this->shared_from_this();
        if (not ipv6_resolved_)
        {
            ipv6_resolver_.async_resolve(
                tcp::v6(),
                host_,
                service_,
                [self](boost::system::error_code const error, tcp::resolver::results_type const& results) {
                    self->resolved(true, error, results);
                }
            );
        }
        if (not ipv4_resolved_)
        {
            ipv4_resolver_.async_resolve(
                tcp::v4(),
                host_,
                service_,
                [self](boost::system::error_code const error, tcp::resolver::results_type const& results) {
                    self->resolved(false, error, results);
                }
            );
        }
    }

    /// Record one family's answer (dropping v4-mapped addresses from the
    /// AAAA answer), then start an attempt now or schedule one
    auto resolved(
        bool const ipv6,
        boost::system::error_code const error,
        tcp::resolver::results_type const& results
    ) -> void
    {
        if (done_)
        {
            return;
        }

        auto& endpoints = ipv6 ? ipv6_endpoints_ : ipv4_endpoints_;
        auto& family_resolved = ipv6 ? ipv6_resolved_ : ipv4_resolved_;
        auto& resolve_error = ipv6 ? ipv6_resolve_error_ : ipv4_resolve_error_;
        family_resolved = true;
        if (error)
        {
            resolve_error = error;
        }
        else
        {
            for (auto const& result : results)
            {
                // Some platforms (macOS) answer an AAAA query for an IPv4
                // literal with its v4-mapped form. The IPv4 query already
                // yields that address, so don't count it as an IPv6 endpoint.
                auto const address = result.endpoint().address();
                if (ipv6 && address.is_v6() && address.to_v6().is_v4_mapped())
                {
                    continue;
                }
                endpoints.push_back(Endpoint{address, result.endpoint().port()});
            }
        }

        if (active_attempts_ == 0)
        {
            start_next();
        }
        else if (has_endpoints() && stagger_elapsed_)
        {
            start_next();
        }
        else if (has_endpoints() && not timer_pending_)
        {
            schedule_next();
        }
    }

    /// Whether any address is left to try
    auto has_endpoints() const -> bool
    {
        return not ipv4_endpoints_.empty() || not ipv6_endpoints_.empty();
    }

    /// Take the next address, alternating families and falling back to the
    /// other family when the preferred one has none left
    auto take_endpoint() -> std::optional<Endpoint>
    {
        auto& preferred = prefer_ipv6_ ? ipv6_endpoints_ : ipv4_endpoints_;
        auto& alternate = prefer_ipv6_ ? ipv4_endpoints_ : ipv6_endpoints_;
        auto* source = not preferred.empty() ? &preferred : not alternate.empty() ? &alternate : nullptr;
        if (not source)
        {
            return {};
        }

        auto endpoint = source->front();
        source->pop_front();
        prefer_ipv6_ = not endpoint.address().is_v6();
        return endpoint;
    }

    /// Start a connection attempt to the next address, unless the first
    /// attempt should wait the resolution delay for AAAA answers. With no
    /// address left and nothing pending, finish with the best failure.
    /// Schedules the next attempt while more may come.
    auto start_next() -> void
    {
        if (done_)
        {
            return;
        }

        if (resolution_timer_pending_ && (ipv6_resolved_ || not ipv6_endpoints_.empty()))
        {
            ++resolution_timer_generation_;
            resolution_timer_pending_ = false;
            resolution_timer_.cancel();
        }
        if (
            active_attempts_ == 0 &&
            not ipv4_endpoints_.empty() &&
            ipv6_endpoints_.empty() &&
            not ipv6_resolved_ &&
            not resolution_delay_elapsed_
        )
        {
            if (not resolution_timer_pending_)
            {
                schedule_resolution_delay();
            }
            return;
        }

        if (timer_pending_)
        {
            ++timer_generation_;
            timer_pending_ = false;
            timer_.cancel();
        }

        auto const endpoint = take_endpoint();
        if (not endpoint)
        {
            if (active_attempts_ == 0 && ipv4_resolved_ && ipv6_resolved_)
            {
                finish_failure();
            }
            return;
        }

        stagger_elapsed_ = false;
        auto attempt = std::make_shared<Socket>(socket_.get_executor());
        attempts_.push_back(attempt);
        ++active_attempts_;

        auto self = this->shared_from_this();

        // Open the socket close-on-exec so that neither the winner nor any
        // in-flight or losing attempt can leak into a spawned process. Setup
        // failing fails the attempt as an open would.
        boost::system::error_code open_error;
        open_cloexec(*attempt, endpoint->protocol(), open_error);
        if (not open_error && setup_)
        {
            setup_(*attempt, open_error);
        }
        if (open_error)
        {
            // Report through the normal completion path, but not re-entrantly.
            asio::post(socket_.get_executor(), [self, attempt, endpoint = *endpoint, open_error] {
                self->attempt_finished(attempt, endpoint, open_error);
            });
        }
        else
        {
            attempt->async_connect(
                *endpoint,
                [self, attempt, endpoint = *endpoint](boost::system::error_code const error) {
                    self->attempt_finished(attempt, endpoint, error);
                }
            );
        }

        if (has_endpoints() || not ipv4_resolved_ || not ipv6_resolved_)
        {
            schedule_next();
        }
    }

    /// Start the next attempt after attempt_delay unless something starts
    /// one sooner; a stale wait (older generation) does nothing
    auto schedule_next() -> void
    {
        auto const generation = ++timer_generation_;
        timer_pending_ = true;
        timer_.expires_after(attempt_delay);
        auto self = this->shared_from_this();
        timer_.async_wait([self, generation](boost::system::error_code const error) {
            if (error || generation != self->timer_generation_)
            {
                return;
            }
            self->timer_pending_ = false;
            self->stagger_elapsed_ = true;
            if (self->has_endpoints())
            {
                self->start_next();
            }
        });
    }

    /// Give AAAA answers resolution_delay to arrive before trying IPv4
    auto schedule_resolution_delay() -> void
    {
        auto const generation = ++resolution_timer_generation_;
        resolution_timer_pending_ = true;
        resolution_timer_.expires_after(resolution_delay);
        auto self = this->shared_from_this();
        resolution_timer_.async_wait([self, generation](boost::system::error_code const error) {
            if (error || generation != self->resolution_timer_generation_)
            {
                return;
            }
            self->resolution_timer_pending_ = false;
            self->resolution_delay_elapsed_ = true;
            self->start_next();
        });
    }

    /// Finish with the winner on success; otherwise record the family's
    /// first error, drop the attempt and move on
    auto attempt_finished(
        std::shared_ptr<Socket> const& attempt,
        Endpoint const& endpoint,
        boost::system::error_code const error
    ) -> void
    {
        if (done_)
        {
            return;
        }

        --active_attempts_;
        if (not error)
        {
            finish({}, attempt, endpoint);
            return;
        }

        auto& connect_error = endpoint.address().is_v6() ? ipv6_connect_error_ : ipv4_connect_error_;
        if (not connect_error)
        {
            connect_error = error;
        }
        boost::system::error_code ignored;
        attempt->close(ignored);
        attempts_.erase(std::remove(attempts_.begin(), attempts_.end(), attempt), attempts_.end());
        if (has_endpoints())
        {
            start_next();
        }
        else if (active_attempts_ == 0 && ipv4_resolved_ && ipv6_resolved_)
        {
            finish_failure();
        }
    }

    /// The connect error to report, if any attempt failed
    auto connect_failure() const -> boost::system::error_code
    {
        if (ipv6_connect_error_ && ipv4_connect_error_)
        {
            // Prefer the IPv6 error unless it only reflects local IPv6
            // trouble and IPv4 produced a more informative error.
            return is_local_unreachable(ipv6_connect_error_) && not is_local_unreachable(ipv4_connect_error_)
                ? ipv4_connect_error_
                : ipv6_connect_error_;
        }
        return ipv6_connect_error_ ? ipv6_connect_error_ : ipv4_connect_error_;
    }

    /// Finish with the most informative error: a connect error, then a real
    /// resolver failure, then "no records", then host_not_found
    auto finish_failure() -> void
    {
        if (auto const error = connect_failure())
        {
            finish(error);
        }
        else if (ipv6_resolve_error_ && not is_name_not_found(ipv6_resolve_error_))
        {
            finish(ipv6_resolve_error_);
        }
        else if (ipv4_resolve_error_ && not is_name_not_found(ipv4_resolve_error_))
        {
            finish(ipv4_resolve_error_);
        }
        else if (ipv6_resolve_error_)
        {
            finish(ipv6_resolve_error_);
        }
        else if (ipv4_resolve_error_)
        {
            finish(ipv4_resolve_error_);
        }
        else
        {
            finish(asio::error::host_not_found);
        }
    }

    /// Finish with operation_aborted
    auto cancel() -> void
    {
        finish(asio::error::operation_aborted);
    }

    /// Complete once: stop every resolve, timer and losing attempt, then
    /// post the handler, moving a winner into the caller's socket just
    /// before it runs. Later calls do nothing.
    auto finish(
        boost::system::error_code const error,
        std::shared_ptr<Socket> const& winner = {},
        Endpoint const& endpoint = {}
    ) -> void
    {
        if (done_)
        {
            return;
        }
        done_ = true;

        ipv4_resolver_.cancel();
        ipv6_resolver_.cancel();
        ++timer_generation_;
        timer_pending_ = false;
        timer_.cancel();
        ++resolution_timer_generation_;
        resolution_timer_pending_ = false;
        resolution_timer_.cancel();
        boost::system::error_code ignored;
        for (auto const& attempt : attempts_)
        {
            if (attempt != winner)
            {
                attempt->close(ignored);
            }
        }

        // Caller-owned state (their socket, their cancellation slot) is
        // touched only in the posted completion, just before the handler
        // resumes: never inline, since finish() may run inside the slot's
        // own handler, which must not clear it.
        auto executor = asio::get_associated_executor(handler_, socket_.get_executor());
        asio::post(
            executor,
            [handler = std::move(handler_),
             slot = associated_cancellation_,
             socket = &socket_,
             winner,
             error,
             endpoint]() mutable {
                slot.clear();
                if (winner)
                {
                    *socket = std::move(*winner);
                }
                std::move(handler)(error, endpoint);
            }
        );
    }
};

} // namespace

template <typename Protocol>
auto happy_eyeballs::async_connect(
    boost::asio::basic_stream_socket<Protocol>& socket,
    std::string host,
    std::string service,
    std::type_identity_t<Setup<Protocol>> setup,
    std::optional<boost::asio::ip::tcp> const family
) -> boost::asio::awaitable<boost::asio::ip::basic_endpoint<Protocol>>
{
    using Signature = void(boost::system::error_code, boost::asio::ip::basic_endpoint<Protocol>);
    auto token = boost::asio::use_awaitable;

    if (socket.is_open())
    {
        throw boost::system::system_error{boost::asio::error::already_open};
    }

    // Checked here, on the coroutine's own executor with no suspension point
    // before the initiation below, so an already-canceled coroutine never
    // starts any work.
    auto const cancellation_state = co_await boost::asio::this_coro::cancellation_state;
    if (cancellation_state.cancelled() != boost::asio::cancellation_type::none)
    {
        throw boost::system::system_error{boost::asio::error::operation_aborted};
    }

    co_return co_await boost::asio::async_initiate<
        decltype(token),
        Signature
    >(
        // host, service and setup are captured by reference: the initiation
        // runs synchronously inside co_await, while this coroutine frame is
        // alive. (Moving them via init-captures miscompiles on GCC 11.)
        [&socket, &host, &service, &setup, &family](auto handler) mutable {
            using Handler = decltype(handler);
            auto const associated_cancellation = boost::asio::get_associated_cancellation_slot(handler);
            auto operation = std::make_shared<ConnectOperation<Protocol, Handler>>(
                socket,
                std::move(setup),
                family,
                std::move(handler),
                associated_cancellation,
                host,
                service
            );
            operation->start();
        },
        token
    );
}

template auto happy_eyeballs::async_connect<boost::asio::ip::tcp>(
    boost::asio::ip::tcp::socket&, std::string, std::string, Setup<boost::asio::ip::tcp>, std::optional<boost::asio::ip::tcp>
) -> boost::asio::awaitable<boost::asio::ip::tcp::endpoint>;

#ifdef SNOWCONE_HAVE_KERNEL_SCTP
template auto happy_eyeballs::async_connect<net::sctp>(
    net::sctp::socket&, std::string, std::string, Setup<net::sctp>, std::optional<boost::asio::ip::tcp>
) -> boost::asio::awaitable<net::sctp::endpoint>;
#endif
