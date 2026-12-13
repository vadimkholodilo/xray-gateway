# Managed by xray-gateway (os module). Rendered by os/provision.sh;
# @@LAN_NET@@ is the LAN subnet derived from GW_IP/GW_NETMASK.

table inet filter {
    chain input {
        type filter hook input priority filter; policy drop;
        ct state established,related accept
        ct state invalid drop
        iifname "lo" accept
        meta l4proto icmp accept
        meta l4proto ipv6-icmp accept
        tcp dport 22 accept comment "ssh (key-only)"
        ip saddr @@LAN_NET@@ udp dport 5353 accept comment "mDNS (LAN only)"
        ip6 saddr fe80::/10 udp dport 5353 accept comment "mDNS (link-local only)"
    }

    chain forward {
        type filter hook forward priority filter; policy drop;
        ct state established,related accept
        ct state invalid drop
        meta nfproto ipv6 drop comment "never route IPv6 (tunnel bypass)"
        ip saddr @@LAN_NET@@ ip daddr != @@LAN_NET@@ accept comment "LAN clients -> internet"
    }

    chain output {
        type filter hook output priority filter; policy accept;
    }
}

# Single-NIC gateway: without SNAT the router would answer clients directly,
# the gateway would only see one direction of each flow, and conntrack would
# drop the rest as invalid. Masquerading makes replies return via the gateway.
table ip nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr @@LAN_NET@@ ip daddr != @@LAN_NET@@ masquerade
    }
}
