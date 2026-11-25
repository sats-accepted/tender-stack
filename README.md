# lightning-service-provider

A Lightning service provider's infrastructure, on mutinynet first and
mainnet later. Each service is an upstream program that this flake
packages and exports as a NixOS module. A host imports the module and
sets its options, so a desktop and a dedicated host run the same
configuration.

| Service | Upstream | Module | Spec | Caller |
| ------- | -------- | ------ | ---- | ------ |
| VSS | [lightningdevkit/vss-server](https://github.com/lightningdevkit/vss-server) | `nixosModules.vss-server` | [01](specs/01-vss.md) | ldk-node clients |
| bitcoind | [bitcoin/bitcoin](https://github.com/bitcoin/bitcoin), with [a signet block-time patch](https://github.com/amackillop/bitcoin/commit/98946bed9e20b860f89aef39133563d1d863bfc4) for mutinynet | `nixosModules.bitcoind` | [02](specs/02-bitcoind.md) | chain clients on the same host |
| Fulcrum | [cculianu/Fulcrum](https://github.com/cculianu/Fulcrum) | `nixosModules.fulcrum` | [03](specs/03-fulcrum.md) | Electrum clients on the LAN (ldk-node) |

How to work on this repository is in [AGENTS.md](AGENTS.md).

## License

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or
[MIT license](LICENSE-MIT), at your option.
