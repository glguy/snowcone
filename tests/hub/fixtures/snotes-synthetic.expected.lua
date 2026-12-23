-- Written by tests/hub/tools/expect-snotes.lua: the parse of each line of the
-- fixture, false for a line that is not a notice the parser knows
return {
  {
    account = "account1",
    class = "users",
    gecos = "Alice Example",
    host = "host1.example.net",
    ip = "192.0.2.10",
    name = "connect",
    nick = "alice",
    server = "alpha.example",
    time = "10:00:00",
    user = "~al"
  },
  {
    account = "*",
    class = "users",
    gecos = "Bob",
    host = "user/bob",
    name = "connect",
    nick = "bob",
    server = "alpha.example",
    time = "10:00:01",
    user = "bob"
  },
  {
    account = "*",
    class = "?",
    gecos = "carol [the] third",
    host = "2001:db8::c",
    ip = "2001:db8::c",
    name = "connect",
    nick = "carol",
    server = "beta.example",
    time = "10:00:02",
    user = "~c"
  },
  {
    account = "*",
    class = "users",
    gecos = "x] {staff} <account1> [y",
    host = "host4.example.net",
    ip = "192.0.2.40",
    name = "connect",
    nick = "dave",
    server = "beta.example",
    time = "10:00:03",
    user = "~d"
  },
  {
    host = "host1.example.net",
    name = "nick",
    new = "alice_",
    old = "alice",
    server = "alpha.example",
    time = "10:00:04",
    user = "~al"
  },
  {
    host = "host1.example.net",
    ip = "192.0.2.10",
    name = "filter",
    nick = "alice_",
    server = "alpha.example",
    time = "10:00:05",
    user = "~al"
  },
  {
    host = "host1.example.net",
    ip = "192.0.2.10",
    name = "disconnect",
    nick = "alice_",
    reason = "Quit: bye",
    server = "alpha.example",
    time = "10:00:06",
    user = "~al"
  },
  {
    host = "user/bob",
    name = "disconnect",
    nick = "bob",
    reason = "Ping timeout: 240 seconds",
    server = "alpha.example",
    time = "10:00:07",
    user = "bob"
  },
  {
    duration = 1440,
    host = "staff/oper1",
    mask = "*@192.0.2.10",
    name = "kline",
    nick = "oper1",
    oper = "oper1",
    reason = "Spam|!s ticket",
    server = "gamma.example",
    time = "10:00:08",
    user = "o"
  },
  {
    duration = 60,
    host = "staff/oper1",
    mask = "*spam?gecos*",
    name = "xline",
    nick = "oper1",
    oper = "oper1",
    reason = "no",
    server = "gamma.example",
    time = "10:00:09",
    user = "o"
  },
  {
    duration = 10080,
    host = "staff/oper2",
    mask = "198.51.100.0/24",
    name = "dline",
    nick = "oper2",
    oper = "oper2",
    reason = "Abuse",
    server = "gamma.example",
    time = "10:00:10",
    user = "o"
  },
  {
    duration = 525600,
    host = "staff/oper2",
    mask = "#badchan",
    name = "resv",
    nick = "oper2",
    oper = "oper2",
    reason = "Abuse",
    server = "gamma.example",
    time = "10:00:11",
    user = "o"
  },
  {
    host = "staff/oper1",
    mask = "*@192.0.2.11",
    name = "kline",
    nick = "oper1",
    oper = "oper1",
    reason = "Forever|!s",
    server = "gamma.example",
    time = "10:00:11",
    user = "o"
  },
  {
    host = "staff/oper1",
    mask = "198.51.100.9",
    name = "dline",
    nick = "oper1",
    oper = "oper1",
    reason = "Abuse",
    server = "gamma.example",
    time = "10:00:11",
    user = "o"
  },
  {
    duration = 30,
    host = "staff/oper1",
    mask = "~u@192.0.2.12",
    name = "kline",
    nick = "oper1",
    oper = "oper1",
    reason = "Spam",
    server = "gamma.example",
    time = "10:00:11",
    user = "o"
  },
  {
    host = "host5.example.net",
    mask = "*@192.0.2.10",
    name = "kline_active",
    nick = "eve",
    server = "alpha.example",
    time = "10:00:13",
    user = "~e"
  },
  {
    host = "198.51.100.6",
    mask = "198.51.100.0/24",
    name = "dline_active",
    nick = "frank",
    server = "beta.example",
    time = "10:00:14",
    user = "f"
  },
  {
    host = "host7.example.net",
    ip = "192.0.2.10",
    kind = "k-line",
    mask = "*@192.0.2.10",
    name = "rejected",
    nick = "grace",
    server = "beta.example",
    time = "10:00:16",
    user = "~g"
  },
  {
    host = "host8.example.net",
    kind = "x-line",
    mask = "*spam?gecos*",
    name = "rejected",
    nick = "heidi",
    server = "beta.example",
    time = "10:00:17",
    user = "~h"
  },
  {
    host = "host9.example.net",
    mask = "*spam?gecos*",
    name = "xline_active",
    nick = "ivan",
    server = "beta.example",
    time = "10:00:17",
    user = "~i"
  },
  {
    kind = "k-line",
    mask = "*@192.0.2.99",
    name = "expired",
    server = "alpha.example",
    time = "10:00:18"
  },
  {
    kind = "resv",
    mask = "#oldchan",
    name = "expired",
    server = "alpha.example",
    time = "10:00:19"
  },
  {
    kind = "propagated",
    mask = "*@192.0.2.98",
    name = "expired",
    server = "alpha.example",
    time = "10:00:20"
  },
  {
    host = "staff/oper1",
    kind = "k-line",
    mask = "*@192.0.2.10",
    name = "removed",
    nick = "oper1",
    oper = "oper1",
    server = "gamma.example",
    time = "10:00:21",
    user = "o"
  },
  {
    host = "staff/oper2",
    kind = "d-line",
    mask = "198.51.100.0/24",
    name = "removed",
    nick = "oper2",
    oper = "oper2",
    server = "gamma.example",
    time = "10:00:22",
    user = "o"
  },
  {
    host = "staff/oper1",
    kind = "k-line",
    mask = "*@192.0.2.11",
    name = "removed",
    nick = "oper1",
    oper = "oper1",
    server = "gamma.example",
    time = "10:00:22",
    user = "o"
  },
  {
    name = "netsplit",
    reason = "Ping timeout: 120 seconds",
    server = "alpha.example",
    server1 = "hub.example",
    server2 = "beta.example",
    servers = 2,
    time = "10:00:23",
    users = 15
  },
  {
    name = "netsplit",
    reason = "by oper1: relink",
    server = "alpha.example",
    server1 = "hub.example",
    server2 = "delta.example",
    time = "10:00:23"
  },
  {
    name = "netjoin",
    server = "alpha.example",
    server1 = "hub.example",
    server2 = "beta.example",
    servers = 2,
    time = "10:00:24",
    users = 15
  },
  {
    from = "services.example",
    host = "host9.example.net",
    name = "kill",
    nick = "ivan",
    reason = "Nick collision",
    server = "alpha.example",
    time = "10:00:25",
    user = "~i"
  },
  {
    from = "oper1",
    host = "host10.example.net",
    name = "kill",
    nick = "judy",
    reason = "spamming",
    server = "alpha.example",
    time = "10:00:26",
    user = "~j"
  },
  {
    from = "oper1",
    host = "host15.example.net",
    name = "kill",
    nick = "kim",
    reason = "flooding",
    server = "alpha.example",
    time = "10:00:26",
    user = "~k"
  },
  {
    clients = 12345,
    name = "newmaxlocal",
    server = "alpha.example",
    time = "10:00:27"
  },
  {
    host = "host11.example.net",
    name = "flooder",
    nick = "mallory",
    server = "beta.example",
    target = "#chan1",
    time = "10:00:28",
    user = "~m"
  },
  {
    host = "host11.example.net",
    name = "spambot",
    nick = "mallory",
    server = "beta.example",
    target = "#chan2",
    time = "10:00:29",
    user = "~m"
  },
  {
    host = "host11.example.net",
    name = "targetchange",
    nick = "mallory",
    server = "beta.example",
    time = "10:00:30",
    user = "~m"
  },
  {
    channel = "#chan3",
    name = "create_channel",
    nick = "mallory",
    server = "beta.example",
    time = "10:00:31"
  },
  {
    channel = "#chan4",
    name = "create_channel",
    nick = "niaj",
    server = "beta.example",
    time = "10:00:32"
  },
  {
    arg = "someone",
    host = "staff/oper1",
    name = "operspy",
    nick = "oper1",
    oper = "oper1",
    server = "gamma.example",
    time = "10:00:33",
    token = "WHOIS",
    user = "o"
  },
  {
    host = "staff/oper2",
    kind = "banwalking",
    name = "override",
    nick = "oper2",
    oper = "oper2",
    server = "gamma.example",
    target = "#chan1",
    time = "10:00:34",
    user = "o"
  },
  {
    host = "host12.example.net",
    ip = "192.0.2.12",
    kind = "local",
    name = "toomany",
    nick = "olivia",
    server = "alpha.example",
    time = "10:00:36",
    user = "~o"
  },
  {
    account = "account2",
    count = 5,
    host = "192.0.2.13",
    name = "badlogin",
    server = "services.example",
    time = "10:00:37"
  },
  {
    account = "account3",
    count = 3,
    host = "host14.example.net",
    name = "badlogin",
    nick = "peggy",
    server = "services.example",
    time = "10:00:38",
    user = "~p"
  },
  {
    host = "staff/oper3",
    name = "oper",
    nick = "oper3",
    server = "alpha.example",
    time = "10:00:39",
    user = "o"
  },
  {
    host = "staff/oper4",
    name = "oper",
    nick = "oper4",
    oper = "opername",
    server = "alpha.example",
    time = "10:00:39",
    user = "o"
  },
  {
    host = "staff/oper1",
    name = "grant",
    nick = "oper1",
    oper = "oper1",
    privset = "helper",
    server = "gamma.example",
    target = "oper3",
    time = "10:00:40",
    user = "o"
  },
  {
    host = "staff/oper1",
    name = "grant",
    nick = "oper1",
    oper = "oper1",
    privset = "admin",
    server = "gamma.example",
    target = "oper3",
    time = "10:00:41",
    user = "o"
  },
  {
    host = "staff/oper1",
    name = "ungrant",
    nick = "oper1",
    oper = "oper1",
    server = "gamma.example",
    target = "oper3",
    time = "10:00:42",
    user = "o"
  },
  {
    module = "drain",
    name = "modload",
    server = "alpha.example",
    time = "10:00:43"
  },
  {
    module = "drain",
    name = "modunload",
    server = "alpha.example",
    time = "10:00:44"
  },
  {
    host = "staff/oper1",
    interval = 30,
    name = "shedding_on",
    nick = "oper1",
    oper = "oper1",
    reason = "maintenance",
    server = "gamma.example",
    time = "10:00:45",
    user = "o"
  },
  {
    host = "staff/oper1",
    name = "shedding_off",
    nick = "oper1",
    oper = "oper1",
    server = "gamma.example",
    time = "10:00:46",
    user = "o"
  },
  {
    name = "filtering_enabled",
    server = "alpha.example",
    time = "10:00:47"
  },
  {
    name = "filtering_disabled",
    server = "alpha.example",
    time = "10:00:47"
  },
  {
    name = "filtering_loaded",
    server = "alpha.example",
    time = "10:00:48"
  },
  {
    name = "rehash_config",
    server = "alpha.example",
    time = "10:00:49"
  },
  {
    name = "rehash_motd",
    server = "alpha.example",
    time = "10:00:49"
  },
  {
    duration = 1440,
    kind = "k-line",
    mask = "*@192.0.2.10",
    name = "ban_added",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    duration = 30,
    kind = "k-line",
    mask = "~u@192.0.2.12",
    name = "ban_added",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    kind = "k-line",
    mask = "*@192.0.2.11",
    name = "ban_added",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    duration = 60,
    kind = "d-line",
    mask = "198.51.100.0/24",
    name = "ban_added",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    kind = "x-line",
    mask = "*spam?gecos*",
    name = "ban_added",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    duration = 525600,
    kind = "resv",
    mask = "#badchan",
    name = "ban_added",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    kind = "k-line",
    mask = "*@192.0.2.10",
    name = "ban_removed",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    kind = "d-line",
    mask = "198.51.100.0/24",
    name = "ban_removed",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    kind = "k-line",
    mask = "*@192.0.2.11",
    name = "ban_removed",
    server = "gamma.example",
    time = "10:00:49"
  },
  {
    kind = "resv",
    mask = "#badchan",
    name = "ban_removed",
    server = "gamma.example",
    time = "10:00:49"
  },
  false,
  false,
  false,
  false
}
