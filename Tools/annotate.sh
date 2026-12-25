#!/bin/bash
# Shows build output, and repeats errors and warnings as GitHub annotations so they are easy to find.
tee >(grep -E "(error|warning): " | grep -vE "appintentsmetadataprocessor|IDERunDestination" | sort -u | head -9 \
  | sed -E 's/^.*(error|warning): .*$/&/; s/%/%25/g; s/^(.*warning: .*)$/::warning::\1/; t; s/^/::error::/' >&2)
sleep 1
