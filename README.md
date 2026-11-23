# lightning-service-provider

A Lightning service provider's infrastructure, on mutinynet first and
mainnet later. Each service is an upstream program that this flake
packages and exports as a NixOS module. A host imports the module and
sets its options, so a desktop and a dedicated host run the same
configuration.

| Service | Upstream | Module | Spec | Caller |
| ------- | -------- | ------ | ---- | ------ |
| VSS | [lightningdevkit/vss-server](https://github.com/lightningdevkit/vss-server) | `nixosModules.vss-server` | [01](specs/01-vss.md) | ldk-node clients |

How to work on this repository is in [AGENTS.md](AGENTS.md).

## License

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or
[MIT license](LICENSE-MIT), at your option.
