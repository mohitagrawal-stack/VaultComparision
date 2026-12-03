# Vault Parity utility

A local UI for defining and validating two Veeva Vault environment connections before configuring a comparison.

## Run locally

```bash
perl server.pl
```

Open `http://localhost:8080` in a browser.

### Keep the local utility monitored

Start the local watchdog once to probe the utility immediately and then every three minutes. It writes its status and log under `.vault-parity-data/` and starts a managed `server.pl` process if the health probe fails.

```bash
nohup tools/vault-parity-watchdog.sh >/dev/null 2>&1 &
```

Use `VAULT_PARITY_WATCHDOG_INTERVAL=180` to keep the default three-minute interval. The watchdog only restarts a server process that it started; it does not terminate an independently started process.

The watchdog is a local workspace process. It cannot survive a full workspace/container shutdown; use an approved platform-level supervisor, health check, and restart policy for production availability.

## Automated validation tests

Open `/tests/validation.test.html` through the local server. The self-contained browser test harness covers valid connection details plus missing credentials, invalid URLs, missing usernames, and multi-field validation messages. Run `tests/backend-smoke.sh` while the server is running to verify capability reporting, verified-session enforcement, and artifact-route validation.

Run the complete local readiness suite while the server is running:

```bash
bash tests/run-all.sh
```

## Downloadable comparison files

Each new completed Vault DX comparison provides these review artifacts:

| File | Purpose |
|---|---|
| `Compare Source and Target Excel.xlsx` | Excel comparison report with a clickable **Insights** tab, filterable complete **Raw data** tab(s), and filterable component-family tabs. This workbook is generated for newly completed comparisons; historical retained reports may not include it. |
| `vault-dx-file-comparison.csv` | File-level manifest comparison showing the status and configuration path for each exported DX file. |
| `Vault Comparision File - Source and Target.csv` | **Difference Report** — the downloadable tabular version of the UI outcome table, including component type/area, component/property, Source and Target values, status, and recommended action. |
| `vault-configuration-property-differences.json` | Structured normalized comparison data for integrations and technical review. |

Source and target last-modified and changed-by values are retained internally only when the native Vault Compare workbook or an approved Vault audit/metadata source provides them. They are currently excluded from the UI, Difference Report CSV, and review workbook. A DX collection timestamp is not treated as a configuration-change timestamp.

### Approved audit attribution

After a normalized comparison completes, a Veeva-approved connector may send audit rows to `POST /api/runs/{runId}/audit-records`. The request contains `source_records` and/or `target_records`; each row requires a `component` (or `component_path`), optional `property`, `changed_at`, and `changed_by` (a display string or `{ user_id, display_name, active }`). The utility normalizes the component/property key exactly as the comparison engine does, prefers the newest matching record, and falls back to a component-level audit row when a property row is unavailable.

Only matched values populate the internally retained attribution fields. Stable `user_id` values allow renamed accounts to retain attribution, inactive users are marked `(inactive)`, and `VAULT_PARITY_AUDIT_REDACT_IDENTITIES=1` pseudonymises displayed identities. Raw audit rows are not retained separately: the matched attribution is held with the comparison report and is automatically deleted with the existing seven-day comparison retention. The tenant must supply the approved Vault Audit Trail/API or export contract for the collector; this utility does not scrape the Vault UI or bypass retention and privacy controls.

## Vault DX troubleshooting

- **Login is not retained between comparison workers:** on the utility host, authenticate with the approved integration account using `vault login --scope global` (use the CLI's confirmation option when requested). Do not save an individual user's password in the utility.
- **Login or pull is rejected:** confirm the non-production integration account can authenticate by the tenant's approved method and has the required Vault DX/API and component-read permissions.
- **Vault cannot be reached:** verify DNS, proxy, TLS trust, IP allow-list, and firewall access from the utility host to both Vault URLs.
- **Comparison is blocked after restart:** reconnect both environments. Browser session credentials are intentionally transient and are never written to local history.

## Implemented flow

1. Enter source (SIT) and target (UAT) names, URLs, usernames, and credentials.
2. Test each connection; comparison options unlock only after both tests pass.
3. Select comparison domains and optional user/profile.
4. Start a tracked comparison run using both verified connection IDs.
5. Attach and download the native Vault Compare workbook/error CSV. The utility normalizes recognized workbook rows into the detailed comparison model and stores artifacts locally for seven days.

### Manual artifact workflow

When a supported native Compare API is not available, use the **Manual artifact workflow** panel in the UI. It creates a SIT/UAT comparison run without Vault credentials. Upload the official Excel workbook and optional error CSV generated by Vault Compare. The utility retains the original files, parses recognized component/status/source/target columns, and presents normalized component and property differences alongside the live DX result format.

## Production integration requirements

The browser must never contact Vault with the supplied credentials. Replace the test and comparison simulations in `app.js` with requests to a backend that:

- retains credentials only for the request/session, with encrypted secret handling;
- authenticates to each Vault using approved Veeva service accounts or OAuth/session flow;
- retrieves only supported metadata/configuration through Veeva APIs or Vault Compare/Configuration Report jobs;
- calculates effective access separately from configured permission differences;
- redacts secrets from logs, errors, telemetry, exports, and browser storage.

The application does not generate sample comparison results. It displays only the actual backend status and attached artifacts.

## Agreed live-comparison design

- **Environment scope:** SIT and UAT are Veeva non-production sandbox Vaults.
- **Authentication:** authenticate the supplied User ID and password against each Vault through the backend. The browser must not persist or log either password.
- **Utility access:** any authenticated utility user may connect, compare, validate, and download reports. The backend must still identify the user and audit each action.
- **Authentication compatibility:** SIT/UAT may use password-only login, MFA, SSO, IP allow-lists, or API restrictions. The connector must detect the supported method and return an actionable requirement rather than bypassing a control.
- **Data sources:** use both (1) the native Vault Compare output, where the Vault-to-Vault comparison is available, and (2) API/configuration-report retrieval. The application presents both source results so reviewers can decide which differences to act on.
- **Comparison coverage:** include all supported configuration components and both configured permissions and effective access, including groups, roles, sharing, lifecycle state, and atomic security.
- **Workflow:** connect, compare, validate, and report.
- **Comparison record:** store a comparison run with its requested scope, source/target identifiers, timestamps, status, and generated report references. Do not store passwords, API tokens, or session tokens.
- **Retention and storage:** retain comparison history and report artifacts for at least seven days in a local Ona workspace folder (`.vault-parity-data/`). Removal is disabled before the retention period ends. The backend must purge expired artifacts automatically; credentials, API tokens, and session tokens are never written there.
- **Download centre:** show generated detailed CSV/XLSX reports, native Vault Compare workbooks, source configuration reports, and validation summaries in the UI. Native files remain pending until a live connector can produce them.

## Recommended Vault retrieval approach

1. Use **Admin > Deployment > Vault Compare** in SIT to compare against UAT, choose *Differences Only* and *Complex* detail, then download the generated workbook.
2. Generate a **Vault Configuration Report** in each environment from **Admin > Deployment > Vault Configuration Report**, including selected component types, object data, and Vault Settings as appropriate.
3. Use the Metadata API for detail that is not present in the workbooks. Do not attempt to bypass tenant controls or automate an unsupported Vault UI action.
4. Until Veeva confirms a supported API/job endpoint for native Vault Compare in the tenant, ingest the generated workbook through the utility's upload/import route.

## Current Vault DX integration state

The backend detects the approved `vault` CLI (`VAULT_DX_BIN` can override its path) and runs the read-only [dx-runner.sh](dx-runner.sh) adapter only after both Vault connections are verified. It starts an asynchronous DX collection, uses each short-lived Vault session only through standard input, pulls SIT and UAT into separate job workspaces, creates a downloadable `vault-dx-file-comparison.csv`, and deletes the raw workspaces immediately. The connector never runs `vault mdl`, `vault config push`, or package deployment as part of a comparison.

Install the approved Vault DX CLI on the host, ensure `dx-runner.sh` is executable, and set `VAULT_DX_BIN` only when the binary is not available on `PATH`.
