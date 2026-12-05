"""Plan Pi builds using derivation metadata and explicit availability checks."""

import argparse
import base64
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

STORE = "/nix/store/"
NIX32 = "0123456789abcdfghijklmnpqrsvwxyz"
STORE_BASENAME = re.compile(rf"[{NIX32}]{{32}}-[A-Za-z0-9+._?=-]+")
FLAG_RE = re.compile(
    r"^(linux[_-]rpi[^ ]*|linux-config-[0-9][^ ]*|raspberrypi(-wireless)?-firmware[^ ]*"
    r"|linux-firmware[^ ]*|firmware-nonfree[^ ]*|bluez-firmware[^ ]*|[^ ]*dtbs[^ ]*"
    r"|device-tree-overlays[^ ]*)$"
)
# Cheap local assembly steps, even when the kernel prefix matches FLAG_RE.
SKIP_RE = re.compile(r"(-modules|-modules-shrunk|-zstd|\.sh|\.conf)$|^initrd-")
SENTINELS = {
    "kernel": re.compile(r"^linux[_-]rpi[^ ]*-[0-9][^ ]*$"),
    "firmware": re.compile(r"^raspberrypi-firmware-[0-9][^ ]*$"),
}
HIT, MISSING, UNKNOWN = "hit", "missing", "unknown"
VERDICTS = ("OK", "MISS", "INCOMPLETE")


def run(command, **kwargs):
    return subprocess.run(
        command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        text=True, check=True, **kwargs
    ).stdout.strip()


def store_path(path):
    name = path[len(STORE):] if path.startswith(STORE) else path
    if not STORE_BASENAME.fullmatch(name):
        raise ValueError(f"invalid store path {path!r}")
    return STORE + name


def drv_name(path):
    if not path.endswith(".drv"):
        raise ValueError(f"invalid derivation path {path!r}")
    return path[len(STORE) + 33:-4]


def fixed_output_path(name, output, spec):
    # Version 4 omits the fixed output's path. Reconstruct it from its content
    # address with no references, per the Nix store path specification.
    method = spec["method"]
    algorithm, encoded = spec["hash"].split("-", 1)
    content_hash = base64.b64decode(encoded, validate=True).hex()
    if method == "text" and algorithm == "sha256":
        kind = "text"
    elif method == "nar" and algorithm == "sha256":
        kind = "source"
    else:
        prefix = {"flat": "", "nar": "r:", "git": "git:"}[method]
        fixed = f"fixed:out:{prefix}{algorithm}:{content_hash}:"
        content_hash = hashlib.sha256(fixed.encode()).hexdigest()
        algorithm, kind = "sha256", "output:out"

    output_name = name if output == "out" else f"{name}-{output}"
    fingerprint = f"{kind}:{algorithm}:{content_hash}:{STORE[:-1]}:{output_name}"
    folded = bytearray(20)
    for index, byte in enumerate(hashlib.sha256(fingerprint.encode()).digest()):
        folded[index % len(folded)] ^= byte
    value = int.from_bytes(folded, "little")
    digest = "".join(NIX32[(value >> shift) & 31] for shift in range(155, -1, -5))
    return store_path(f"{digest}-{output_name}")


@dataclass
class Derivation:
    name: str
    outputs: dict
    inputs: dict
    fetch: bool


def load_graph(data):
    graph = {}
    for path, raw in data.get("derivations", data).items():
        path = store_path(path)
        name = drv_name(path)
        outputs = {}
        fetch = False
        for output, spec in raw["outputs"].items():
            fixed = "hash" in spec
            fetch |= fixed
            if spec.get("path"):
                outputs[output] = store_path(spec["path"])
            elif fixed:
                outputs[output] = fixed_output_path(name, output, spec)
            else:
                outputs[output] = None  # No statically known path.
        if not outputs:
            raise ValueError(f"{name} has no outputs")
        inputs = raw["inputs"]["drvs"] if "inputs" in raw else raw["inputDrvs"]
        wanted = {}
        for dependency, selection in inputs.items():
            if isinstance(selection, dict):
                if selection.get("dynamicOutputs"):
                    raise ValueError(f"{name} has dynamic input derivations")
                selection = selection["outputs"]
            if not isinstance(selection, list) or not selection:
                raise ValueError(f"{name} has invalid input output names: {selection!r}")
            wanted[store_path(dependency)] = selection
        graph[path] = Derivation(name, outputs, wanted, fetch)
    return graph


def missing_sentinels(graph, top):
    seen = set()
    pending = [top]
    missing = SENTINELS.copy()
    while pending:
        path = pending.pop()
        if path not in seen:
            drv = graph[path]
            seen.add(path)
            pending.extend(drv.inputs)
            for kind, pattern in list(missing.items()):
                if pattern.fullmatch(drv.name) and not SKIP_RE.search(drv.name):
                    del missing[kind]
    return [f"No {kind} derivation matched the name sentinel in the system closure."
            for kind in missing]


def narinfo_code(path, substituter, override):
    store_hash = Path(path).name.split("-", 1)[0]
    command = (
        [override, path, substituter] if override else
        ["curl", "-q", "-s", "-o", os.devnull, "-w", "%{http_code}", "--retry", "3",
         "--retry-delay", "2", "--retry-max-time", "35", "--connect-timeout", "10",
         "--max-time", "30", "--", f"{substituter}/{store_hash}.narinfo"]
    )
    try:
        return run(command, timeout=70)
    except (OSError, subprocess.SubprocessError):
        return "000"


def target_validity(host, paths, override):
    validity = {}
    for start in range(0, len(paths), 128):
        batch = paths[start:start + 128]
        command = (
            [override, host, *batch] if override else
            ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", f"root@{host}",
             shlex.join(["nix-store", "--check-validity", "--print-invalid", *batch])]
        )
        try:
            invalid = set(run(command, timeout=45).splitlines())
            if not invalid.issubset(batch):
                raise ValueError("unexpected paths in validity response")
            validity.update((path, MISSING if path in invalid else HIT) for path in batch)
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            print(f"::warning::pi-cache-miss: {host} store query failed: {error}", file=sys.stderr)
    return validity


def check_availability(paths, substituters, target, pool):
    paths = sorted(paths - {None})
    validity = target_validity(target, paths, os.getenv("PI_CACHE_TARGET_QUERY")) if target else {}
    override = os.getenv("PI_CACHE_NARINFO_PROBE")

    def check(path):
        store_status = validity.get(path, UNKNOWN) if target else MISSING
        if store_status == HIT:
            return HIT
        all_absent = bool(substituters)
        for substituter in substituters:
            code = narinfo_code(path, substituter, override)
            if code == "200":
                return HIT
            all_absent &= code == "404"
        return MISSING if all_absent and store_status == MISSING else UNKNOWN

    return dict(zip(paths, pool.map(check, paths)))


@dataclass
class Plan:
    heavy: list = field(default_factory=list)
    cheap: int = 0
    fetches: int = 0
    problems: list = field(default_factory=list)

    @property
    def status(self):
        if self.problems:
            return 2
        return int(bool(self.heavy))


def plan_builds(graph, top, availability):
    plan = Plan(problems=missing_sentinels(graph, top))
    wanted = {top: set(graph[top].outputs)}
    memo = {}
    built = set()
    unknown = []

    while wanted:
        # Group requests from all consumers at this level. Reuse results when
        # a later consumer wants another output of a previously visited drv.
        unprobed = {
            (drv, output): graph[drv].outputs[output]
            for drv, outputs in wanted.items()
            for output in outputs
            if (drv, output) not in memo
        }
        states = availability(set(unprobed.values())) if unprobed else {}
        for request, path in unprobed.items():
            memo[request] = states.get(path, UNKNOWN)
            if memo[request] == UNKNOWN:
                drv, output = request
                unknown.append(f"{graph[drv].name}!{output}")

        next_wanted = defaultdict(set)
        for path, outputs in wanted.items():
            if path in built or not any(memo[path, output] == MISSING for output in outputs):
                continue
            built.add(path)
            drv = graph[path]
            if drv.fetch:
                plan.fetches += 1
            elif FLAG_RE.fullmatch(drv.name) and not SKIP_RE.search(drv.name):
                plan.heavy.append(Path(path).name)
            else:
                plan.cheap += 1
            for dependency, selection in drv.inputs.items():
                next_wanted[dependency].update(selection)
        wanted = next_wanted

    if unknown:
        examples = ", ".join(sorted(unknown)[:5])
        plan.problems.append(f"No definitive availability for {len(unknown)} wanted output(s) ({examples}).")
    return plan


def check_host(flake, host, target):
    nix = [*shlex.split(os.getenv("PI_CACHE_NIX_WRAP", "")), "nix"]
    config = f"{flake}#nixosConfigurations.{host}.config"
    substituters = json.loads(run([
        *nix, "eval", "--json", "--no-write-lock-file", f"{config}.nix.settings.substituters"
    ]))
    substituters = list(dict.fromkeys(url.rstrip("/") for url in substituters))
    top = store_path(run([
        *nix, "eval", "--raw", "--no-write-lock-file", f"{config}.system.build.toplevel.drvPath"
    ]))
    graph = load_graph(json.loads(run([*nix, "derivation", "show", "--recursive", top])))
    with ThreadPoolExecutor(max_workers=8) as pool:
        return plan_builds(graph, top, lambda paths: check_availability(paths, substituters, target, pool))


def host_summary(host, plan):
    total = len(plan.heavy) + plan.cheap + plan.fetches
    counts = f"{total} planned build(s), {len(plan.heavy)} heavy, {plan.cheap} other, {plan.fetches} fetch."
    lines = [f"#### `{host}` — {VERDICTS[plan.status]}", "", counts]
    print(f"{host}: {VERDICTS[plan.status]}. {counts}", file=sys.stderr)
    for problem in plan.problems:
        print(f"::warning::pi-cache-miss: {host}: {problem}", file=sys.stderr)
        lines.extend(["", problem])
    if plan.heavy:
        lines.extend(["", "```", *sorted(plan.heavy), "```"])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(
        prog="pi-cache-miss.sh", description=__doc__,
        epilog="Exit 0 for OK, 1 for MISS, 2 for INCOMPLETE or a usage error.",
    )
    parser.add_argument("--mode", choices=("fresh", "target"), default="fresh",
                        help="fresh (default) uses caches only. target also checks the Pi store over SSH")
    parser.add_argument("--flake", default=".")
    parser.add_argument("--markdown", type=Path)
    parser.add_argument("--github-output", type=Path)
    parser.add_argument("hosts", nargs="*")
    args = parser.parse_intermixed_args()
    hosts = args.hosts or ["rpi5", "rpi5-full"]
    for host in hosts:
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", host):
            parser.error(f"invalid host: {host!r}")

    # rpi5-full is the deploy configuration for the machine named rpi5.
    targets = {host: ("rpi5" if host == "rpi5-full" else host) for host in hosts}
    status = 0
    sections = []
    for host in hosts:
        try:
            target = targets[host] if args.mode == "target" else None
            plan = check_host(args.flake, host, target)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, AttributeError) as error:
            plan = Plan(problems=[f"Could not read derivation metadata or host settings: {error}"])
        status = max(status, plan.status)
        sections.append(host_summary(host, plan))

    mode = "fresh: blank Pi from caches"
    if args.mode == "target":
        target_names = ", ".join(dict.fromkeys(targets.values()))
        mode = f"target: {target_names} store"
    detail = (
        "No heavy builds are planned.",
        "The plan includes heavy kernel, firmware, or device-tree builds.",
        "Some required information is unavailable. See the host results below.",
    )[status]
    markdown = "\n\n".join([
        f"### Raspberry Pi cache check ({mode})", f"**{VERDICTS[status]}** — {detail}",
        *sections,
    ]) + "\n"
    try:
        if args.markdown:
            args.markdown.write_text(markdown, encoding="utf-8")
        else:
            print(markdown, end="", flush=True)
    except OSError as error:
        print(f"::warning::pi-cache-miss: could not write markdown: {error}", file=sys.stderr)
        status = 2
    if args.github_output:
        try:
            with args.github_output.open("a", encoding="utf-8") as output:
                print(f"miss={str(status == 1).lower()}", f"failed={str(status == 2).lower()}",
                      sep="\n", file=output)
        except OSError as error:
            print(f"::warning::pi-cache-miss: could not write GitHub output: {error}", file=sys.stderr)
            return 2
    return status


if __name__ == "__main__":
    sys.exit(main())
