# Verifies that every audited Cargo.lock exists, is non-empty, and parses cleanly.
{
  pkgs,
  lockfiles,
}:
let
  inherit (pkgs) lib;
  manifest = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: path: "${name}\t${path}") lockfiles
  );
in
pkgs.runCommand "cargo-audit-eval"
  {
    nativeBuildInputs = [ pkgs.python3 ];
    passAsFile = [ "manifest" ];
    inherit manifest;
  }
  ''
    python3 - "$manifestPath" "$out" <<'PY'
    import pathlib
    import sys
    import tomllib

    manifest_path = pathlib.Path(sys.argv[1])
    out_path = pathlib.Path(sys.argv[2])

    entries = []
    for raw in manifest_path.read_text(encoding="utf-8").splitlines():
        if not raw:
            continue
        name, lock_str = raw.split("\t", 1)
        lock_path = pathlib.Path(lock_str)
        if not lock_path.is_file():
            sys.exit(f"{name}: missing lockfile {lock_path}")
        if lock_path.stat().st_size == 0:
            sys.exit(f"{name}: empty lockfile {lock_path}")
        try:
            with lock_path.open("rb") as fh:
                data = tomllib.load(fh)
        except (tomllib.TOMLDecodeError, UnicodeDecodeError) as exc:
            sys.exit(f"{name}: failed to parse {lock_path}: {exc}")
        packages = data.get("package")
        if not isinstance(packages, list) or len(packages) == 0:
            sys.exit(f"{name}: lockfile {lock_path} has no [[package]] entries")
        entries.append(f"{name}\t{lock_path}")

    if not entries:
        sys.exit("cargo-audit-eval: lockfile list is empty")

    out_path.write_text("\n".join(entries) + "\n", encoding="utf-8")
    PY
  ''
