/// 只在家里的网络上连得到的地址：本机、私网 IP、`nas.lan` 这类名字。
bool isHomeHost(String host) =>
    host == 'localhost' ||
    host.endsWith('.local') ||
    host.endsWith('.lan') ||
    RegExp(r'^(?:127|10|192\.168|172\.(?:1[6-9]|2\d|3[01]))\.').hasMatch(host);

/// Tailscale 这类组网用的地址（RFC 6598，100.64.0.0/10）：不是公网 IP，出了门也连得到。
bool isOverlayHost(String host) => RegExp(r'^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.').hasMatch(host);
