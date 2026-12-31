//! Spec: specs/deployment-and-bootstrap.md: the domain types of a deployment.

/// A fieldless enum and the word each variant is written as.
#[macro_export]
macro_rules! keyword_enum {
    ($(#[$doc:meta])* $name:ident { $($variant:ident => $text:literal),+ $(,)? }) => {
        $(#[$doc])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub enum $name {
            $($variant),+
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$variant),+];

            pub fn as_str(self) -> &'static str {
                match self {
                    $(Self::$variant => $text),+
                }
            }

            pub fn parse(text: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|v| v.as_str() == text)
            }

            pub fn parse_ignoring_case(text: &str) -> Option<Self> {
                Self::ALL
                    .iter()
                    .copied()
                    .find(|v| v.as_str().eq_ignore_ascii_case(text))
            }
        }

        impl ::std::fmt::Display for $name {
            fn fmt(&self, f: &mut ::std::fmt::Formatter<'_>) -> ::std::fmt::Result {
                f.write_str(self.as_str())
            }
        }
    };
}

keyword_enum!(Network {
    Mainnet => "mainnet",
    Mutinynet => "mutinynet",
    Testnet4 => "testnet4",
    Signet => "signet",
    Regtest => "regtest",
});

keyword_enum!(ProfileKind {
    PrivateNode => "private-node",
    RoutingNode => "routing-node",
    WalletBackend => "wallet-backend",
    FullLsp => "full-lsp",
});

impl Network {
    /// `p2pPort` of nix/bitcoind/module.nix.
    pub fn bitcoind_p2p_port(self) -> u16 {
        match self {
            Self::Mainnet => 8333,
            Self::Mutinynet => 38333,
            Self::Testnet4 => 48333,
            Self::Signet => 58333,
            Self::Regtest => 18444,
        }
    }

    /// `p2pPort` of nix/ldk-server/module.nix, which has no mainnet instance.
    pub fn node_p2p_port(self) -> Option<u16> {
        match self {
            Self::Mainnet => None,
            Self::Mutinynet => Some(39735),
            Self::Testnet4 => Some(49735),
            Self::Signet => Some(59735),
            Self::Regtest => Some(19735),
        }
    }
}
