#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
set -eu

INSTALLER_VERSION=1.0.5
FORGE="${ISLANDS_FORGE:-https://github.com}"
API="${ISLANDS_API:-https://api.github.com}"
OWNER="${ISLANDS_OWNER:-ian-miller-gz}"
ENGINE="${ISLANDS_ENGINE:-islands}"
PACKAGES="${ISLANDS_PACKAGES:-islands-packages}"
INSTALLER="${ISLANDS_INSTALLER:-islands-installer}"
PLATFORM=linux-x64
EXTENSION=tar.gz
HOSTS="build/Island build/Reef"
CARRIED="cartridges configs"
CORE=.core
WAIT_LIMIT=600      # tenths of a second, for the host that asked to go
LEAVE_LIMIT=50      # the same, after a failure
RECORD=installed.yaml
MOVING=.moving      # stands in a replaced folder until all of the user's is out

command=install
channel=
version=
prefix="${ISLANDS_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/islands}"
case "$0" in
  installer/install.sh|*/installer/install.sh)
    seated="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"
    [ -n "$seated" ] && [ -f "$seated/$RECORD" ] && prefix="$seated" ;;
esac
bin="${ISLANDS_BIN:-$HOME/.local/bin}"
wait_pid=
restart=0
force=0

usage() {
  cat <<USAGE
install.sh [install] [--channel stable|latest] [--version X.Y.Z]
           [--prefix DIR] [--bin DIR | --no-bin] [--wait PID] [--restart]
install.sh update
install.sh check      exit 0 current, 10 update, 11 none, 12 unreached
install.sh rollback
install.sh run [args] install when absent, then start the host
install.sh version
USAGE
}

say() { printf '%s\n' "$*"; }
fail() { printf 'install.sh: %s\n' "$*" >&2; exit "${2:-1}"; }

case "${1:-}" in
  install|update|check|rollback|version) command="$1"; shift ;;
  run) command=run; shift; [ "${1:-}" = "--" ] && shift ;;
  -h|--help|help) usage; exit 0 ;;
esac
while [ "$command" != run ] && [ $# -gt 0 ]; do
  case "$1" in
    --channel) channel="$2"; shift 2 ;;
    --version) version="$2"; shift 2 ;;
    --prefix) prefix="$2"; shift 2 ;;
    --bin) bin="$2"; shift 2 ;;
    --no-bin) bin=; shift ;;
    --wait) wait_pid="$2"; shift 2 ;;
    --restart) restart=1; shift ;;
    --force) force=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; fail "unknown argument $1" 2 ;;
  esac
done
[ "$command" = version ] && { say "$INSTALLER_VERSION"; exit 0; }
[ -n "$channel" ] && [ -n "$version" ] && fail "--channel and --version together" 2
case "$channel" in ''|stable|latest) ;; *) fail "channel $channel is not stable or latest" 2 ;; esac

recorded() {
  [ -f "$prefix/$RECORD" ] || return 0
  sed -n "s/^$1:[[:space:]]*//p" "$prefix/$RECORD" | head -1
}

record() {
  cat > "$4/$RECORD" <<RECORD
version: $1
channel: $2
platform: $PLATFORM
sha256: $3
installed: $(date -u +%Y-%m-%dT%H:%M:%SZ)
installer: $INSTALLER_VERSION
RECORD
}

fetch() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$2" "$1"
  else
    fail "neither curl nor wget on PATH"
  fi
}

digest() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

by_git() {
  url="$FORGE/$OWNER/$ENGINE.git"
  head="$(git ls-remote "$url" "refs/heads/$1" 2>/dev/null | cut -f1)" || return 2
  [ -n "$head" ] || return 2
  git ls-remote --refs --tags "$url" 2>/dev/null |
    awk -v head="$head" '$1 == head { sub("refs/tags/", "", $2); print $2 }' |
    sort -V | tail -1
}

by_api() {
  json="$work/ref.json"
  fetch "$API/repos/$OWNER/$ENGINE/git/ref/heads/$1" "$json" || return 2
  fetch "$API/repos/$OWNER/$ENGINE/git/matching-refs/tags" "$work/tags.json" || return 2
  python3 -I - "$json" "$work/tags.json" <<'PY'
import json, sys
head = json.load(open(sys.argv[1]))["object"]["sha"]
tags = [t["ref"].split("/", 2)[2] for t in json.load(open(sys.argv[2]))
        if t["object"]["sha"] == head]
tags.sort(key=lambda v: [int(p) if p.isdigit() else p for p in v.split(".")])
print(tags[-1] if tags else "")
PY
}

resolve() {
  if command -v git >/dev/null 2>&1; then
    found="$(by_git "$1")" || return 2
  elif command -v python3 >/dev/null 2>&1; then
    found="$(by_api "$1")" || return 2
  else
    fail "resolving a channel needs git or python3 on PATH"
  fi
  [ -n "$found" ] || fail "no tag on the tip of $1"
  say "$found"
}

asset_name() { say "$ENGINE-$1-$PLATFORM.$EXTENSION"; }
asset_url() { say "$FORGE/$OWNER/$PACKAGES/releases/download/$1/$(asset_name "$1")"; }

download() {
  name="$(asset_name "$1")"
  fetch "$(asset_url "$1")" "$work/$name" || fail "no asset $name on the release $1" 12
  fetch "$(asset_url "$1").sha256" "$work/$name.sha256" || fail "no $name.sha256 beside the asset" 12
  expected="$(cut -d' ' -f1 "$work/$name.sha256")"
  actual="$(digest "$work/$name")"
  [ "$expected" = "$actual" ] || fail "$name does not match its sha256" 20
  say "$actual"
}

# The new engine is laid out beside the folder it replaces, on the same disk:
# every move of the swap is then a rename, which happens whole or not at all.
unpack() {
  rm -rf "$next"
  mkdir -p "$next"
  tar -xzf "$work/$(asset_name "$1")" -C "$next"
  [ -d "$next/$ENGINE" ] || fail "the asset has no $ENGINE/ folder"
  for host in $HOSTS; do
    [ -f "$next/$ENGINE/$host" ] || fail "the asset has no $host"
  done
}

carry_entry() {
  [ -e "$1" ] || return 0
  [ -e "$2" ] && return 0
  mkdir -p "$(dirname "$2")" && mv "$1" "$2" || missed=1
}

shared() {
  case " $CARRIED " in *" $1 "*) return 0 ;; esac
  return 1
}

carry() {
  [ -d "$1" ] || return 0
  for entry in "$1"/* "$1"/.[!.]*; do
    [ -e "$entry" ] || continue
    name="${entry##*/}"
    case "$name" in "$RECORD"|"$MOVING") continue ;; esac
    if shared "$name"; then
      for inner in "$entry"/* "$entry"/.[!.]* "$entry/$CORE"/*; do
        [ -e "$inner" ] || continue
        carry_entry "$inner" "$2/$name/${inner#"$entry"/}"
      done
    else
      carry_entry "$entry" "$2/$name"
    fi
  done
}

alive() {
  kill -0 "$1" 2>/dev/null || return 1
  [ -r "/proc/$1/status" ] || return 0
  ! grep -q '^State:[[:space:]]*Z' "/proc/$1/status"
}

# The lock names its holder: one an installer was killed over is taken over.
lock() {
  mkdir -p "$(dirname "$prefix")"
  holder="$(cat "$prefix.lock/pid" 2>/dev/null)" || holder=
  if [ -n "$holder" ] && ! alive "$holder"; then rm -rf "$prefix.lock"; fi
  mkdir "$prefix.lock" 2>/dev/null || fail "another installer holds $prefix.lock"
  say "$$" > "$prefix.lock/pid"
  trap finish EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  settle
}

# Whatever ended the run: the user's things are back under the prefix, and
# whoever waited for a restart gets one, from the engine that stands.
finish() {
  code=$?
  set +e
  settle
  rm -rf "$next" "$work" "$prefix.lock"
  [ "$code" = 0 ] || relaunch
}

await() {
  [ -n "$wait_pid" ] || return 0
  say "ready $version"
  waited=0
  while alive "$wait_pid"; do
    [ "$waited" -lt "$WAIT_LIMIT" ] || fail "pid $wait_pid still runs" 13
    sleep 0.1
    waited=$((waited + 1))
  done
}

# Put the engine at $1 in the prefix's place and bring over what the user
# has. Nothing of the user's ever stands anywhere but in the prefix or in
# the folder beside it that was the prefix, and that one says so.
swap() {
  rm -rf "$prefix.previous"
  if [ -d "$prefix" ]; then
    : > "$prefix/$MOVING"
    mv "$prefix" "$prefix.previous"
  fi
  mv "$1" "$prefix"
  settle
}

# Finish a swap, also one an earlier run was stopped in.
settle() {
  [ -f "$prefix.previous/$MOVING" ] || return 0
  if [ -d "$prefix" ]; then
    missed=0
    carry "$prefix.previous" "$prefix"
    [ "$missed" = 0 ] || { say "not everything was brought over from $prefix.previous" >&2; return 1; }
    rm -f "$prefix.previous/$MOVING"
  else
    mv "$prefix.previous" "$prefix" || return 1
  fi
  rm -f "$prefix/$MOVING"
}

self_url() { say "$FORGE/$OWNER/$INSTALLER/releases/latest/download/install.sh"; }

# The installer's own copy, in the engine at $1.
seat() {
  mkdir -p "$1/installer"
  if [ -f "$work/self.sh" ]; then
    cp "$work/self.sh" "$1/installer/install.sh"
  else
    fetch "$(self_url)" "$1/installer/install.sh" ||
      { rm -rf "$1/installer"; say "installer not placed"; return 0; }
  fi
  chmod 755 "$1/installer/install.sh"
}

link() {
  seat="$prefix/installer/install.sh"
  [ -n "$bin" ] || return 0
  mkdir -p "$bin"
  ln -sfn "$prefix/${HOSTS%% *}" "$bin/islands"
  [ -f "$seat" ] && ln -sfn "$seat" "$bin/islands-installer"
  return 0
}

launch() {
  [ "$restart" = 1 ] || return 0
  (cd "$prefix" && setsid nohup "$prefix/${HOSTS%% *}" >/dev/null 2>&1 &)
}

# After a failure. The host that asked may still be there, or on its way out.
relaunch() {
  [ -x "$prefix/${HOSTS%% *}" ] || return 0
  if [ -n "$wait_pid" ]; then
    waited=0
    while alive "$wait_pid"; do
      [ "$waited" -lt "$LEAVE_LIMIT" ] || return 0
      sleep 0.1
      waited=$((waited + 1))
    done
  fi
  launch
}

do_check() {
  current="$(recorded version)"
  [ -n "$current" ] || { say "installed none"; exit 11; }
  line="${channel:-$(recorded channel)}"
  [ -n "$line" ] || line=stable
  wanted="$(resolve "$line")" || { say "installed $current"; say "$line unreached"; exit 12; }
  say "installed $current"
  say "$line $wanted"
  [ "$wanted" = "$current" ] && exit 0
  exit 10
}

do_install() {
  current="$(recorded version)"
  if [ -z "$version" ]; then
    line="${channel:-$(recorded channel)}"
    [ -n "$line" ] || line=stable
    version="$(resolve "$line")" || fail "$line unreached" 12
  else
    line=
  fi
  if [ "$version" = "$current" ] && [ "$force" = 0 ]; then
    say "up to date $current"
    launch
    exit 0
  fi
  sum="$(download "$version")"
  unpack "$version"
  record "$version" "$line" "$sum" "$next/$ENGINE"
  seat "$next/$ENGINE"
  await
  swap "$next/$ENGINE"
  link
  say "installed $version"
  launch
}

do_run() {
  current="$(recorded version)"
  if [ -z "$current" ]; then
    lock
    do_install
    finish
    trap - EXIT INT TERM
  elif [ "$(recorded installer)" != "$INSTALLER_VERSION" ]; then
    seat "$prefix"
    link
    sed -i "s/^installer: .*/installer: $INSTALLER_VERSION/" "$prefix/$RECORD"
  fi
  cd "$prefix" && exec "$prefix/${HOSTS%% *}" "$@"
}

do_rollback() {
  [ -d "$prefix.previous" ] || fail "nothing at $prefix.previous"
  [ -d "$prefix" ] || fail "nothing at $prefix"
  version="$(sed -n 's/^version:[[:space:]]*//p' "$prefix.previous/$RECORD" | head -1)"
  await
  rm -rf "$next"
  mkdir -p "$next"
  mv "$prefix.previous" "$next/$ENGINE"
  seat "$next/$ENGINE"
  swap "$next/$ENGINE"
  link
  say "installed $(recorded version)"
  launch
}

next="$prefix.next"
work="$(mktemp -d)"
case "$0" in *install.sh) [ -f "$0" ] && cp "$0" "$work/self.sh" ;; esac
case "$command" in
  check) trap 'rm -rf "$work"' EXIT INT TERM; do_check ;;
  install|update) lock; do_install ;;
  rollback) lock; do_rollback ;;
  run) do_run "$@" ;;
esac
