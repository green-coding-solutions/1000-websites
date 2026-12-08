#!/usr/bin/env bash
# Print the GMT notes that playwright/batch-site.js wrote, and empty the file.
#
# The eval'd JavaScript of a "playwright" flow command has no stdout that GMT
# reads, so batch-site.js appends its notes to a file. This runs as a console
# command with read-notes-stdout right after each stage, and GMT stores every
# "<16-digit µs timestamp> <text>" line it prints. It never fails the run.
NOTES=/tmp/batch-site-notes
if [[ -s "$NOTES" ]]; then
    cat "$NOTES"
    : > "$NOTES"
fi
exit 0
