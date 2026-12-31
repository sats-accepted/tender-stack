# Lightning deployment

This repository describes one host running
[lightning-service-provider](https://github.com/amackillop/lightning-service-provider).
Its configuration is in `tender-stack.toml`.

## Quickstart

If you made this repository with `tender-stack init`, it already has its `tender-stack.toml`.
Unless you passed `--no-git`, it is also a git repository with its files
staged. Run `cd <dir>` and skip to `nix develop`.

To create it by hand instead:

```sh
mkdir <dir> && cd <dir>
nix flake init -t github:amackillop/lightning-service-provider
git init && git add -A   # right away: the flake sees only files git tracks
$EDITOR tender-stack.toml
nix develop              # just, nixfmt, statix, deadnix
just check
just vm
```

Commit `flake.lock` with the other files. To move to a newer commit of the
modules, run `nix flake update tender-stack`.

## Local VM

`just vm` boots the deployment under QEMU on any Linux host with Nix, without
root. The VM has 4 cores, 8 GiB of memory and a disk of up to 40 GiB.

- The console logs in as root.
- `tender-stack status` reports on the services, and `tender-stack status --pairing` prints
  copy-pasteable endpoints for an `ldk-node` wallet client.
- Ctrl-a x quits.
- No port is forwarded into the VM by default, and SSH is off. Pass
  `just vm --expose-loopback` to forward enabled client-facing ports (Esplora,
  Fulcrum, VSS, RGS HTTP, LDK Server P2P, and HTTPS proxy on `127.0.0.1:8443`
  -> guest `443` when enabled) on `127.0.0.1` only. `vm.nix` binds unproxied
  client services (and the proxy, when enabled) to `0.0.0.0` and opens `eth0`
  in the VM variant so forwarded traffic reaches them without exposing anything
  on a real host.

The disk is `$XDG_STATE_HOME/tender-stack-vm/node.qcow2` (`~/.local/state` when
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

`nixosConfigurations.node` exists only once git tracks that file, and takes its
architecture (`x86_64-linux` or `aarch64-linux`) from
`hardware-configuration.nix`'s `nixpkgs.hostPlatform`. On the host:

```sh
nixos-rebuild switch --flake .#node
```

A real host does not include `vm.nix`, so no console logs in
automatically.

## Secrets

`tender-stack.toml` is world-readable in the Nix store. Keys such as
`passphrase_file` name files that you provide on the host, with
[sops-nix](https://github.com/Mic92/sops-nix) or by hand.
