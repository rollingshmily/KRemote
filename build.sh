#!/bin/sh
set -eu

ROOT_DIR=$(cd "$(dirname "$0")" && pwd)
SRC_DIR="$ROOT_DIR/src"
KO_DIR="$ROOT_DIR/koreader/kremote.koplugin"
BIN_OUT="$KO_DIR/runtime/bin/kremote"
VERSION=$(python3 "$ROOT_DIR/scripts/release.py")
KO_ZIP_OUT="$ROOT_DIR/Kindle_KRemote_KOReader_v${VERSION}.zip"

SDK_CACHE_DIR="/tmp/kremote-go-sdk"
TMP_GO_ROOT=""

cleanup() {
	if [ -n "$TMP_GO_ROOT" ] && [ -d "$TMP_GO_ROOT" ]; then
		chmod -R u+w "$TMP_GO_ROOT" 2>/dev/null || true
		rm -rf "$TMP_GO_ROOT"
	fi
}
trap cleanup EXIT INT TERM

ensure_go() {
	if command -v go >/dev/null 2>&1; then
		return 0
	fi
	if [ -x "$SDK_CACHE_DIR/go/bin/go" ]; then
		export PATH="$SDK_CACHE_DIR/go/bin:$PATH"
		export GOPATH="${GOPATH:-/tmp/kremote-gopath}"
		export GOMODCACHE="${GOMODCACHE:-/tmp/kremote-gopath/pkg/mod}"
		export GOCACHE="${GOCACHE:-/tmp/kremote-gocache}"
		return 0
	fi
	if [ -x /tmp/kproxy-go-sdk/go/bin/go ]; then
		export PATH="/tmp/kproxy-go-sdk/go/bin:$PATH"
		export GOPATH="${GOPATH:-/tmp/kremote-gopath}"
		export GOMODCACHE="${GOMODCACHE:-/tmp/kremote-gopath/pkg/mod}"
		export GOCACHE="${GOCACHE:-/tmp/kremote-gocache}"
		return 0
	fi

	os_name=$(uname -s | tr '[:upper:]' '[:lower:]')
	arch_raw=$(uname -m)
	case "$arch_raw" in
		x86_64|amd64) arch_name="amd64" ;;
		arm64|aarch64) arch_name="arm64" ;;
		*)
			printf 'Unsupported host architecture: %s\n' "$arch_raw" >&2
			exit 1
			;;
	esac

	go_ver="${GO_VERSION:-}"
	if [ -z "$go_ver" ]; then
		go_ver=$(curl -fsSL "https://go.dev/VERSION?m=text" 2>/dev/null | head -n 1 | sed 's/^go//' || true)
	fi
	if [ -z "$go_ver" ]; then
		go_ver="1.24.2"
	fi

	mkdir -p "$SDK_CACHE_DIR"
	TMP_GO_ROOT=$(mktemp -d /tmp/kremote-build-go.XXXXXX)
	tgz="$TMP_GO_ROOT/go.tar.gz"
	url="https://go.dev/dl/go${go_ver}.${os_name}-${arch_name}.tar.gz"
	printf 'Go not found in PATH, downloading Go %s (%s/%s) -> %s...\n' "$go_ver" "$os_name" "$arch_name" "$SDK_CACHE_DIR"
	curl -fsSL "$url" -o "$tgz"
	tar -xzf "$tgz" -C "$SDK_CACHE_DIR"
	export PATH="$SDK_CACHE_DIR/go/bin:$PATH"
	export GOPATH="${GOPATH:-/tmp/kremote-gopath}"
	export GOMODCACHE="${GOMODCACHE:-/tmp/kremote-gopath/pkg/mod}"
	export GOCACHE="${GOCACHE:-/tmp/kremote-gocache}"
}

find_lua_runner() {
	for cand in luajit lua5.1 lua \
		"$HOME/Documents/deepseek-harness/default-workspace/LuaJIT-2.1/src/luajit" \
		"$HOME/Documents/deepseek-harness/default-workspace/wk-ref/tmp/koreader-runtime/luajit"; do
		if command -v "$cand" >/dev/null 2>&1; then
			printf '%s' "$cand"
			return 0
		elif [ -x "$cand" ]; then
			printf '%s' "$cand"
			return 0
		fi
	done
	return 1
}

ensure_go
printf 'Using Go: %s\n' "$(go version)"

cd "$SRC_DIR"
printf 'Running Go unit & integration tests (-race -count=1)...\n'
go test -race -count=1 -v ./...

mkdir -p "$KO_DIR/runtime/bin"
printf 'Cross-compiling ARMv7 static binary -> %s\n' "$BIN_OUT"
CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 go build \
	-trimpath \
	-ldflags "-s -w -buildid= -X main.Version=v${VERSION}" \
	-o "$BIN_OUT" \
	.

chmod +x "$ROOT_DIR/build.sh" "$KO_DIR/runtime/kremote_ctl.sh" "$BIN_OUT"

/bin/sh -n "$ROOT_DIR/build.sh"
/bin/sh -n "$KO_DIR/runtime/kremote_ctl.sh"

if command -v python3 >/dev/null 2>&1; then
	python3 -m json.tool "$KO_DIR/runtime/config.default.json" >/dev/null
fi

cd "$ROOT_DIR"
LUA_BIN=$(find_lua_runner || true)
if [ -n "$LUA_BIN" ]; then
	printf 'Running Lua syntax & UI layout tests with %s...\n' "$LUA_BIN"
	for f in "$KO_DIR"/*.lua "$KO_DIR"/kremote_lib/*.lua; do
		LUA_FILE="$f" "$LUA_BIN" -e 'assert(loadfile(os.getenv("LUA_FILE")))' </dev/null
	done
	"$LUA_BIN" "$ROOT_DIR/spec/run_tests.lua" </dev/null
else
	printf 'LuaJIT or Lua 5.1 is required\n' >&2
	exit 1
fi

file "$BIN_OUT"
ls -lh "$BIN_OUT"

python3 "$ROOT_DIR/scripts/package.py" "$KO_ZIP_OUT" "$(go env GOROOT)/LICENSE"
ls -lh "$KO_ZIP_OUT"
unzip -l "$KO_ZIP_OUT"
printf 'Build succeeded:\n  Binary:   %s\n  KOReader: %s\n' "$BIN_OUT" "$KO_ZIP_OUT"
