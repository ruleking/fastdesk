#!/bin/zsh
# Double-click, or add to Login Items, to start the fastdesk host in Terminal.
# Runs in Terminal so it uses Terminal's Screen Recording and Accessibility permissions.
# Looks for the binary next to this file, then in ./bin.
dir="${0:A:h}"
for bin in "$dir/fastdesk" "$dir/bin/fastdesk"; do
  [[ -x "$bin" ]] && exec "$bin" host
done
echo "fastdesk binary not found next to $0"
