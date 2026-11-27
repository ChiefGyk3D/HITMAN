# GitHub App token broker: design note and threat model

Status: draft 1, 2026-11-24. Issue: ChiefGyk3D/Reach-Around#852. Closes the design half of
open question Q2 in `threat-model.md` (gate G-B needs this note PLUS its adversarial review,
Round 1b). Nothing here is implemented, probed or run. Every fixture is a plan.

Method: pack-threat-model deliverable shape; parsing and client rules from
pack-python-untrusted-input. Parent model: `docs/threat-model.md` (threats T2, T3, T4, T18,
credential inventory C2 and C3, gates G-A to G-E, question Q2, Daybreak R1 F4).

## 0. Labels and sources

Every factual claim carries `[V:Sn]` (VERIFIED: read from source Sn on 2026-11-24) or `[I]`
(INFERRED: reasoned or remembered, still needs a check). A claim with no label is a defect.
Section 14 counts them.

| Id | Source (fetched 2026-11-24) |
|---|---|
| S1 | https://docs.github.com/en/rest/apps/apps?apiVersion=2022-11-28 (create installation token, suspend, unsuspend, delete installation) |
| S2 | https://docs.github.com/en/rest/apps/installations?apiVersion=2022-11-28 (revoke an installation access token) |
| S3 | https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-json-web-token-jwt-for-a-github-app |
| S4 | https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-an-installation-access-token-for-a-github-app |
| S5 | https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api |
| S6 | https://docs.github.com/en/rest/overview/permissions-required-for-github-apps |
| S7 | https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/managing-private-keys-for-github-apps |
| S8 | https://docs.github.com/en/issues/planning-and-tracking-with-projects/automating-your-project/using-the-api-to-manage-projects and https://docs.github.com/en/rest/projects/projects?apiVersion=2022-11-28 |
| S9 | https://docs.github.com/en/rest/actions/self-hosted-runners?apiVersion=2022-11-28 (fetched 2026-11-27) |

Placeholders: `<BROKER_HOST>`, `<BROKER_USER>`, `<OWNER_USER>`, `<MINT_USER>`, `<AGENT_USER>`,
`<CONNECTOR>`, `<APP_ID>`, `<CLIENT_ID>`, `<INSTALLATION_ID>`, `<OWNER>`, `<REPO>`. No real
hostname, address, key or identifier appears here.

## 1. Verified GitHub facts the design rests on

| Fact | Label |
|---|---|
| `POST /app/installations/{installation_id}/access_tokens` creates an installation token; it must be called with an App JWT | [V:S1] |
| The token expires one hour after creation; an expired token returns 401 | [V:S1][V:S4] |
| Body parameters are exactly `repositories` (names), `repository_ids` (integers) and `permissions` (object). There is NO parameter to choose a shorter lifetime, a branch, a path or an expiry | [V:S1] |
| Without `repositories` or `repository_ids` the token covers every repository the installation can reach; without `permissions` it carries every permission granted to the App | [V:S1] |
| The token cannot get a repository the installation lacks, nor a permission the App lacks. Up to 500 repositories can be listed | [V:S1] |
| App JWT: signed RS256; claims `iat` (recommended 60 seconds in the past), `exp` (at most 10 minutes ahead), `iss` (client ID recommended, app ID accepted); header `alg` is RS256 | [V:S3] |
| `permissions` keys include `metadata`, `contents`, `pull_requests`, `issues`, `checks`, `actions`, `statuses`, `workflows`, `administration` (read or write), plus others | [V:S1] |
| `DELETE /installation/token` revokes the installation token used to call it; 204 on success | [V:S2] |
| Suspend and unsuspend endpoints exist (JWT); a suspended App is blocked from the account's resources. `DELETE /app/installations/{id}` uninstalls (JWT) | [V:S1] |
| Installation tokens: primary limit minimum 5,000 requests per hour per installation (15,000 on an Enterprise Cloud organization) | [V:S5] |
| Secondary limits: at most 100 concurrent requests (REST and GraphQL together), 900 points per minute per REST endpoint, 2,000 per minute for GraphQL | [V:S5] |
| App private keys do not expire; they must be revoked by hand. A key can be deleted only after a second key exists. GitHub advises a key vault, sign-only, and calls an environment variable weaker | [V:S7] |
| The permissions reference lists a Projects permission only under ORGANIZATION permissions; the list has no user-level Projects permission | [V:S6] |
| The REST "List projects for user" endpoint does not work with installation tokens. The GraphQL Projects guide says an installation token can be used and notes some mutations need extra permissions | [V:S8] |
| Therefore an installation token cannot write a USER-owned Projects (v2) board | [I] (inferred from the absent user-level permission and the REST statement; the GraphQL page is ambiguous, so confirm with a throwaway user board in Phase 4) |
| Installation tokens cannot be limited to chosen branches | [I] (no such body parameter in the endpoint list, S1; branch protection is the only branch control) |
| Suspending the installation also kills outstanding installation tokens | [I] (S1 says the app's API access is blocked; confirm timing in the Phase 6 drill) |
| The broker should read the `X-GitHub-Request-Id` response header for the audit log | [I] |

Consequence for the board: the App cannot move cards on the owner's user-owned board
(INFERRED above). Card moves stay with the owner's and the lead's own credentials. The
broker never grants a Projects permission, so this is a non-goal, not a gap.

## 2. Goals and non-goals

Goals:

1. G1. The GitHub App private key (C3) never exists on the agent box (decision D5).
2. G2. Every installation token the box receives is narrowed by a SERVER-SIDE decision that
   the agent cannot influence (Daybreak R1 F4: a caller-chosen scope defeats narrowing).
3. G3. A token is minted only for a job the owner or lead approved (T18), once, before expiry.
4. G4. Every mint, refusal and revocation is logged without secrets.
5. G5. The owner can stop all minting in under one minute and kill the App in under five.
6. G6. The broker fails closed, and is small enough to read in one sitting (target under
   600 lines of Python, standard library plus one JWT-signing dependency, pinned).

Non-goals:

- N1. Making the agent trustworthy. The broker limits what a compromised agent can obtain.
- N2. Stopping a malicious change inside an approved grant (T2, human review stays).
- N3. Moving cards on the owner's user-owned board (Section 1).
- N4. Serving other agents or other users. One owner, one App, one box.
- N5. A multi-tenant or internet-facing service.
- N6. Replacing the T12 pre-run tree check, the T5 network layer or the T1 login controls.
- N7. Creating the App or installing it. That waits for gate G-B (Section 12).

## 3. Components and trust boundaries

```
 owner/lead (human)                  <BROKER_HOST>                          box (untrusted)
 ------------------      +---------------------------------+      +---------------------------+
 grant CLI (TTY)  -----> | grant store (read by daemon)    |      | <AGENT_USER>: the agent   |
                         | broker daemon (<BROKER_USER>)   |      | <MINT_USER>: job launcher |
                         |   App key (memory only)         |      |   (root-owned script)     |
                         |   ledger + audit log (append)   |      +---------------------------+
                         +---------------+-----------------+                  ^
                                         | HTTPS to api.github.com            | token file, tmpfs,
                                         v                                    | one job, ssh from main
                                      GitHub                                  | (push mode, Section 6)
```

| Id | Boundary | Crossing | Trust change |
|---|---|---|---|
| BB1 | Owner to grant store | Interactive CLI on `<BROKER_HOST>`; TTY required | Human authorization becomes a record. The ONLY writer of approvals |
| BB2 | Box to broker | Push mode: none (the broker has no listener for the box). Pull mode: one request shape, Section 6 | Untrusted caller to the authorization decision |
| BB3 | Broker to GitHub | HTTPS to `api.github.com` only, no redirects followed | App key signs; response contains a bearer token |
| BB4 | Broker to box (token delivery) | `<BROKER_HOST>` initiates ssh to `<CONNECTOR>` path (B5 direction preserved); the token is written to one tmpfs file | Bearer token enters the box for one job |
| BB5 | Secret manager to broker | Read of the App key at daemon start | The key leaves storage and exists in broker memory |
| BB6 | Issue text to approver display | GitHub issue title and body shown to the owner | Untrusted text reaches a human decision |

Assets: A4 App private key (Critical), the grant store (High: whoever writes it chooses
scopes), the audit log (Medium: evidence), A3 minted tokens (High, one hour), owner time.
Actors: X1 prompt injection through issue text, X3 the agent beyond its brief, X4 compromised
runner container, X5 VLAN neighbor, X8 holder of a leaked credential, X7 the owner by mistake.
All as in `threat-model.md` Section 3.

## 4. Server-side job grant model

A grant is a record the OWNER creates before a job. It is the only source of scope. The
request side never says what it wants.

### 4.1 Record

| Field | Rule |
|---|---|
| `grant_id` | 128 random bits from `secrets`, hex. Never derived from the issue number |
| `repo_id` and `repo_full_name` | Numeric repository ID is authoritative (a rename or transfer must not redirect a grant); the name is for humans and is re-checked at mint |
| `issue_number` and `issue_hash` | SHA-256 over canonical JSON of title, body and the sorted label names, as fetched by the approver tool itself from GitHub (never pasted by a person or supplied by the agent) |
| `base_sha` | Full 40-hex commit the approver saw at the tip of the base branch. The job launcher checks out exactly this; the T12 tree check uses it |
| `actions` | Non-empty set drawn from a CLOSED enum in broker code (Section 4.2) |
| `budget` | `max_usd`, `wall_seconds`, `max_mints` (always 1 in v1). The broker records them and forwards them to the launcher; the launcher and the CLI flags enforce them (T10) |
| `not_before`, `expires_at` | Absolute UTC times. Maximum validity from approval to redemption: 2 hours, a constant in code, not in config |
| `state` | `approved`, `redeeming`, `redeemed`, `revoked`, `expired`. Transitions Section 4.4 |
| `approved_by`, `approved_at` | Name of the approving human identity and the time |
| `tool_version` | Of the approver CLI, for forensics |

Unknown fields make the record invalid. A record that fails validation is treated as absent.

### 4.2 Actions map to permissions, in code

The mapping is a constant in the broker source, not in a file the grant or the agent can reach:

| Action | `permissions` sent to GitHub |
|---|---|
| `push_branch` | `metadata: read`, `contents: write` |
| `open_pr` | `metadata: read`, `pull_requests: write` |
| `comment_issue` | `metadata: read`, `issues: write` |
| `read_ci` | `metadata: read`, `checks: read`, `actions: read`, `statuses: read` |
| `read_repo` | `metadata: read`, `contents: read` (also implied by `push_branch`) |

The permission set is the UNION over the grant's actions, taking the higher level per key.
The ceiling is the set above. `workflows`, `administration`, `actions: write`, `secrets`,
`environments`, `pull_requests` on other repositories, every `organization_*` key and every
key not in the table are NOT representable. A `repo_id` outside the broker policy list
(Section 4.5) is refused even if a grant names it.

The Bladerunner pool App is a separate App with a separate installation and credentials. Its
runner profile needs `administration: write` to create repository just-in-time runner
configurations and `actions: read` for runner read operations [V:S9]. It has no Contents or
Pull requests write permission, is installed only on selected private repositories, and is
never used by this agent box broker. Its higher runner-specific ceiling does not weaken this
broker's ceiling.

### 4.3 Who may create a grant

- ONLY the owner or the lead acting under the owner's explicit message, through the grant
  CLI on `<BROKER_HOST>`, run as `<OWNER_USER>` from an interactive terminal. The CLI refuses
  without a TTY, checks that its parent is a login session of `<OWNER_USER>`, and refuses stdin that is not the keyboard
  for the confirmation prompt. [I] (TTY and parent checks are best effort; they stop an
  accident and a naive script, not a determined local attacker. The real control is that the
  agent and the box have no account, no key and no network path to `<BROKER_HOST>`'s grant CLI.)
- NEVER the GitHub App: the App has no token path into the grant store, and a "ready" label,
  a card move or a comment is not a grant (T18).
- NEVER the agent, the runner, `<MINT_USER>` or any process on the box. The broker daemon
  holds read access to the store plus write access to its OWN ledger only (4.4); the daemon
  cannot create a grant either.
- The CLI fetches the issue and the base SHA ITSELF using the owner's own credential, prints
  the title and body with control characters, bidirectional overrides and zero-width
  characters stripped or escaped (BB6, BT14), shows the hash, repo, SHA, actions and budget,
  and requires the owner to type the first 8 hex characters of the hash to confirm. Bulk
  approval is not offered (T18 residual).

### 4.4 State machine and single use

```
approved --redeem begins--> redeeming --token written to launcher--> redeemed
   |                            |
   | expires_at passes          | crash, GitHub error, delivery failure
   v                            v
expired                      revoked (dead; owner must approve a NEW grant)
```

- Redemption is one atomic compare-and-set on the ledger: `approved -> redeeming`, committed
  and fsynced BEFORE any GitHub call. A second request for the same `grant_id` finds a state
  other than `approved` and is refused. There is no `redeeming -> approved` edge.
- `redeeming` that never finishes (crash) stays dead. This is deliberate: a mint with an
  unknown outcome is never replayed (pack rule: non-idempotent calls are not retried after an
  ambiguous outcome). The cost is one owner re-approval.
- The ledger is a SQLite file in WAL mode, opened by the daemon only, with `BEGIN IMMEDIATE`
  transactions; the grant store is a separate file the daemon opens read-only. [I] (SQLite
  behavior on the chosen filesystem is not read; the Phase 2 concurrency fixture tests it.)

### 4.5 Maximum policy (defense in depth)

A root-or-`<OWNER_USER>`-owned policy file, read at daemon start, lists the repository IDs the
broker may EVER mint for and a per-hour mint cap. It can only narrow what the code ceiling
(4.2) allows. The App registration is a third wall: register the App with only the permission
keys in 4.2 and install it on SELECTED repositories only, so a broker bug still cannot reach
`workflows` or `administration` (GitHub gives no token a permission the App lacks [V:S1]).
Adding a permission to a registered App later needs the installation owner's acceptance [I].

## 5. Request and response shapes

Push mode (pilot, recommended, Section 6) has no box-to-broker request. The launcher runs ON
`<BROKER_HOST>` for the redemption step:

```
broker redeem --grant-id <hex32> --deliver <CONNECTOR_JOB_SLOT>
```

Pull mode (later, for unattended jobs; blocked by G-A until a dedicated seat or API credential
exists) uses ONE request shape. Wire format: UTF-8 JSON, one object, at most 512 bytes,
duplicate keys rejected, nesting depth 1, exact types, read with a hard byte cap.

Request:

```
{"v": 1, "grant_id": "<32 hex>", "nonce": "<32 hex>", "ts": <integer seconds>}
```

Rules, each with a rejecting fixture: exactly these four keys and no others (any extra key,
including `repositories`, `repository_ids` or `permissions`, is a hard error and is logged,
never forwarded: this is the R1 F4 control); `grant_id` and `nonce` match `^[0-9a-f]{32}$`;
`ts` within 30 seconds of the broker clock; types checked with `type(x) is str` or `int`
(not `isinstance`, not `bool`); the whole body decoded with `object_pairs_hook` that raises on
a repeated key; any `RecursionError`, `UnicodeDecodeError` or `ValueError` maps to one
`BrokerRequestError`.

Response (success):

```
{"v": 1, "token": "<opaque>", "expires_at": "<ISO 8601 UTC from GitHub>",
 "repo": "<OWNER>/<REPO>", "permissions": {"contents": "write", "metadata": "read"}}
```

The `repo` and `permissions` echo what GitHub RETURNED, not what was requested, and the
launcher compares them with the grant before it writes the token anywhere (a mismatch revokes
the token and fails the job). Failure responses carry only `{"v":1,"error":"<code>"}` with
codes `denied`, `expired`, `consumed`, `bad_request`, `unavailable`. No detail text, no
echo of caller input, no distinction between "no such grant" and "wrong state" on the wire
(the log has the detail) so a caller cannot enumerate grants. The token is never logged,
never in an exception message, never in argv or the environment.

Broker to GitHub: `POST /app/installations/<INSTALLATION_ID>/access_tokens` with
`Authorization: Bearer <JWT>` and a body built ONLY from the grant: `repository_ids:
[<repo_id>]` and the `permissions` object from 4.2 [V:S1]. The HTTP client refuses every
redirect (the default `urllib` opener forwards `Authorization` to the redirect target), has
connect and read timeouts, caps the response at 64 KiB, and never retries this POST.

JWT: RS256; `iat` = now minus 60 s, `exp` = now plus 60 s (well inside the 10 minute maximum),
`iss` = `<CLIENT_ID>` [V:S3]. One JWT per mint, held in memory, never written, discarded after
use. The 60 second `exp` limits what a leaked JWT can do, but a leaked JWT still mints any
scope the App has, so it is treated like the key (BT5).

## 6. Authentication of the box to the broker; replay and impersonation

Two modes. The pilot uses push mode only.

### 6.1 Push mode (recommended for the pilot)

The box never calls the broker. The owner approves a grant on `<BROKER_HOST>`; the owner or
the lead starts the job from `<BROKER_HOST>`; the broker redeems the grant, then DELIVERS the
token by writing it over ssh (initiated from `<BROKER_HOST>` through `<CONNECTOR>`, the
direction B5 already requires) into a tmpfs file owned `<MINT_USER>`, mode 0400, readable to
the job's service via `LoadCredential=` (T20 pattern), one job slot per grant.

Analysis:

- Impersonation: there is no box-facing listener, so there is nothing to impersonate. The
  only inbound path to `<BROKER_HOST>` is the owner's own ssh.
- Replay: no request exists to replay. The only repeatable object is `grant_id`, protected by
  the single-use state machine (4.4).
- Cost: unattended timers cannot start a job on their own. That matches gate G-A (no
  unattended jobs on the main login). It does not match the later P6 goal; pull mode covers
  that, after its own review.

### 6.2 Pull mode (later)

A job launcher `<MINT_USER>` (root-owned script; the key to the broker is readable by it only)
asks the broker for a grant's token. The channel must be one allowed path through the nftables
filter (T5), so it is a new hole in the box and needs its own approval and review.

Authentication options, recommended first:

1. Pinned mutual TLS: the broker listens on one address and port, requires a client
   certificate issued by a private CA used for this one purpose, whose private half is held by
   `<MINT_USER>` (0400). The broker pins the client certificate fingerprint; nftables allows
   the box to reach only that address and port.
2. A forced-command ssh key held by `<MINT_USER>` whose only command is `redeem`, with
   `from=` and `no-pty` restrictions. This conflicts with B5 ("the box holds no key that logs
   in anywhere") and would need a recorded exception.
3. A shared HMAC secret over a plain port. Rejected: it adds nothing mTLS does not, and the
   secret is one more thing to leak.

Whatever the choice, authentication is DEFENSE IN DEPTH (R1 F4, T4 property 5): a stolen
credential proves "a box asked", never "this job is authorized". Authorization is the grant.

Replay and impersonation analysis for pull mode:

| Attack | Result with the design |
|---|---|
| Replay a captured request | Refused: `grant_id` single use (4.4); `nonce` stored in the ledger for the grant's life; `ts` window 30 s. Response replay is irrelevant (the token is not re-sent) |
| Agent on the box (same host) calls the broker | `<AGENT_USER>` cannot read the mTLS key (0400 `<MINT_USER>`); nftables allows only the launcher path [I] (uid-keyed rules have a known bypass class, T5 R1 F6, so test by packet capture). If the agent DOES get the key, it can only redeem a grant the owner already approved, once, for the scope that grant bound |
| Race: agent redeems before the real launcher | The job's token goes to the agent instead of the launcher. Impact equals the grant's scope for one hour, and the legitimate job fails visibly (logged `consumed`). Accepted as residual (a compromised agent already holds what that job holds) |
| Guess a `grant_id` | 128 bits; the wire gives no oracle (uniform `denied`) |
| Impersonate the broker to the box | The launcher pins the broker certificate; a wrong certificate means no token is accepted and no request body is sent |
| Network neighbor on the shared VLAN (X5) | Sees TLS only. Cannot reach the broker without the pinned client certificate |
| Clock skew | `ts` mismatch refuses; NTP drift beyond 30 s is a fail-closed outage, logged |

## 7. Where the broker runs and how the key is stored

Hard constraints: never on the box (D5); the box has no inbound path to the key store;
availability matters less than confidentiality for a pilot of attended sessions.

| Option | Confidentiality | Integrity | Availability | Cost | Notes |
|---|---|---|---|---|---|
| A. Owner's main machine, key in the secret manager, loaded into broker memory at start | Good: the key is on a host the owner already protects; never on the box; never on disk in the clear | Good: the grant CLI and the daemon are on one trusted host; local ssh only | Poor to fair: broker is up only when the main machine is up. Fits attended pilot sessions; blocks unattended timers (already blocked by G-A) | Zero. Roughly 1 to 2 hours extra setup | Main machine also holds the owner's other credentials, so a compromise of it already loses far more than the App |
| B. Small separate service host (a dedicated low-power machine or a small VM on a segment the box cannot reach) | Better: smaller attack surface, no browser, no daily use | Good | Good: always on | New hardware or VM to buy, patch, back up and watch: owner time about 2 to 3 hours to build plus ongoing patching. Hardware cost not estimated here | Needs its own hardening and its own secret-manager access identity |
| C. Hosted function (a serverless Worker holding the key as a write-only secret) | Fair: key in a vendor platform, hard to read back [I] (write-only secrets assumed, not read) | Fair: grant store and approval flow would need a hosted store too | Best | Free tier likely, [I] not read | Moves the grant store and approval path to the cloud; a different trust story; owner's cloud account becomes the target. Not recommended before A is proven |

Recommendation: A for the pilot, B once unattended jobs (gate G-A cleared) need an always-on
broker. Reason: A costs nothing, matches the attended-only rule (T1), and keeps the key on the
host the owner already guards; B's extra availability has no use until unattended jobs
exist, and its extra patching burden is real. Moving A to B is a config change if the broker
reads its key and policy through the same two interfaces (Section 11, Phase 7).

Key storage, for A:

1. The App key lives in a NEW secret-manager project for the broker, dev environment first
   (owner rule: dev before prd; promotion is its own step), separate from the box's project
   (D4, T8). The box's service token can never read it; a fixture proves it.
2. `<BROKER_USER>` is a dedicated account with no login shell. The daemon fetches the key at
   start with its own service token, holds it only in process memory, sets `RLIMIT_CORE` to 0,
   `PR_SET_DUMPABLE` to 0 (so a same-uid ptrace or core dump cannot read it) and
   `mlock`s nothing it does not need. The key is never written to a file, a unit file, the
   environment of any child, a log or a backup. [I] (secret-manager fetch and process
   hardening calls are stated from general practice, not read for the chosen manager.)
3. Hardening step (Phase 7, optional): import the key into a hardware token that can sign
   RS256 so the key becomes sign-only and unreadable, as GitHub advises ("key vault ...
   sign-only" [V:S7]). Whether the owner's hardware key supports an imported RSA key for
   signing is [I]; verify before relying on it.
4. Two keys exist at any time (one active, one offline spare in the secret manager) so a
   compromised key can be deleted at once [V:S7: deleting the only key requires a new one
   first].
5. The key is rotated at least every 90 days, and at once on any suspicion. Keys never expire
   by themselves [V:S7], so the rotation date is an owner calendar item and a health-check
   line, not a GitHub feature.

## 8. Audit log (no secrets)

Append-only JSON Lines at `<BROKER_HOME>/audit.jsonl`, owned by `<BROKER_USER>`, 0600, written
under `flock`, one `fsync` per record, rotated by size with the chain carried across files.

Record fields: `seq` (monotonic integer), `ts`, `event` (`grant_created`, `redeem_begin`,
`mint_ok`, `mint_refused`, `deliver_ok`, `deliver_fail`, `token_revoked`, `kill_switch`,
`policy_loaded`, `startup`, `shutdown`), `grant_id`, `repo_id`, `permissions` (as sent),
`granted_permissions` (as returned), `github_status`, `github_request_id`, `token_expires_at`,
`refusal_code` and `prev_hash` (SHA-256 of the previous line) plus `hash` of this line.

Never in a record: the token, any prefix, suffix, hash or length of it; the JWT; the key or
its fingerprint beyond the one GitHub shows; issue body text; caller-supplied strings except
after regex validation (hex ids only). Anything from the wire is written through
`json.dumps` of validated fields, never concatenated, so a caller cannot forge or inject a
line. A log writer unit test feeds hostile bytes and checks that the line count rises by one.

Honesty: the chain is tamper-EVIDENT, not tamper-proof. A holder of `<BROKER_USER>` can
rewrite the whole file and its head. Mitigation: once a day the head hash and `seq` are copied
into the owner's daily digest or note on a different host; a mismatch at the next check is a
finding. [I] (the digest channel is fixed by D-B3, Section 14; its availability on the owner's side is not checked.)

## 9. Revocation and kill switch

| Layer | Action | What it stops | Time | Backing |
|---|---|---|---|---|
| L0 per token | `DELETE /installation/token` with the token itself | That one token | Seconds | [V:S2]. The launcher runs it at job end and on any failure, on `<BROKER_HOST>` |
| L1 freeze | `broker freeze` writes `<BROKER_HOME>/FROZEN` (0600) and signals the daemon; the daemon checks the file on EVERY redeem | All new mints | Under 10 s | Local; no GitHub call needed, so it works when GitHub or the network is down |
| L2 suspend | Suspend the installation (JWT endpoint, or the App settings page) | All App API access for the account | About 1 minute | [V:S1] endpoint; effect on tokens already issued [I] (drill in Phase 6) |
| L3 key | Delete the compromised key in the App settings after the spare is active | Any JWT signed with that key | About 5 minutes | [V:S7] |
| L4 uninstall | Delete the installation (JWT endpoint or settings) | Everything on that account | Minutes | [V:S1] |

Order for a suspected leak of a token only: L1, L0 if the token is known, L2 until clear.
Suspected broker host or key compromise: L2 and L3 from a DIFFERENT machine first (the owner's
browser session), then L1. The runbook goes in `REVOKE.md` next to the T1 steps and is
rehearsed with timing in Phase 6 (an exit criterion, as T1 requires). Grants issued before a
freeze stay `approved` but cannot redeem; `broker revoke-all` marks every open grant
`revoked`.

## 10. Failure behavior (fail closed)

| Condition | Behavior |
|---|---|
| Secret manager unreachable or key missing at start | Daemon refuses to start (exit non-zero); no degraded mode |
| Key present but wrong (JWT rejected by GitHub with 401) | Mint refused, `unavailable`, logged; no retry loop |
| Policy file missing, unparseable, duplicate-keyed, or too large | Start refused; a reload that fails keeps the old policy and logs it. A reload that WIDENS needs a restart |
| Audit log not writable or fsync fails | Mint refused (no unlogged mint is ever possible) |
| Ledger write fails before the GitHub call | Mint refused, nothing sent |
| GitHub timeout, 5xx or connection loss during the mint | State stays `redeeming`, grant is dead, no replay; if a token body was received and then delivery fails, the token is revoked at once (L0); the outcome is logged as unknown |
| GitHub returns scope different from the grant (extra repos or permissions) | Token revoked at once, grant dead, `mint_refused` logged with the diff |
| Rate limited (403 or 429 with `Retry-After`) | Refuse with `unavailable`; the CLI shows the wait. `Retry-After` is parsed defensively (reject `nan`, `inf`, negative, over 1 hour); no sleep loop in the daemon |
| Clock skew over 30 s | Refuse; JWT never signed with a bad clock |
| Issue hash mismatch at redeem, base SHA gone, repo ID or name changed | Refuse, grant `revoked`, logged |
| `FROZEN` present, kill switch used | Refuse every redeem |
| Anything unscannable, any unhandled exception | Refuse. Top-level handler maps every exception to the single error code and logs the exception TYPE only (never `str()` of foreign objects) |

## 11. Ranked threat model

Rank: impact first, then prerequisite (the pack rule). "Fixture" lists revert-provable tests:
each is run with the mitigation reverted in a scratch copy, must go red, then restored.

| Rank | Id | Abuse case | Impact | Prerequisite |
|---|---|---|---|---|
| 1 | BT1 | Caller-chosen scope: a compromised agent sends `repositories` or `permissions` and the broker forwards them (R1 F4) | Critical | low |
| 2 | BT2 | Agent or App creates or edits a grant, or marks a card "ready" and that starts a job (T18) | Critical | low |
| 3 | BT3 | Theft of the App key from `<BROKER_HOST>` (disk, memory, backup, logs, ptrace) | Critical | high |
| 4 | BT4 | Issue edited after approval (TOCTOU) so the job runs different instructions | High | none (public repo) |
| 5 | BT5 | Leaked JWT or token used out of band | High | low |
| 6 | BT6 | Replay or double redemption of a grant | High | low |
| 7 | BT7 | Approved scope abused inside the grant: push to any branch, tags, releases (token cannot be branch-limited) | High | low |
| 8 | BT8 | Hostile input to the request parser (duplicate keys, depth, size, subclass objects) | Medium | low |
| 9 | BT9 | Secrets or injected lines in logs, tamper of the log | Medium | low |
| 10 | BT10 | Confused deputy: control characters or look-alike text in the issue shown to the approver | Medium | none |
| 11 | BT11 | Redirect carries the JWT or token to another host; ambiguous mint outcome replayed | Medium | high |
| 12 | BT12 | Installation rate-limit exhaustion (denial of service) | Low | low |
| 13 | BT13 | Broker host or secret manager outage blocks all work | Low | none |

### BT1. Caller-chosen scope (Critical)

- Mitigation: the request schema has four fixed keys (Section 5) and the mint body is built
  only from the grant (4.1, 4.2). Extra keys are a hard error. There is no code path from a
  request field to the GitHub body.
- Fixtures (R): F-B1a: request with `repositories` added: refused, log shows `bad_request`,
  and the fake GitHub server (Section 12) saw ZERO requests. F-B1b: `permissions` added,
  `repository_ids` added, an unknown key, a nested object: each refused. F-B1c (negative):
  the exact four-key request for an approved grant mints and the fake server saw exactly the
  grant's `repository_ids` and permissions. Revert proof: change the builder to merge request
  fields over the grant; F-B1a and F-B1b must go red.
- Residual: none for this path. The broker's own bug is covered by the App registration and
  the ceiling (4.2, 4.5).

### BT2. Forged approval (Critical)

- Mitigation: the grant store is writable only by the CLI run as `<OWNER_USER>`; the daemon
  opens it read-only; the box and the App have no path to `<BROKER_HOST>`'s store (push mode
  has no listener at all). State-changing CLI commands need a TTY and a typed confirmation
  (4.3). The ready label and card state are never read by the broker.
- Fixtures (R): F-B2a: run the grant CLI with stdin not a TTY: refused. F-B2b: as
  `<BROKER_USER>` and as a stand-in unprivileged user, open the grant store for write:
  permission denied. F-B2c: a record added to the store by a different uid (planted file)
  fails the owner-uid and mode check at load and is treated as absent. F-B2d (negative): the
  owner path creates a grant that redeems. Revert proof: remove the uid and mode check in the
  loader; F-B2c must go red.
- Residual: a compromised `<OWNER_USER>` on `<BROKER_HOST>` approves anything. Accepted; that
  host is already the owner's root of trust (Section 7).

### BT3. App key theft (Critical)

- Mitigation: Section 7 (memory only, no core, non-dumpable, dedicated user, never in env or
  argv, two keys, 90 day rotation, optional sign-only hardware key), plus the `box-deny`
  private-key header rule on the box (C3), plus no backup of the broker process or swap
  (`mlock` or encrypted swap [I]).
- Fixtures (R): F-B3a: start the daemon with a disposable test key; then grep the
  daemon's `/proc/<pid>/environ`, `cmdline`, the audit log, the journal for the unit, every
  file under `<BROKER_HOME>` and the state directory for the key's PEM header and the base64
  body; expected zero hits. F-B3b: planted copy of the PEM in `<BROKER_HOME>` must make the
  check go red (negative case proving the scan bites). F-B3c: `ptrace` attach from another uid
  and `gcore` as `<BROKER_USER>` fail or yield a core without the key (dumpable off). Revert
  proof: pass the key through `Environment=` in a scratch unit; F-B3a goes red.
- Residual: root on `<BROKER_HOST>` reads process memory. Reopen on any local privilege
  escalation advisory for the host, or if the hardware-token option is adopted (then lowered).

### BT4. Issue edited after approval (High)

- Mitigation: `issue_hash` bound in the grant and re-fetched and recomputed at redeem by the
  broker with a throwaway read-only token it mints for the check (`issues: read`,
  `contents: read`, `metadata: read`, one repository, revoked right after); `base_sha` must
  still exist in the repository; the root launcher on the box repeats the hash check (T18).
- Fixtures (R): F-B4a: edit the fake issue by one character after approval: redeem refused,
  no job token minted, check token revoked (fake server sees the DELETE). F-B4b: change only a
  label in the hash set: refused. F-B4c: change a comment (not in the hash): redeem succeeds
  (documents the boundary; comments are NOT approved text, so the job instructions must not
  read them, noted in the launcher contract). F-B4d: repo renamed (same ID): succeeds with a
  logged name change; repo ID changed: refused. Revert proof: skip the hash compare; F-B4a
  and F-B4b go red.
- Residual: the hash covers title, body, labels; instructions placed in comments are outside
  it. The launcher passes ONLY the hashed text to the agent as the task.

### BT5. Leaked JWT or token (High)

- Mitigation: JWT lives 60 s in memory; the token file is tmpfs, 0400 `<MINT_USER>`, delivered
  through `LoadCredential=`, deleted and the token revoked (L0) at job end; the log never
  holds either; the scanner flags token shapes outside the job directory (C2 row).
- Fixtures (R): F-B5a: after a job, the token is rejected by the fake server (revoked) and the
  tmpfs file is gone. F-B5b: kill the job with SIGKILL: a timer-driven reaper revokes within
  the stated bound and removes the file. F-B5c: JWT claims: `exp - iat` is at most 120 s and
  `alg` is RS256 (decode the signed test JWT). Revert proof: remove the revoke call; F-B5a and
  F-B5b go red.
- Residual: up to one hour of use between a leak and the revoke if the revoke itself fails;
  the L0/L1/L2 steps cover it.

### BT6. Replay and double redemption (High)

- Mitigation: Section 4.4 compare-and-set before any GitHub call; nonce ledger in pull mode;
  expiry.
- Fixtures (R): F-B6a: redeem twice sequentially: second refused. F-B6b: two threads and two
  processes redeem at once (barrier-synchronized): exactly one mint at the fake server.
  F-B6c: expired grant: refused; grant not yet valid: refused. F-B6d: kill the daemon after
  `redeem_begin` and restart: the grant stays dead and the fake server saw zero or one mint,
  never two. Revert proof: replace compare-and-set with read-then-write; F-B6b goes red.
- Residual: one lost approval after a crash; the owner re-approves.

### BT7. Abuse inside the approved scope (High)

- Abuse: `contents: write` on one repository lets a compromised job push any branch, create
  tags or releases, and rewrite unprotected refs; the token cannot be restricted to a branch
  [I]. A malicious branch is T2, not solved here.
- Mitigation: default branch protection with required `CI green`, no App on a bypass list
  (checked via GraphQL as well as REST, T2); `actions` list excludes `workflows`; grants
  carry one repository and a one-hour life; `base_sha` bound; the launcher records the branch
  name pattern the job may push (`agent/<issue>-*`) and a server-side ruleset (a repository
  ruleset restricting who may create refs outside that pattern [I], verify the exact feature
  in Phase 4) is the control GitHub can enforce; the broker cannot.
- Fixtures (R): F-B7a: with the minted token, push to `main` of the throwaway repo: refused by
  protection. F-B7b: change `.github/workflows/x.yml`: refused (no `workflows` permission).
  F-B7c: push to a branch outside the pattern: refused if the ruleset exists, otherwise the
  fixture is recorded RED and the residual stays open. Revert proof: add `workflows: write`
  to the action map in a scratch copy; F-B7b goes red.
- Residual: tags and branches in the allowed pattern. Review before merge (T2).

### BT8. Hostile request input (Medium)

- Mitigation: Section 5 parser rules (byte cap, duplicate-key rejection, exact types, one
  error type, no `str()` or `repr()` of foreign objects, anything not 32 hex rejected before
  use as a ledger key).
- Fixtures (R): oversize by one byte; duplicate `grant_id`; 10,000-deep nesting; BOM; a
  `str` subclass with raising `__eq__`, `__hash__` and `__str__`; a `bool` for `ts`; NUL and
  control bytes in `grant_id`. Each returns one `BrokerRequestError` and one log line, and the
  ledger row count is unchanged. Mutation sweep: delete each validation in turn; list
  survivors; the target is zero.
- Residual: parser CPU cost under flood; covered by the connection limit (pull mode).

### BT9. Log secrets, injection and tamper (Medium)

- Mitigation: Section 8.
- Fixtures (R): F-B9a: after a full test run, grep the log for the test token, JWT, PEM header
  and issue body: zero. F-B9b (negative): plant the token in a field; the grep goes red.
  F-B9c: hostile bytes (newline, quote, ANSI) in a caller field: still exactly one line, valid
  JSON. F-B9d: flip one byte in the middle of the log: `broker verify-log` reports the break
  at that `seq`. Revert proof: log the token fingerprint; F-B9a goes red.
- Residual: a full-file rewrite by `<BROKER_USER>` (Section 8 digest copy).

### BT10. Confused deputy at approval (Medium)

- Mitigation: the approver tool escapes C0, C1, bidi override, zero-width and default-ignorable
  characters in everything it prints; NFC-normalizes and `casefold()`s repository and label
  names before comparing; the owner types part of the hash; text is shown, never executed or
  rendered as markdown; the displayed text is the exact text that was hashed.
- Fixtures (R): an issue body with RLO and zero-width characters displays escaped; two labels
  differing only by case or normalization collide in the comparison; a body hash computed
  from displayed text equals the stored hash. Revert proof: print raw text; the first fails.
- Residual: persuasive plain-text instructions the owner approves anyway (T18 residual).

### BT11. Redirect and ambiguous outcome (Medium)

- Mitigation: a redirect handler that refuses every redirect; no retry of the mint POST; HTTP
  timeouts; response cap 64 KiB; the host and scheme are constants (`https`, `api.github.com`).
- Fixtures (R): two loopback servers on different ports (the fake GitHub): server A answers 302
  to B; B must never see an `Authorization` header and the mint fails closed. Timeout after
  send: exactly one send, grant dead, state `redeeming`. Revert proof: use the default opener;
  the redirect fixture goes red.
- Residual: none expected.

### BT12. Rate-limit exhaustion (Low)

- Abuse: a compromised job burns the installation's 5,000 per hour [V:S5] or trips secondary
  limits [V:S5], which also starves the owner's other use of the same App.
- Mitigation: the App is used only for agent jobs; the broker caps mints per hour (4.5); the
  launcher passes a request budget to the job; the log shows `github_status` 403 and 429.
- Fixture (R): the fake server returns 429 with `Retry-After: nan`, `inf`, `-1`, `99999999`:
  all handled as `unavailable`, no sleep. Revert proof: trust the header; the test goes red.
- Residual: a job can still exhaust the limit within its hour.

### BT13. Availability (Low)

- Option A is down when the main machine is down. Accepted for attended pilot (Section 7).
  Reopen when unattended jobs begin (Section 13, D-B1).

## 12. Test plan

Principles: no live GitHub calls until Phase 4; every guard test collects loosely, asserts
strictly (including that something was collected), and has a negative case; every mitigation
is reverted in a scratch copy and must turn its fixture red.

1. Unit tests, no network: schema and parser (BT8), state machine (BT6), action-to-permission
   map and ceiling (BT1), grant validation, log writer (BT9), JWT builder (BT5), Retry-After
   parser (BT12). The ceiling test enumerates the full set of permission keys GitHub lists
   [V:S1] and asserts that every key outside 4.2 is unrepresentable (collects all keys,
   asserts the count, negative case adds a key and goes red).
2. Fake GitHub: a local HTTP server standing in for `api.github.com` (two instances for the
   redirect test). It records every request, returns narrowed tokens by echoing what it was
   sent, and can inject timeouts, 5xx, 429, wrong scope and 302. All tests assert on what it
   RECEIVED. Shut it down with `shutdown()`, close the socket and join the thread.
3. Concurrency: threads and processes redeeming one grant (BT6).
4. Mutation sweep over the validation code; survivors listed.
5. Process hardening tests (BT3): core, ptrace, `/proc` greps, scratch unit.
6. Live tests (Phase 4 only), against a throwaway App installed on one throwaway repository
   and one throwaway user-owned board: the narrowed token reaches only the one repository
   (other repository returns 404, T3), only the granted permissions (403 outside), the
   revoke endpoint works, and the Projects write attempt on the user-owned board fails or
   succeeds (settles the INFERRED row in Section 1).
7. Kill-switch drill with timing (Section 9) is an exit criterion.
8. Gate: the repository's full gate, as CI runs it. The linter in this repository does not
   yet cover broker code; Phase 1 adds a small rule set (no `shell=True`, no `yaml.load`, no
   `os.environ` passthrough, no redirect-following opener).

## 13. Implementation plan and honest estimates

Budget: about 2 hours per weeknight, and the owner plans at 60 percent capacity (about
1.2 effective hours a night). The estimates below are in nights at the stated 2 hours; add
about 40 percent for slip. Agents write the code under briefs; the owner time is review,
approval and the steps only he can do.

| Phase | Work | Owner nights | Exit check |
|---|---|---|---|
| 0 | Owner approves the access plan for the `agent-box` project and its broker config (D-B1 to D-B4 already decided); DO NOT create the App yet | 0.5 | Approval recorded in this file |
| 1 | Grant model, schema, store loader, closed enums, action map, ceiling, repo lint rules (no network) | 2 | Unit tests green; BT1, BT2, BT8 fixtures red-on-revert |
| 2 | Daemon core against the fake GitHub: state machine, ledger, audit log with chain, JWT builder, mint, revoke, freeze | 3 | BT1, BT4 to BT6, BT9, BT11, BT12 fixtures revert-proved |
| 3 | Approver CLI (TTY rules, issue fetch, escaping, hash confirm), push-mode launcher with ssh delivery and tmpfs slot | 2 | BT2, BT10 fixtures; delivery tests with a stub target |
| 4 | Adversarial review Round 1b of this design plus the implementation (cyber tier, three-round bound, fixtures revert-proved by a reviewer agent); fix findings | 2 (owner review) | G-B inputs: review clean |
| 5 | Register the App with the minimum permissions (owner, in the GitHub UI), install on ONE throwaway repository, live tests of Section 12.6 | 1.5 | Live fixtures green; Projects row settled |
| 6 | Kill-switch drill and `REVOKE.md`; key rotation rehearsal; secret-manager key load; BT3 fixtures | 1.5 | Drill timing recorded; under 1 minute freeze, under 5 minutes L3 |
| 7 | Optional: hardware sign-only key; move to host B; pull mode with pinned mTLS (needs its own review and a T5 matrix cell) | 3 (later) | Not on the pilot critical path |

Pilot critical path (phases 0 to 6): about 12.5 nights, roughly 2.5 working weeks at five
nights, about 3.5 weeks with slip at 60 percent capacity. Gate G-B cannot clear before the
end of Phase 4 and the P3 network layer review; the App is created in Phase 5 only after G-B
(Section 2, N7). These are estimates, not measurements.

## 14. Decisions (2026-11-24)

Authority: the owner's standing decision rights (decide with CIA and a security lean, least
privilege within budget, standard stack, report after). The lead decided the four questions
below on 2026-11-24 and the owner is told after. The facts they rest on keep their labels in
Sections 1 and 7. Nothing here creates the secret-manager project or the App: the project
waits for the owner's approval of its access plan, and the App waits for gate G-B.

- D-B1 (was OQ1). The broker runs on the owner's main machine. Traded: availability (down
  when that machine is down, which suits attended-only pilot sessions, G-A) for zero new
  hardware or spend. Revisit a separate host when a second consumer exists.
- D-B2 (was OQ2). The App key lives in the planned `agent-box` secret-manager project, dev
  environment only, in its OWN config dedicated to the broker with its own read-only service
  identity, never in the agent's config. Traded: one more config to manage for least
  privilege and no new project. No prd until the owner says the product is live. Keeping the
  key sign-only in hardware stays an optional Phase 7 hardening whose support is [I].
- D-B3 (was OQ3). The daily audit head hash goes to a digest file on another host the owner
  already controls, only if one exists; otherwise to a private issue comment in the
  `agent-box` repository. Never skipped. Traded: the issue comment sits on GitHub, the same
  platform as the App, which is acceptable because the chain is tamper-evident evidence, not
  a secret, and a skipped check would leave a full-file rewrite undetected.
- D-B4 (was OQ4). The first live grants name a throwaway repository only; widening needs a
  new grant record. Traded: slower rollout for live evidence before real repositories are at
  risk.

## 15. Counts, coverage and what was not covered

Label counts, by script over this file: 27 `[V:Sn]` tags and 19 `[I]` tags (tags, not
unique claims; Section 1 holds 14 VERIFIED and 4 INFERRED rows). Further
INFERRED items stated inline: TTY and parent checks best effort, SQLite behavior on the
chosen filesystem, App permission change acceptance, nftables uid-key bypass class, write-only
cloud secrets, hardware key import, `mlock` or encrypted swap, repository ruleset feature,
digest channel.

Not covered: no live GitHub call was made; the App was not created; the implementation, the
fake server and the fixtures do not exist yet; the secret-manager fetch API and the ssh
delivery path were not read; GitHub's token format and any token-prefix scanning behavior were
not read; the Enterprise rate-limit scaling text for non-Enterprise installations was
truncated in the fetched page and is not relied on. This is a design-stage threat model, not a
complete security audit. Findings from the Round 1b review will be folded in as draft 2 with a
review log row, as `threat-model.md` Section 11 does.
