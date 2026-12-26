#!/usr/bin/env python3
"""Write myncurses/spacing_marks.h: Unicode's spacing combining marks
(general category Mc), as Python's unicodedata has them.

    python3 scripts/spacing-marks.py > myncurses/spacing_marks.h
"""

import unicodedata

ranges = []
for c in range(0x110000):
    if unicodedata.category(chr(c)) == 'Mc':
        if ranges and ranges[-1][1] == c - 1:
            ranges[-1][1] = c
        else:
            ranges.append([c, c])

print(f'// Spacing combining marks (Mc) of Unicode {unicodedata.unidata_version}, first and last of each')
print('// range, in order. Written by scripts/spacing-marks.py.')
print('static struct { wchar_t first, last; } const spacing_marks[] = {')
for i in range(0, len(ranges), 4):
    print('    ' + ' '.join(f'{{0x{a:04x}, 0x{b:04x}}},' for a, b in ranges[i:i + 4]))
print('};')
