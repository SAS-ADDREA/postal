# Outbound SMTP relays

For a version 2 configuration, set `postal.smtp_relays` to an ordered list of SMTP URLs. The following examples use fictional credentials. Choose one transport supported by the relay.

```yaml
version: 2
postal:
  smtp_relays:
    - "smtp://user%40example.org:sample%2Bpass@relay.example.org:587?ssl_mode=STARTTLS"
```

For implicit TLS use `smtp://user%40example.org:sample%2Bpass@relay.example.org:465?ssl_mode=TLS`. The port alone does not select a transport. The default port is 25.

* Authenticated relays must advertise AUTH LOGIN after TLS negotiation. Both a username and password are required. Postal verifies the certificate chain and the relay hostname using the system trust store. Missing STARTTLS, certificate errors and rejected credentials fail the connection. There is no plaintext retry with credentials.
* With credentials, omitting `ssl_mode` or setting it to `Auto` requires STARTTLS. The legacy spelling `STARTLS` is accepted. `None` is rejected. Without credentials, `Auto` remains opportunistic and `None` disables TLS.
* Encode reserved characters in each credential separately, including `@` as `%40`, `:` as `%3A`, `/` as `%2F`, `%` as `%25` and commas as `%2C`. Literal plus signs are preserved. The environment variable `POSTAL_SMTP_RELAYS` takes comma-separated URLs.
* Protect configuration files and environment variables as secrets. Restart the delivery workers after changing credentials to refresh cached servers and sessions.
* By default, configured relays apply to ordinary outbound delivery for all domains. Explicit servers take precedence. Postal can try the next configured relay if one fails. Configure every relay with the desired security policy. If all fail, Postal schedules a retry without falling back to direct MX delivery.

This setting does not open inbound ports or change submission credentials.

## Send only selected domains through relays

Set `postal.smtp_relay_domains` alongside the ordered relay list. The filter applies across all mail servers on the installation. These example domains are operator choices. No provider list is built in.

```yaml
version: 2
postal:
  smtp_relays:
    - "smtp://user%40example.org:sample%2Bpass@relay.example.org:587?ssl_mode=STARTTLS"
  smtp_relay_domains:
    - outlook.com
    - hotmail.com
```

You can also set `POSTAL_SMTP_RELAY_DOMAINS=outlook.com,hotmail.com`. This replaces the YAML list. Legacy files use a top-level `smtp_relay_domains` beside their existing `smtp_relays`.

1. Explicit SMTP endpoints always take precedence.
2. Postal checks each envelope recipient domain, including the target domain of address forwarding. Message headers and MX providers have no influence on the selection. Names are case insensitive, support Punycode and ignore a single final dot. List each domain separately. Wildcards are invalid.
3. Listed domains use the relay pool. If none can connect, delivery is deferred without trying the recipient's MX. SMTP rejection handling after connection is unchanged.
4. Other domains use normal direct delivery. This includes subdomains and businesses using Microsoft 365 unless explicitly listed. A direct failure never triggers a relay attempt.

Preview the loaded policy from the application directory before restarting workers. This command makes no DNS or SMTP requests and prints no relay URLs.

```sh
bundle exec ruby script/smtp_route.rb outlook.com hotmail.com business.example gmail.com
```

The example selects `relay` for the first two domains and `direct` for the others. A nonempty domain list requires at least one configured relay. Unset the environment variable instead of setting it to a blank string.

**An omitted or empty YAML list restores global relaying if relays remain configured.** To restore direct delivery everywhere, remove both settings and both environment overrides. Restart all delivery workers after changing the policy. Before rolling back to a version without domain filtering, restore the previous relay configuration too.
