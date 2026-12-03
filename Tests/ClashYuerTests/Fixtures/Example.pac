function FindProxyForURL(url, host) {
  var i = 4, half = i++ / 2, quarter = i-- / 4;
  if (
    // SOCKS5 is used when HTTP is off
    /^https?:\/\//.test(url) || /"/.test(host)
  ) { return "DIRECT"; }
  return /^local\./.test(host) ? "DIRECT" : "PROXY %proxy-host%:%mixed-port%";
}
