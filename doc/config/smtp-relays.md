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

Preview the effective policy from the application directory. The default command reads the main database. Use `--config-only` to check just the environment and YAML settings offline. Neither command resolves recipient MX records or opens SMTP sessions.

```sh
bundle exec ruby script/smtp_route.rb outlook.com hotmail.com business.example gmail.com
```

The example selects `relay` for the first two domains and `direct` for the others. A nonempty domain list requires at least one configured relay. Unset the environment variable instead of setting it to a blank string.

**An omitted or empty YAML list restores global relaying if relays remain configured.** To restore direct delivery through configuration, select Server configuration in the admin interface and remove both settings and both environment overrides. Restart all delivery workers after changing the policy. Before rolling back to a version without domain filtering, restore the previous relay configuration too.

## Manage routing in Postal

Run the main database migration `20261219220000` before starting the updated web and delivery processes. Build the web assets with the application image. Upgrade every worker before changing rules. Older workers ignore the admin policy and may use a global relay.

Sign in as a Postal administrator and open **SMTP routing** at `/smtp-routing`. The selection is the default for all organizations. Explicit SMTP endpoints always have priority.

| Mode | Ordinary delivery |
| --- | --- |
| Server configuration | Respect the existing environment and YAML rules. This is the initial mode and may relay all mail. |
| Selected domains | Replace the configured domain filter with 1 to 200 exact domains. Use the existing relay pool for those domains and direct delivery for others. |
| Direct delivery | Use direct delivery for every domain, even if a relay pool is configured. |

Enter up to ten sample domains to compare current and proposed routes. Preview is read-only and sends no mail. The confirmation page requires explicit approval before applying a change. Concurrent edits are rejected. Reload to review the latest saved policy.

The page cannot change SMTP credentials, endpoints or TLS settings. Configure the same relay pool and environment on every process. A missing pool prevents enabling selected domains. If a worker later has no usable relay, selected deliveries are deferred. A failed database lookup aborts the routing decision.

The main database stores a single policy with the mode, canonical domains, revision, editor ID and timestamps. Each new SMTP sender reads the policy. Existing sessions finish with their initial decision. Changes through the page require no restart. Switching back to Server configuration discards the saved domain override.

Before downgrading, save a copy of the active selection and restore equivalent file or environment settings on every process. In particular, remove the relay pool if rolling back a direct-only policy. Rolling back the migration removes the saved override.

## Managed providers

Apply migration `20261219233000` after the routing policy migration. Upgrade every web and worker process before selecting the new mode. Existing modes keep using their previous configuration.

1. Open **SMTP routing → Manage providers** as an instance administrator. Create a paused provider using a permanent alias such as `PRIMARY`. Names and aliases are public to administrators. Never paste an SMTP URL, password or token into the form.
2. On the web service and every delivery worker, provision `POSTAL_SMTP_PROVIDER_PRIMARY` through your private environment or secret manager. Its value is one complete authenticated relay URL. Keep the host, TLS mode and credentials together. Restart those processes after adding or rotating the connection. For example, these values use fictional credentials.

   ```text
   POSTAL_SMTP_PROVIDER_PRIMARY=smtp://demo:example@relay.example.org:587?ssl_mode=STARTTLS
   POSTAL_SMTP_PROVIDER_BACKUP=smtp://demo:example@backup.example.org:465?ssl_mode=TLS
   ```

3. Enable the provider. Choose **All selected domains** or restrict eligibility to a subset. For fallback, enable another provider covering the same domains. Lower priority numbers go first, then older IDs. The page checks local configuration, not remote reachability or account authorization.
4. In **SMTP routing**, select **Managed providers** and list the exact recipient domains to protect. Preview the ordered candidates and confirm. This mode is independent of `postal.smtp_relays`. Unlisted domains go direct. Explicit SMTP endpoints always have priority.

Each selected domain must have a configured, enabled provider at activation. Updates on the provider page affect all organizations using this mode. Provider eligibility is read for each queued delivery. An existing session must recheck the provider revision before each reservation. A submission already authorized can finish. Pausing all providers leaves the protected domains queued without global or direct fallback.

### Limits and delivery semantics

- A blank daily limit is unlimited. Set a positive limit per provider entry. Use only one alias per external account. Different aliases have separate counters even if a vendor bills them together. This counter measures local attempts, not the vendor's accepted volume.
- Each envelope submission reserves one slot in the main database before sending, under a transactional row lock. All organizations and workers share the counter. Connection failures and previews use no slots. Failed or ambiguous submissions and crashes after reservation keep the slot. The next queued submission uses another slot.
- Usage rolls over at midnight UTC. Keep worker clocks synchronized. Pausing or editing does not reset usage. Remove only paused entries with zero usage that day.
- Pre-submission connection problems or exhausted capacity allow the next eligible provider. With none available, Postal checks again in 15 minutes without increasing the recipient retry count. Monitor the queue if this persists. An ambiguous send is never immediately replayed on another provider. Normal queued retries can still cause duplicates when a remote acknowledgement is lost.
- To roll back, first choose a supported routing mode and verify its destinations before reverting workers. Removing the provider table discards provider settings and local counters. Retain private connection values separately.

## Provider statistics

Apply main database migration `20261220002000` and update all workers and web processes. Open **SMTP routing → Manage providers → Statistics** as an instance administrator. The report covers managed provider traffic across all organizations for 7, 14 (default), 30 or 90 calendar days including today, in UTC. Select a provider for its own breakdown. The daily table gives exact counts for the chart.

- Each finished submission records one outcome on the day it finishes. Retries count separately, even in a reused session. Acceptance rate is the share of recorded attempts accepted by the relay. Acceptance cannot establish inbox placement or exclude later bounces.
- Temporary and permanent follow Postal's soft and hard delivery classifications. Read timeouts and unexpected submission errors are uncertain. A backup attempt uses a provider other than the first enabled match for the domain in the session's routing snapshot, including when that first match has no capacity or credentials. Backup attempts are already included in the outcome totals.
- One failed connection is counted when no endpoint for an attempted provider connects. A deferral is a queue event when no provider can submit. Deferrals belong to scope totals only. Both are excluded from attempts. Direct, legacy and explicitly addressed SMTP sessions never contribute.
- Quota slots are charged before submission. A process interruption, preparation failure, UTC rollover or statistics write failure can make quota and recorded results differ. Statistics are best effort. A failed write is logged without the SMTP reply and never changes the delivery decision.
- Daily aggregates store the day, numeric provider and scope IDs, and counters. No recipient address, domain, credentials, SMTP text or message content is collected. Renamed providers show their current name. Deleted providers retain their own history by ID. The 90-day display window does not purge older rows. No history is reconstructed. Reverting the migration drops all aggregates. Revert web and workers first.

## Routing by organization, server and credential

Back up the main database and pause delivery before applying migration `20261220090000`. Upgrade all web processes and workers together. Older workers ignore local policies. The migration preserves global history with zero scope IDs. The down migration refuses to discard local rules or attributed statistics. Restore a consistent database backup and matching application version if a rollback is needed after activation.

| Level | Where to configure it | Effect |
| --- | --- | --- |
| Global | SMTP routing | Default route, managed provider inventory, connection aliases and account quotas |
| Organization | Organization → SMTP routing | Shared provider access, exceptions and daily limit for all its servers |
| Server | Settings → SMTP routing | Additional constraints and domain rules for one mail server |
| Credential | Credentials → SMTP routing & statistics | Overrides for one SMTP or API credential on that server |

Only instance administrators can apply changes. Members with access to all servers can inspect routes and statistics inside their organization. Restricted memberships cannot open these pages. An SMTP credential identifies the submitting application. It never grants access to the management interface or changes the existing server API permissions.

### How a delivery is selected

Postal uses the exact recipient domain on the envelope. Each domain inherits independently. A matching local exception requires managed providers even when the global default is direct. The most specific matching rule supplies the order. The eligible set must satisfy every ancestor's matching rule and allocation, and the provider's domain restrictions. A child cannot turn a mandatory managed relay into direct delivery.

For example, allocate A and B to the organization. Add a server exception for `outlook.com` in order A, B. Give the Calendar credential an exception with B only. Calendar waits if B cannot submit. Other credentials on that server can use A then B. Both inherit the default for `outlook.fr` until someone configures that domain explicitly.

- Inherit access leaves the parent allocation unchanged. Restricting access with no providers selected blocks managed submissions. It does not block direct delivery or the separate legacy relay pool on other routes.
- Removing one exception restores inheritance for those domains. Preview up to ten domains to compare current and proposed routes before confirmation. Previews never reserve capacity or open a connection. A parent edit may make an existing child rule unavailable. Review affected children after changing allocations.
- Without a credential, Postal uses the server and organization. IP credentials inherit their server rules. A queued message whose original credential is missing or belongs to another server is held, even on manual release. When rotating, preview a copy from another credential on the same server. Counters and history stay with the original identity.
- Incoming address forwarding follows the server policy. Explicit SMTP endpoints and HTTP routes retain their own destinations.
- Each managed submission reserves capacity in one transaction on the provider and all saved scopes. Local counters start when a scope is first saved. A blank limit adds no cap. All quotas reset at midnight UTC. A failed reservation never consumes a partial quota. An unavailable managed route waits without direct fallback.
- New statistics roll up from credential to server, organization and global reports. Historical global-only rows stay global. Direct and legacy traffic remain outside managed statistics.
