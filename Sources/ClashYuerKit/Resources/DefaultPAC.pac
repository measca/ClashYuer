function FindProxyForURL(url, host) {
  if (isPlainHostName(host)
      || host === "localhost"
      || host === "::1"
      || host === "[::1]"
      || dnsDomainIs(host, ".local")
      || dnsDomainIs(host, ".localhost")) {
    return "DIRECT";
  }
  var cleanHost = host.charAt(0) === "[" && host.charAt(host.length - 1) === "]"
      ? host.slice(1, -1)
      : host;
  if (cleanHost.indexOf(":") !== -1) {
    if (cleanHost === "::1"
        || /^f[cd][0-9a-f]{0,2}:/i.test(cleanHost)
        || /^fe[89ab][0-9a-f]:/i.test(cleanHost)) {
      return "DIRECT";
    }
  }
  if (/^\d+\.\d+\.\d+\.\d+$/.test(host)) {
    if (isInNet(host, "127.0.0.0", "255.0.0.0")
        || isInNet(host, "10.0.0.0", "255.0.0.0")
        || isInNet(host, "172.16.0.0", "255.240.0.0")
        || isInNet(host, "192.168.0.0", "255.255.0.0")
        || isInNet(host, "169.254.0.0", "255.255.0.0")) {
      return "DIRECT";
    }
  }
  return "%proxy-chain%";
}
