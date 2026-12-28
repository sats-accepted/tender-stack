default:
    @just --list

# Every flake check; the commit gate, run by the pre-commit hook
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
