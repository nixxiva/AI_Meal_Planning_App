# Dayplate hosted backend

## Production configuration

Set these values on the Rails service. Keep keys in the hosting secret store.

- `DAYPLATE_BACKEND_URL` is the public Rails HTTPS origin used in Devise email links.
- `DAYPLATE_FRONTEND_URL` is the public HTTPS frontend entry page. Rails uses its origin for CORS and redirects confirmation links back to the entry page with a status flag.
- `BREVO_API_KEY` is the Brevo transactional API key.
- `BREVO_SENDER_EMAIL` is the email address verified in Brevo. Authenticate the sending domain before the pilot.
- `DATABASE_URL` is the direct, TLS-enabled connection string for a fresh Neon database dedicated to the pilot. Keep the TLS options from Neon.
- `RAILS_MASTER_KEY` must decrypt the Rails credentials file used by the release. That file must contain `devise_jwt_secret_key`. Keep `SECRET_KEY_BASE` stable across releases, either in Rails credentials or as an environment secret.
- `MEAL_AI_PROVIDER=cloudflare`, `CLOUDFLARE_ACCOUNT_ID` and `CLOUDFLARE_API_TOKEN` enable the meal-generation provider. The token must have Workers AI access in the chosen account.
- `NUTRITIONIX_APP_ID` and `NUTRITIONIX_APP_KEY` enable nutrition lookup.

Keep recipe photo generation disabled for the initial hosted pilot. It needs separate worker setup and storage that survives restarts. Development continues to capture mail under `tmp/mail` and Rails tests use the test mailer.

## Render startup

1. Build the existing Dockerfile from the approved Git revision in a Linux checkout. Keep its default command, `./bin/rails server`, and let Render supply `PORT`.
2. The existing entrypoint runs `./bin/rails db:prepare` before starting Rails. On a fresh database, this initializes the schema and seeds the seven health goals. If the database was initialized earlier without the seeds, run `./bin/rails db:seed` deliberately against the pilot database.
3. Configure `/up` as the Render health check. After startup, check that `GET /api/v1/health_goals` returns seven goals to verify database access and seed data separately.
4. After approval for live checks, use a pilot test inbox to sign up, request a new link, follow it, and sign in normally. Check the browser's exact CORS origin and open a saved day after verifying real Cloudflare generation and Nutritionix lookup.

[Render Docker deploys](https://render.com/docs/deploys) · [Render health checks](https://render.com/docs/health-checks) · [Neon connections](https://neon.com/docs/connect/connect-from-any-app) · [Brevo verified senders](https://help.brevo.com/hc/en-us/articles/208836149-Create-a-new-sender-From-name-and-From-email)

## Confirmation recovery

If Brevo rejects or times out on the first confirmation request, signup still returns HTTP 200 for the saved pending account and adds `status.confirmation_delivery: "retry"`. Offer resend in the frontend. The resend endpoint still returns generic HTTP 202 for a valid address, including when delivery fails. A 202 is an acknowledgement of the request. Brevo acceptance and inbox delivery are separate events.

## Before making the API public

Apply a friends-only access or signup gate and server-side request limits to signup, confirmation resend, and the existing Devise password-recovery route. Add a shared per-recipient send cooldown and a project mail cap. Start by allowing one resend per recipient per minute and limit signup and resend attempts per source IP over a longer window. Test the limits against the Rails origin directly, including provider outages, and ensure they do not reveal which accounts exist. Frontend-only limits and CORS do not enforce this.
