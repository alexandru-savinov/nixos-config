"""Derive the Home Assistant integration data used by modules/services/advisory-check.nix.

Usage: python3 -I scripts/advisory-check-ha-components.py <home-assistant source> \
         > modules/services/advisory-check-ha-components.json

<home-assistant source> is the unpacked source of the pinned package, e.g.
  nix build --no-link --print-out-paths --inputs-from . nixpkgs#home-assistant.src

Output (stable, sorted JSON):
  haVersion     MAJOR.MINOR.PATCH from homeassistant/const.py
  bootstrap     CORE_INTEGRATIONS | DEFAULT_INTEGRATIONS from homeassistant/bootstrap.py:
                what HA sets up whatever the configuration (outside recovery mode)
  platforms     the values of the Platform enum named in homeassistant/const.py
                (Platform = <Enum>, imported from the module that defines it):
                the entity platforms an integration forwards to (tplink -> switch,
                sensor, light; met -> weather), which no manifest lists
  dependencies  {domain: [dependencies]} from every
                homeassistant/components/<domain>/manifest.json with a non-empty
                "dependencies" list (after_dependencies are not loaded by them)
"""

import ast
import json
import os
import sys


def assigned(tree, name):
    """The literal value assigned to a module-level name (plain or annotated)."""
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(
            isinstance(t, ast.Name) and t.id == name for t in node.targets
        ):
            return ast.literal_eval(node.value)
        if (
            isinstance(node, ast.AnnAssign)
            and isinstance(node.target, ast.Name)
            and node.target.id == name
        ):
            return ast.literal_eval(node.value)
    raise SystemExit(f"{name} not found")


def platforms(ha, const):
    """Values of the enum that const.py binds to the name Platform."""
    target = None
    for node in const.body:
        if (
            isinstance(node, ast.Assign)
            and any(isinstance(t, ast.Name) and t.id == "Platform" for t in node.targets)
            and isinstance(node.value, ast.Name)
        ):
            target = node.value.id
    if target is None:
        raise SystemExit("const.py: Platform = <Enum> not found")
    module = None
    for node in const.body:
        if isinstance(node, ast.ImportFrom) and any(a.name == target for a in node.names):
            module = node.module
    if module is None:
        raise SystemExit(f"const.py: import of {target} not found")
    path = os.path.join(ha, *module.split(".")) + ".py"
    tree = parse(path)
    for node in tree.body:
        if isinstance(node, ast.ClassDef) and node.name == target:
            values = [
                ast.literal_eval(item.value)
                for item in node.body
                if isinstance(item, ast.Assign)
            ]
            if not values or not all(isinstance(v, str) for v in values):
                raise SystemExit(f"{path}: {target} has no string members")
            return sorted(values)
    raise SystemExit(f"{path}: class {target} not found")


def parse(path):
    with open(path, encoding="utf-8") as f:
        return ast.parse(f.read(), path)


def main(src):
    ha = os.path.join(src, "homeassistant")
    const = parse(os.path.join(ha, "const.py"))
    version = "{}.{}.{}".format(
        assigned(const, "MAJOR_VERSION"),
        assigned(const, "MINOR_VERSION"),
        assigned(const, "PATCH_VERSION"),
    )
    boot = parse(os.path.join(ha, "bootstrap.py"))
    bootstrap = set(assigned(boot, "CORE_INTEGRATIONS")) | set(
        assigned(boot, "DEFAULT_INTEGRATIONS")
    )
    comps = os.path.join(ha, "components")
    deps = {}
    for domain in sorted(os.listdir(comps)):
        manifest = os.path.join(comps, domain, "manifest.json")
        if not os.path.isfile(manifest):
            continue
        with open(manifest, encoding="utf-8") as f:
            d = json.load(f).get("dependencies") or []
        if d:
            deps[domain] = sorted(d)
    json.dump(
        {
            "haVersion": version,
            "bootstrap": sorted(bootstrap),
            "platforms": platforms(ha, const),
            "dependencies": deps,
        },
        sys.stdout,
        indent=1,
        sort_keys=True,
    )
    sys.stdout.write("\n")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    main(sys.argv[1])
