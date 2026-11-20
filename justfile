default:
    @just --list

# Every flake check; the commit gate, run by the pre-commit hook
check:
    nix flake check

# Format the tracked Nix files
fmt:
    git ls-files -z '*.nix' | xargs -0 -r nixfmt
