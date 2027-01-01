# The shed package. The Zig dependencies are one directory from the shared
# `zigPackages` fixed-output derivation: `zig build --fetch=all` assembles it,
# and one hash covers every dependency. `just nix-hash` prints the new hash
# after a bump.
{
  lib,
  zig_0_17,
  zigPackages,
  zigPackage,
}:
let
  packageSet = zigPackages {
    zig = zig_0_17;
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ../build.zig
        ../build.zig.zon
      ];
    };
    hash = "sha256-Q27nKdzt7wVickeLmJPOFRUf2CQpSQIuZIyAgO9faU0=";
  };
in
zigPackage {
  pname = "shed";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../build_reference.zig
      ../src
    ];
  };
  zig = zig_0_17;
  inherit packageSet;
  passVersion = true;
  meta = {
    description = "Keep Zig's local build caches per checkout and its dependency pins current";
    homepage = "https://github.com/baskingspot/shed";
    license = lib.licenses.mit;
    mainProgram = "shed";
  };
}
