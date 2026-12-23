#!/usr/bin/env bash
# Fetch pinned toolchains and real public OSS repositories (colinhacks/zod,
# spf13/cobra) and build an EROFS image for reproducible runsc benchmarking.
set -euo pipefail

WORKDIR="/tmp/gvisor-bench"
GO_VERSION="1.24.2"
NODE_VERSION="22.14.0"
GOLANGCI_VERSION="1.64.8"
RUFF_VERSION="0.9.10"
ZOD_TAG="v3.24.2"
COBRA_TAG="v1.9.1"
CPYTHON_TAG="v3.13.2"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --workdir) WORKDIR="$2"; shift 2 ;;
    --go-version) GO_VERSION="$2"; shift 2 ;;
    --node-version) NODE_VERSION="$2"; shift 2 ;;
    --golangci-version) GOLANGCI_VERSION="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--workdir DIR] [--go-version VER] [--node-version VER] [--golangci-version VER]"
      exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)  GO_ARCH="amd64"; NODE_ARCH="x64"; RUFF_ARCH="x86_64-unknown-linux-gnu" ;;
  aarch64) GO_ARCH="arm64"; NODE_ARCH="arm64"; RUFF_ARCH="aarch64-unknown-linux-gnu" ;;
  *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;;
esac

STAGE="$WORKDIR/stage"
mkdir -p "$STAGE/tools" "$STAGE/repos" "$STAGE/gopath" "$STAGE/warm-gocache" "$STAGE/home"

echo "==> 1. Toolchains (Go $GO_VERSION, Node v$NODE_VERSION, golangci-lint v$GOLANGCI_VERSION)"
if [[ ! -x "$STAGE/tools/go/bin/go" ]]; then
  curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${GO_ARCH}.tar.gz" | tar -xz -C "$STAGE/tools"
fi
if [[ ! -x "$STAGE/tools/node/bin/node" ]]; then
  curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${NODE_ARCH}.tar.xz" \
    | tar -xJ -C "$STAGE/tools"
  mv "$STAGE/tools/node-v${NODE_VERSION}-linux-${NODE_ARCH}" "$STAGE/tools/node"
fi
if [[ ! -x "$STAGE/tools/bin/golangci-lint" ]]; then
  mkdir -p "$STAGE/tools/bin"
  curl -fsSL "https://github.com/golangci/golangci-lint/releases/download/v${GOLANGCI_VERSION}/golangci-lint-${GOLANGCI_VERSION}-linux-${GO_ARCH}.tar.gz" \
    | tar -xz -C /tmp
  mv "/tmp/golangci-lint-${GOLANGCI_VERSION}-linux-${GO_ARCH}/golangci-lint" "$STAGE/tools/bin/golangci-lint"
  rm -rf "/tmp/golangci-lint-${GOLANGCI_VERSION}-linux-${GO_ARCH}"
fi

if [[ ! -x "$STAGE/tools/bin/ruff" ]]; then
  mkdir -p "$STAGE/tools/bin"
  curl -fsSL "https://github.com/astral-sh/ruff/releases/download/${RUFF_VERSION}/ruff-${RUFF_ARCH}.tar.gz" \
    | tar -xz -C /tmp
  mv "/tmp/ruff-${RUFF_ARCH}/ruff" "$STAGE/tools/bin/ruff"
  rm -rf "/tmp/ruff-${RUFF_ARCH}"
fi

export PATH="$STAGE/tools/go/bin:$STAGE/tools/node/bin:$STAGE/tools/bin:$PATH"
export GOPATH="$STAGE/gopath"
export GOCACHE="$STAGE/warm-gocache"
export HOME="$STAGE/home"

echo "==> 2. Clone & prepare colinhacks/zod @ $ZOD_TAG"
if [[ ! -d "$STAGE/repos/zod/.git" ]]; then
  git clone --depth=1 --branch "$ZOD_TAG" https://github.com/colinhacks/zod.git "$STAGE/repos/zod"
fi
(
  cd "$STAGE/repos/zod"
  if [[ ! -d node_modules ]]; then
    if [[ -f package-lock.json ]]; then
      npm ci --no-audit --no-fund
    else
      npm install --no-audit --no-fund
    fi
  fi
)

echo "==> 3. Clone & prepare spf13/cobra @ $COBRA_TAG"
if [[ ! -d "$STAGE/repos/cobra/.git" ]]; then
  git clone --depth=1 --branch "$COBRA_TAG" https://github.com/spf13/cobra.git "$STAGE/repos/cobra"
fi
(
  cd "$STAGE/repos/cobra"
  go mod download
  # Warm Go stdlib/dependency build cache for go-test
  go test -count=1 ./... >/dev/null
)

echo "==> 3b. Clone python/cpython @ $CPYTHON_TAG (for ripgrep & ruff workloads)"
if [[ ! -d "$STAGE/repos/cpython/.git" ]]; then
  git clone --depth=1 --branch "$CPYTHON_TAG" https://github.com/python/cpython.git "$STAGE/repos/cpython"
fi

echo "==> 3c. Prepare Python venv (fastapi, pydantic, uvicorn, numpy)"
if [[ ! -x "$STAGE/pyvenv/bin/python3" ]]; then
  python3 -m venv "$STAGE/pyvenv"
  "$STAGE/pyvenv/bin/pip" install --quiet --no-cache-dir \
    fastapi==0.115.12 uvicorn==0.34.0 pydantic==2.10.6 numpy==2.2.4
fi

echo "==> 3d. Build local benchmark drivers (httpbench, mcbench) & stage apps"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$STAGE/tools/bin" "$STAGE/apps"
cp -f "$SCRIPT_DIR/apps/fastapi_app.py" "$STAGE/apps/fastapi_app.py"
(
  cd "$SCRIPT_DIR"
  CGO_ENABLED=0 go build -o "$STAGE/tools/bin/httpbench" ./cmd/httpbench
  CGO_ENABLED=0 go build -o "$STAGE/tools/bin/mcbench" ./cmd/mcbench
)

echo "==> 4. Build EROFS image (if mkfs.erofs is installed)"
if command -v mkfs.erofs >/dev/null 2>&1; then
  rm -f "$WORKDIR/work.erofs"
  mkfs.erofs -x-1 -T0 --all-root "$WORKDIR/work.erofs" "$STAGE" >/dev/null
  ls -lh "$WORKDIR/work.erofs"
else
  echo "mkfs.erofs not found; skipping EROFS image build (gofer-overlay mode still works)."
fi

echo "==> Setup complete in $WORKDIR"
