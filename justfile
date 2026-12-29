default:
    @just --list

# Fast commit gate (assertions, style, hygiene, shellcheck, and local Rust checks), run by .githooks/pre-commit
pre-commit flake=".":
    #!/usr/bin/env bash
    set -euo pipefail
    flake={{quote(flake)}}
    case "$(uname -m)" in
        x86_64) system=x86_64-linux ;;
        aarch64|arm64) system=aarch64-linux ;;
        *)
            echo "pre-commit: unsupported architecture: $(uname -m)" >&2
            exit 1
            ;;
    esac

    # Populate the flake source store path once before parallel --no-eval-cache evaluations.
    nix build --no-link "${flake}#checks.${system}.repo-hygiene"

    checks=(
        address-tests
        bitcoind-assertions
        commit-msg-hook
        deployment-assertions
        esplora-assertions
        flake-assertions
        fulcrum-assertions
        ldk-server-assertions
        metrics-assertions
        nix-style
        profiles-assertions
        proxy-assertions
        regtest-assertions
        rgs-assertions
        security-assertions
        shellcheck-services
        status-assertions
        vss-server-assertions
    )
    if [ "$system" = "x86_64-linux" ]; then
        checks+=(cve-scan-eval)
    fi
    printf '%s\n' "${checks[@]}" | xargs -P 8 -I{} nix build --no-link --no-eval-cache "${flake}#checks.${system}.{}"

    export LSP_TEMPLATE_DIR="$PWD/templates/default"
    export LSP_SKILL_PATH="$PWD/skills/deploy-lsp/SKILL.md"
    cargo fmt --manifest-path tools/Cargo.toml --all --check
    cargo clippy --manifest-path tools/Cargo.toml --workspace --locked --all-targets -- -D warnings
    cargo test --manifest-path tools/Cargo.toml --workspace --locked

    if command -v shellcheck >/dev/null 2>&1; then
        shellcheck .githooks/pre-commit .githooks/commit-msg
    else
        nix run --inputs-from "$flake" nixpkgs#shellcheck -- .githooks/pre-commit .githooks/commit-msg
    fi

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
