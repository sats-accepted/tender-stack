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

    export TENDER_STACK_TEMPLATE_DIR="$PWD/templates/default"
    export TENDER_STACK_SKILL_PATH="$PWD/skills/deploy-tender-stack/SKILL.md"
    cargo fmt --manifest-path tools/Cargo.toml --all --check
    cargo clippy --manifest-path tools/Cargo.toml --workspace --locked --all-targets -- -D warnings
    cargo test --manifest-path tools/Cargo.toml --workspace --locked
    cargo deny --manifest-path tools/Cargo.toml --config tools/deny.toml --locked --offline check bans licenses sources

# Every flake check, NixOS VM test, package, and devShell; full validation and merge gate; flags go to nix-fast-build
[positional-arguments]
check *args:
    #!/usr/bin/env bash
    set -euo pipefail

    system=$(nix config show system)
    has_target=false
    has_select=false
    has_systems=false
    for arg in "$@"; do
        case "$arg" in
            -f|--flake|--flake=*|--file|--file=*) has_target=true ;;
            --select|--select=*) has_select=true ;;
            --sys*) has_systems=true ;;
        esac
    done

    target_args=()
    if ! "$has_target"; then
        target_args+=(--flake .)
        if ! "$has_select"; then
            if "$has_systems"; then
                target_args+=(--select 'f: { inherit (f.outputs) checks nixosTests packages devShells; }')
            else
                target_args+=(--select "f: { checks = f.outputs.checks.\"${system}\"; nixosTests = f.outputs.nixosTests.\"${system}\"; packages = f.outputs.packages.\"${system}\"; devShells = f.outputs.devShells.\"${system}\"; }")
            fi
        fi
    fi

    cmd=(nix-fast-build)
    if ! command -v nix-fast-build >/dev/null 2>&1; then
        cmd=(nix run --inputs-from . nixpkgs#nix-fast-build --)
    fi

    # Cap eval memory (6 * 3072 MiB = 18 GiB) and builds (2 workers * 1 nix job = 2) to avoid OOM.
    exec "${cmd[@]}" \
        "${target_args[@]}" \
        --eval-workers 6 \
        --eval-max-memory-size 3072 \
        --max-jobs 2 \
        --option max-jobs 1 \
        "$@"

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

# Audit tools/Cargo.lock and every shipped Rust service Cargo.lock; flags go to cargo audit
[positional-arguments]
cargo-audit *args:
    #!/usr/bin/env bash
    set -euo pipefail

    system=$(nix config show system)
    manifest=$(nix build --no-link --print-out-paths ".#checks.${system}.cargo-audit-eval")

    status=0
    while IFS=$'\t' read -r name lockfile; do
        printf '=== cargo-audit: %s (%s) ===\n' "$name" "$lockfile" >&2
        if ! cargo-audit audit --file "$lockfile" "$@"; then
            status=1
        fi
    done < "$manifest"

    exit "$status"
