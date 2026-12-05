# 24. Single sign-on for the Wazuh dashboard with Okta, and the agent on DC01

**Purpose**: Records how `SIEM01`'s Wazuh dashboard was made to trust Okta for sign-in, so that who may use the SIEM, and with which permissions, is decided by each person's role in Active Directory instead of by accounts kept inside Wazuh. The chapter covers the two permission layers in Wazuh, the SAML authentication domain added to the indexer, the role mapping and why the most privileged mapping can only be changed with the admin certificate, the dashboard offering single sign-on while keeping a break-glass local administrator, the proof of an analyst signing in with a read-only role, and the Okta AD agent's footprint on `DC01`. The identity side (the Okta org, the AD import, the role groups and the SAML application) is in the identity repository.

**Status**: Indexer SAML authentication, role mapping, dashboard login options and an end-to-end analyst sign-in complete. Next steps in section 9.

Related: [enterprise-iam-lab `docs/04`](https://github.com/noble-antwi/enterprise-iam-lab/blob/main/docs/04-okta-ad-sourced-roles-and-saml.md) (the Okta side: AD as the source, role groups by rule, the SAML application), `docs/23` (Keycloak, the lab's other identity provider), `docs/22` (the lab CA and LDAPS on `DC01`, used by the Okta agent), `docs/20` (detection engineering on `SIEM01`), `scripts/ad/New-OktaPilotUsers.ps1` (the pilot population).

---

## 1. Why the SIEM should not keep its own users

A SIEM holds the most sensitive view of the estate: every alert, every log, every host. If it keeps its own user list, someone has to remember to create, change and remove accounts there by hand, and a departed analyst can keep reading security data after leaving. With single sign-on, access to the SIEM follows the person's record: their job title in AD decides their role, multi-factor authentication is enforced in one place, and disabling them in AD ends their access.

## 2. Design decisions

| Decision | Chosen | Why |
|---|---|---|
| Protocol | **SAML 2.0**, Okta as identity provider | The protocol the Wazuh dashboard supports for enterprise SSO, and the one most security tools use |
| Login options | **Both** single sign-on and the built-in username/password | SSO for everyone day to day; the built-in `admin` account stays as a **break-glass** if Okta or SAML ever fails |
| Default prompt | **SAML challenges**, basic authentication stays enabled but silent | People are sent to Okta; the local login is still there for emergencies |
| Roles source | The assertion attribute **`Roles`**, holding the person's `APP-Wazuh-` groups | One attribute, agreed with the identity provider, carrying only this tool's roles |
| Analysts | **Read-only** (`readall`, `kibana_user`) | Least privilege: viewing alerts needs no write access |
| Detection engineers | Read-only for now | Editing rules and decoders needs a custom role, built deliberately later |
| Platform administrators | **`all_access`** | Full control of the SIEM |
| Mapping changes | **In the file, loaded with `securityadmin`** | One source of truth; and the most privileged mapping refuses changes from the interface anyway (section 5) |

## 3. Two permission layers

Wazuh has two separate permission systems, and single sign-on has to be mapped in both:

| Layer | Decides | Configured in |
|---|---|---|
| **Indexer** (OpenSearch security plugin) | Which **data** a person can read or change: alert, archive and other indices | `config.yml` (how people authenticate) and `roles_mapping.yml` (who gets which role), loaded with `securityadmin` |
| **Wazuh server** (Wazuh API RBAC) | Which **Wazuh features** a person can use: agents, rules, decoders, configuration | Server management, Security, Roles mapping |

This chapter completes the indexer layer. The server layer is the next step (section 9).

## 4. The indexer: a SAML authentication domain

`config.yml` lists the ways the indexer accepts a sign-in, each as an *authentication domain*. The shipped file contains a menu of them (Kerberos, LDAP, JWT, proxy, client certificate), all disabled except **basic internal authentication**, the username and password checked against Wazuh's own user list.

Two changes were made, after backing up the whole security configuration folder:

1. **Basic internal authentication** moved to `order: 0` and `challenge: false`: still accepted, but no longer the method that prompts an unauthenticated visitor.
2. A new **SAML** authentication domain, the one that now prompts (`challenge: true`):

```yaml
      saml_auth_domain:
        http_enabled: true
        transport_enabled: false
        order: 1
        http_authenticator:
          type: saml
          challenge: true
          config:
            idp:
              metadata_url: https://<okta-org>.okta.com/app/<app-id>/sso/saml/metadata
              entity_id: http://www.okta.com/<app-id>
            sp:
              entity_id: wazuh-saml
            kibana_url: https://192.168.20.2
            roles_key: Roles
            exchange_key: '<64 random hex characters>'
        authentication_backend:
          type: noop
```

| Setting | Must match | Meaning |
|---|---|---|
| `idp.metadata_url` | The Okta application's metadata URL | Where the indexer fetches Okta's sign-in address and **signing certificate**, and picks up a rotated certificate automatically |
| `idp.entity_id` | Okta's issuer for this application | Assertions must come from this issuer |
| `sp.entity_id` | The application's Audience URI in Okta | Assertions must be addressed to this name |
| `kibana_url` | The host part of the ACS URL | The dashboard's own address |
| `roles_key` | The group attribute statement's name in Okta | The attribute that carries the person's roles |
| `exchange_key` | Nothing outside `SIEM01` | Signs the token the dashboard and indexer pass between themselves after the assertion is checked. Generated with `openssl rand -hex 32` directly into the file, never displayed |
| `authentication_backend: noop` | | Trust the signed assertion; look the person up nowhere else |

The file was checked as valid YAML before loading, then loaded into the security index with `securityadmin`, which authenticates with the **admin certificate** rather than a password:

```bash
sudo JAVA_HOME=/usr/share/wazuh-indexer/jdk/ bash /usr/share/wazuh-indexer/plugins/opensearch-security/tools/securityadmin.sh \
  -f /etc/wazuh-indexer/opensearch-security/config.yml -t config -icl -nhnv \
  -key /etc/wazuh-indexer/certs/admin-key.pem -cert /etc/wazuh-indexer/certs/admin.pem \
  -cacert /etc/wazuh-indexer/certs/root-ca.pem -h 127.0.0.1
```

![securityadmin loading the SAML configuration](../images/siem/siem-32-securityadmin-saml-config-loaded.png)
*Figure 24.1: `securityadmin` connects as the admin certificate's subject, finds the cluster green, and replaces only the `config` part of the security configuration: "Done with success".*

## 5. Role mapping, and the reserved role

The first attempt to map the administrators' group to `all_access` was made in the dashboard (Indexer management, Security, Roles) and was refused with **Forbidden**. In Wazuh's mapping file, `all_access` and `readall` are marked `reserved: true`: their mappings cannot be changed through the interface or the REST API by any user, `admin` included. Only the holder of the admin certificate can change them, through `securityadmin`. The most powerful role in the SIEM is protected that way on purpose.

So every mapping lives in `roles_mapping.yml`, which also keeps one source of truth (a later `securityadmin` load of the file would otherwise overwrite any mapping made in the interface):

| Role | Backend roles added (Okta groups) |
|---|---|
| `all_access` | `APP-Wazuh-PlatformAdmin` |
| `readall` | `APP-Wazuh-Analyst-T1`, `-T2`, `-T3`, `APP-Wazuh-DetectionEngineer` |
| `kibana_user` | `APP-Wazuh-Analyst-T1`, `-T2`, `-T3`, `APP-Wazuh-DetectionEngineer` |

A *backend role* is the indexer's name for a role asserted by the identity provider: the values inside `Roles` on the assertion. The file was validated and loaded the same way with `-t rolesmapping`, which replaces only the mappings.

## 6. The dashboard: single sign-on with a break-glass

The dashboard's settings file had no authentication type set. Three settings were appended:

```yaml
opensearch_security.auth.multiple_auth_enabled: true
opensearch_security.auth.type: ["basicauth", "saml"]
server.xsrf.allowlist: ["/_opendistro/_security/saml/acs", "/_opendistro/_security/saml/logout", "/_opendistro/_security/saml/acs/idpinitiated"]
```

The first two make the login page offer both methods. The third lets Okta **post** the assertion to the dashboard's SAML endpoints, which cross-site request protection would otherwise block.

![The dashboard login page with both methods](../images/siem/siem-31-dashboard-login-sso-and-break-glass.png)
*Figure 24.2: After the restart, the login page offers the built-in username and password (the break-glass administrator) above **Log in with single sign-on**.*

## 7. Proof

An analyst persona, Ama Mensah (AD title SOC Analyst I), chose single sign-on, was sent to Okta, signed in with her AD password and Okta Verify, and was returned to the dashboard signed in as `ama.mensah@biirabank.com`.

![The analyst's roles and backend role](../images/siem/siem-33-saml-user-roles-and-backend-role.png)
*Figure 24.3: The dashboard's "View roles and identities" for the analyst: backend role `APP-Wazuh-Analyst-T1`, taken from the `Roles` attribute in Okta's assertion, and the roles mapped to it, `readall` and `kibana_user` (plus `own_index`, which every signed-in user receives by default). The whole chain is visible: AD title, Okta group, assertion attribute, backend role, native role.*

**A lesson on the way.** The first completed sign-in was rejected by the dashboard with HTTP 400, "Invalid requestId". That sign-in page had been left open overnight: the dashboard had sent the request ten hours earlier, the short-lived session cookie holding its request ID had expired, and the answer was rejected as unsolicited. It is replay protection working: an assertion is accepted only as the answer to a request this browser session made. A fresh sign-in succeeded at once.

## 8. The Okta AD agent on DC01

The Okta AD agent that imports the pilot users and checks their passwords runs on `DC01`:

| Property | Value |
|---|---|
| Service | Okta Active Directory Service (plus an update service that runs only when an update arrives) |
| Runs as | `CORP\OktaService`, an ordinary domain account |
| To Active Directory | LDAPS, port 636, with the certificate from `CA01` (`docs/22`) |
| To Okta | Outbound HTTPS only; no inbound rule |

A domain controller was chosen over `CA01`, the only other Windows server, because adding an identity synchroniser to the certificate authority would enlarge the one machine that should stay untouched. The agent can check every user's password, so its host is Tier 0 wherever it runs; a larger estate would run two dedicated member servers for redundancy.

The installer's evidence trail was worth reading. After a first failed attempt, later installs silently skipped choosing the service account and never created the agent's service: a leftover program file had made the installer take its **upgrade** path. Its log recorded the decision (`OktaUpgradeFromModernAgent` set to 1 because an existing `OktaAgentService.exe` was found). Moving the leftover folders aside, with their logs kept, gave a clean install. A sign-in app installed briefly on `DC01` while registering the agent was removed again; the registration code is approved from an administrator's own device instead (identity repository, `docs/04` section 5).

## 9. Next steps

1. **The Wazuh server layer**: map `APP-Wazuh-PlatformAdmin` to the Wazuh `administrator` role and the analyst groups to `readonly`, so signed-in analysts see agents and their alerts.
2. **Tests**: the platform administrator's full access, the contractor (no role group) refused, the mover's role changing after a title change in AD, and the leaver losing access after being disabled in AD.
3. **A custom role for detection engineers**: read alerts, and edit rules and decoders, nothing more.
4. **Okta's System Log into Wazuh**, with detections for administrative changes in Okta and repeated failed sign-ins.

## 10. Control mapping

| Control | How this chapter meets it |
|---|---|
| NIST SP 800-53 AC-2 (Account management) | No local analyst accounts; SIEM access follows the person's AD record through Okta |
| AC-3 (Access enforcement), AC-6 (Least privilege) | Analysts receive read-only roles; full access only through the administrators' group |
| AC-6(1) (Authorize access to security functions) | The `all_access` mapping is reserved and changeable only with the admin certificate |
| IA-2(1) (Multi-factor authentication) | MFA is enforced at Okta for every SSO sign-in |
| IA-8 / SC-23 (Session authenticity) | Assertions are signed, addressed to this service and accepted only in answer to this session's request |
| CP-2 contingency | A break-glass local administrator remains available if the identity provider fails |
