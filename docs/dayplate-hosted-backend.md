# Mealiably hosted backend

## Production configuration

Set these values on the Rails service. Keep keys in the hosting secret store.

- `DAYPLATE_BACKEND_URL` optionally overrides the public Rails HTTPS origin used in Devise email links. Leave it blank to use the HTTPS origin Render provides in `RENDER_EXTERNAL_URL`.
- `DAYPLATE_FRONTEND_URL` is the public HTTPS frontend entry page. Rails uses its origin for CORS and redirects confirmation links back to the entry page with a status flag.
- `BREVO_API_KEY` is the Brevo transactional API key.
- `BREVO_SENDER_EMAIL` is the email address verified in Brevo. Emails display Mealiably as the sender name. Authenticate the sending domain before the pilot.
- `DAYPLATE_SIGNUP_MODE` defaults to `invite_only`. Set it to `public` to accept signups from any valid email address without an account cap.
- `DAYPLATE_PILOT_ALLOWED_EMAILS` is required in invite-only mode. Keep a private, comma-separated list of approved signup addresses. Restore `invite_only` with a valid list to close public signup. Existing accounts can still sign in, resend confirmation, and reset their password.
- `DAYPLATE_PILOT_MAIL_DAILY_LIMIT` is optional and defaults to 30 reserved sends in a 24-hour window.
- `DATABASE_URL` is the direct, TLS-enabled connection string for a fresh Neon database dedicated to the pilot. Keep the TLS options from Neon.
- `SECRET_KEY_BASE` is the production Rails signing secret. Generate a fresh value for the hosted pilot and keep it stable across releases.
- `DEVISE_JWT_SECRET_KEY` is the production sign-in token signing secret. Generate it separately from `SECRET_KEY_BASE` and keep it stable across releases.
- `MEAL_AI_PROVIDER=cloudflare`, `CLOUDFLARE_ACCOUNT_ID` and `CLOUDFLARE_API_TOKEN` enable the meal-generation provider. The token must have Workers AI access in the chosen account.
- `NUTRITIONIX_APP_ID` and `NUTRITIONIX_APP_KEY` enable nutrition lookup.

Leave `RAILS_MASTER_KEY` unset for the hosted pilot. Rails boots with the environment settings above.

Keep recipe photo generation disabled until the worker and durable storage are ready. Development continues to capture mail under `tmp/mail` and Rails tests use the test mailer.

### Recipe photos

New generated plans can queue one 1536 × 1536 FLUX.2 Klein 4B photo per meal. The photo job uses the saved recipe and the existing Workers AI credentials.

Set `MEAL_PHOTO_BUCKET` and `AWS_REGION` for a private S3-compatible bucket. Set `MEAL_PHOTO_S3_ENDPOINT` for a custom endpoint. Static S3 credentials use `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`.

For a shared Supabase project, use [S3 session authentication](https://supabase.com/docs/guides/storage/s3/authentication). Create a dedicated Supabase Auth user for Rails. Restrict its storage permissions to reading, inserting, and deleting under `recipe-photos/` in the Mealiably bucket. Check which permissions the user inherits from existing project policies before connecting Rails.

Set `MEAL_PHOTO_S3_AUTH=supabase_session` and use the project's HTTPS S3 endpoint from Supabase Storage settings. Set `MEAL_PHOTO_SUPABASE_EMAIL` and `MEAL_PHOTO_SUPABASE_PASSWORD` for the dedicated user. Set `MEAL_PHOTO_SUPABASE_ANON_KEY` to the project's legacy public `anon` key. Store these values on the Rails service. Rails signs in on the first storage request and renews the session automatically.

With generation disabled, verify that Rails can upload, read, and delete a synthetic photo in the configured bucket. Check that an anonymous request cannot read the photo.

Set `SOLID_QUEUE_IN_PUMA=1` to start Solid Queue with the Rails web service when photos are enabled. The Docker entrypoint prepares the database before starting Puma. Use `bin/jobs start` only for a deployment with a separate worker.

Deploy the daily budget migration with `MEAL_PHOTO_QUEUE_ENABLED=0`. Earlier workers use the original lifetime counter. The migration counts previously spent attempts against the day it runs, in UTC.

To enable the pilot on the new revision, set `MEAL_PHOTO_QUEUE_ENABLED=1` and `MEAL_PHOTO_PILOT_MAX_ATTEMPTS=3`. The first plan to reserve photos after saving gets the day's allowance across all accounts. Later plans can still save all three meals. The cap counts up to three reserved photo attempts, including failures, and persists through restarts. The next window begins at midnight UTC, which is 8 a.m. in the Philippines. Pending photos from the previous window expire without making a provider request.

Keep the Cloudflare account on Workers Free for the no-charge pilot. Recipe text and photos share that account's [Workers AI allowance](https://developers.cloudflare.com/workers-ai/platform/pricing/). The meal plan stays saved when a photo fails or the allowance runs out. Render Free clears [local files on idle spin-down and restart](https://render.com/docs/free#local-files-lost-on-redeploy), so use the durable bucket before enabling hosted photos.

For the first hosted check, generate one day and reopen it from Saved Plans. Confirm all three photos load for the owner before and after restarting the service. Set `MEAL_PHOTO_QUEUE_ENABLED=0` to stop generation. Previously saved photos remain readable when their stored files are available.

## Render startup

Use `mealiably-api` for the Render service and `mealiably` for the Cloudflare frontend Worker.

1. Build the existing Dockerfile from the approved Git revision in a Linux checkout. Keep its default command, `./bin/rails server`, and let Render supply `PORT`.
2. The existing entrypoint runs `./bin/rails db:prepare` before starting Rails. On a fresh database, this initializes the schema and seeds the seven health goals. If the database was initialized earlier without the seeds, run `./bin/rails db:seed` deliberately against the pilot database.
3. Configure `/up` as the Render health check. After startup, check that `GET /api/v1/health_goals` returns seven goals to verify database access and seed data separately.
4. After approval for live checks, use a pilot test inbox to sign up, request a new link, follow it, and sign in normally. Check the browser's exact CORS origin and open a saved day after verifying real Cloudflare generation and Nutritionix lookup.

[Render Docker deploys](https://render.com/docs/deploys) · [Render health checks](https://render.com/docs/health-checks) · [Neon connections](https://neon.com/docs/connect/connect-from-any-app) · [Brevo verified senders](https://help.brevo.com/hc/en-us/articles/208836149-Create-a-new-sender-From-name-and-From-email)

## Confirmation recovery

Hosted signup returns HTTP 200 with `status.code: 200` and `status.confirmation_delivery: "check_inbox"` for well-formed requests regardless of eligibility, duplicate accounts, limits, or a failed first send. Show conditional copy such as “If this address can join Mealiably, check your inbox or request a new link.” An approved account remains pending if mail is delayed or fails. The local demo continues to use its existing signup and retry response fields.

Resend still returns HTTP 202 and `{"status":"accepted"}` for a valid address. The hosted password-recovery request gives the same acknowledgement. These responses acknowledge the request, while Brevo acceptance and delivery to an inbox are separate events.

## Before making the API public

Signup, confirmation resend, and password recovery share a limit of 10 requests per IP in 15 minutes in both signup modes. Mail across those actions shares a one-minute per-recipient cooldown and the project limit. Failed provider calls count toward both mail limits. PostgreSQL shares the counters across instances and restarts. Hosted profile email changes are disabled because Devise would otherwise send a separate reconfirmation email. Other profile fields remain editable.

Verify the client IP Rails sees behind Render's proxy before enabling public signup. Hosted responses suppress eligibility and account details. Because delivery runs during the request, response time can still vary. Delete expired hashed limit rows during routine database maintenance to keep the table small, using `./bin/rails runner 'PilotMailWindow.where("expires_at < ?", 1.day.ago).delete_all'` against the hosted database.
