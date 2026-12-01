#!/usr/bin/env python3
"""Multi-core GHDL regression and overnight soak runner for AAU verification.

Prerequisites:
    - Python 3.8+
    - GHDL available in PATH (GCC/LLVM backend strongly recommended for speed):
        * Ubuntu/Debian : sudo apt update && sudo apt install -y ghdl-gcc
        * Windows       : install GHDL (GitHub Releases / MSYS2 / OSS CAD Suite)
                          and add its bin/ directory to PATH

Usage examples (Ubuntu: use 'python3', Windows: use 'python' or 'py'):
    # Quick local regression (4 parallel runs x 400 random packets + directed suite)
    python3 scripts/run_regression.py --runs 4 --packets 400

    # Overnight soak test for 8 hours across all CPU cores (400 packets/batch)
    python3 scripts/run_regression.py --duration-min 480 --packets 400

    # Reproduce a specific failure with fixed seeds and full CSV trace
    python3 scripts/run_regression.py --runs 1 --packets 400 --seed1 1337 --seed2 4242 --skip-directed --log-all

CLI Flags:
    --runs N            Total number of independent simulation runs to execute
                        (each gets unique random seeds). Ignored when
                        --duration-min > 0. Default: 4.
    --duration-min M    Enables timed soak mode: keeps launching new simulation
                        batches across workers until M wall-clock minutes elapse
                        (e.g. 480 for an 8-hour overnight run). Set to 0 to run
                        a fixed count via --runs. Default: 0.0.
    --packets N         Number of Phase 3 constrained-random SPI packets per run
                        (passed to tb_aau generic G_NUM_RAND_PKTS). Default: 400.
    --jobs N            Maximum number of parallel GHDL worker processes running
                        simultaneously. Default: all available CPU threads.
    --seed1 N           Fixed first PRNG seed (G_SEED1, range 1..2147483562)
                        applied to run 1 for exact failure reproduction. Must be
                        used together with --seed2. Default: random.
    --seed2 N           Fixed second PRNG seed (G_SEED2, range 1..2147483398)
                        applied to run 1 for exact failure reproduction. Must be
                        used together with --seed1. Default: random.
    --skip-directed     Disables Phase 1 (Directed), Phase 2 (Corner-Case), and
                        EXT_01..13 even on run 1 (sets G_RUN_DIRECTED=false),
                        executing only Phase 3 random fuzzing. Useful when
                        reproducing a failure from a random-only worker.
    --log-all           Enables G_LOG_ALL=true so tb_aau dumps a full per-frame
                        sim_trace.csv alongside sim_errors.log for every run
                        (saved in logs/). Warning: generates large CSV files
                        during long soak tests.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import os
import random
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD_DIR = ROOT / "build" / "ghdl"
LOGS_DIR = ROOT / "logs"

RTL_FILES = [
    ROOT / "src" / "spi_if.vhd",
    ROOT / "src" / "pkt_ctrl.vhd",
    ROOT / "src" / "arith_unit.vhd",
    ROOT / "src" / "aau.vhd",
    ROOT / "tests" / "tb_aau.vhd",
]

# IEEE 1076.2 uniform() valid seed upper bounds
SEED1_MAX = 2_147_483_562
SEED2_MAX = 2_147_483_398


def detect_ghdl() -> tuple[str, bool]:
    """Return (ghdl_binary, supports_opt_flag), preferring faster GCC/LLVM backends."""
    for candidate in ("ghdl-gcc", "ghdl-llvm", "ghdl"):
        found = shutil.which(candidate)
        if found:
            ver = subprocess.run([found, "--version"], capture_output=True, text=True)
            out = (ver.stdout + ver.stderr).lower()
            is_native = ("gcc" in out) or ("llvm" in out)
            return found, is_native
    sys.exit(
        "[FATAL] No GHDL executable found in PATH.\n"
        "  Ubuntu/Debian: sudo apt install -y ghdl-gcc\n"
        "  Windows      : install GHDL (GitHub Releases / MSYS2 / OSS CAD Suite) and add bin/ to PATH"
    )


def compile_design(ghdl_bin: str, use_opt: bool) -> None:
    """Analyze all VHDL sources and elaborate tb_aau into BUILD_DIR."""
    if BUILD_DIR.exists():
        shutil.rmtree(BUILD_DIR)
    BUILD_DIR.mkdir(parents=True, exist_ok=True)

    missing = [str(f) for f in RTL_FILES if not f.exists()]
    if missing:
        sys.exit("[FATAL] Missing VHDL source files:\n  " + "\n  ".join(missing))

    backend_tag = "native (-O2)" if use_opt else "mcode (slower; consider installing ghdl-gcc)"
    print(f"[BUILD] Using {ghdl_bin} [{backend_tag}]")

    opt_flags = ["-O2"] if use_opt else []
    for vhd in RTL_FILES:
        cmd = [ghdl_bin, "-a", *opt_flags, f"--workdir={BUILD_DIR}", str(vhd)]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            print(res.stdout)
            print(res.stderr, file=sys.stderr)
            sys.exit(f"[FATAL] GHDL analyze failed on {vhd.name}")

    print("[BUILD] Elaborating tb_aau...")
    # Run inside BUILD_DIR so GCC/LLVM backends place the executable there instead of repo root
    res = subprocess.run(
        [ghdl_bin, "-e", f"--workdir={BUILD_DIR}", "tb_aau"],
        cwd=BUILD_DIR,
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        print(res.stdout)
        print(res.stderr, file=sys.stderr)
        sys.exit("[FATAL] GHDL elaborate failed")


def parse_log(log_text: str) -> dict:
    """Extract summary counters and PASS/FAIL status from sim_errors.log."""
    def grab(pattern: str, default: int = 0) -> int:
        m = re.search(pattern, log_text)
        return int(m.group(1)) if m else default

    status_m = re.search(r"STATUS:\s*(PASS|FAIL)", log_text)
    status = status_m.group(1) if status_m else "UNKNOWN"
    return {
        "status": status,
        "frames": grab(r"Total frames sent\s*:\s*(\d+)"),
        "checks": grab(r"Total MISO checks\s*:\s*(\d+)"),
        "data_err": grab(r"Data mismatches\s*:\s*(\d+)"),
        "miso_err": grab(r"MISO monitor errors\s*:\s*(\d+)"),
        "resyncs": grab(r"Auto-resync events\s*:\s*(\d+)"),
    }


def run_worker(
    ghdl_bin: str,
    run_id: int,
    seed1: int,
    seed2: int,
    packets: int,
    run_directed: bool,
    log_all: bool,
) -> dict:
    """Execute one isolated GHDL simulation run with given seeds."""
    work_dir = BUILD_DIR / f"work_{run_id:04d}"
    work_dir.mkdir(parents=True, exist_ok=True)

    generic_args = [
        f"-gG_SEED1={seed1}",
        f"-gG_SEED2={seed2}",
        f"-gG_NUM_RAND_PKTS={packets}",
        f"-gG_RUN_DIRECTED={'true' if run_directed else 'false'}",
        f"-gG_LOG_ALL={'true' if log_all else 'false'}",
    ]

    # Run elaborated binary directly on GCC/LLVM backends; fall back to 'ghdl -r' on mcode
    exe_name = "tb_aau.exe" if os.name == "nt" else "tb_aau"
    exe_path = BUILD_DIR / exe_name
    if exe_path.exists():
        cmd = [str(exe_path), *generic_args]
    else:
        cmd = [ghdl_bin, "-r", f"--workdir={BUILD_DIR}", "tb_aau", *generic_args]

    t0 = time.monotonic()
    proc = subprocess.run(cmd, cwd=work_dir, capture_output=True, text=True)
    elapsed = time.monotonic() - t0

    err_log = work_dir / "sim_errors.log"
    log_text = err_log.read_text(encoding="utf-8") if err_log.exists() else ""
    parsed = parse_log(log_text)
    passed = (proc.returncode == 0) and (parsed["status"] == "PASS")

    # Preserve logs on any failure, on run 1 (for coverage reference), or when tracing is enabled
    saved_log = None
    if not passed or run_id == 1 or log_all:
        LOGS_DIR.mkdir(parents=True, exist_ok=True)
        tag = "FAIL" if not passed else "PASS"
        dst = LOGS_DIR / f"run_{run_id:04d}_{tag}_s1_{seed1}_s2_{seed2}.log"
        dst.write_text(
            log_text + ("\n--- STDERR ---\n" + proc.stderr if proc.stderr else ""),
            encoding="utf-8",
        )
        saved_log = dst.relative_to(ROOT).as_posix()
        if log_all and (work_dir / "sim_trace.csv").exists():
            shutil.copy2(
                work_dir / "sim_trace.csv",
                LOGS_DIR / f"run_{run_id:04d}_trace.csv",
            )

    shutil.rmtree(work_dir, ignore_errors=True)

    return {
        "run_id": run_id,
        "seed1": seed1,
        "seed2": seed2,
        "run_directed": run_directed,
        "passed": passed,
        "elapsed": elapsed,
        "saved_log": saved_log,
        **parsed,
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Run multi-core GHDL verification regressions and soak tests for AAU.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument(
        "--runs", type=int, default=4,
        help="Total number of independent seeded runs to execute (ignored if --duration-min > 0).",
    )
    parser.add_argument(
        "--duration-min", type=float, default=0.0,
        help="Soak test wall-clock duration in minutes (e.g. 480 for 8 hours); 0 disables timed mode and uses --runs.",
    )
    parser.add_argument(
        "--packets", type=int, default=400,
        help="Number of Phase 3 constrained-random SPI packets per run (tb_aau generic G_NUM_RAND_PKTS).",
    )
    parser.add_argument(
        "--jobs", type=int, default=os.cpu_count() or 2,
        help="Maximum number of parallel GHDL worker processes.",
    )
    parser.add_argument(
        "--seed1", type=int, default=None,
        help=f"Fixed G_SEED1 (1..{SEED1_MAX}) for run 1 reproduction; requires --seed2.",
    )
    parser.add_argument(
        "--seed2", type=int, default=None,
        help=f"Fixed G_SEED2 (1..{SEED2_MAX}) for run 1 reproduction; requires --seed1.",
    )
    parser.add_argument(
        "--skip-directed", action="store_true",
        help="Skip Phase 1/2/EXT even on run 1 (sets G_RUN_DIRECTED=false) to run random fuzzing only.",
    )
    parser.add_argument(
        "--log-all", action="store_true",
        help="Dump full per-frame sim_trace.csv and keep logs for every run (sets G_LOG_ALL=true).",
    )
    args = parser.parse_args()

    if (args.seed1 is None) != (args.seed2 is None):
        parser.error("--seed1 and --seed2 must be specified together.")
    if args.seed1 is not None and not (1 <= args.seed1 <= SEED1_MAX):
        parser.error(f"--seed1 must be in range 1..{SEED1_MAX}.")
    if args.seed2 is not None and not (1 <= args.seed2 <= SEED2_MAX):
        parser.error(f"--seed2 must be in range 1..{SEED2_MAX}.")

    ghdl_bin, use_opt = detect_ghdl()
    compile_design(ghdl_bin, use_opt)
    LOGS_DIR.mkdir(parents=True, exist_ok=True)

    rng = random.SystemRandom()
    results = []
    start_time = time.monotonic()
    deadline = start_time + args.duration_min * 60.0 if args.duration_min > 0 else None

    def next_seeds(idx: int) -> tuple[int, int]:
        if args.seed1 is not None and args.seed2 is not None and idx == 1:
            return args.seed1, args.seed2
        return rng.randint(1, SEED1_MAX), rng.randint(1, SEED2_MAX)

    def should_run_directed(idx: int) -> bool:
        # Execute deterministic Phase 1/2/EXT suite only once (on run 1) unless skipped
        return (idx == 1) and (not args.skip_directed)

    print(
        f"[RUN] jobs={args.jobs}, packets/run={args.packets}, "
        + (f"duration={args.duration_min:.1f} min" if deadline else f"runs={args.runs}")
    )

    with concurrent.futures.ProcessPoolExecutor(max_workers=args.jobs) as pool:
        if deadline is None:
            futures = [
                pool.submit(
                    run_worker, ghdl_bin, i, *next_seeds(i),
                    args.packets, should_run_directed(i), args.log_all,
                )
                for i in range(1, args.runs + 1)
            ]
            for fut in concurrent.futures.as_completed(futures):
                r = fut.result()
                results.append(r)
                state = "PASS" if r["passed"] else "FAIL"
                mode = "DIR+RAND" if r["run_directed"] else "RAND"
                print(
                    f"  [{state}] run={r['run_id']:04d} ({mode:8s}) seeds=({r['seed1']},{r['seed2']}) "
                    f"checks={r['checks']} err={r['data_err']}+{r['miso_err']} "
                    f"resyncs={r['resyncs']} ({r['elapsed']:.1f}s)"
                )
        else:
            # Timed soak mode: keep all worker slots busy until wall-clock deadline expires
            run_id = 0
            in_flight: set[concurrent.futures.Future] = set()
            while time.monotonic() < deadline or in_flight:
                while len(in_flight) < args.jobs and time.monotonic() < deadline:
                    run_id += 1
                    s1, s2 = next_seeds(run_id)
                    in_flight.add(
                        pool.submit(
                            run_worker, ghdl_bin, run_id, s1, s2,
                            args.packets, should_run_directed(run_id), args.log_all,
                        )
                    )
                done, in_flight = concurrent.futures.wait(
                    in_flight, return_when=concurrent.futures.FIRST_COMPLETED
                )
                for fut in done:
                    r = fut.result()
                    results.append(r)
                    state = "PASS" if r["passed"] else "FAIL"
                    mode = "DIR+RAND" if r["run_directed"] else "RAND"
                    print(
                        f"  [{state}] run={r['run_id']:04d} ({mode:8s}) seeds=({r['seed1']},{r['seed2']}) "
                        f"checks={r['checks']} err={r['data_err']}+{r['miso_err']} "
                        f"resyncs={r['resyncs']} ({r['elapsed']:.1f}s)"
                    )

    total_wall = time.monotonic() - start_time
    total_runs = len(results)
    failed_runs = [r for r in results if not r["passed"]]
    total_frames = sum(r["frames"] for r in results)
    total_checks = sum(r["checks"] for r in results)
    total_err = sum(r["data_err"] + r["miso_err"] for r in results)
    total_resyncs = sum(r["resyncs"] for r in results)

    summary_lines = [
        "=== AAU REGRESSION SUMMARY ===",
        f"Total runs           : {total_runs} (passed={total_runs - len(failed_runs)}, failed={len(failed_runs)})",
        f"Total frames sent    : {total_frames}",
        f"Total MISO checks    : {total_checks}",
        f"Total errors         : {total_err}",
        f"Total auto-resyncs   : {total_resyncs}",
        f"Wall-clock time      : {total_wall:.1f} s",
        f"OVERALL STATUS       : {'PASS' if not failed_runs else 'FAIL'}",
    ]
    if failed_runs:
        summary_lines.append("--- FAILED RUNS ---")
        for r in failed_runs:
            skip_flag = "" if r["run_directed"] else " --skip-directed"
            summary_lines.append(
                f"  run={r['run_id']:04d} log={r['saved_log']} | "
                f"repro: python3 scripts/run_regression.py --runs 1 --packets {args.packets} "
                f"--seed1 {r['seed1']} --seed2 {r['seed2']}{skip_flag}"
            )

    summary_text = "\n".join(summary_lines)
    (LOGS_DIR / "regression_summary.txt").write_text(summary_text + "\n", encoding="utf-8")
    print("\n" + summary_text)

    return 0 if not failed_runs else 1


if __name__ == "__main__":
    sys.exit(main())