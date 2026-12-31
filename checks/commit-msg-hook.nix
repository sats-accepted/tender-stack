# The commit-msg hook is executable, passes shellcheck, and accepts and refuses what it should.
{ pkgs }:
let
  inherit (pkgs) lib;
  hook = ../.githooks/commit-msg;

  emDash = ''\xe2\x80\x94'';
  eAcute = ''\xc3\xa9'';
  chars = n: c: lib.concatStrings (lib.genList (_: c) n);
  scissors = "# ------------------------ >8 ------------------------";

  emptySubject = "subject line is empty";
  tooLong = n: "subject line is ${toString n} characters, over 72";
  period = "subject line ends with a period";
  lowercase = "subject line starts with a lowercase letter";
  prefix = "subject line has a conventional or subsystem prefix";
  line2 = "line 2 is not blank";
  dash = "message contains an em dash (U+2014)";
  trailer = "message has an AI Co-Authored-By trailer";
  generated = "message contains 'Generated with'";

  # Messages are printf %b strings, so \n and \x escapes expand in the builder.
  accepted = {
    "plain subject" = "Add a hook\\n";
    "subject and body" = "Add a hook\\n\\nIt checks messages.\\n";
    "no final newline" = "Add a hook";
    "colon after multiple words" = "Add hook: reject prefixes\\n";
    "colon after multiple words with verb" = "Fix foo: bar\\n";
    "72 characters" = "${chars 72 "A"}\\n";
    "72 two-byte characters" = "${chars 72 eAcute}\\n";
    "leading comment and blank line" = "# a comment\\n\\nAdd a hook\\n";
    "comment on line 2" = "Add a hook\\n# a comment\\n\\nBody\\n";
    "rejected text in comments" = "Add a hook\\n\\n# ${emDash} Generated with\\n";
    "rejected text below scissors" =
      "Add a hook\\n${scissors}\\ndiff ${emDash}\\n+Co-Authored-By: Claude\\n+Generated with\\n";
    "human co-author" = "Add a hook\\n\\nCo-Authored-By: Alice <alice@example.com>\\n";
    "prose generated with" = "Add a hook\\n\\nKeys are generated with a hardware RNG.\\n";
    "exempt fixup with prefix" = "fixup! feat: add a hook.\\n";
    "exempt squash with prefix" = "squash! fix(cli): add a hook.\\n";
    "exempt amend with prefix" = "amend! feat: add a hook.\\n";
    "exempt merge with prefix" = "Merge branch 'feat: add a hook'\\n";
    "exempt revert with prefix" = "Revert \"feat: add a hook\"\\n";
  }
  // lib.listToAttrs (
    map (prefix: lib.nameValuePair "exempt ${prefix}" "${prefix}${chars 80 "a"}.\\n") [
      "fixup! "
      "squash! "
      "amend! "
      "Merge "
      "Revert \""
    ]
  );

  refused = {
    "empty file" = {
      message = "";
      rules = [ emptySubject ];
    };
    "comments only" = {
      message = "# a comment\\n\\n${scissors}\\ndiff\\n";
      rules = [ emptySubject ];
    };
    "73 characters" = {
      message = "${chars 73 "A"}\\n";
      rules = [ (tooLong 73) ];
    };
    "73 two-byte characters" = {
      message = "${chars 73 eAcute}\\n";
      rules = [ (tooLong 73) ];
    };
    "trailing period" = {
      message = "Add a hook.\\n";
      rules = [ period ];
    };
    "trailing period before whitespace" = {
      message = "Add a hook. \\r\\n";
      rules = [ period ];
    };
    "lowercase subject" = {
      message = "add a hook\\n";
      rules = [ lowercase ];
    };
    "conventional prefix" = {
      message = "feat: Add a hook\\n";
      rules = [
        lowercase
        prefix
      ];
    };
    "scoped conventional prefix" = {
      message = "fix(cli): Add a hook\\n";
      rules = [
        lowercase
        prefix
      ];
    };
    "breaking conventional prefix" = {
      message = "feat!: Add a hook\\n";
      rules = [
        lowercase
        prefix
      ];
    };
    "scoped breaking conventional prefix" = {
      message = "docs(api)!: Add a hook\\n";
      rules = [
        lowercase
        prefix
      ];
    };
    "subsystem prefix" = {
      message = "nix: Format files\\n";
      rules = [
        lowercase
        prefix
      ];
    };
    "path subsystem prefix" = {
      message = "tools/init: Add flag\\n";
      rules = [
        lowercase
        prefix
      ];
    };
    "comma subsystem prefix" = {
      message = "ui,boot: Add flag\\n";
      rules = [
        lowercase
        prefix
      ];
    };
    "hyphenated subsystem prefix" = {
      message = "tender-stack: Add flag\\n";
      rules = [
        lowercase
        prefix
      ];
    };
    "dotfile subsystem prefix" = {
      message = ".githooks: Reject prefixes\\n";
      rules = [ prefix ];
    };
    "uppercase prefix" = {
      message = "Fix: Add a hook\\n";
      rules = [ prefix ];
    };
    "uppercase scoped breaking prefix" = {
      message = "Docs(api)!: Add a hook\\n";
      rules = [ prefix ];
    };
    "body on line 2" = {
      message = "Add a hook\\nBody\\n";
      rules = [ line2 ];
    };
    "em dash in subject" = {
      message = "Add ${emDash} hook\\n";
      rules = [ dash ];
    };
    "em dash in body" = {
      message = "Add a hook\\n\\nBody ${emDash} more\\n";
      rules = [ dash ];
    };
    "generated with" = {
      message = "Add a hook\\n\\ngenerated WITH a tool\\n";
      rules = [ generated ];
    };
    "generated with emoji" = {
      message = "Add a hook\\n\\n\\xf0\\x9f\\xa4\\x96 Generated with Claude\\n";
      rules = [ generated ];
    };
    "fixup keeps the other rules" = {
      message = "fixup! Add ${emDash} hook\\nGenerated with x\\nCo-Authored-By: Claude\\n";
      rules = [
        line2
        dash
        trailer
        generated
      ];
    };
    "every subject rule at once" = {
      message = "feat: ${chars 66 "a"}.\\nBody\\n";
      rules = [
        (tooLong 73)
        period
        lowercase
        prefix
        line2
      ];
    };
  }
  // lib.listToAttrs (
    map
      (
        who:
        lib.nameValuePair "co-author ${who}" {
          message = "Add a hook\\n\\nco-authored-by: ${who} <bot@example.com>\\n";
          rules = [ trailer ];
        }
      )
      [
        "Claude"
        "Anthropic"
        "Gemini"
        "Google"
        "OpenAI"
        "Codex"
        "Cursor"
        "Copilot"
        "noreply@anthropic.com"
      ]
  );

  run = name: message: status: stderr: ''
    printf '%b' ${lib.escapeShellArg message} > msg
    check ${lib.escapeShellArg name} ${toString status} ${lib.escapeShellArg stderr} msg
  '';
  cases =
    lib.mapAttrsToList (name: message: run name message 0 "") accepted
    ++ lib.mapAttrsToList (
      name: case: run name case.message 1 (lib.concatMapStrings (r: "commit-msg: ${r}\n") case.rules)
    ) refused;

  nonInteractiveAccepted = {
    "non-interactive hash in body" = "Add a hook\\n\\n# heading in body\\n";
  };
  nonInteractiveRefused = {
    "non-interactive hash on line 2" = {
      message = "Add a hook\\n# heading\\n";
      rules = [ line2 ];
    };
    "non-interactive hash em dash" = {
      message = "Add a hook\\n\\n# ${emDash}\\n";
      rules = [ dash ];
    };
    "non-interactive scissors kept" = {
      message = "Add a hook\\n\\n${scissors}\\n${emDash}\\n";
      rules = [ dash ];
    };
  };
  nonInteractiveCases =
    lib.mapAttrsToList (name: message: run name message 0 "") nonInteractiveAccepted
    ++ lib.mapAttrsToList (
      name: case: run name case.message 1 (lib.concatMapStrings (r: "commit-msg: ${r}\n") case.rules)
    ) nonInteractiveRefused;
in
pkgs.runCommand "commit-msg-hook" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
  [ -x ${hook} ]
  shellcheck ${hook}
  unset GIT_EDITOR

  # The sandbox has no /usr/bin/env, so the hook runs through bash.
  check() {
    local name=$1 want=$2 stderr=$3 status=0
    shift 3
    bash ${hook} "$@" 2> err || status=$?
    if [ "$status" -ne "$want" ] || ! diff <(printf '%s' "$stderr") err; then
      echo "$name ($LC_ALL): exit $status, wanted $want"
      exit 1
    fi
  }

  for locale in C C.UTF-8; do
    export LC_ALL=$locale
    ${lib.concatStrings cases}
    (
      export GIT_EDITOR=:
      ${lib.concatStrings nonInteractiveCases}
    )
  done

  check "no argument" 1 $'commit-msg: usage: commit-msg <message-file>\n'
  check "missing file" 1 $'commit-msg: cannot read message file: absent\n' absent
  check "directory" 1 $'commit-msg: cannot read message file: .\n' .
  touch $out
''
