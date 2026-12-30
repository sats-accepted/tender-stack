#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob

status=0

if [ -e .git ]; then
  regular_files=()
  symlinks=()
  spec_files=()
  while IFS= read -r -d '' p; do
    if [ -L "$p" ]; then
      symlinks+=("$p")
      if [[ $p =~ ^(nix/[^/]+/(module|package)\.nix|tests/[^/]+\.nix)$ ]]; then
        spec_files+=("$p")
      fi
    elif [ -f "$p" ]; then
      regular_files+=("$p")
      if [[ $p =~ ^(nix/[^/]+/(module|package)\.nix|tests/[^/]+\.nix)$ ]]; then
        spec_files+=("$p")
      fi
    fi
  done < <(git ls-files -z)
  wait "$!"
else
  spec_files=(nix/*/module.nix nix/*/package.nix tests/*.nix)
fi

if [ "${#spec_files[@]}" -eq 0 ]; then
  echo "no module, package or test file to check for its spec header"
  status=1
fi
for f in "${spec_files[@]}"; do
  spec=$(head -n 1 "$f" | sed -nE 's|^# Spec: (specs/[a-z0-9-]+\.md): .+|\1|p')
  if [ -z "$spec" ]; then
    echo "$f: first line does not name its spec as '# Spec: specs/<name>.md: ...'"
    status=1
  elif [ ! -e "$spec" ]; then
    echo "$f: names $spec, which does not exist"
    status=1
  fi
done

grep_files() {
  local flags=$1 pattern=$2 rc=0
  if [ -e .git ]; then
    local i=0 total=${#regular_files[@]}
    while [ "$i" -lt "$total" ]; do
      rc=0
      # grep exits 1 on no match and 2 on an error, which must fail the check.
      grep "$flags" -e "$pattern" -- "${regular_files[@]:i:500}" || rc=$?
      if [ "$rc" -gt 1 ]; then
        return "$rc"
      fi
      i=$((i + 500))
    done
  else
    grep "-r${flags#-}" -e "$pattern" . || rc=$?
    if [ "$rc" -gt 1 ]; then
      return "$rc"
    fi
  fi
}

# Each pattern is written so that it does not match its own line.
keys=$(grep_files -lE 'BEGIN ([A-Z0-9]+ )*PRIVATE KEY|A[G]E-SECRET-KEY-1')
if [ -n "$keys" ]; then
  echo "$keys"
  echo "the files above hold a private key in plaintext"
  status=1
fi

homes=$(grep_files -l '/[h]ome/')
if [ -n "$homes" ]; then
  echo "$homes"
  echo "the files above hold a home path"
  status=1
fi

links=""
if [ -e .git ]; then
  for p in "${symlinks[@]}"; do
    target=$(readlink "$p")
    case "$target" in
      */[h]ome/*) links+="${links:+$'\n'}$p" ;;
    esac
  done
else
  links=$(find . -type l -lname '*/[h]ome/*')
fi
if [ -n "$links" ]; then
  echo "$links"
  echo "the symlinks above point into a home directory"
  status=1
fi

[ "$status" -eq 0 ]
