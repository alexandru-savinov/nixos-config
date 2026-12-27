# Provide orjson through meteorjson inside Home Assistant's Python package set,
# as Home Assistant 2026.12.2 does upstream. meteorjson is Trail of Bits' fork
# of orjson 3.13.0. HA here is 2025.11.3 on a 25.11 package set, so the
# packaging is backported by hand, in the same shape nixpkgs uses
# (NixOS/nixpkgs#600461):
#   - meteorjson: the fork, built from source.
#   - orjson: a pure-Python alias package, so every `import orjson` in HA and
#     its dependencies loads meteorjson.
# Remove this file once rpi5-full's Home Assistant comes from a package set
# that already contains meteorjson.
#
# The fork gets security fixes only until 31 May 2027. rpi5-full must have
# moved off this file by then.
#
# meteorjson declares rust-version = 1.95. The 25.11 rustc is 1.91, so the
# compiler and cargo come from nixos-unstable; maturin and the hooks stay on
# 25.11.
{ pkgs }:

self: _super: {
  meteorjson = self.buildPythonPackage rec {
    pname = "meteorjson";
    version = "3.13.0";
    pyproject = true;

    src = pkgs.fetchFromGitHub {
      owner = "trailofbits";
      repo = "meteorjson";
      tag = "v${version}";
      hash = "sha256-NqBn9pSzHWKkMtzb1Ck7KUdK+Ea/t4bvIbz2vuGrqnU=";
    };

    # Missing target_arch checks for the avx512 feature (from nixpkgs).
    patches = [ ./meteorjson-cross-arch-compat.patch ];

    cargoDeps = pkgs.rustPlatform.fetchCargoVendor {
      inherit pname version src;
      hash = "sha256-UsBdRcU6YmRNJOQ9KPR182Xvf3cLsyNrt3Jnp6Y2JLQ=";
    };

    # The 25.11 maturin hook takes cargo and rustc from pkgsHostTarget
    # (makeRustPlatform does not reach it), so the newer pair is passed there.
    nativeBuildInputs = [
      pkgs.rustPlatform.cargoSetupHook
      (pkgs.rustPlatform.maturinBuildHook.override (old: {
        pkgsHostTarget = old.pkgsHostTarget // {
          inherit (pkgs.unstable) cargo rustc;
        };
      }))
    ];

    nativeCheckInputs = with self; [
      numpy
      pendulum
      psutil
      pytestCheckHook
      python-dateutil
      pytz
    ];

    disabledTestPaths = [
      # Segfaults under a 96K stack limit (nixpkgs disables it too).
      "test/test_issue19.py::test_deep_loads_with_small_stack"
    ];

    pythonImportsCheck = [ "meteorjson" ];

    meta = {
      description = "Fast Python JSON library (patched fork of orjson)";
      homepage = "https://github.com/trailofbits/meteorjson";
      license = with pkgs.lib.licenses; [ mpl20 asl20 mit ];
    };
  };

  orjson = self.buildPythonPackage rec {
    pname = "orjson";
    inherit (self.meteorjson) version;
    pyproject = true;

    src = pkgs.fetchFromGitHub {
      owner = "conda-forge";
      repo = "orjson-feedstock";
      # Merge commit of https://github.com/conda-forge/orjson-feedstock/pull/158
      rev = "51622bfa44eb4ee01cab2403ca89cf4a498330c7";
      hash = "sha256-5v/EDgETeUu7077eUUPn6K3MEx+UWNPdxeJuL5vE7FA=";
    };

    sourceRoot = "${src.name}/recipe/orjson-shim";

    postPatch = ''
      substituteInPlace pyproject.toml \
        --replace-fail 'flit_core>=3.4,<4' flit_core
    '';

    build-system = [ self.flit-core ];
    dependencies = [ self.meteorjson ];

    nativeCheckInputs = [ self.pytestCheckHook ];
    enabledTestPaths = [
      "../test_orjson_alias.py"
      "../test_security_fixes.py"
    ];

    pythonImportsCheck = [ "orjson" ];

    meta = {
      description = "Alias that makes `import orjson` load meteorjson";
      homepage = "https://github.com/conda-forge/orjson-feedstock";
      license = pkgs.lib.licenses.mpl20;
    };
  };
}
