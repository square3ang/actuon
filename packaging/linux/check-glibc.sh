#!/bin/sh
# Usage: packaging/linux/check-glibc.sh DIR VERSION
# Fails on the first ELF under DIR that needs a glibc newer than VERSION.
set -eu
# cd, not find "$1": find's failure would not fail the pipe.
cd "$1"
find . -type f | while read -r f; do
  need=$(objdump -T "$f" 2>/dev/null | grep -o 'GLIBC_[0-9.]*[0-9]' | cut -d_ -f2 | sort -V | tail -n1)
  if [ -n "$need" ] && ! printf '%s\n' "$need" "$2" | sort -VC; then
    echo "$f needs glibc $need, newer than $2" >&2
    exit 1
  fi
done
