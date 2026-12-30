default:
    @just --list

# Fast commit gate (style, hygiene, shellcheck, and local Rust checks), run by .githooks/pre-commit
pre-commit:
    #!/usr/bin/env bash
    set -euo pipefail

    if [ -e .git ]; then
        nix_files=()
        while IFS= read -r -d '' f; do
            if [ -f "$f" ]; then
                nix_files+=("$f")
            fi
        done < <(git ls-files -z -- '*.nix')
        wait "$!"
        if [ "${#nix_files[@]}" -gt 0 ]; then
            nixfmt --check -- "${nix_files[@]}"
            # statix check accepts a single target path, not a file list.
            printf '%s\0' "${nix_files[@]}" | xargs -0 -n 1 statix check --
            deadnix --fail -- "${nix_files[@]}"
        fi
    else
        find . -name '*.nix' -exec nixfmt --check {} +
        statix check .
        deadnix --fail .
    fi

    ./checks/repo-hygiene.sh
    shellcheck .githooks/pre-commit .githooks/commit-msg checks/repo-hygiene.sh

    export LSP_TEMPLATE_DIR="$PWD/templates/default"
    export LSP_SKILL_PATH="$PWD/skills/deploy-lsp/SKILL.md"
    cargo fmt --manifest-path tools/Cargo.toml --all --check
    cargo clippy --manifest-path tools/Cargo.toml --workspace --locked --all-targets -- -D warnings
    cargo test --manifest-path tools/Cargo.toml --workspace --locked

# Every flake check; full validation and merge gate
check:
    nix flake check

# Format the tracked Nix files
fmt:
    git ls-files -z '*.nix' | xargs -0 -r nixfmt

# Boot the regtest network (specs/architecture.md) in a local VM; flags go to `regtest-vm up`
regtest-up *flags:
    nix run .#regtest-vm -- up {{flags}}

# Power the regtest VM off; flags go to `regtest-vm down`
regtest-down *flags:
    nix run .#regtest-vm -- down {{flags}}

# Build a representative LSP host and scan its runtime closure for CVEs; flags go to vulnix
cve-scan *args:
    #!/usr/bin/env bash
    set -euo pipefail
    toplevel=$(nix build --no-link --print-out-paths .#nixosConfigurations.cve-scan.config.system.build.toplevel)
    vulnix --closure "$toplevel" {{args}}
