# Muslumanim Diyanet prayer proxy

Small Node.js 22+ HTTPS-only upstream proxy. Diyanet credentials stay in the server secret store; the mobile app receives only normalized locations and schedules.

## Diyanet setup

Diyanet remains the default provider. To use the alternate Imsakiyem API without changing the Diyanet integration, set `PRAYER_PROVIDER=imsakiyem`; configure `IMSAKIYEM_BASE_URL` (defaults to `https://ezanvakti.imsakiyem.com`) and `IMSAKIYEM_COUNTRY_ID` (defaults to Türkiye ID `2`). The Imsakiyem client uses `/api/locations/countries`, `/api/locations/states?countryId=...`, `/api/locations/districts?stateId=...`, and the date range endpoint. Its daily proxy response includes the normalized prayer fields plus `source` and `copied_from` from upstream `meta`, including the Diyanet source attribution and copied record ID.

1. Apply for access using the form on the [official Diyanet Awqat Salah API page](https://awqatsalah.diyanet.gov.tr/). The service requires issued credentials and enforces per-endpoint quotas.
2. Obtain the Türkiye country ID from the authenticated `GET /api/v2/Place/Countries` response. Confirm this ID and the login payload/schema in the interactive Diyanet documentation that accompanies the issued account.
3. Supply `DIYANET_BASE_URL`, `DIYANET_USERNAME`, `DIYANET_PASSWORD`, and `DIYANET_COUNTRY_ID` through your deployment platform's secret/environment configuration. Never put secrets in Android `BuildConfig`, source control, container image layers, or client responses.

The proxy uses Diyanet `POST /Auth/Login` with `{ "email": "<DIYANET_USERNAME>", "password": "<DIYANET_PASSWORD>" }`, `GET /api/v2/Place/States/{countryId}` for Turkish provinces, `GET /api/v2/Place/Cities/{stateId}` for districts, and `GET /api/PrayerTime/Daily/{cityId}` for schedules. The issued username environment variable is mapped to the API's required `email` field; the password is sent as `password`. Token extraction accepts `accessToken`, `token`, or `jwt` (and refresh token aliases) from the response's `data` envelope. Schedule data is normalized only after field/date validation.

## Railway deployment preparation

The `.railway/railway.ts` file defines the backend service's Railpack start command, `/health` startup check, and non-secret Imsakiyem settings. It intentionally does not declare a GitHub repository because this project directory currently has no Git repository or remote configured. Railway's current Infrastructure as Code flow requires the Railway CLI and an account link; this project has not been linked or deployed. Connect the GitHub repository in Railway and set the service root directory to `/backend`. Keep the service named `muslumanim-backend` if applying the included IaC configuration.

In Railway service Variables, set `PRAYER_PROVIDER=imsakiyem`, `IMSAKIYEM_BASE_URL=https://ezanvakti.imsakiyem.com`, `IMSAKIYEM_COUNTRY_ID=2`, `HOST=0.0.0.0`, and `NODE_ENV=production`. Railway supplies `PORT`; do not set it manually. If switching to Diyanet, set `PRAYER_PROVIDER=diyanet` and configure `DIYANET_BASE_URL`, `DIYANET_USERNAME`, `DIYANET_PASSWORD`, and `DIYANET_COUNTRY_ID` as Railway variables. Never commit these secrets or set them in the IaC file.

Railway terminates public TLS and forwards `X-Forwarded-Proto: https`; the API rejects non-HTTPS requests in production. `/health` returns only `{ "status": "ok" }` and is exempt from the forwarded-header check so Railway's internal startup health probe can reach it. The service binds to `0.0.0.0` when the Railway `HOST` variable is set and uses the injected `PORT`. SIGTERM/SIGINT trigger graceful connection draining. The process does not configure CORS; the existing per-process rate limit remains in place.

The Android release URL is a Gradle project property. Preserve the placeholder until Railway provides a real domain, then build with `-PMUSLUMANIM_PRAYER_API_BASE_URL=https://<real-railway-domain>/`. Debug continues to use `http://10.0.2.2:8081/` and release does not permit cleartext traffic.

## Configure and run

```sh
cd backend
cp .env.example .env
# Fill values only in the local ignored file or deployment secret manager.
npm test
npm start
```

To query the real Imsakiyem API through the local HTTP routes (health, city, Bursa, Osmangazi, and today's six prayer times/metadata), set `PRAYER_PROVIDER=imsakiyem` and run `npm run verify:imsakiyem`. This verification needs outbound network access but no API credentials.

Node does not load `.env` automatically; for local development export the variables in your shell or use your platform's environment loader. The service binds to `127.0.0.1` by default. Put it behind a maintained reverse proxy/load balancer that terminates TLS, forwards `X-Forwarded-Proto: https`, restricts direct access, and enforces request/body/network limits. Production API requests reject traffic that does not arrive with that HTTPS marker. Set a stable HTTPS URL in the Android `MUSLUMANIM_PRAYER_API_BASE_URL` Gradle property.

### Live Windows check (secure credential prompt)

From the `backend` directory in PowerShell, dot-source `scripts/verify-live.ps1`. It prompts with `Get-Credential`, requests the country list, discovers Türkiye's ID, verifies Bursa and the chosen district's current prayer schedule through this proxy, then leaves the local proxy running for the emulator. It keeps credentials in that PowerShell process environment and does not write them to a file. Stop the server with the PID printed by the script. This is a local development check, not a public deployment.

```powershell
Set-Location C:\Users\PC\AndroidStudioProjects\Muslumanim\backend
. .\scripts\verify-live.ps1
```

## App endpoints and response format

- `GET /health` → `{ "status": "ok" }`
- `GET /v1/locations/countries` → supported countries.
- `GET /v1/locations/cities` → all Diyanet provinces as `[{ "id": "<Diyanet state ID>", "name": "<province name>", "parentId": "<countryId>" }]`
- `GET /v1/locations/cities/{cityId}/districts` → the selected province's districts as locations with `id`, `name`, and `parentId`
- `GET /v1/prayer-times/{districtId}/daily?date=YYYY-MM-DD` → one normalized schedule; times are `HH:mm` local to the selected location.
- `GET /v1/prayer-times/{districtId}/range?startDate=YYYY-MM-DD&endDate=YYYY-MM-DD` → schedules for a validated range of up to 31 days.

When `PRAYER_PROVIDER=imsakiyem`, daily and range responses also include `source` and `copied_from` metadata from upstream `meta`. The Android client carries these optional fields into the schedule model and SQLite cache.

Invalid IDs/dates return `400`, unknown routes `404`, request throttling `429`, and Diyanet/auth/schema errors return a generic `502`/`503` without upstream details or credentials. The server applies a simple per-process IP rate limit (60 requests/minute); use a shared gateway limiter for multiple replicas. It does not synthesize schedules or return fallback times.

## Android compatibility

Configure the app's existing `MUSLUMANIM_PRAYER_API_BASE_URL` Gradle property to this proxy's HTTPS URL. Keep the app's repository/ViewModel boundary unchanged. The Android client currently models the normalized city/district and daily schedule endpoints above; its Diyanet URL is never used directly.
