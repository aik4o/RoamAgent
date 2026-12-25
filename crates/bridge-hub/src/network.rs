use std::net::{IpAddr, Ipv4Addr};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum EndpointKind {
    Public,
    Tailscale,
    Lan,
    Loopback,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveredEndpoint {
    pub url: String,
    pub kind: EndpointKind,
    pub interface_name: String,
}

/// Tailscale assigns IPv4 addresses strictly from the CGNAT range 100.64.0.0/10 (100.64.0.0 - 100.127.255.255).
pub fn is_tailscale_ipv4(ip: Ipv4Addr) -> bool {
    let octets = ip.octets();
    octets[0] == 100 && (64..=127).contains(&octets[1])
}

fn score_interface(name: &str, ip: Ipv4Addr) -> (i32, EndpointKind) {
    let lower = name.to_lowercase();
    let ip_str = ip.to_string();

    if is_tailscale_ipv4(ip) || lower.contains("tailscale") {
        // High priority right alongside primary LAN so mobile clients seamlessly fail over
        // between Wi-Fi LAN (at home) and Tailscale (on 4G/5G).
        return (55, EndpointKind::Tailscale);
    }

    let mut score = 0;
    if ip_str.starts_with("192.168.") {
        score += 40;
    } else if ip_str.starts_with("10.") {
        score += 30;
    } else if ip_str.starts_with("172.") {
        let second = ip.octets()[1];
        if (16..=31).contains(&second) {
            score += 25;
        }
    }

    if lower.contains("wi-fi")
        || lower.contains("wifi")
        || lower.contains("wlan")
        || lower.contains("wireless")
        || lower.contains("ethernet")
        || name.contains("以太网")
    {
        score += 20;
    }

    let is_tunnel = lower.contains("zerotier")
        || lower.contains("wireguard")
        || lower.contains("easytier");
    if is_tunnel {
        score += 15;
    }

    let is_virtual = lower.contains("vethernet")
        || lower.contains("wsl")
        || lower.contains("hyper-v")
        || lower.contains("vmware")
        || lower.contains("virtualbox")
        || lower.contains("vbox")
        || lower.contains("docker")
        || lower.contains("bluetooth");
    if is_virtual && !is_tunnel {
        score -= 50;
    }

    (score, EndpointKind::Lan)
}

/// Filter out RFC 2544 / proxy TUN fake-IP ranges (e.g. Clash/Mihomo 198.18.0.0/15)
/// and APIPA link-local addresses (169.254.0.0/16) that are unreachable from other devices.
pub fn is_unusable_ipv4(ip: Ipv4Addr) -> bool {
    let octets = ip.octets();
    (octets[0] == 198 && (octets[1] == 18 || octets[1] == 19))
        || (octets[0] == 169 && octets[1] == 254)
}

/// Discover candidate HTTP endpoints with classification (Public, LAN, Tailscale).
pub fn discover_detailed_endpoints(port: u16, public_url: Option<&str>) -> Vec<DiscoveredEndpoint> {
    let mut results = Vec::new();
    if let Some(pub_url) = public_url {
        let trimmed = pub_url.trim().trim_end_matches('/');
        if !trimmed.is_empty() {
            results.push(DiscoveredEndpoint {
                url: trimmed.to_string(),
                kind: EndpointKind::Public,
                interface_name: "public-url".into(),
            });
        }
    }

    let mut scored: Vec<(i32, DiscoveredEndpoint)> = Vec::new();
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if iface.is_loopback() {
                continue;
            }
            if let IpAddr::V4(v4) = iface.ip() {
                if is_unusable_ipv4(v4) {
                    continue;
                }
                let (score, kind) = score_interface(&iface.name, v4);
                scored.push((
                    score,
                    DiscoveredEndpoint {
                        url: format!("http://{v4}:{port}"),
                        kind,
                        interface_name: iface.name,
                    },
                ));
            }
        }
    }

    scored.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.url.cmp(&b.1.url)));
    for (_, item) in scored {
        if !results.iter().any(|r| r.url == item.url) {
            results.push(item);
        }
    }

    if results.is_empty() {
        results.push(DiscoveredEndpoint {
            url: format!("http://127.0.0.1:{port}"),
            kind: EndpointKind::Loopback,
            interface_name: "loopback".into(),
        });
    }
    results
}

/// Discover ordered URL list encoded into QR payloads.
pub fn discover_endpoints(port: u16, public_url: Option<&str>) -> Vec<String> {
    discover_detailed_endpoints(port, public_url)
        .into_iter()
        .map(|e| e.url)
        .collect()
}

/// Return the detected Tailscale endpoint URL, if Tailscale is active on this host.
pub fn detect_tailscale_endpoint(port: u16) -> Option<String> {
    discover_detailed_endpoints(port, None)
        .into_iter()
        .find(|e| e.kind == EndpointKind::Tailscale)
        .map(|e| e.url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognizes_tailscale_cgnat_range() {
        assert!(is_tailscale_ipv4(Ipv4Addr::new(100, 64, 0, 1)));
        assert!(is_tailscale_ipv4(Ipv4Addr::new(100, 101, 22, 33)));
        assert!(is_tailscale_ipv4(Ipv4Addr::new(100, 127, 255, 254)));
        assert!(!is_tailscale_ipv4(Ipv4Addr::new(100, 63, 255, 255)));
        assert!(!is_tailscale_ipv4(Ipv4Addr::new(100, 128, 0, 1)));
        assert!(!is_tailscale_ipv4(Ipv4Addr::new(192, 168, 1, 10)));
    }
}
