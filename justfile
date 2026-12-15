default:
    @just --list

# Every flake check; the commit gate, run by the pre-commit hook
check:
    nix flake check

# Format the tracked Nix files
fmt:
    git ls-files -z '*.nix' | xargs -0 -r nixfmt

# Boot the regtest network (spec 07) in a local VM; flags go to `regtest-vm up`
regtest-up *flags:
    nix run .#regtest-vm -- up {{flags}}

# Power the regtest VM off; flags go to `regtest-vm down`
regtest-down *flags:
    nix run .#regtest-vm -- down {{flags}}
