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
* Global relays apply to ordinary outbound delivery for all domains. Explicit servers take precedence. Postal can try the next configured relay if one fails. Configure every relay with the desired security policy. If all fail, Postal schedules a retry without falling back to direct MX delivery.

This setting does not open inbound ports or change submission credentials.
