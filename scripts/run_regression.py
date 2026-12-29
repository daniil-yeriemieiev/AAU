#!/usr/bin/env python3
"""Multi-core GHDL / Vivado XSim regression and overnight soak runner for AAU.

Prerequisites:
    - Python 3.8+
    - At least one supported simulator available in PATH:
        * GHDL (--sim ghdl, default; GCC/LLVM backend recommended):
            - Ubuntu/Debian : sudo apt update && sudo apt install -y ghdl-gcc
            - Windows       : install GHDL (GitHub Releases / MSYS2 / OSS CAD Suite)
                              and add its bin/ directory to PATH
        * Vivado XSim (--sim xsim, fastest for multi-million overnight soak tests):
            - Ubuntu        : source /tools/Xilinx/<ver>/Vivado/settings64.sh
            - Windows       : run from Vivado Tcl Shell or add <Vivado>/bin to PATH

Usage examples (Ubuntu: use 'python3', Windows: use 'python' or 'py'):
    # Quick local GHDL regression (4 parallel runs x 400 random packets + directed suite)
    python3 scripts/run_regression.py --runs 4 --packets 400

    # Fast local Vivado XSim sanity test (4 parallel runs x 1,000 random packets, no GUI/waves)
    python3 scripts/run_regression.py --sim xsim --runs 4 --packets 1000

    # Overnight 8-hour Vivado XSim soak test (6 parallel workers x 20,000 packets/batch)
    python3 scripts/run_regression.py --sim xsim --duration-min 480 --packets 20000 --jobs 6

    # Reproduce a specific failure with fixed seeds and full CSV trace
    python3 scripts/run_regression.py --sim xsim --runs 1 --packets 1000 --seed1 1337 --seed2 4242 --skip-directed --log-all

CLI Flags:
    --sim {ghdl,xsim}   Simulator backend to use. 'ghdl' is free/CI-friendly;
                        'xsim' uses headless Vivado xvhdl/xelab/xsim (-debug off,
                        no waveforms) for 10-20x faster local soak testing.
                        Default: ghdl.
    --runs N            Total number of independent simulation runs to execute
                        (each gets unique random seeds). Ignored when
                        --duration-min > 0. Default: 4.
    --duration-min M    Enables timed soak mode: keeps launching new simulation
                        batches across workers until M wall-clock minutes elapse
                        (e.g. 480 for an 8-hour overnight run). Set to 0 to run
                        a fixed count via --runs. Default: 0.0.
    --packets N         Number of Phase 3 constrained-random SPI packets per run
                        (passed to tb_aau generic G_NUM_RAND_PKTS). For xsim
                        overnight soak runs, 10,000-50,000 amortizes xelab
                        overhead effectively. Default: 400.
    --jobs N            Maximum number of parallel worker processes running
                        simultaneously. Default: all available CPU threads
                        (consider 6-8 for xsim overnight runs to keep RAM/heat low).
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
                        (saved in logs/). Warning: generates huge CSV files
                        during long soak tests.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import math
import os
import random
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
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


def detect_ghdl() -> dict:
    """Locate GHDL binary, preferring faster GCC/LLVM native backends over mcode."""
    for candidate in ("ghdl-gcc", "ghdl-llvm", "ghdl"):
        found = shutil.which(candidate)
        if found:
            ver = subprocess.run([found, "--version"], capture_output=True, text=True)
            out = (ver.stdout + ver.stderr).lower()
            is_native = ("gcc" in out) or ("llvm" in out)
            return {
                "sim": "ghdl",
                "ghdl": found,
                "use_opt": is_native,
                "build_dir": str(ROOT / "build" / "ghdl"),
            }
    sys.exit(
        "[FATAL] No GHDL executable found in PATH.\n"
        "  Ubuntu/Debian: sudo apt install -y ghdl-gcc\n"
        "  Windows      : install GHDL (GitHub Releases / MSYS2 / OSS CAD Suite) and add bin/ to PATH"
    )


def detect_xsim() -> dict:
    """Locate Vivado headless simulation tools (xvhdl, xelab, xsim) in PATH."""
    tools = {name: shutil.which(name) for name in ("xvhdl", "xelab", "xsim")}
    missing = [name for name, path in tools.items() if path is None]
    if missing:
        sys.exit(
            f"[FATAL] Missing Vivado XSim tool(s) in PATH: {', '.join(missing)}.\n"
            "  Ubuntu : source /tools/Xilinx/<version>/Vivado/settings64.sh\n"
            "  Windows: run inside Vivado Tcl Shell or add <Vivado>/bin to PATH"
        )
    return {
        "sim": "xsim",
        "xvhdl": tools["xvhdl"],
        "xelab": tools["xelab"],
        "xsim": tools["xsim"],
        "build_dir": str(ROOT / "build" / "xsim"),
    }


def compile_design(sim_cfg: dict) -> None:
    """Compile VHDL sources once into build/<sim> before spawning parallel workers."""
    build_dir = Path(sim_cfg["build_dir"])
    if build_dir.exists():
        shutil.rmtree(build_dir)
    build_dir.mkdir(parents=True, exist_ok=True)

    missing = [str(f) for f in RTL_FILES if not f.exists()]
    if missing:
        sys.exit("[FATAL] Missing VHDL source files:\n  " + "\n  ".join(missing))

    if sim_cfg["sim"] == "ghdl":
        ghdl_bin = sim_cfg["ghdl"]
        use_opt = sim_cfg["use_opt"]
        backend_tag = "native (-O2)" if use_opt else "mcode (slower; consider installing ghdl-gcc)"
        print(f"[BUILD] Using {ghdl_bin} [{backend_tag}]")

        opt_flags = ["-O2"] if use_opt else []
        for vhd in RTL_FILES:
            cmd = [ghdl_bin, "-a", *opt_flags, f"--workdir={build_dir}", str(vhd)]
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                print(res.stdout)
                print(res.stderr, file=sys.stderr)
                sys.exit(f"[FATAL] GHDL analyze failed on {vhd.name}")

        print("[BUILD] Elaborating tb_aau...")
        # Run inside build_dir so GCC/LLVM backends place the executable there instead of repo root
        res = subprocess.run(
            [ghdl_bin, "-e", f"--workdir={build_dir}", "tb_aau"],
            cwd=build_dir,
            capture_output=True,
            text=True,
        )
        if res.returncode != 0:
            print(res.stdout)
            print(res.stderr, file=sys.stderr)
            sys.exit("[FATAL] GHDL elaborate failed")
    else:
        xvhdl_bin = sim_cfg["xvhdl"]
        print(f"[BUILD] Using Vivado XSim ({xvhdl_bin}) [headless, -debug off]")
        cmd = [xvhdl_bin, "--nolog", "--relax", "-work", "work", *(str(f) for f in RTL_FILES)]
        res = subprocess.run(cmd, cwd=build_dir, capture_output=True, text=True)
        if res.returncode != 0:
            print(res.stdout)
            print(res.stderr, file=sys.stderr)
            sys.exit("[FATAL] Vivado xvhdl analysis failed")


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
    sim_cfg: dict,
    run_id: int,
    seed1: int,
    seed2: int,
    packets: int,
    run_directed: bool,
    log_all: bool,
) -> dict:
    """Execute one isolated simulation run with given seeds."""
    build_dir = Path(sim_cfg["build_dir"])
    work_dir = build_dir / f"work_{run_id:04d}"
    work_dir.mkdir(parents=True, exist_ok=True)

    dir_str = "true" if run_directed else "false"
    log_str = "true" if log_all else "false"

    t0 = time.monotonic()
    diag_output = ""
    returncode = 0

    if sim_cfg["sim"] == "ghdl":
        generic_args = [
            f"-gG_SEED1={seed1}",
            f"-gG_SEED2={seed2}",
            f"-gG_NUM_RAND_PKTS={packets}",
            f"-gG_RUN_DIRECTED={dir_str}",
            f"-gG_LOG_ALL={log_str}",
        ]
        # Run elaborated binary directly on GCC/LLVM backends; fall back to 'ghdl -r' on mcode
        exe_name = "tb_aau.exe" if os.name == "nt" else "tb_aau"
        exe_path = build_dir / exe_name
        if exe_path.exists():
            cmd = [str(exe_path), *generic_args]
        else:
            cmd = [sim_cfg["ghdl"], "-r", f"--workdir={build_dir}", "tb_aau", *generic_args]

        proc = subprocess.run(cmd, cwd=work_dir, capture_output=True, text=True)
        returncode = proc.returncode
        if proc.stderr:
            diag_output = proc.stderr
    else:
        # Copy pre-analyzed xsim.dir/work into isolated worker dir to avoid parallel write races
        shutil.copytree(build_dir / "xsim.dir", work_dir / "xsim.dir")

        elab_cmd = [
            sim_cfg["xelab"],
            "--nolog",
            "--relax",
            "-debug", "off",
            "-mt", "off",
            "-s", "tb_aau_snap",
            "-generic_top", f"G_SEED1={seed1}",
            "-generic_top", f"G_SEED2={seed2}",
            "-generic_top", f"G_NUM_RAND_PKTS={packets}",
            "-generic_top", f"G_RUN_DIRECTED={dir_str}",
            "-generic_top", f"G_LOG_ALL={log_str}",
            "work.tb_aau",
        ]
        # Windows compatibility: preserve generic name=value pairs.
        arg_file = work_dir / "xelab_args.txt"
        arg_file.write_text(
            "\n".join(f'"{a}"' if "=" in a else a for a in elab_cmd[1:]),
            encoding="ascii",
        )
        elab_proc = subprocess.run(
            [elab_cmd[0], "-f", arg_file.name],
            cwd=work_dir,
            capture_output=True,
            text=True,
        )
        if elab_proc.returncode != 0:
            returncode = elab_proc.returncode
            diag_output = "--- XELAB STDOUT ---\n" + elab_proc.stdout + "\n--- XELAB STDERR ---\n" + elab_proc.stderr
        else:
            sim_cmd = [sim_cfg["xsim"], "--nolog", "-R", "tb_aau_snap"]
            sim_proc = subprocess.run(sim_cmd, cwd=work_dir, capture_output=True, text=True)
            returncode = sim_proc.returncode
            if sim_proc.returncode != 0 or sim_proc.stderr:
                diag_output = "--- XSIM STDOUT ---\n" + sim_proc.stdout + "\n--- XSIM STDERR ---\n" + sim_proc.stderr

    elapsed = time.monotonic() - t0

    err_log = work_dir / "sim_errors.log"
    log_text = err_log.read_text(encoding="utf-8") if err_log.exists() else ""
    parsed = parse_log(log_text)
    passed = (
        returncode == 0
        and parsed["status"] == "PASS"
        and parsed["checks"] > 0
        and parsed["data_err"] == 0
        and parsed["miso_err"] == 0
    )

    # Preserve logs on any failure, on run 1 (for coverage reference), or when tracing is enabled
    saved_log = None
    if not passed or run_id == 1 or log_all:
        LOGS_DIR.mkdir(parents=True, exist_ok=True)
        tag = "FAIL" if not passed else "PASS"
        dst = LOGS_DIR / f"run_{run_id:04d}_{sim_cfg['sim']}_{tag}_s1_{seed1}_s2_{seed2}.log"
        dst.write_text(
            log_text + ("\n" + diag_output if diag_output else ""),
            encoding="utf-8",
        )
        saved_log = dst.relative_to(ROOT).as_posix()
        if log_all and (work_dir / "sim_trace.csv").exists():
            shutil.copy2(
                work_dir / "sim_trace.csv",
                LOGS_DIR / f"run_{run_id:04d}_{sim_cfg['sim']}_trace.csv",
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
        description="Run multi-core GHDL or Vivado XSim verification regressions and soak tests for AAU.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument(
        "--sim", choices=("ghdl", "xsim"), default="ghdl",
        help="Simulator backend: 'ghdl' (CI / free) or 'xsim' (headless Vivado without GUI/waves).",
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
        help="Maximum number of parallel worker processes.",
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

    if args.runs < 1:
        parser.error("--runs must be at least 1.")

    if args.jobs < 1:
        parser.error("--jobs must be at least 1.")

    if args.packets < 0:
        parser.error("--packets cannot be negative.")

    if not math.isfinite(args.duration_min) or args.duration_min < 0:
        parser.error("--duration-min must be finite and non-negative.")

    if args.packets == 0 and (
        args.skip_directed or args.runs != 1 or args.duration_min > 0
    ):
        parser.error("--packets 0 requires one fixed run with directed tests enabled.")

    if (args.seed1 is None) != (args.seed2 is None):
        parser.error("--seed1 and --seed2 must be specified together.")
    if args.seed1 is not None and not (1 <= args.seed1 <= SEED1_MAX):
        parser.error(f"--seed1 must be in range 1..{SEED1_MAX}.")
    if args.seed2 is not None and not (1 <= args.seed2 <= SEED2_MAX):
        parser.error(f"--seed2 must be in range 1..{SEED2_MAX}.")

    sim_cfg = detect_ghdl() if args.sim == "ghdl" else detect_xsim()
    compile_design(sim_cfg)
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
        f"[RUN] sim={args.sim}, jobs={args.jobs}, packets/run={args.packets}, "
        + (f"duration={args.duration_min:.1f} min" if deadline else f"runs={args.runs}")
    )

    with concurrent.futures.ProcessPoolExecutor(max_workers=args.jobs) as pool:
        if deadline is None:
            futures = [
                pool.submit(
                    run_worker, sim_cfg, i, *next_seeds(i),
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
                            run_worker, sim_cfg, run_id, s1, s2,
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

    overall_pass = total_runs > 0 and total_checks > 0 and not failed_runs

    summary_lines = [
        "=== AAU REGRESSION SUMMARY ===",
        f"Simulator            : {args.sim}",
        f"Total runs           : {total_runs} (passed={total_runs - len(failed_runs)}, failed={len(failed_runs)})",
        f"Total frames sent    : {total_frames}",
        f"Total MISO checks    : {total_checks}",
        f"Total errors         : {total_err}",
        f"Total auto-resyncs   : {total_resyncs}",
        f"Wall-clock time      : {total_wall:.1f} s",
        f"OVERALL STATUS       : {'PASS' if overall_pass else 'FAIL'}",
    ]
    if failed_runs:
        summary_lines.append("--- FAILED RUNS ---")
        for r in failed_runs:
            skip_flag = "" if r["run_directed"] else " --skip-directed"
            summary_lines.append(
                f"  run={r['run_id']:04d} log={r['saved_log']} | "
                f"repro: python3 scripts/run_regression.py --sim {args.sim} --runs 1 "
                f"--packets {args.packets} --seed1 {r['seed1']} --seed2 {r['seed2']}{skip_flag}"
            )

    summary_text = "\n".join(summary_lines)
    (LOGS_DIR / "regression_summary.txt").write_text(summary_text + "\n", encoding="utf-8")
    print("\n" + summary_text)

    return 0 if overall_pass else 1


if __name__ == "__main__":
    sys.exit(main())
