# som's public face for the hermes agents: dashboards and serve ports
# on davhau.fyi (hyperhermes exposure), their DNS records, the agents'
# receive-only mail, the screen relay and som's public IPv6.
{
  config,
  inputs,
  lib,
  ...
}:
{
  # Public hermes dashboards, one per agent in ./hermes-agents.nix:
  # https://<agent>.davhau.fyi/ with hermes' own pocket-id login, and their
  # serve ports at https://<port>.<agent>.davhau.fyi/ (hyperhermes'
  # exposure, sso, dashboards and publish modules, set up in
  # ./hermes-agents.nix). davhau.fyi is the agents'
  # site, apart from davhau.com. *.davhau.fyi and *.<agent>.davhau.fyi A ->
  # sgp (forwarded here by ipv4-forward), AAAA -> the token address below,
  # kept by porkbun-records. https://hermes.davhau.com/ (oauth2-proxy)
  # redirects the signed-in account to its dashboard, /app lists its
  # addresses for Hermes Mobile; the mail owner page sits next to it. The
  # old names <agent>.agents.davhau.com and <port>.hermes.davhau.com only
  # answer 301 to the new ones during the transition (`legacyDomain`,
  # `legacyFrontDoorPorts`).
  services.hyperhermes.exposure = {
    enable = true;
    mode = "public";
    domain = (import ./hermes-dashboards.nix).domain;
    publicIPv4 = "38.89.142.76";
    publicIPv6.ipv6OnLink = {
      inherit (config.networking.publicIPv6) interface;
      suffix = config.networking.publicIPv6.token;
    };
    acme = {
      dnsProvider = "porkbun";
      credentialFiles = {
        PORKBUN_API_KEY_FILE = config.clan.core.vars.generators.porkbun-api.files.apikey.path;
        PORKBUN_SECRET_API_KEY_FILE = config.clan.core.vars.generators.porkbun-api.files.secretkey.path;
      };
      email = "info@davhau.com";
      # Let's Encrypt only, by DNS-01 only. Without issuewild the issue
      # property governs wildcards as well.
      caa = ''0 issue "letsencrypt.org; validationmethods=dns-01"'';
    };
  };
  services.hyperhermes.dashboards.legacyDomain = "agents.davhau.com";
  services.hyperhermes.publish.legacyFrontDoorPorts = true;
  hyper.porkbunRecords.records = lib.mkMerge (
    map (r: { ${r.name}.${r.type} = r.value; }) config.services.hyperhermes.exposure.dnsRecords
    ++ [ config.services.hyperhermes.mail.sending.dnsRecords ]
  );

  # Receive-only mail for every agent in ./hermes-agents.nix at
  # <agent>@agents.davhau.com, later <address>@davhau.com (hyperhermes' mail module, which lists the DNS
  # records the davhau.com zone holds for it: mail.agents.davhau.com A
  # 38.89.142.76, MX, SPF, DMARC, empty DKIM). Inbound SMTP arrives only as
  # IPv4 forwarded from sgp, on the tunnel interface of
  # ../../modules/nixos/ipv4-forward.nix; 25 is open there and nowhere
  # else. The owner page is https://mailgate.hermes.davhau.com/, next to
  # the front door.
  # Roman's desktop for Dave at https://hermes.davhau.com/screen/roman/,
  # live only while a stream is at /run/screen-relay/roman.vnc.sock.
  hyper.screenRelay.sessions.roman.accounts = [ "dave" ];

  services.hyperhermes.mail = {
    enable = true;
    # Stays primary until davhau.com's MX points here (it is Porkbun's
    # forwarding today); davhau.com is accepted already, and the owner's own
    # addresses there (Porkbun forwards) are no mailbox's. Here they get a
    # 550: before the MX moves, their forwarding must exist on this host.
    domain = "agents.davhau.com";
    aliasDomains = [ "davhau.com" ];
    reservedLocalParts = [
      "info"
      "need-more-ram"
      "bot"
      "ai-subs"
      "postmaster"
      "abuse"
      "dave"
    ];
    smtpInterfaces = [ "wg-v4fwd" ];
    # Agents send and reply from their primary address. Stalwart delivers
    # from the tunnel address, which sgp masquerades as 38.89.142.76 for
    # 25/tcp only (../../modules/nixos/ipv4-forward.nix, outboundTcpPorts):
    # som's own uplink is a residential address no receiver accepts mail
    # from. Big receivers also want a PTR 38.89.142.76 -> mail.agents.davhau.com
    # (set at sgp's provider).
    sending = {
      enable = true;
      sourceAddress = config.hyper.ipv4Forward.backendAddress;
    };
    # sgp's address, forwarded here: agents must not reach the MX through
    # it as internet senders.
    mxAddresses = [ "38.89.142.76" ];
    # p0, as the agents' own brain (./hermes-inference.nix); the token is
    # the shared inference var, read as a credential.
    summarizer = {
      enable = true;
      url = "https://inference.p0.contact/v1";
      model = "qwen";
      keyFile = config.clan.core.vars.generators.inference-api-key.files.token.path;
    };
  };

  # Public address 2405:9800:b901:94e3::c0de:ba5e on the LAN bridge (prefix
  # from the RA, ../../modules/nixos/public-ipv6-token.nix); the matching AIS
  # router allow rule is `router-ais ipv6-rules list` -> "som".
  networking.publicIPv6 = {
    token = "::c0de:ba5e";
    interface = "br0";
  };
}
