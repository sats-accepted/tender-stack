# Spec: specs/deployment-and-bootstrap.md: the built tender-stack init writes the fixtures, refuses what tests/init-scenarios.nix says and scaffolds a repository.
{ pkgs, tender-stack }:
let
  inherit (pkgs) lib;
  scenarios = import ../tests/init-scenarios.nix;

  toStdout = args: "tender-stack init --non-interactive --toml-only - ${lib.escapeShellArgs args}";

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
      tender-stack
      pkgs.gitMinimal
      pkgs.jq
    ];
  }
  ''
    export HOME=$TMPDIR
    cd "$TMPDIR"
    ${lib.concatMapStrings roundtrip scenarios.accepted}
    ${lib.concatMapStrings refusal (scenarios.sharedRefused ++ scenarios.cliStricter)}

    scaffold() {
      tender-stack init "$1" --non-interactive --network mutinynet "''${@:2}"
    }
    full=(--profile full-lsp --lsps2-preset default)
    repo=$TMPDIR/repo

    # Refuses with status 1 and the message, leaving tender-stack.toml as it was.
    refuses() {
      local message=$1 status=0
      shift
      rm -f before && cp -L "$repo/tender-stack.toml" before
      scaffold "$repo" "$@" 2> err || status=$?
      [ "$status" -eq 1 ]
      grep -qF -- "$message" err || { cat err; exit 1; }
      cmp before "$repo/tender-stack.toml"
    }

    (umask 077 && scaffold "$repo" "''${full[@]}")
    files=(.gitignore README.md flake.nix host.nix justfile tender-stack.toml vm.nix)
    [ "$(ls -A "$repo" | LC_ALL=C sort)" = "$(printf '%s\n' .git "''${files[@]}" | LC_ALL=C sort)" ]
    [ "$(stat -c %a "$repo")" = 755 ]
    for f in "''${files[@]}"; do
      [ "$(stat -c %a "$repo/$f")" = 644 ]
    done
    git -C "$repo" status --porcelain | LC_ALL=C sort > status
    printf 'A  %s\n' "''${files[@]}" | LC_ALL=C sort | diff -u - status

    scaffold "$TMPDIR/no-git" "''${full[@]}" --no-git
    [ -f "$TMPDIR/no-git/tender-stack.toml" ]
    [ ! -e "$TMPDIR/no-git/.git" ]

    refuses "refusing to overwrite" "''${full[@]}"

    echo '# edited by the operator' >> "$repo/host.nix"
    cp "$repo/host.nix" host.edited
    scaffold "$repo" "''${full[@]}" --hostname node-b --force
    cmp host.edited "$repo/host.nix"
    grep -qx 'hostname = "node-b"' "$repo/tender-stack.toml"

    routing=(--profile routing-node --alias routing --force)
    refuses "--allow-fork-downgrade" "''${routing[@]}"
    scaffold "$repo" "''${routing[@]}" --allow-fork-downgrade
    grep -qx 'profile = "routing-node"' "$repo/tender-stack.toml"

    mv "$repo/tender-stack.toml" target.toml
    ln -s "$TMPDIR/target.toml" "$repo/tender-stack.toml"
    refuses "refusing to replace the symlink" "''${full[@]}" --force
    [ -L "$repo/tender-stack.toml" ]

    tender-stack skill > skill.md
    cmp ${../skills/deploy-tender-stack/SKILL.md} skill.md

    # Runs tender-stack init --json: one JSON object on stdout, nothing on stderr, and the status given.
    reports() {
      local expected=$1 status=0
      shift
      tender-stack init --non-interactive --json "$@" > out.json 2> err || status=$?
      [ "$status" -eq "$expected" ] || { cat out.json err; exit 1; }
      [ ! -s err ] || { cat err; exit 1; }
      [ "$(jq -s length out.json)" -eq 1 ]
    }
    holds() {
      jq -e "$1" out.json > /dev/null || { echo "not $1:"; cat out.json; exit 1; }
    }

    backup=(--backup-posix /mnt/backup --backup-passphrase-file /run/secrets/passphrase)
    reports 0 json-repo --network mutinynet --profile wallet-backend "''${backup[@]}"
    holds '.ok == true and .mode == "scaffold" and .path == "json-repo"'
    holds '.profile == "wallet-backend" and .network == "mutinynet" and .git_initialized'
    holds '.files_written == [".gitignore", "README.md", "flake.nix", "host.nix", "justfile", "vm.nix", "tender-stack.toml"]'
    holds '.secret_paths == ["/run/secrets/passphrase"]'
    holds '.next_steps[:4] == ["cd json-repo", "nix develop", "just check", "just vm"]'

    reports 0 --toml-only json.toml --network regtest --profile private-node
    holds '.ok == true and .mode == "toml-only" and .files_written == ["json.toml"]'

    reports 1 --toml-only refused.toml --network mutinynet --profile wallet-backend \
      --backup-posix /mnt/backup --backup-passphrase-file hunter2
    holds '.ok == false and .error_kind == "validation" and .errors[0].field == "backup.encryption.passphrase_file"'
    if grep -qF hunter2 out.json; then echo "the secret leaked"; exit 1; fi
    [ ! -e refused.toml ]

    reports 2 --toml-only refused.toml --network mutinynet --bogus=hunter2
    holds '.ok == false and .error_kind == "usage" and .errors[0].code == "unknown_flag"'
    if grep -qF hunter2 out.json; then echo "the secret leaked"; exit 1; fi

    touch $out
  ''
