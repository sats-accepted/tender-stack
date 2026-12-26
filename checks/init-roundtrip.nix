# Spec 11: the built lsp-init writes the fixtures, refuses what tests/init-scenarios.nix says and scaffolds a repository.
{ pkgs, lsp-init }:
let
  inherit (pkgs) lib;
  scenarios = import ../tests/init-scenarios.nix;

  toStdout = args: "lsp-init --non-interactive --toml-only - ${lib.escapeShellArgs args}";

  roundtrip = scenario: ''
    echo ${lib.escapeShellArg "accepted: ${scenario.name}"}
    ${toStdout scenario.args} > out.toml
    diff -u ${scenario.fixture} out.toml
  '';

  refusal = case: ''
    echo ${lib.escapeShellArg "refused: ${case.name}"}
    if ${toStdout case.args} > out.toml 2> err; then echo "accepted"; exit 1; else status=$?; fi
    [ "$status" -eq 1 ]
    [ ! -s out.toml ]
    grep -qF -- ${lib.escapeShellArg case.cliError} err || { cat err; exit 1; }
    ${lib.optionalString (case ? secret) ''
      if grep -qF -- ${lib.escapeShellArg case.secret} err; then echo "the secret path leaked"; exit 1; fi
    ''}
  '';
in
pkgs.runCommand "init-roundtrip"
  {
    nativeBuildInputs = [
      lsp-init
      pkgs.gitMinimal
    ];
  }
  ''
    export HOME=$TMPDIR
    cd "$TMPDIR"
    ${lib.concatMapStrings roundtrip scenarios.accepted}
    ${lib.concatMapStrings refusal (scenarios.sharedRefused ++ scenarios.cliStricter)}

    scaffold() {
      lsp-init "$1" --non-interactive --network mutinynet "''${@:2}"
    }
    full=(--profile full-lsp --lsps2-preset default)
    repo=$TMPDIR/repo

    # Refuses with status 1 and the message, leaving lsp.toml as it was.
    refuses() {
      local message=$1 status=0
      shift
      rm -f before && cp -L "$repo/lsp.toml" before
      scaffold "$repo" "$@" 2> err || status=$?
      [ "$status" -eq 1 ]
      grep -qF -- "$message" err || { cat err; exit 1; }
      cmp before "$repo/lsp.toml"
    }

    (umask 077 && scaffold "$repo" "''${full[@]}")
    files=(.gitignore README.md flake.nix host.nix justfile lsp.toml vm.nix)
    [ "$(ls -A "$repo" | LC_ALL=C sort)" = "$(printf '%s\n' .git "''${files[@]}" | LC_ALL=C sort)" ]
    [ "$(stat -c %a "$repo")" = 755 ]
    for f in "''${files[@]}"; do
      [ "$(stat -c %a "$repo/$f")" = 644 ]
    done
    git -C "$repo" status --porcelain | LC_ALL=C sort > status
    printf 'A  %s\n' "''${files[@]}" | LC_ALL=C sort | diff -u - status

    scaffold "$TMPDIR/no-git" "''${full[@]}" --no-git
    [ -f "$TMPDIR/no-git/lsp.toml" ]
    [ ! -e "$TMPDIR/no-git/.git" ]

    refuses "refusing to overwrite" "''${full[@]}"

    echo '# edited by the operator' >> "$repo/host.nix"
    cp "$repo/host.nix" host.edited
    scaffold "$repo" "''${full[@]}" --hostname node-b --force
    cmp host.edited "$repo/host.nix"
    grep -qx 'hostname = "node-b"' "$repo/lsp.toml"

    routing=(--profile routing-node --alias routing --force)
    refuses "--allow-fork-downgrade" "''${routing[@]}"
    scaffold "$repo" "''${routing[@]}" --allow-fork-downgrade
    grep -qx 'profile = "routing-node"' "$repo/lsp.toml"

    mv "$repo/lsp.toml" target.toml
    ln -s "$TMPDIR/target.toml" "$repo/lsp.toml"
    refuses "refusing to replace the symlink" "''${full[@]}" --force
    [ -L "$repo/lsp.toml" ]

    touch $out
  ''
