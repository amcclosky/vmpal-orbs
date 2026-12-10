#!/bin/sh
# The macOS guest's end of vmpal-netproxy, run as root at boot by com.vmpal-orbs.macfwd.
#
# macOS has no tap device, so the guest gets a fake Ethernet pair: the system uses feth0, and macfwd
# moves feth1's frames to vsock port 1024, which VMPal joins to vmpal-netproxy on the Mac.
#
# The address is static. netproxy gives every guest 192.168.127.2 (gateway and DNS 192.168.127.1)
# for its pinned MAC, but macOS's DHCP client sometimes asked with feth's default MAC
# (66:65:74:68:00:00) and got nothing, leaving the VM offline.
set -u
ifconfig feth0 >/dev/null 2>&1 || {
	ifconfig feth0 create
	ifconfig feth1 create
	ifconfig feth1 peer feth0
}
ifconfig feth0 lladdr 5a:94:ef:e4:0c:ee mtu 1500
ifconfig feth1 mtu 1500 up
ipconfig set feth0 NONE 2>/dev/null
ifconfig feth0 inet 192.168.127.2 netmask 255.255.255.0 up
# Publish it as a network service, so configd makes it the primary one: default route and DNS.
scutil <<'EOF'
d.init
d.add Addresses * 192.168.127.2
d.add SubnetMasks * 255.255.255.0
d.add Router 192.168.127.1
d.add InterfaceName feth0
set State:/Network/Service/vmpal-orbs-macfwd/IPv4
d.init
d.add ServerAddresses * 192.168.127.1
set State:/Network/Service/vmpal-orbs-macfwd/DNS
EOF
route -n add default 192.168.127.1 >/dev/null 2>&1
exec /usr/local/libexec/macfwd
