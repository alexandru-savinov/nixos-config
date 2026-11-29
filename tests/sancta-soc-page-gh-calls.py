#!/usr/bin/env python3
"""Extract representative GitHub argv from soc.mjs without running it."""

import argparse
import json
import re
from pathlib import Path

from tree_sitter import Language, Parser
from tree_sitter_javascript import language


def children(node):
    return [child for child in node.named_children if child.type != "comment"]


def walk(node):
    yield node
    for child in children(node):
        yield from walk(child)


def unsupported(node, description):
    raise ValueError(f"line {node.start_point.row + 1}: unsupported {description}")


def constants_in(scope):
    constants = {}
    for statement in children(scope):
        if statement.type == "export_statement":
            statement = statement.child_by_field_name("declaration")
        if statement is None or statement.type != "lexical_declaration":
            continue
        if statement.child_by_field_name("kind").type != "const":
            continue
        for declaration in children(statement):
            name = declaration.child_by_field_name("name")
            if name.type == "identifier":
                constants[name.text.decode()] = declaration.child_by_field_name("value")
    return constants


def value(node, constants, variables):
    if node.type in {"string", "template_string"}:
        parts = []
        for child in children(node):
            if child.type == "string_fragment":
                parts.append(child.text.decode())
            elif child.type == "template_substitution":
                parts.append(value(children(child)[0], constants, variables))
            else:
                unsupported(child, "literal fragment in GitHub argv")
        return "".join(parts)

    expression = re.sub(r"\s+", "", node.text.decode())
    if expression in variables:
        return variables[expression]
    if node.type == "identifier" and expression in constants:
        remaining = constants.copy()
        return value(remaining.pop(expression), remaining, {})
    # Resolve a literal split and index, such as REPO.split('/')[0].
    split = re.fullmatch(
        r"""(\w+)\s*\.\s*split\s*\(\s*(['"])([^'"\\]+)\2\s*\)\s*\[\s*(0|[1-9][0-9]*)\s*\]""",
        node.text.decode(),
    )
    if split and split[1] in constants:
        remaining = constants.copy()
        parts = value(remaining.pop(split[1]), remaining, {}).split(split[3])
        index = int(split[4])
        if index < len(parts):
            return parts[index]
    unsupported(node, "expression in GitHub argv")


def enclosing_arrow(call):
    node = call.parent
    while node is not None and node.type != "arrow_function":
        node = node.parent
    if node is None:
        unsupported(call, "GitHub callback or helper")
    return node


def pr_matches(exec_call, constants):
    """Replay the PR captures from the literal refs in TREE."""
    body = enclosing_arrow(exec_call).child_by_field_name("body")
    matcher = constants_in(body).get("m")
    if matcher is None:
        unsupported(exec_call, "PR reference matcher")

    # This is the generator's /^...$/.exec(ref) form. Keep JS escapes
    # verbatim and match ASCII so \w and \d behave as in the generator.
    pattern = re.fullmatch(r"/(.+)/\s*\.\s*exec\s*\(\s*ref\s*\)", matcher.text.decode())
    if not pattern or not pattern[1].startswith("^") or not pattern[1].endswith("$"):
        unsupported(matcher, "PR reference matcher")
    try:
        regex = re.compile(pattern[1], re.ASCII)
    except re.error:
        unsupported(matcher, "PR reference regular expression")
    if regex.groups != 2:
        unsupported(matcher, "PR reference captures")

    tree = constants.get("TREE")
    if tree is None or tree.type != "array":
        unsupported(exec_call, "literal TREE array for PR references")
    refs = {}
    for item in children(tree):
        if item.type != "object":
            unsupported(item, "TREE entry for PR references")
        for prop in children(item):
            key = prop.child_by_field_name("key")
            if prop.type != "pair" or key.type != "property_identifier":
                unsupported(prop, "TREE property for PR references")
            if key.text == b"pr":
                ref = value(prop.child_by_field_name("value"), constants, {})
                match = regex.fullmatch(ref)
                if not match or not all(match.groups()):
                    unsupported(prop, "PR reference")
                refs[ref] = {"m[1]": match[1], "m[2]": match[2]}
    if not refs:
        unsupported(tree, "TREE without PR references")
    return refs.values()


def helper_calls(exec_call, argv, constants):
    """Expand the local single-parameter arrow helper at each direct call."""
    arrow = enclosing_arrow(exec_call)
    if arrow.parent.type != "variable_declarator":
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
        variables = {parameter.text.decode(): value(arguments[0], constants, {})}
        yield call.start_byte, [value(arg, constants, variables) for arg in argv]


def process_calls(root):
    """Require a direct, unaliased execFileSync import and call form."""
    import_binding = None
    for node in walk(root):
        if node.type in {"string", "template_string"} and node.text[1:-1] in {
            b"child_process", b"node:child_process",
        }:
            statement = node.parent
            if statement.type != "import_statement" or statement.child_by_field_name("source") != node:
                unsupported(node, "child_process access")
            bindings = [
                child for child in walk(statement)
                if child.type in {"identifier", "string", "import_specifier"}
                and child != node
            ]
            if (
                import_binding is not None
                or [child.type for child in bindings] != ["import_specifier", "identifier"]
                or bindings[1].text != b"execFileSync"
            ):
                unsupported(statement, "child_process import")
            import_binding = bindings[1]
    if import_binding is None:
        unsupported(root, "missing execFileSync import")

    for use in walk(root):
        if use.type not in {
            "identifier", "shorthand_property_identifier", "shorthand_property_identifier_pattern",
        } or use.text != b"execFileSync" or use == import_binding:
            continue
        node = use.parent
        if node.type != "call_expression" or node.child_by_field_name("function") != use:
            unsupported(use, "execFileSync reference")
        yield node


def extract(root):
    constants = constants_in(root)
    calls = []
    for node in process_calls(root):
        args = children(node.child_by_field_name("arguments"))
        if not args or args[0].type != "string":
            unsupported(node, "execFileSync executable")
        if value(args[0], {}, {}) != "gh":
            if any(
                part.type == "string_fragment"
                and re.search(rb"(?<![\w-])gh(?![\w-])", part.text)
                for part in walk(node.child_by_field_name("arguments"))
            ):
                unsupported(node, "indirect gh invocation")
            continue
        if len(args) not in {2, 3} or args[1].type != "array":
            unsupported(node, "GitHub argv array")
        if len(args) == 3 and (
            args[2].type != "object" or any(
                option.type != "pair" or option.child_by_field_name("key").text not in
                {b"encoding", b"maxBuffer", b"timeout"}
                for option in children(args[2])
            )
        ):
            unsupported(args[2], "execFileSync GitHub options")
        # Named children omit array holes. Check each item position first.
        items = [child for child in args[1].children if child.type not in {"[", "]", "comment"}]
        if any(item.type == "," for item in items[::2]):
            unsupported(args[1], "sparse GitHub argv array")
        argv = children(args[1])
        if any(arg.type == "identifier" and arg.text.decode() not in constants for arg in argv):
            expanded = list(helper_calls(node, argv, constants))
            if not expanded:
                unsupported(node, "GitHub helper without call sites")
            calls.extend(expanded)
        else:
            uses_pr_match = any(
                part.type == "subscript_expression" and part.child_by_field_name("object").text == b"m"
                for arg in argv for part in walk(arg)
            )
            contexts = pr_matches(node, constants) if uses_pr_match else ({},)
            for variables in contexts:
                calls.append((node.start_byte, [value(arg, constants, variables) for arg in argv]))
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
