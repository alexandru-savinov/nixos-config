# Split the evaluated x86_64 flake checks into VM tests and the rest, and
# print root-anchored build selectors for each list.
# Input: {"names": [check names], "derivations": {name: derivation name}}.
# Output: {"vm": [selectors], "other": [selectors]}.
def is_vm: .value | startswith("vm-test-run-");
# Names become command-line selectors. \A and \z anchor the whole string,
# so a trailing newline cannot pass.
def safe: test("\\A[A-Za-z0-9_-]+\\z");
# These VM checks exist today; losing one from the VM list is an error.
["agterm-sancta-scope", "errorflow-alert-vm", "soc-audit-vm"] as $known_vm
| (.derivations | to_entries) as $checks
| .names as $names
| {
    vm: ($checks | map(select(is_vm) | .key)),
    other: ($checks | map(select(is_vm | not) | .key))
  }
| if ($names | length) == 0 then
    error("no x86_64 checks were evaluated")
  elif ($names | all(safe) | not) then
    error("an x86_64 check name is outside [A-Za-z0-9_-]")
  elif ((.vm + .other) | sort) != ($names | sort) then
    error("x86_64 check partition has missing or duplicate checks")
  elif ($known_vm - .vm | length) != 0 then
    error("a known VM check is missing from the VM partition")
  elif (.other | length) == 0 then
    error("the non-VM partition is empty")
  else
    # The leading dot after # anchors the path at the flake root, so no
    # packages.* or legacyPackages.* attribute can shadow a check.
    map_values(map(".#.checks.x86_64-linux." + . + "^*"))
  end
