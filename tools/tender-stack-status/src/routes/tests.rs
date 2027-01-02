//! Spec: specs/deployment-and-bootstrap.md: unit tests for pure WireGuard route-overlap classification.

use super::*;
use crate::manifest::TunnelAddress;

fn json(text: &str) -> JsonValue {
    JsonValue::parse(text).unwrap()
}

fn relay_tunnel() -> Vec<WireguardTunnel> {
    vec![WireguardTunnel {
        unit: "tender-stack-relay-wg.service".into(),
        interface: "wg-relay".into(),
        addresses: vec![
            TunnelAddress {
                label: "tunnel address".into(),
                address: Ipv4Addr::new(10, 100, 0, 1),
                options: "services.tender-stack.relay.tunnel.address".into(),
            },
            TunnelAddress {
                label: "tunnel origin peer address".into(),
                address: Ipv4Addr::new(10, 100, 0, 2),
                options: "services.tender-stack.relay.tunnels.origin.address".into(),
            },
        ],
    }]
}

#[test]
fn ignores_own_interface_gateways_and_default_routes() {
    let main = json(
        r#"[
          {"dst":"default","gateway":"192.0.2.1","dev":"eth0"},
          {"dst":"default","dev":"ppp0","scope":"link"},
          {"dst":"0.0.0.0/1","dev":"tun0","scope":"link"},
          {"dst":"128.0.0.0/1","dev":"tun0","scope":"link"},
          {"dst":"10.0.0.0/8","gateway":"192.0.2.1","dev":"eth0"},
          {"dst":"10.0.0.0/8","via":{"family":"inet6","host":"fe80::1"},"dev":"eth0"},
          {"dst":"10.100.0.2","dev":"wg-relay","scope":"link"},
          {"dst":"10.100.1.0/24","dev":"lan0","scope":"link"}
        ]"#,
    );
    let local = json(
        r#"[
          {"type":"local","dst":"10.100.0.1","dev":"wg-relay","scope":"host"},
          {"type":"local","dst":"127.0.0.1","dev":"lo","scope":"host"}
        ]"#,
    );
    assert_eq!(
        classify_overlaps(&relay_tunnel(), &main, &local),
        Ok(vec![])
    );
}

#[test]
fn detects_on_link_subnet_and_exact_host_overlaps() {
    let main = json(
        r#"[
          {"dst":"10.100.0.0/24","dev":"lan0","protocol":"kernel","scope":"link"},
          {"dst":"10.100.0.2","dev":"eth2","scope":"link"}
        ]"#,
    );
    let local = json("[]");
    let found = classify_overlaps(&relay_tunnel(), &main, &local).unwrap();
    assert_eq!(
        found
            .iter()
            .map(|o| (&o.label, o.route_dev.as_deref(), &o.kind))
            .collect::<Vec<_>>(),
        vec![
            (
                &"tunnel address".to_owned(),
                Some("lan0"),
                &OverlapKind::OnLinkSubnet {
                    prefix: "10.100.0.0/24".into(),
                },
            ),
            (
                &"tunnel origin peer address".to_owned(),
                Some("lan0"),
                &OverlapKind::OnLinkSubnet {
                    prefix: "10.100.0.0/24".into(),
                },
            ),
            (
                &"tunnel origin peer address".to_owned(),
                Some("eth2"),
                &OverlapKind::OnLinkSubnet {
                    prefix: "10.100.0.2".into(),
                },
            ),
        ]
    );
    assert_eq!(
        found[0].warning_line(),
        "route warning: tender-stack-relay-wg.service (wg-relay): tunnel address 10.100.0.1 overlaps existing on-link route 10.100.0.0/24 on lan0; change services.tender-stack.relay.tunnel.address and rebuild."
    );
}

#[test]
fn detects_local_address_gateway_match_non_unicast_and_multipath_hops() {
    let main = json(
        r#"[
          {"dst":"default","gateway":"10.100.0.1","dev":"eth0"},
          {"dst":"10.100.0.0/24","nexthops":[
            {"dev":"wg-relay"},
            {"dev":"eth1"}
          ]}
        ]"#,
    );
    let local = json(
        r#"[
          {"type":"local","dst":"10.100.0.2","dev":"lan0","scope":"host"},
          {"type":"broadcast","dst":"10.100.0.1","dev":"lan0","scope":"link"}
        ]"#,
    );
    let found = classify_overlaps(&relay_tunnel(), &main, &local).unwrap();
    assert_eq!(found.len(), 5);
    assert!(found.iter().any(|o| {
        o.address == Ipv4Addr::new(10, 100, 0, 1)
            && o.route_dev.as_deref() == Some("eth0")
            && o.kind
                == OverlapKind::MatchesGateway {
                    dst: "default".into(),
                }
    }));
    assert!(found.iter().any(|o| {
        o.address == Ipv4Addr::new(10, 100, 0, 1)
            && o.route_dev.as_deref() == Some("eth1")
            && o.kind
                == OverlapKind::OnLinkSubnet {
                    prefix: "10.100.0.0/24".into(),
                }
    }));
    assert!(found.iter().any(|o| {
        o.address == Ipv4Addr::new(10, 100, 0, 2)
            && o.route_dev.as_deref() == Some("lan0")
            && o.kind == OverlapKind::LocalAddress
    }));
    assert!(found.iter().any(|o| {
        o.address == Ipv4Addr::new(10, 100, 0, 1)
            && o.route_dev.as_deref() == Some("lan0")
            && o.kind
                == OverlapKind::NonUnicast {
                    route_type: "broadcast".into(),
                    dst: "10.100.0.1".into(),
                }
    }));
}

#[test]
fn ignores_non_unicast_aggregates_and_flags_slash_32_host_collisions() {
    let main = json(
        r#"[
          {"type":"blackhole","dst":"10.0.0.0/8"},
          {"type":"unreachable","dst":"10.100.0.0/24"},
          {"type":"prohibit","dst":"10.100.0.0/16"},
          {"type":"blackhole","dst":"10.100.0.2"}
        ]"#,
    );
    let found = classify_overlaps(&relay_tunnel(), &main, &json("[]")).unwrap();
    assert_eq!(
        found,
        vec![RouteOverlap {
            unit: "tender-stack-relay-wg.service".into(),
            interface: "wg-relay".into(),
            label: "tunnel origin peer address".into(),
            address: Ipv4Addr::new(10, 100, 0, 2),
            route_dev: None,
            kind: OverlapKind::NonUnicast {
                route_type: "blackhole".into(),
                dst: "10.100.0.2".into(),
            },
            options: "services.tender-stack.relay.tunnels.origin.address".into(),
        }]
    );
}

#[test]
fn rejects_malformed_route_tables_and_handles_default_and_wide_unicast() {
    assert_eq!(
        classify_overlaps(&relay_tunnel(), &json("{}"), &json("[]")),
        Err(RouteParseError::NotAnArray { table: "main" })
    );
    assert_eq!(
        classify_overlaps(&relay_tunnel(), &json("[]"), &json("[123]")),
        Err(RouteParseError::InvalidEntry {
            table: "local",
            index: 0
        })
    );
    assert_eq!(
        classify_overlaps(
            &relay_tunnel(),
            &json(r#"[{"dst":"default","dev":"ppp0"}]"#),
            &json("[]"),
        ),
        Ok(vec![])
    );
    let wide = classify_overlaps(
        &relay_tunnel(),
        &json(r#"[{"dst":"10.0.0.0/8","dev":"vpn0"}]"#),
        &json("[]"),
    )
    .unwrap();
    assert_eq!(wide.len(), 2);
}
