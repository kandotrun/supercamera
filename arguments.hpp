#pragma once

#include <charconv>
#include <string_view>

inline bool parse_positive_argument(std::string_view input, int maximum, int &value)
{
    int parsed = 0;
    const auto end = input.data() + input.size();
    const auto result = std::from_chars(input.data(), end, parsed);
    if (result.ec != std::errc{} || result.ptr != end || parsed < 1 || parsed > maximum) {
        return false;
    }
    value = parsed;
    return true;
}
