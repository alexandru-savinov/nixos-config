#!/usr/bin/env python3
"""Extract representative GitHub argv from soc.mjs without running it."""

import argparse
import json
import re
from pathlib import Path

from tree_sitter import Language, Parser
from tree_sitter_javascript import language


REPO = "alexandru-savinov/agterm-omarchy"
VALUES = {
    "REPO": REPO,
    "REPO.split('/')[0]": REPO.split("/")[0],
    'REPO.split("/")[0]': REPO.split("/")[0],
    "m[1]": REPO.split("/")[1],
    "m[2]": "1",
}


def children(node):
    return [child for child in node.named_children if child.type != "comment"]


def walk(node):
    yield node
    for child in children(node):
        yield from walk(child)


def unsupported(node, description):
    raise ValueError(f"line {node.start_point.row + 1}: unsupported {description}")


def value(node, variables):
    if node.type in {"string", "template_string"}:
        parts = []
        for child in children(node):
            if child.type == "string_fragment":
                parts.append(child.text.decode())
            elif child.type == "template_substitution":
                parts.append(value(children(child)[0], variables))
            else:
                unsupported(child, "literal fragment in GitHub argv")
        return "".join(parts)

    expression = re.sub(r"\s+", "", node.text.decode())
    if expression in variables:
        return variables[expression]
    unsupported(node, "expression in GitHub argv")


def helper_calls(exec_call, argv):
    """Expand the local single-parameter arrow helper at each direct call."""
    arrow = exec_call.parent
    while arrow is not None and arrow.type != "arrow_function":
        arrow = arrow.parent
    if arrow is None or arrow.parent.type != "variable_declarator":
        unsupported(exec_call, "GitHub helper definition")
    parameter = arrow.child_by_field_name("parameter")
    if parameter is None:
        parameters = children(arrow.child_by_field_name("parameters"))
        if len(parameters) != 1:
            unsupported(arrow, "GitHub helper parameters")
        parameter = parameters[0]
    name = arrow.parent.child_by_field_name("name")
    scope = arrow.parent.parent.parent
    if (
        parameter.type != "identifier"
        or name.type != "identifier"
        or scope.type != "statement_block"
    ):
        unsupported(arrow, "GitHub helper definition")

    for use in walk(scope):
        if use.type != "identifier" or use.text != name.text or use == name:
            continue
        call = use.parent
        if call.type != "call_expression" or call.child_by_field_name("function") != use:
            unsupported(use, "GitHub helper reference")
        arguments = children(call.child_by_field_name("arguments"))
        if len(arguments) != 1:
            unsupported(call, "GitHub helper arguments")
        variables = {**VALUES, parameter.text.decode(): value(arguments[0], VALUES)}
        yield call.start_byte, [value(arg, variables) for arg in argv]


def extract(root):
    calls = []
    for node in walk(root):
        if node.type != "call_expression":
            continue
        callee = node.child_by_field_name("function")
        if callee.type != "identifier" or callee.text != b"execFileSync":
            continue
        args = children(node.child_by_field_name("arguments"))
        if not args or args[0].type != "string":
            unsupported(node, "execFileSync executable")
        if value(args[0], {}) != "gh":
            continue
        if len(args) < 2 or args[1].type != "array":
            unsupported(node, "GitHub argv array")
        # Named children omit array holes. Check each item position first.
        items = [child for child in args[1].children if child.type not in {"[", "]", "comment"}]
        if any(item.type == "," for item in items[::2]):
            unsupported(args[1], "sparse GitHub argv array")
        argv = children(args[1])
        if any(arg.type == "identifier" and arg.text != b"REPO" for arg in argv):
            expanded = list(helper_calls(node, argv))
            if not expanded:
                unsupported(node, "GitHub helper without call sites")
            calls.extend(expanded)
        else:
            calls.append((node.start_byte, [value(arg, VALUES) for arg in argv]))
    if not calls:
        raise ValueError("no GitHub calls found")
    return [argv for _, argv in sorted(calls, key=lambda call: call[0])]


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("soc_mjs", type=Path)
    args = cli.parse_args()
    parser = Parser(Language(language()))
    try:
        root = parser.parse(args.soc_mjs.read_bytes()).root_node
        if root.has_error:
            raise ValueError("could not parse JavaScript")
        calls = extract(root)
    except (OSError, ValueError) as error:
        cli.exit(1, f"{cli.prog}: {error}\n")
    for argv in calls:
        print(json.dumps(argv, separators=(",", ":")))


if __name__ == "__main__":
    main()
