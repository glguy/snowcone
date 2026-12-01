#pragma once

#include <string>
#include <variant>

namespace proxy {

struct NoCredential
{
};

struct UsernamePasswordCredential
{
    std::string username;
    std::string password;
};

using Auth = std::variant<NoCredential, UsernamePasswordCredential>;

}
