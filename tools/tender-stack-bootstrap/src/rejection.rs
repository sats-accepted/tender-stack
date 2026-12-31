//! Spec: specs/deployment-and-bootstrap.md: what a counterparty's rejection says about its smallest channel.

use tender_stack_core::keyword_enum;

keyword_enum!(
    /// What the peer's minimum measures: the funding amount, or what is left of it
    /// after reserves and fees.
    MinKind {
        Funding => "funding",
        UsableCapacity => "usable_capacity",
    }
);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PeerMinimum {
    pub sats: u64,
    pub kind: MinKind,
}

/// What follows `marker` in `text`.
fn after<'a>(text: &'a str, marker: &str) -> Option<&'a str> {
    text.find(marker).map(|at| &text[at + marker.len()..])
}

fn leading_number(text: &str) -> Option<(u64, &str)> {
    let end = text
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(text.len());
    Some((text[..end].parse().ok()?, &text[end..]))
}

/// A BTC amount such as `1` or `0.00020000`, in satoshis.
fn btc(text: &str) -> Option<(u64, &str)> {
    let (whole, rest) = leading_number(text)?;
    let (fraction, rest) = match rest.strip_prefix('.') {
        None => (0, rest),
        Some(decimals) => {
            let (value, after) = leading_number(decimals)?;
            let digits = u32::try_from(decimals.len() - after.len()).ok()?;
            (
                value.checked_mul(10_u64.pow(8_u32.checked_sub(digits)?))?,
                after,
            )
        }
    };
    let sats = whole.checked_mul(100_000_000)?.checked_add(fraction)?;
    Some((sats, rest))
}

fn lnd(message: &str) -> Option<u64> {
    let (_, rest) = btc(after(message, "chan size of ")?)?;
    let (min, rest) = btc(rest.strip_prefix(" BTC is below min chan size of ")?)?;
    rest.starts_with(" BTC").then_some(min)
}

fn cln(message: &str) -> Option<u64> {
    let rest = after(message, "channel capacity is ")?;
    let (min, rest) = leading_number(after(rest, ", which is below ")?)?;
    rest.starts_with("sat").then_some(min)
}

fn ldk(message: &str) -> Option<u64> {
    let (_, rest) = leading_number(after(message, "Funding satoshis (")?)?;
    let (min, rest) =
        leading_number(rest.strip_prefix(") is less than the user specified limit (")?)?;
    rest.starts_with(')').then_some(min)
}

/// The minimum an LND, CLN or LDK peer states, or `None` for any other message.
/// `message` is the peer's whole text: truncating first could cut a number short.
pub fn peer_minimum(message: &str) -> Option<PeerMinimum> {
    let funding = |sats| PeerMinimum {
        sats,
        kind: MinKind::Funding,
    };
    lnd(message)
        .map(funding)
        .or_else(|| {
            cln(message).map(|sats| PeerMinimum {
                sats,
                kind: MinKind::UsableCapacity,
            })
        })
        .or_else(|| ldk(message).map(funding))
}

/// The bytes kept of text that another node or a command wrote.
pub const KEPT: usize = 256;

/// At most [`KEPT`] printable ASCII characters, any other shown as `?`.
pub fn printable(text: &str) -> String {
    text.chars()
        .take(KEPT)
        .map(|c| {
            if c == ' ' || c.is_ascii_graphic() {
                c
            } else {
                '?'
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn funding(sats: u64) -> Option<PeerMinimum> {
        Some(PeerMinimum {
            sats,
            kind: MinKind::Funding,
        })
    }

    #[test]
    fn reads_each_implementation() {
        assert_eq!(
            peer_minimum("chan size of 0.00010000 BTC is below min chan size of 0.00020000 BTC"),
            funding(20_000)
        );
        assert_eq!(
            peer_minimum("chan size of 0.5 BTC is below min chan size of 1 BTC"),
            funding(100_000_000)
        );
        assert_eq!(
            peer_minimum(
                "They sent ERROR channel capacity with funding 100000sat, reserves 1000sat/1000sat, \
                 max_htlc_value_in_flight_msat is 100000000msat, channel capacity is 97000sat, \
                 which is below 546000sat"
            ),
            Some(PeerMinimum {
                sats: 546_000,
                kind: MinKind::UsableCapacity,
            })
        );
        assert_eq!(
            peer_minimum("Funding satoshis (1000) is less than the user specified limit (50000)"),
            funding(50_000)
        );
    }

    #[test]
    fn leaves_other_messages_unread() {
        for message in [
            "no",
            "chan size of 1 BTC is below min chan size of 0.000000001 BTC",
            "chan size of 1 BTC is below min chan size of 2 sat",
            "channel capacity is 1, which is below 2msat",
            "Funding satoshis (1) is less than the user specified limit (99999999999999999999)",
        ] {
            assert_eq!(peer_minimum(message), None, "{message}");
        }
    }

    #[test]
    fn parses_before_truncating() {
        let message = format!(
            "{}Funding satoshis (1) is less than the user specified limit (123456)",
            "x".repeat(KEPT)
        );
        assert_eq!(peer_minimum(&message), funding(123_456));
        assert_eq!(printable(&message), "x".repeat(KEPT));
    }

    #[test]
    fn keeps_printable_ascii_alone() {
        assert_eq!(printable("a b\n\u{1b}[31mé~"), "a b??[31m?~");
    }
}
