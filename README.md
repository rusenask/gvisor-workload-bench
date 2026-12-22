# gvisor-workload-bench

Reproducible, real-world developer-workload benchmarks for comparing [gVisor](https://gvisor.dev) (`runsc`) revisions against each other and native Linux.

Every workload runs pinned tags of public open-source repositories — no synthetic generators or closed-source code:

| Workload | Upstream Repository (pinned) | Command | Primary Sentry Paths Exercised |
|---|---|---|---|
| `vitest-threads` | [`colinhacks/zod`](https://github.com/colinhacks/zod) `@ v3.24.2` | `vitest run --config ./configs/vitest.config.ts --threads` (59 files, 545 tests) | Multi-threaded VFS `stat`/`open` across `node_modules`, V8 `mprotect`/page faults (`mm.activeMu`), `futex` |
| `vitest-single` | [`colinhacks/zod`](https://github.com/colinhacks/zod) `@ v3.24.2` | `vitest run --config ./configs/vitest.config.ts --no-threads` (59 files, 545 tests) | Single-threaded module resolution, `stat`/`open`/`read` over overlay + lower layer |
| `go-test` | [`spf13/cobra`](https://github.com/spf13/cobra) `@ v1.9.1` | `GOCACHE=/tmp/gocache go test -count=1 -skip TestFailGen ./...` | Parallel Go compilation + linking + test execution, short-lived subprocesses, `open`/`stat`/tmpfs writes |
| `golangci-cold` | [`spf13/cobra`](https://github.com/spf13/cobra) `@ v1.9.1` | `GOCACHE=/tmp/gocache GOLANGCI_LINT_CACHE=/tmp/lintcache golangci-lint run ./...` | Cold-cache Go stdlib + module tree traversal (`readdir`, `stat`, `open`), heavy memory allocation |

> Note: `-skip TestFailGen` skips `cobra`'s `TestFailGenFishCompletionFile`, which creates a `0444` file and expects `EACCES` (fails when run as `uid=0` with `CAP_DAC_OVERRIDE` on both native Linux and gVisor).

## Filesystem & Platform Modes

- **Storage backends (`--fs`):**
  - `--fs=erofs-overlay` *(default)*: packages the pinned toolchains and OSS repositories into an uncompressed EROFS image (`mkfs.erofs`) mounted via OCI `type: "erofs"` with `--overlay2=all:memory`.
  - `--fs=gofer-overlay`: bind-mounts the staged host directory through gVisor's gofer with `--overlay2=all:memory`.
- **Platforms (`--platform`):** `systrap` (any Linux host/VM) or `kvm` (bare-metal or nested KVM), always compared alongside a `native` Linux baseline unless `--no-native` is passed.

## Quick Start

### 1. Prerequisites
- Linux x86_64 or arm64 with `git`, `curl`, `python3`, `taskset`, and `mkfs.erofs` (`erofs-utils`, for `--fs=erofs-overlay`).
- One or more gVisor `//:release` installations (`runsc` + `gvisor-bin/` sidecars) built with `-c opt` from the revisions you want to compare.

### 2. Fetch pinned OSS repos & toolchains
```bash
./setup.sh --workdir /tmp/gvisor-bench
```
This downloads pinned Go (`1.24.2`), Node.js (`v22.14.0`), and `golangci-lint` (`v1.64.8`), clones `colinhacks/zod @ v3.24.2` and `spf13/cobra @ v1.9.1`, installs npm and Go module dependencies offline, and builds `/tmp/gvisor-bench/work.erofs`.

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

`bench.sh` rotates runtime order across interleaved rounds, asserts exit code `0` and expected test output (`545 passed` for `zod`, package pass output for `cobra`), writes raw per-round timings to `results-<platform>-<fs>.tsv`, and prints a Markdown summary table of medians.

## Sample Results (`c5.4xlarge`, 16 vCPU, Linux 7.0, `--platform=systrap`)

Comparing upstream `gvisor` `master` (`e7fb25c694`) vs PR [#18892](https://github.com/google/gvisor/pull/18892) (`overlay: add bounded CLOCK second-chance dentry cache`), median wall time across 3 interleaved rounds:

### `gofer-overlay` (`--overlay2=all:memory`)

| Workload | `native` | `master` | `PR #18892` | Delta vs `master` |
|---|---:|---:|---:|---:|
| `vitest-threads` (`colinhacks/zod`) | 1.251s | 2.855s | **2.727s** | **-4.5%** |
| `vitest-single` (`colinhacks/zod`) | 1.441s | 2.164s | **2.016s** | **-6.8%** |
| `go-test` (`spf13/cobra`) | 6.450s | 10.422s | **10.147s** | **-2.6%** |
| `golangci-cold` (`spf13/cobra`) | 7.753s | 12.305s | **11.678s** | **-5.1%** |

### `erofs-overlay` (`type: "erofs"` + `--overlay2=all:memory`)

| Workload | `native` | `master` | `PR #18892` | Delta vs `master` |
|---|---:|---:|---:|---:|
| `vitest-threads` (`colinhacks/zod`) | 1.251s | 2.704s | **2.670s** | **-1.3%** |
| `vitest-single` (`colinhacks/zod`) | 1.441s | 2.042s | **1.982s** | **-2.9%** |
| `go-test` (`spf13/cobra`) | 6.450s | 10.174s | **10.049s** | **-1.2%** |
| `golangci-cold` (`spf13/cobra`) | 7.753s | 11.628s | **11.512s** | **-1.0%** |

## License

Apache-2.0
