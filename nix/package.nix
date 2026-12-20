# The shed package. The Zig dependencies come from build.zig.zon.nix
# (`just zon2nix` regenerates it after a dependency bump), so the build needs
# no network.
{
  lib,
  stdenv,
  callPackage,
  zig_0_17,
}:
let
  # The version comes from build.zig.zon, which release-prep.py rewrites. If
  # that line ever stops matching, this evaluation fails instead of shipping a
  # stale version.
  version = lib.head (
    builtins.match ''[ ]*\.version = "([^"]+)".*'' (
      lib.findFirst (line: lib.hasInfix ".version = " line) "" (
        lib.splitString "\n" (builtins.readFile ../build.zig.zon)
      )
    )
  );
in
stdenv.mkDerivation {
  pname = "shed";
  inherit version;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../src
    ];
  };
  nativeBuildInputs = [ zig_0_17.hook ];
  zigBuildFlags = [
    "-Dversion=${version}"
    "--system"
    "${callPackage ../build.zig.zon.nix { }}"
  ];
  meta = {
    description = "Keep Zig's local build caches per checkout, deduplicated, and collected";
    homepage = "https://github.com/baskingspot/shed";
    license = lib.licenses.mit;
    mainProgram = "shed";
    platforms = lib.platforms.unix;
  };
}
