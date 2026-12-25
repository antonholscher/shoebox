#!/bin/bash
# Shows build output, and repeats errors and warnings as GitHub annotations so they are easy to find.
log=$(mktemp)
tee "$log"
grep -E "(error|warning): " "$log" | grep -vE "appintentsmetadataprocessor|IDERunDestination" | sort -u | head -9 \
  | sed -E -e 's/%/%25/g' -e '/error: /s/^/::error::/' -e '/^::error::/!s/^/::warning::/'
rm -f "$log"
