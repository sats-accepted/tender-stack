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
| RGS | [lightningdevkit/rapid-gossip-sync-server](https://github.com/lightningdevkit/rapid-gossip-sync-server), with [a v2 reference-timestamp fix](https://github.com/amackillop/rapid-gossip-sync-server/commit/5e9bf584934f6396fb1a7f8ef7b02603e8a3fe9e) | `nixosModules.rgs` | [04](specs/04-rgs.md) | ldk-node clients whose chain source cannot verify gossip |
| LSP node | [lightningdevkit/ldk-server](https://github.com/lightningdevkit/ldk-server), from [our fork's tag `tender-lsp-2`](https://github.com/amackillop/ldk-server/tree/tender-lsp-2) with LSPS2 splice-in | `nixosModules.ldk-server` | [05](specs/05-ldk-server.md) | ldk-node clients using LSPS2 |
| Esplora | [Blockstream/electrs](https://github.com/Blockstream/electrs), new-index | `nixosModules.esplora` | [06](specs/06-esplora.md) | Esplora clients on the LAN (ldk-node) |
| Regtest network | the modules above, on regtest | `nixosModules.regtest` | [07](specs/07-regtest.md) | a client's end-to-end tests |

How to work on this repository is in [AGENTS.md](AGENTS.md).

## License

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or
[MIT license](LICENSE-MIT), at your option.
