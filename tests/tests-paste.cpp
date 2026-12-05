// Collecting a bracketed paste (client/terminal/paste.hpp): where it ends, and what
// happens to one too large to deliver

#include "terminal/paste.hpp"

#include <gtest/gtest.h>

#include <string>
#include <string_view>

namespace {

/// Feed bytes one at a time; the index of the byte that completed the
/// paste, or npos
auto feed(PasteBuffer& paste, std::string_view const bytes) -> std::size_t
{
    for (std::size_t i = 0; i < bytes.size(); ++i)
    {
        if (paste.add(bytes[i]))
        {
            return i;
        }
    }
    return std::string_view::npos;
}

auto const marker = std::string{PasteBuffer::end_marker};

TEST(Paste, EndsAtTheMarker)
{
    PasteBuffer paste;
    auto const input = "hello" + marker;
    EXPECT_EQ(feed(paste, input), input.size() - 1);
    EXPECT_FALSE(paste.discarding());
    EXPECT_EQ(paste.text(), "hello");
    EXPECT_EQ(paste.size(), 5u);
}

TEST(Paste, KeepsEscapeSequencesThatAreNotTheMarker)
{
    PasteBuffer paste;
    // An up arrow, and a marker's start that doesn't finish it
    std::string const pasted = "a\x1b[Ab\x1b[201x";
    EXPECT_NE(feed(paste, pasted + marker), std::string_view::npos);
    EXPECT_EQ(paste.text(), pasted);
}

TEST(Paste, IsEmptyWhenOnlyTheMarkerArrives)
{
    PasteBuffer paste;
    EXPECT_EQ(feed(paste, marker), marker.size() - 1);
    EXPECT_EQ(paste.text(), "");
    EXPECT_EQ(paste.size(), 0u);
}

TEST(Paste, DeliversOneAtTheLimit)
{
    PasteBuffer paste;
    std::string const pasted(PasteBuffer::max_paste, 'x');
    EXPECT_NE(feed(paste, pasted + marker), std::string_view::npos);
    EXPECT_FALSE(paste.discarding());
    EXPECT_EQ(paste.text(), pasted);
}

TEST(Paste, DiscardsOnePastTheLimitButCountsIt)
{
    PasteBuffer paste;
    auto const size = PasteBuffer::max_paste * 3 + 1;
    std::string const pasted(size, 'x');
    EXPECT_EQ(feed(paste, pasted + marker), size + marker.size() - 1);
    EXPECT_TRUE(paste.discarding());
    EXPECT_EQ(paste.size(), size);
    // Only a tail is kept, never the whole paste
    EXPECT_LT(paste.text().size(), marker.size());
}

TEST(Paste, FindsTheMarkerWhileDiscarding)
{
    PasteBuffer paste;
    // The marker's first bytes arrive just as the buffer is trimmed
    std::string const pasted(PasteBuffer::max_paste + marker.size() + 1, 'x');
    auto const input = pasted + marker + "after";
    EXPECT_EQ(feed(paste, input), pasted.size() + marker.size() - 1);
    EXPECT_TRUE(paste.discarding());
}

TEST(Paste, StartsAfreshAfterClear)
{
    PasteBuffer paste;
    feed(paste, std::string(PasteBuffer::max_paste * 2, 'x') + marker);
    ASSERT_TRUE(paste.discarding());
    paste.clear();
    EXPECT_NE(feed(paste, "next" + marker), std::string_view::npos);
    EXPECT_FALSE(paste.discarding());
    EXPECT_EQ(paste.text(), "next");
    EXPECT_EQ(paste.size(), 4u);
}

} // namespace
