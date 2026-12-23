# gvisor-workload-bench

Reproducible, real-world developer, Python/AI-sandbox, and server workload benchmarks for comparing [gVisor](https://gvisor.dev) (`runsc`) revisions against each other and native Linux.

Every workload uses pinned public open-source repositories, pinned PyPI packages, or standard Linux system benchmarks — no closed-source code or synthetic generators:

### Developer Build / Test / Lint Workloads

| Workload | Upstream Source (pinned) | Command | Primary Sentry Paths Exercised |
|---|---|---|---|
| `vitest-threads` | [`colinhacks/zod`](https://github.com/colinhacks/zod) `@ v3.24.2` | `vitest run --config ./configs/vitest.config.ts --threads` (59 files, 545 tests) | Multi-threaded VFS `stat`/`open` across `node_modules`, V8 `mprotect`/page faults (`mm.activeMu`), `futex` |
| `vitest-single` | [`colinhacks/zod`](https://github.com/colinhacks/zod) `@ v3.24.2` | `vitest run --config ./configs/vitest.config.ts --no-threads` (59 files, 545 tests) | Single-threaded module resolution, `stat`/`open`/`read` over overlay + lower layer |
| `go-test` | [`spf13/cobra`](https://github.com/spf13/cobra) `@ v1.9.1` | `GOCACHE=/tmp/gocache go test -count=1 -skip TestFailGen ./...` | Parallel Go compilation + linking + test execution, short-lived subprocesses, `open`/`stat`/tmpfs writes |
| `golangci-cold` | [`spf13/cobra`](https://github.com/spf13/cobra) `@ v1.9.1` | `GOCACHE=/tmp/gocache GOLANGCI_LINT_CACHE=/tmp/lintcache golangci-lint run ./...` | Cold-cache Go stdlib + module tree traversal (`readdir`, `stat`, `open`), memory allocation |

> Note: `-skip TestFailGen` skips `cobra`'s `TestFailGenFishCompletionFile`, which creates a `0444` file and expects `EACCES` (fails when run as `uid=0` with `CAP_DAC_OVERRIDE` on both native Linux and gVisor).

### Python / AI-Agent Repo & Serving Workloads

| Workload | Upstream Source (pinned) | Command | Primary Sentry Paths Exercised |
|---|---|---|---|
| `cpython-ripgrep` | [`python/cpython`](https://github.com/python/cpython) `@ v3.13.2` + `ripgrep` | 5× `rg -j 16 --no-ignore --stats PyObject` across ~4,800 repo files | 16-thread concurrent `openat`/`fstat`/`getdents64`/`read`/`close` over overlay + lower layer |
| `cpython-ruff` | [`python/cpython`](https://github.com/python/cpython) `@ v3.13.2` + `ruff v0.9.10` | 3× `ruff check --no-cache` across `cpython/Lib` (~2,000 Python stdlib files) | Multi-threaded Rust AST scanning, `stat`/`open`/`read` over overlay dcache |
| `python-cold-import` | `fastapi==0.115.12`, `pydantic==2.10.6`, `uvicorn==0.34.0`, `numpy==2.2.4` | 5× fresh `python3 -c "import fastapi, pydantic, uvicorn, numpy"` | Serverless cold-start `importlib` `stat`/`open` storm + `.so` `mmap`/page faults |
| `uvicorn-fastapi-8w` | `uvicorn==0.34.0` + [`apps/fastapi_app.py`](apps/fastapi_app.py) + [`cmd/httpbench`](cmd/httpbench/main.go) | 8-worker `uvicorn` FastAPI JSON endpoint driven by 32 HTTP/1.1 clients (12,000 `GET`s) | Multi-process Python API serving, `epoll_wait`/TCP loopback + Pydantic serialization |

### High-Concurrency I/O, IPC & Server Workloads

| Workload | Tool / Driver | Command | Primary Sentry Paths Exercised |
|---|---|---|---|
| `fio-tmpfs-16t` | `fio` | 16-job 4 KiB random `pread` (`--ioengine=psync --io_size=256m`, 1,048,576 ops) on `/dev/shm` `tmpfs` | Concurrent `pread` syscall & `tmpfs` read throughput (matches `//test/benchmarks/fs:fio_test`) |
| `hackbench-pipes` | `hackbench` (`rt-tests`) | `hackbench -p -T -g 4 -l 2000` (160 threads over pipes) | High-concurrency pipe `read`/`write` IPC & scheduler throughput (matches `//test/benchmarks/base:hackbench_test`) |
| `memcached-16t` | `memcached` + [`cmd/mcbench`](cmd/mcbench/main.go) | `memcached -t 16` over Unix socket + 16 concurrent clients (200,000 ASCII `GET` ops) | 32-thread `epoll_wait` / Unix socket `read` / `write` RPC throughput |
| `http-loopback-16c` | Go `net/http` ([`cmd/httpbench`](cmd/httpbench/main.go)) | Go `net/http` server + 16 concurrent HTTP/1.1 keep-alive workers (64,000 `GET`s on `127.0.0.1`) | Concurrent TCP loopback netstack (`accept`, `epoll_wait`, `read`, `write`) |

## Filesystem & Platform Modes

- **Storage backends (`--fs`):**
  - `--fs=erofs-overlay` *(default)*: packages the pinned toolchains, OSS repositories, Python venv, and compiled Go drivers into an uncompressed EROFS image (`mkfs.erofs`) mounted via OCI `type: "erofs"` with `--overlay2=all:memory`.
  - `--fs=gofer-overlay`: bind-mounts the staged host directory through gVisor's gofer with `--overlay2=all:memory`.
- **Platforms (`--platform`):** `systrap` (any Linux host/VM) or `kvm` (bare-metal or nested KVM), always compared alongside a `native` Linux baseline unless `--no-native` is passed.

## Quick Start

### 1. Prerequisites
- Linux x86_64 or arm64 with `git`, `curl`, `python3`, `python3-venv`, `python3-pip`, `taskset`, `ripgrep`, `fio`, `memcached`, `rt-tests` (`hackbench`), and `mkfs.erofs` (`erofs-utils`, for `--fs=erofs-overlay`).
- One or more gVisor `//:release` installations (`runsc` + `gvisor-bin/` sidecars) built with `-c opt` from the revisions you want to compare.

```bash
sudo apt-get install -y git curl python3 python3-venv python3-pip erofs-utils ripgrep fio memcached rt-tests
```

### 2. Fetch pinned OSS repos, toolchains & build drivers
```bash
./setup.sh --workdir /tmp/gvisor-bench
```
This downloads pinned Go (`1.24.2`), Node.js (`v22.14.0`), `golangci-lint` (`v1.64.8`), and `ruff` (`v0.9.10`), clones `colinhacks/zod @ v3.24.2`, `spf13/cobra @ v1.9.1`, and `python/cpython @ v3.13.2`, creates a pinned Python venv (`fastapi`, `uvicorn`, `pydantic`, `numpy`), compiles `cmd/httpbench` and `cmd/mcbench`, and builds `/tmp/gvisor-bench/work.erofs`.

### 3. Run an interleaved A/B comparison
```bash
sudo ./bench.sh \
  --workdir /tmp/gvisor-bench \
  --platform systrap \
  --fs gofer-overlay \
  --cpus 0-15 \
  --rounds 3 \
  --runtime master=/path/to/master-release/runsc \
  --runtime pr=/path/to/pr-release/runsc
```

Pass `--workloads` to run a subset (e.g., `--workloads cpython-ripgrep,cpython-ruff,python-cold-import,uvicorn-fastapi-8w`). `bench.sh` rotates runtime order across interleaved rounds, verifies exit code `0` and expected output markers, writes raw per-round timings to `results-<platform>-<fs>.tsv`, and prints a Markdown summary table of medians.

## Sample Results (`c5.4xlarge`, 16 vCPU, `--platform=systrap`, median of 3 rounds)

### Developer & Python/AI-Sandbox Workloads (`master` `e7fb25c694` vs [PR #18892](https://github.com/google/gvisor/pull/18892))

#### `gofer-overlay` (`--overlay2=all:memory`)

| Workload | `native` | `master` | `PR #18892` | Delta vs `master` |
|---|---:|---:|---:|---:|
| `cpython-ripgrep` (5× 16T `rg` on `cpython`) | 0.115s | 1.176s | **0.856s** | **-27.2% (1.37×)** |
| `cpython-ruff` (3× 16T `ruff` on `cpython/Lib`) | 0.475s | 0.780s | **0.730s** | **-6.4% (1.07×)** |
| `python-cold-import` (5× `fastapi+numpy`) | 2.597s | 4.165s | **3.984s** | **-4.3% (1.05×)** |
| `uvicorn-fastapi-8w` (8 workers, 12k `GET`s) | 15.590s | 17.636s | **17.525s** | -0.6% |
| `vitest-threads` (`colinhacks/zod`) | 1.251s | 2.855s | **2.727s** | **-4.5%** |
| `vitest-single` (`colinhacks/zod`) | 1.441s | 2.164s | **2.016s** | **-6.8%** |
| `go-test` (`spf13/cobra`) | 6.450s | 10.422s | **10.147s** | **-2.6%** |
| `golangci-cold` (`spf13/cobra`) | 7.753s | 12.305s | **11.678s** | **-5.1%** |

#### `erofs-overlay` (`type: "erofs"` + `--overlay2=all:memory`)

| Workload | `native` | `master` | `PR #18892` | Delta vs `master` |
|---|---:|---:|---:|---:|
| `cpython-ripgrep` (5× 16T `rg` on `cpython`) | 0.115s | 0.850s | **0.798s** | **-6.1% (1.07×)** |
| `cpython-ruff` (3× 16T `ruff` on `cpython/Lib`) | 0.475s | 0.713s | **0.689s** | **-3.4% (1.03×)** |
| `python-cold-import` (5× `fastapi+numpy`) | 2.597s | 4.461s | **4.400s** | **-1.4%** |
| `uvicorn-fastapi-8w` (8 workers, 12k `GET`s) | 15.590s | 18.032s | **18.030s** | -0.0% |
| `vitest-threads` (`colinhacks/zod`) | 1.251s | 2.704s | **2.670s** | **-1.3%** |
| `vitest-single` (`colinhacks/zod`) | 1.441s | 2.042s | **1.982s** | **-2.9%** |
| `go-test` (`spf13/cobra`) | 6.450s | 10.174s | **10.049s** | **-1.2%** |
| `golangci-cold` (`spf13/cobra`) | 7.753s | 11.628s | **11.512s** | **-1.0%** |

### High-Concurrency I/O, IPC & Server Workloads (`--platform=systrap`, `erofs-overlay`, median of 3 rounds)

| Workload | `native` | `runsc` (`systrap`) | Overhead vs `native` |
|---|---:|---:|---:|
| `fio-tmpfs-16t` (1,048,576 4 KiB `pread`s) | 0.659s | 2.580s | 3.92× |
| `hackbench-pipes` (`-p -T -g 4 -l 2000`) | 0.673s | 4.985s | 7.41× |
| `memcached-16t` (`-t 16`, 200,000 `GET`s) | 0.698s | 4.176s | 5.98× |
| `http-loopback-16c` (64,000 `GET`s) | 0.549s | 3.265s | 5.95× |

## License

Apache-2.0
