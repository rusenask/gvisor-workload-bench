#!/usr/bin/env bash
# Interleaved real-world workload benchmark runner for gVisor (runsc).
set -euo pipefail
shopt -s inherit_errexit 2>/dev/null || true

WORKDIR="/tmp/gvisor-bench"
PLATFORM="kvm"
FS_MODE="erofs-overlay"
CPUS="0-15"
ROUNDS=3
INCLUDE_NATIVE=1
EXTRA_FLAGS=""
WORKLOAD_LIST="vitest-threads,vitest-single,go-test,golangci-cold,fio-tmpfs-16t,hackbench-pipes,memcached-16t,http-loopback-16c,cpython-ripgrep,cpython-ruff,python-cold-import,uvicorn-fastapi-8w"
declare -a RUNTIMES=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --workdir) WORKDIR="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --fs) FS_MODE="$2"; shift 2 ;;
    --cpus) CPUS="$2"; shift 2 ;;
    --rounds) ROUNDS="$2"; shift 2 ;;
    --workloads) WORKLOAD_LIST="$2"; shift 2 ;;
    --no-native) INCLUDE_NATIVE=0; shift ;;
    --extra-flags) EXTRA_FLAGS="$2"; shift 2 ;;
    --runtime) RUNTIMES+=("$2"); shift 2 ;;
    -h|--help)
      cat <<'USAGE'
Usage: sudo ./bench.sh [options] --runtime label=/path/to/runsc [--runtime ...]
  --workdir DIR          Directory initialized by setup.sh (default: /tmp/gvisor-bench)
  --platform PLAT        kvm or systrap (default: kvm)
  --fs MODE              erofs-overlay or gofer-overlay (default: erofs-overlay)
  --cpus LIST            taskset CPU list (default: 0-15)
  --rounds N             Interleaved rounds (default: 3)
  --workloads LIST       Comma-separated workloads (default: all 12 workloads)
  --no-native            Skip native Linux baseline
  --extra-flags FLAGS    Extra flags passed to runsc
USAGE
      exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [[ ${#RUNTIMES[@]} -eq 0 ]]; then
  echo "At least one --runtime label=/path/to/runsc is required." >&2
  exit 1
fi

STAGE="$WORKDIR/stage"
OUT_TSV="$WORKDIR/results-${PLATFORM}-${FS_MODE}.tsv"
RUNSC_ROOT="$WORKDIR/runsc-root"
mkdir -p "$RUNSC_ROOT"
printf "round\tworkload\tmode\twall_sec\n" > "$OUT_TSV"

# Build list of modes
declare -a MODE_NAMES=()
declare -A MODE_BINS=()
if [[ "$INCLUDE_NATIVE" -eq 1 ]]; then
  MODE_NAMES+=("native")
fi
for rt in "${RUNTIMES[@]}"; do
  lbl="${rt%%=*}"
  bin="${rt#*=}"
  [[ -x "$bin" ]] || { echo "Not executable: $bin" >&2; exit 1; }
  MODE_NAMES+=("$lbl")
  MODE_BINS["$lbl"]="$bin"
done

# Create minimal rootfs + OCI bundle generator for runsc
BUNDLE_DIR="$WORKDIR/bundle"
ROOTFS_DIR="$WORKDIR/rootfs"
mkdir -p "$BUNDLE_DIR" "$ROOTFS_DIR"/{bin,dev,etc,lib,lib64,proc,sys,tmp,usr,work}
cp -f /etc/passwd /etc/group "$ROOTFS_DIR/etc/" 2>/dev/null || true
printf "127.0.0.1 localhost\n::1 localhost\n" > "$ROOTFS_DIR/etc/hosts"
printf "hosts: files\n" > "$ROOTFS_DIR/etc/nsswitch.conf"
: > "$ROOTFS_DIR/etc/resolv.conf"

write_config() {
  local cmd="$1"
  local cfg="$BUNDLE_DIR/config.json"
  python3 - "$cfg" "$ROOTFS_DIR" "$FS_MODE" "$WORKDIR/work.erofs" "$STAGE" "$cmd" <<'PY'
import json, sys
cfg, rootfs, fs_mode, erofs_img, stage, cmd = sys.argv[1:]
mounts = [
    {"destination": "/proc", "type": "proc", "source": "proc"},
    {"destination": "/dev", "type": "tmpfs", "source": "tmpfs", "options": ["nosuid", "strictatime", "mode=755", "size=65536k"]},
    {"destination": "/sys", "type": "sysfs", "source": "sysfs", "options": ["nosuid", "noexec", "nodev", "ro"]},
    {"destination": "/tmp", "type": "tmpfs", "source": "tmpfs", "options": ["rw", "nosuid", "nodev"]},
    {"destination": "/dev/shm", "type": "tmpfs", "source": "tmpfs", "options": ["rw", "nosuid", "nodev"]},
    {"destination": "/usr", "type": "bind", "source": "/usr", "options": ["rbind", "ro"]},
    {"destination": "/bin", "type": "bind", "source": "/bin", "options": ["rbind", "ro"]},
    {"destination": "/lib", "type": "bind", "source": "/lib", "options": ["rbind", "ro"]},
    {"destination": "/lib64", "type": "bind", "source": "/lib64", "options": ["rbind", "ro"]},
]
annotations = {}
if fs_mode == "erofs-overlay":
    mounts.append({"destination": "/work", "type": "erofs", "source": erofs_img, "options": ["rw"]})
else:
    mounts.append({"destination": "/work", "type": "bind", "source": stage, "options": ["rbind", "rw"]})

caps = [
    "CAP_CHOWN",
    "CAP_DAC_OVERRIDE",
    "CAP_FOWNER",
    "CAP_FSETID",
    "CAP_KILL",
    "CAP_SETGID",
    "CAP_SETUID",
    "CAP_SETPCAP",
]
spec = {
    "ociVersion": "1.0.0",
    "process": {
        "terminal": False,
        "user": {"uid": 0, "gid": 0},
        "capabilities": {
            "bounding": caps,
            "effective": caps,
            "inheritable": caps,
            "permitted": caps,
        },
        "args": ["/bin/sh", "-c", cmd],
        "env": [
            "PATH=/work/tools/go/bin:/work/tools/node/bin:/work/tools/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "HOME=/tmp/home",
            "GOPATH=/work/gopath",
            "GOMODCACHE=/work/gopath/pkg/mod",
        ],
        "cwd": "/work",
    },
    "root": {"path": rootfs, "readonly": True},
    "hostname": "gvisor-bench",
    "mounts": mounts,
    "linux": {
        "namespaces": [
            {"type": "pid"},
            {"type": "ipc"},
            {"type": "uts"},
            {"type": "mount"},
        ]
    },
}
with open(cfg, "w") as f:
    json.dump(spec, f, indent=2)
PY
}

workload_cmd() {
  local w="$1"
  local root="$2"
  case "$w" in
    vitest-threads)
      echo "mkdir -p /tmp/home && cd $root/repos/zod && $root/tools/node/bin/node ./node_modules/vitest/vitest.mjs run --config ./configs/vitest.config.ts --threads" ;;
    vitest-single)
      echo "mkdir -p /tmp/home && cd $root/repos/zod && $root/tools/node/bin/node ./node_modules/vitest/vitest.mjs run --config ./configs/vitest.config.ts --no-threads" ;;
    go-test)
      echo "mkdir -p /tmp/home /tmp/gocache && cd $root/repos/cobra && GOCACHE=/tmp/gocache GOTMPDIR=/tmp $root/tools/go/bin/go test -count=1 -skip TestFailGen ./..." ;;
    golangci-cold)
      echo "mkdir -p /tmp/home /tmp/gocache /tmp/lintcache && cd $root/repos/cobra && GOCACHE=/tmp/gocache GOLANGCI_LINT_CACHE=/tmp/lintcache $root/tools/bin/golangci-lint run ./..." ;;
    fio-tmpfs-16t)
      echo "rm -rf /dev/shm/fio-bench && mkdir -p /dev/shm/fio-bench && fio --name=randread --directory=/dev/shm/fio-bench --size=16m --io_size=256m --bs=4k --rw=randread --ioengine=psync --numjobs=16 --group_reporting && rm -rf /dev/shm/fio-bench" ;;
    hackbench-pipes)
      echo "hackbench -p -T -g 4 -l 2000" ;;
    memcached-16t)
      echo "rm -f /tmp/mc.sock && memcached -u root -t 16 -c 256 -s /tmp/mc.sock & MPID=\$!; trap 'kill -9 \$MPID 2>/dev/null || true; wait \$MPID 2>/dev/null || true; rm -f /tmp/mc.sock' EXIT; $root/tools/bin/mcbench -net unix -addr /tmp/mc.sock -workers 16 -ops 200000" ;;
    http-loopback-16c)
      echo "$root/tools/bin/httpbench -workers 16 -requests 64000" ;;
    cpython-ripgrep)
      echo "for i in 1 2 3 4 5; do rg -j 16 --no-ignore --stats PyObject $root/repos/cpython >/tmp/rg.out; done && tail -n 10 /tmp/rg.out && rm -f /tmp/rg.out" ;;
    cpython-ruff)
      echo "for i in 1 2 3; do $root/tools/bin/ruff check --no-cache --exit-zero --statistics $root/repos/cpython/Lib >/tmp/ruff.out; done && cat /tmp/ruff.out && rm -f /tmp/ruff.out" ;;
    python-cold-import)
      echo "for i in 1 2 3 4 5; do $root/pyvenv/bin/python3 -c \"import fastapi, pydantic, uvicorn, numpy; print('import_ok', numpy.__version__)\"; done" ;;
    uvicorn-fastapi-8w)
      echo "$root/pyvenv/bin/python3 -m uvicorn fastapi_app:app --app-dir $root/apps --host 127.0.0.1 --port 18080 --workers 8 --log-level error & UPID=\$!; trap 'kill -9 \$UPID 2>/dev/null || true; pkill -9 -P \$UPID 2>/dev/null || true; wait \$UPID 2>/dev/null || true' EXIT; $root/tools/bin/httpbench -url http://127.0.0.1:18080/items/42 -workers 32 -requests 12000" ;;
    *) echo "Unknown workload: $w" >&2; exit 1 ;;
  esac
}

expected_marker() {
  case "$1" in
    vitest-threads|vitest-single) echo "545 passed" ;;
    go-test) echo "github.com/spf13/cobra" ;;
    golangci-cold) echo "" ;;
    fio-tmpfs-16t) echo "READ: bw=" ;;
    hackbench-pipes) echo "Time:" ;;
    memcached-16t) echo "mcbench_ok" ;;
    http-loopback-16c|uvicorn-fastapi-8w) echo "httpbench_ok" ;;
    cpython-ripgrep) echo "files searched" ;;
    cpython-ruff) echo "F405" ;;
    python-cold-import) echo "import_ok" ;;
  esac
}

run_one() {
  local mode="$1"
  local w="$2"
  local cid="bench-${RANDOM}-$$"
  local logf="$WORKDIR/last-${mode}-${w}.log"
  local t0 t1 elapsed rc marker
  if [[ "$mode" == "native" ]]; then
    local cmd
    cmd="$(workload_cmd "$w" "$STAGE")"
    rm -rf "/tmp/native-home-$$" /tmp/gocache /tmp/lintcache "$STAGE/repos/zod/node_modules/.vitest"
    t0="$(date +%s.%N)"
    set +e
    taskset -c "$CPUS" env \
      PATH="$STAGE/tools/go/bin:$STAGE/tools/node/bin:$STAGE/tools/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HOME="/tmp/native-home-$$" GOPATH="$STAGE/gopath" GOMODCACHE="$STAGE/gopath/pkg/mod" \
      /bin/sh -c "$cmd" >"$logf" 2>&1
    rc=$?
    set -e
    t1="$(date +%s.%N)"
    rm -rf "/tmp/native-home-$$" /tmp/gocache /tmp/lintcache "$STAGE/repos/zod/node_modules/.vitest"
  else
    local bin="${MODE_BINS[$mode]}"
    local cmd
    cmd="$(workload_cmd "$w" "/work")"
    write_config "$cmd"
    t0="$(date +%s.%N)"
    set +e
    # shellcheck disable=SC2086
    taskset -c "$CPUS" "$bin" \
      --root="$RUNSC_ROOT" \
      --platform="$PLATFORM" \
      --network=none \
      --overlay2=all:memory \
      --ignore-cgroups \
      $EXTRA_FLAGS \
      run --bundle="$BUNDLE_DIR" "$cid" >"$logf" 2>&1
    rc=$?
    set -e
    t1="$(date +%s.%N)"
  fi
  if [[ "$rc" -ne 0 ]]; then
    echo "FAILED: mode=$mode workload=$w rc=$rc (log: $logf)" >&2
    tail -n 30 "$logf" >&2
    return "$rc"
  fi
  marker="$(expected_marker "$w")"
  if [[ -n "$marker" ]] && ! grep -q "$marker" "$logf"; then
    echo "FAILED: mode=$mode workload=$w missing expected output '$marker' (log: $logf)" >&2
    tail -n 30 "$logf" >&2
    return 1
  fi
  elapsed="$(python3 -c "print(f'{float($t1) - float($t0):.3f}')")"
  echo "$elapsed"
}

IFS=',' read -r -a WORKLOADS <<< "$WORKLOAD_LIST"
N_MODES=${#MODE_NAMES[@]}

for ((r = 1; r <= ROUNDS; r++)); do
  for w in "${WORKLOADS[@]}"; do
    for ((i = 0; i < N_MODES; i++)); do
      idx=$(( (i + r - 1) % N_MODES ))
      m="${MODE_NAMES[$idx]}"
      if ! sec="$(run_one "$m" "$w")"; then
        echo "Aborting due to failed run (round=$r workload=$w mode=$m)" >&2
        exit 1
      fi
      printf "%d\t%s\t%s\t%s\n" "$r" "$w" "$m" "$sec" | tee -a "$OUT_TSV"
    done
  done
done

echo ""
echo "=== Summary (median wall seconds across $ROUNDS interleaved rounds, platform=$PLATFORM, fs=$FS_MODE, cpus=$CPUS) ==="
python3 - "$OUT_TSV" <<'PY'
import csv, statistics, sys
rows = list(csv.DictReader(open(sys.argv[1]), delimiter="\t"))
workloads = list(dict.fromkeys(r["workload"] for r in rows))
modes = list(dict.fromkeys(r["mode"] for r in rows))
data = {(w, m): [] for w in workloads for m in modes}
for r in rows:
    data[(r["workload"], r["mode"])].append(float(r["wall_sec"]))

hdr = "| Workload | " + " | ".join(modes) + " |"
sep = "|---|" + "|".join("---:" for _ in modes) + "|"
print(hdr)
print(sep)
for w in workloads:
    vals = [f"{statistics.median(data[(w, m)]):.3f}s" for m in modes]
    print(f"| `{w}` | " + " | ".join(vals) + " |")
PY
