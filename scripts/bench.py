#!/usr/bin/env python3
"""Measures Eva from outside: battery use, and one task against the fixture window.

  scripts/bench.py power [--pid N] [--seconds 30] [--label idle]
  scripts/bench.py task "<task>" --expect <kind>[:<id>] [--seed 1] [--trials 1] [--rounds 1] [--timeout 120] [-- <eva run options>]

`task` opens the fixture window, runs `eva run`, and reads the fixture's own record to decide whether
the task worked and how long the first effect took. It takes the pointer and the keyboard while it runs.
Every result is appended to bench/scorecard.jsonl.
"""
import argparse
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCORECARD = os.path.join(ROOT, "bench", "scorecard.jsonl")


def sh(*args):
    return subprocess.run(args, capture_output=True, text=True).stdout


def system_watts():
    """What the whole Mac draws from the battery now, or None on mains power."""
    text = sh("ioreg", "-rn", "AppleSmartBattery")
    amps = re.search(r'"InstantAmperage" = (\d+)', text)
    volts = re.search(r'"Voltage" = (\d+)', text)
    if not amps or not volts:
        return None
    milliamps = int(amps.group(1))
    if milliamps >= 1 << 63:  # A negative number printed as unsigned: the battery is discharging.
        milliamps -= 1 << 64
    return round(abs(milliamps) * int(volts.group(1)) / 1e6, 2) if milliamps < 0 else None


def sample_power(pid, seconds, stop=None):
    """Per-second CPU share, the system's energy impact figure and idle wake-ups of one process."""
    samples = []
    process = subprocess.Popen(
        ["top", "-l", str(seconds + 1), "-s", "1", "-stats", "pid,cpu,power,idlew", "-pid", str(pid)],
        stdout=subprocess.PIPE, text=True)
    for line in process.stdout:
        parts = line.split()
        if len(parts) == 4 and parts[0] == str(pid):
            samples.append((float(parts[1]), float(parts[2]), int(parts[3].rstrip("+-"))))
        if stop is not None and stop.is_set():
            process.terminate()
            break
    samples = samples[1:]  # The first line covers the time since launch, not one second.
    if not samples:
        return None
    wakes = samples[-1][2] - samples[0][2]
    return {
        "seconds": len(samples),
        "cpu_percent_mean": round(statistics.mean(s[0] for s in samples), 2),
        "cpu_percent_max": max(s[0] for s in samples),
        "energy_impact_mean": round(statistics.mean(s[1] for s in samples), 2),
        "energy_impact_max": max(s[1] for s in samples),
        "idle_wakeups_per_second": round(wakes / max(len(samples) - 1, 1), 1),
    }


def record(result):
    result["at"] = time.strftime("%Y-%m-%dT%H:%M:%S")
    result["commit"] = sh("git", "-C", ROOT, "rev-parse", "--short", "HEAD").strip()
    os.makedirs(os.path.dirname(SCORECARD), exist_ok=True)
    with open(SCORECARD, "a") as out:
        out.write(json.dumps(result, sort_keys=True) + "\n")
    print(json.dumps(result, indent=2, sort_keys=True))


def power(args):
    pid = args.pid or next(iter(sh("pgrep", "-x", "eva").split()), None)
    if not pid:
        sys.exit("Eva is not running. Start it, or pass --pid.")
    result = sample_power(int(pid), args.seconds)
    if result is None:
        sys.exit(f"Process {pid} gave no samples.")
    record({"bench": "power", "label": args.label, "system_watts": system_watts(), **result})


def products():
    return sh("swift", "build", "--package-path", ROOT, "--show-bin-path").strip()


def from_trace(output):
    """The model and the stage timings that `eva run` prints."""
    found = {}
    model = re.search(r"^Provider: (.+?) \| Model: (.+)$", output, re.M)
    if model:
        found["provider"], found["model"] = model.group(1), model.group(2)
    metrics = re.search(r"\*\*Metrics\*\*: `(.+?)`", output)
    if metrics:
        for pair in metrics.group(1).split(" | "):
            key, _, value = pair.partition("=")
            number = re.fullmatch(r"(\d+)(ms)?", value)
            found["eva_" + key + ("_ms" if number and number.group(2) else "")] = int(number.group(1)) if number else value
    if not found:
        found["output_tail"] = output.strip().splitlines()[-6:]
    return found


def task(args):
    """Runs the task `--trials` times, each with the next seed, so the grid asks for a different number."""
    passed = 0
    for trial in range(args.trials):
        passed += one_task(args, args.seed + trial)
        time.sleep(1)
    if args.trials > 1:
        print(f"{passed}/{args.trials} passed")


def one_task(args, seed):
    bin_path = products()
    log = tempfile.NamedTemporaryFile(suffix=".jsonl", delete=False).name
    fixture = subprocess.Popen([os.path.join(bin_path, "EvaFixture"), "--log", log, "--seed", str(seed), "--rounds", str(args.rounds)])
    try:
        deadline = time.time() + 10
        while not os.path.getsize(log):
            if time.time() > deadline:
                sys.exit("The fixture window did not open.")
            time.sleep(0.05)
        started = time.time()
        eva = subprocess.Popen(
            [os.path.join(bin_path, "eva"), "run", args.task, *args.eva_options],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        stop, usage = threading.Event(), {}
        sampler = threading.Thread(
            target=lambda: usage.update(sample_power(eva.pid, args.timeout, stop) or {}), daemon=True)
        sampler.start()
        try:
            output, _ = eva.communicate(timeout=args.timeout)
        except subprocess.TimeoutExpired:
            eva.kill()
            output, _ = eva.communicate()
        total_ms = round((time.time() - started) * 1000)
        stop.set()
        sampler.join(timeout=3)
    finally:
        fixture.terminate()

    with open(log) as lines:
        rows = [json.loads(line) for line in lines if line.strip()]
    kind, _, wanted_id = args.expect.partition(":")
    effects = [r for r in rows if r["kind"] not in ("ready", "raw_key", "raw_mouse") and r["t"] >= started]
    matches = [r for r in effects if r["kind"] == kind and (not wanted_id or r["id"] == wanted_id)]
    record({
        "bench": "task", "task": args.task, "expect": args.expect, "seed": seed,
        "success": bool(matches), "expected_value": matches[0].get("value") if matches else None,
        "first_effect_ms": round((effects[0]["t"] - started) * 1000) if effects else None,
        "expected_effect_ms": round((matches[0]["t"] - started) * 1000) if matches else None,
        "total_ms": total_ms, "exit_code": eva.returncode,
        "rounds": args.rounds, "hits": sum(r["kind"] == "hit" for r in effects),
        "misses": sum(r["kind"] == "miss" for r in effects),
        "unconfirmed_deletes": sum(r["kind"] == "delete" for r in effects),
        "power": usage or None, **from_trace(output),
    })
    return bool(matches)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("power")
    p.add_argument("--pid", type=int)
    p.add_argument("--seconds", type=int, default=30)
    p.add_argument("--label", default="idle")
    p.set_defaults(run=power)
    t = commands.add_parser("task")
    t.add_argument("task")
    t.add_argument("--expect", required=True)
    t.add_argument("--seed", type=int, default=1)
    t.add_argument("--timeout", type=int, default=120)
    t.add_argument("--trials", type=int, default=1)
    t.add_argument("--rounds", type=int, default=1)
    t.add_argument("eva_options", nargs="*")
    t.set_defaults(run=task)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
