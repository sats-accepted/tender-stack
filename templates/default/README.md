# Lightning deployment

This repository describes one host running
[lightning-service-provider](https://github.com/amackillop/lightning-service-provider).
Its configuration is in `lsp.toml`.

## Quickstart

If you made this repository with `lsp init`, it already has its `lsp.toml`.
Unless you passed `--no-git`, it is also a git repository with its files
staged. Run `cd <dir>` and skip to `nix develop`.

To create it by hand instead:

```sh
mkdir <dir> && cd <dir>
nix flake init -t github:amackillop/lightning-service-provider
git init && git add -A   # right away: the flake sees only files git tracks
$EDITOR lsp.toml
nix develop              # just, nixfmt, statix, deadnix
just check
just vm
```

Commit `flake.lock` with the other files. To move to a newer commit of the
modules, run `nix flake update lsp`.

## Local VM

`just vm` boots the deployment under QEMU on any Linux host with Nix, without
root. The VM has 4 cores, 8 GiB of memory and a disk of up to 40 GiB.

- The console logs in as root.
- `lsp status` reports on the services.
- Ctrl-a x quits.
- No port is forwarded into the VM, and SSH is off.

The disk is `$XDG_STATE_HOME/lsp-vm/node.qcow2` (`~/.local/state` when
unset) and is kept between runs. It holds the node's keys, so if you delete
it you lose any funds they control. `[backup]` does not cover the keys.

Back up the node's seed (`keys_mnemonic`) off the machine. As root, pipe
`ldk-server-export-seed-<network>` into an encryption tool such as `age` or
`gpg`. `wallet-backend` does not run a node, so it has no seed.

## A real host

Add the machine's `hardware-configuration.nix`, then a bootloader and your
SSH key in `host.nix`:

```sh
git add hardware-configuration.nix
```

`nixosConfigurations.node` (x86_64-linux) exists only once git tracks that
file. On the host:

```sh
nixos-rebuild switch --flake .#node
```

A real host does not include `vm.nix`, so no console logs in
automatically.

## Secrets

`lsp.toml` is world-readable in the Nix store. Keys such as
`passphrase_file` name files that you provide on the host, with
[sops-nix](https://github.com/Mic92/sops-nix) or by hand.
