# 25. Vault detections, a missed failure, and an identity dashboard

**Purpose**: Records how the lab watches sign-ins to HashiCorp Vault on VAULT01, and what happened when that watching was tested properly for the first time. A deliberate wrong username did not register anywhere. This chapter follows that one event from Vault's audit log to the SIEM, shows why the rule could not see it, and how one setting on Vault and one rewritten rule fixed it. It then proves the most serious rule in the set (a sign-in that succeeds after repeated failures) live, and puts all of it on a dashboard an analyst can read at a glance.

**Status**: Current. Rules 100500 to 100508 deployed on SIEM01 and proven live; rule 100501 rewritten and 100507 proven on 2026-12-28 and 2026-12-29. Dashboard "Vault - Identity activity" built the same night.

Related: `docs/20` (the lab's first detection engineering, and why archives are on), `docs/05` (the Tailscale real-address fix that makes the source address in these alerts trustworthy), [`detections/wazuh/vault_rules.xml`](../detections/wazuh/vault_rules.xml) (every rule, each with a plain-language note), [`detections/README.md`](../detections/README.md) (the rule register).

---

## 1. How Vault sign-ins reach the SIEM

Vault keeps an **audit log**: one JSON line for every request it receives and one for every answer it gives. The Wazuh agent on VAULT01 reads that file (`/var/log/vault/audit.log`) through the `vault` agent group and sends each line to SIEM01, where the rules below decide what it means.

Three properties of that log shape every rule:

| Property | What it means for a rule |
|---|---|
| Two lines per action: a `request` and a `response` | Only the response says how it ended, so every rule about an outcome checks `type = response` |
| Secrets are replaced by HMAC fingerprints (`hmac-sha256:...`) | A rule can see *that* a token or password was present, never the value |
| The same text always gives the same fingerprint | Two hashed values can still be compared, which turned out to matter (section 3) |

The rules form a family. One silent rule, 100500, claims every line from that file; every other rule starts with "only if 100500 matched". A rule that counts others (100502, 100507) is built on top of the rule it counts.

| Rule | Level | Fires when |
|---|---|---|
| 100500 | 0 | Any line of the Vault audit log (silent base) |
| 100501 | 5 | A sign-in failed: wrong username or wrong password |
| 100502 | 10 | 5 failures in 2 minutes from one address (password guessing) |
| 100503 | 5 | An invalid or expired token was used |
| 100504 | 1 | The web page checking its own expired session (recorded, not alerted) |
| 100505 | 10 | 10 of those in 2 minutes from one address (stolen-token testing) |
| 100506 | 3 | A sign-in succeeded |
| 100507 | 12 | A sign-in succeeded after 3 failures in 5 minutes from the same address |
| 100508 | 8 | A sign-in was refused because the account is locked |

## 2. The failure that was not there

While building the dashboard in section 6, I signed in to the Vault web interface with a mistyped username on purpose, expecting the "Failed sign-ins" tile to show it. It showed zero.

![The failed sign-ins tile at zero](../images/vault/vault-12-failed-tile-zero-after-wrong-username.png)
*Figure 25.1: The "Failed sign-ins" visualization being built, counting rule 100501 over the last 60 hours: 0, although a wrong username had just been entered.*

There are four places an event can be lost: Vault might not write it, the agent might not send it, no rule might match it, or the alert might not be stored. I checked them in that order, starting at the source, rather than guessing at the rule.

Vault had written it. Filtering the audit log for sign-in attempts and printing four fields with `jq` showed the attempt at 04:32:39 UTC as `noble-admi`:

```bash
sudo grep '"path":"auth/' /var/log/vault/audit.log | tail -n 6 \
  | jq -c '{time, type, path: .request.path, error, data_error: .response.data.error}'
```

![The wrong-username attempt in the audit log](../images/vault/vault-13-wrong-username-error-hashed.png)
*Figure 25.2: The wrong-username attempt. The top-level `error` is empty; the only error is inside the response data, and it is an HMAC fingerprint (`hmac-sha256:1302d7...`), not readable text.*

That explained the zero. Rule 100501 had been written from a real failed sign-in in November, a wrong **password**, which Vault reports in the top-level `error` field as "invalid credentials". A wrong **username** takes a different route: Vault answers with an error message inside the response data, and the audit device fingerprints everything in the response data by default. The rule was looking in a field that was empty, for words that had been hashed.

This was more than a missing tile. Rules 100502 and 100507 count 100501, so a burst of wrong usernames (username guessing, or trying one password across many names) would have raised nothing at all.

## 3. The fix: one key in clear, and a rule rewritten from the log

The error message is not a secret. It is the same generic sentence for every failure, deliberately worded so it does not reveal whether the username exists. Vault allows a mount to name response keys that should be logged in clear, so I told the userpass sign-in method to leave `error` readable and everything else fingerprinted:

```bash
vault auth tune -audit-non-hmac-response-keys=error userpass/
vault read sys/mounts/auth/userpass/tune
```

The read is through `sys/mounts/...` because the administrator policy grants that path and not its alias `sys/auth/.../tune`; the first read attempt was refused, which is least privilege working as intended.

![The userpass mount tuned](../images/vault/vault-14-userpass-tune-error-in-clear.png)
*Figure 25.3: The userpass mount now lists `error` under `audit_non_hmac_response_keys`.*

Then, before touching the rule, I caused one of each outcome and read what Vault actually wrote:

![Three sign-ins compared](../images/vault/vault-15-three-logins-compared.png)
*Figure 25.4: A wrong username, a wrong password and a correct sign-in, side by side. Both failures carry "invalid username or password" in the response data; only the wrong password also carries "invalid credentials" at the top; only the success carries a token.*

| Attempt | `error` | `response.data.error` | Token issued |
|---|---|---|---|
| Wrong username | empty | invalid username or password | no |
| Wrong password | invalid credentials | invalid username or password | no |
| Correct | empty | empty | yes |

The one field both failures share is `response.data.error`, so the rule now keys on that, limited to sign-in paths:

```xml
<rule id="100501" level="5">
  <if_sid>100500</if_sid>
  <field name="type">^response$</field>
  <field name="request.path" type="pcre2">^auth/[^/]+/login(/|$)</field>
  <field name="response.data.error">^invalid username or password$</field>
  <description>Vault: failed login on $(request.path) from $(request.remote_address)</description>
</rule>
```

The rule's note in the file records the dependency: without the mount setting above, this rule cannot match. Any new sign-in method gets the same treatment: tune it, cause one failure, read the line, then write the rule.

The rules file was checked with `wazuh-analysisd -t` before the manager was restarted, so a broken rule can never be loaded. The result, in Discover:

![Rule 100501 before and after](../images/vault/vault-16-rule-100501-before-and-after.png)
*Figure 25.5: Rule 100501 over the last hour. 23:16, a wrong password before the change, with its response error still fingerprinted. 23:30, a wrong password after the change, now readable. 23:42, a wrong username, now caught by the rewritten rule. The wrong username at 23:30:19 does not appear: the old rule never saw it.*

The fingerprint at 23:16 is the same value as the wrong-username line in Figure 25.2. Same text, same fingerprint: even before the change, the two events could be shown to carry the same message without either being readable.

## 4. Proving the rule that matters most

Rule 100507 is the one an analyst must never miss: repeated failures from one machine followed by a success from the same machine. That is what a password guess that worked looks like.

```xml
<rule id="100507" level="12" frequency="3" timeframe="300">
  <if_sid>100506</if_sid>
  <if_matched_sid>100501</if_matched_sid>
  <same_field>request.remote_address</same_field>
  ...
</rule>
```

It triggers on a successful sign-in (100506), but only when 100501 has matched 3 times in the last 300 seconds from the same address. It counts per address, not per account, so trying several accounts and getting into one is caught too. The threshold is 3 because Vault locks an account after 5 failures, and a locked account cannot sign in at all (that case is 100508).

Because it counts 100501, it inherited the fix from section 3 without being edited. I tested it with wrong usernames only, which also avoids locking the real account: three wrong usernames at 22:19:59, 22:20:09 and 22:20:17, then the correct sign-in at 22:20:25.

![Rule 100507 fired](../images/vault/vault-17-rule-100507-fired.png)
*Figure 25.6: Rule 100507 at level 12. The `previous_output` field carries the earlier failures that built up to it, so the analyst sees the failures and the success in one alert.*

## 5. One event, one alert

The successful sign-in at 22:20:25 appears in the SIEM only as 100507, not also as 100506. Wazuh gives each event one alert, from the most specific rule that matches it, and 100507 is a more specific version of 100506.

That has a consequence for counting: a tile that counts only 100506 under-counts successful sign-ins by exactly the ones that matter most. The "Successful sign-ins" tile therefore counts `rule.id:100506 or rule.id:100507`.

## 6. The dashboard

"Vault - Identity activity" is built for an analyst starting a shift: numbers on top that answer "is anything wrong?", and the events underneath that answer "what exactly?".

| Tile | Query | Display |
|---|---|---|
| Successful sign-ins | `rule.id:100506 or rule.id:100507` | Neutral |
| Failed sign-ins | `rule.id:100501` | Neutral |
| Sign-in after repeated failures | `rule.id:100507` | Green at 0, red at 1 or more |
| Locked account sign-in attempts | `rule.id:100508` | Green at 0, red at 1 or more |
| Recent events (table) | `rule.groups:vault` | Time, level, description, source address, rule |

Design choices, each for a reason:

- **Every tile has a query.** The same tile with no query counted 10,695 alerts in a day: every rule in the SIEM. A number only means something when it answers one question.
- **Names describe what was observed, not a conclusion.** "Sign-in after repeated failures", not "Brute force succeeded". The analyst decides what it means.
- **Colour only where action is needed.** Successful and failed sign-ins are normal traffic and stay neutral. The two tiles that should be zero turn red when they are not.
- **The table uses the rule group, not rule numbers**, so a Vault rule added later appears without editing the dashboard. Every tile and saved object is named `Vault - ...` so they can be reused in a wider SOC dashboard.
- **The time range is stored with the dashboard** as the last 24 hours, the length of a shift review.

![Colour ranges on a metric tile](../images/vault/vault-18-metric-colour-ranges.png)
*Figure 25.7: The colour ranges behind the red tile: 0 to 1 green, 1 and above red, applied to the background.*

![The Vault identity activity dashboard](../images/vault/vault-19-identity-activity-dashboard.png)
*Figure 25.8: The finished dashboard. Read from the bottom of the table up, it tells the test in order: three failed sign-ins with guessed usernames, then the level 12 sign-in after repeated failures, in red above. The source address column shows at a glance which sign-ins came from the Vault server itself (`192.168.50.5`, the command line) and which from the administrator's laptop over Tailscale.*

## 7. Lessons

1. **Follow the event, hop by hop, from the source.** A silent rule is a question about four places, not one. Starting at the log found the cause in minutes.
2. **Write the rule from the log, and from every kind of failure.** The first version of 100501 was written correctly from a real event, but from only one kind of failure. Causing each outcome once and reading them side by side is now the standard step before writing a sign-in rule.
3. **Know what the log hides.** Vault's fingerprinting protects secrets and also hides messages a rule needs. Unhiding one key on one mount kept the protection and restored the signal.
4. **Fix the parent and the children follow.** 100502 and 100507 improved without an edit because they count 100501.
5. **One event gives one alert.** Count parents and children together when the question is "how many".
6. **A number needs a question.** An unfiltered tile is noise; a red tile is only useful if it is green when nothing is wrong.

## 8. Next steps

1. **Okta's System Log into Wazuh**, with the same approach: cause each outcome, read the lines, then write the rules (failed sign-ins, administrator changes, attempts to open an unassigned application).
2. **Alerts to one place**: send level 10 and above to a phone, so a red tile is also a notification.
3. **A wider SOC dashboard** built from the `Vault - ...` tiles and their Okta and Windows equivalents.
4. **Keycloak sign-in to Vault** (OIDC with MFA): tune the OIDC mount the same way and extend 100501 from its real failure lines.

## 9. Control mapping (NIST SP 800-53 Rev. 5)

| Control | How this chapter meets it |
|---|---|
| AU-2 (Event logging), AU-12 (Audit record generation) | Vault records every request and response; the agent ships every line |
| AU-3 (Content of audit records) | The sign-in error message was made readable so the record says what happened, while secrets stay fingerprinted |
| AU-6 (Audit record review, analysis and reporting) | Rules turn raw lines into alerts; the dashboard presents them for review each shift |
| AU-9 (Protection of audit information) | Tokens and passwords are never written in clear; only a generic error message was exempted |
| AC-7 (Unsuccessful logon attempts) | Failed sign-ins, bursts of them, and sign-ins to locked accounts are each detected |
| SI-4 (System monitoring) | A successful sign-in after repeated failures raises a level 12 alert, proven live |
