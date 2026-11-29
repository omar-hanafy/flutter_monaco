#!/usr/bin/env bash

set -euo pipefail

check_channel() {
  local branch=$1 version=$2 prerelease=false
  if [[ -z "$version" ]]; then
    echo "Missing package version." >&2
    return 1
  fi

  # Build metadata can itself contain hyphens, for example 1.2.3+build-9.
  if [[ "${version%%+*}" == *-* ]]; then
    prerelease=true
  fi
  case "$branch:$prerelease" in
    main:true) echo "Main requires a stable version." >&2; return 1 ;;
    dev:false) echo "Dev requires a prerelease version." >&2; return 1 ;;
  esac
  printf '%s\n' "$prerelease"
}

expect_channel() {
  local actual
  actual=$(check_channel "$1" "$2" 2>/dev/null) || actual=rejected
  if [[ "$actual" != "$3" ]]; then
    printf 'Branch %s, version "%s": expected %s, got %s\n' "$1" "$2" "$3" "$actual" >&2
    exit 1
  fi
}

if [[ "${1:-}" == '--self-test' ]]; then
  for version in 1.2.3 1.2.3+build-9; do
    expect_channel main "$version" false
    expect_channel dev "$version" rejected
  done
  for version in 1.2.3-dev.1 1.2.3-dev.1+build-9; do
    expect_channel main "$version" rejected
    expect_channel dev "$version" true
  done
  expect_channel main '' rejected
  echo 'Release channel checks passed.'
elif [[ $# == 2 ]]; then
  check_channel "$1" "$2"
else
  echo "Usage: $0 <branch> <version> | --self-test" >&2
  exit 2
fi
