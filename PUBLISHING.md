# Publishing sapphirekeep on GitHub Pages

Your site goes to the root of your Pages address and the Alpha build to `/alpha/`:

- Site: `https://purity-bot.github.io/sapphirekeep/`
- Alpha: `https://purity-bot.github.io/sapphirekeep/alpha/`

Every time you push a new site, the workflow in `.github/workflows/publish.yml` does three things:

1. It runs the database updates Supabase hasn't recorded yet, each in one transaction. If an update fails, nothing changes and the publish stops.
2. It checks the site and the Alpha build, then publishes both.
3. It moves the release forward, but only when you ask (see "Moving the release forward" below).

## Setting up (once)

1. **Make the repository.** On GitHub, create a repository (private is fine) and copy everything in this folder into it: `.github/`, `scripts/`, `supabase/` and this file.
2. **Turn Pages on.** In the repository, open Settings → Pages. Under Build and deployment → Source, choose **GitHub Actions**.
3. **Connect the database.**
   1. In Supabase, open your project and press **Connect** in the top bar.
   2. Copy the **Session pooler** connection string (port 5432; GitHub's runners reach IPv4 addresses only).
   3. Put your database password in the string.
   4. In GitHub, open Settings → Secrets and variables → Actions → New repository secret. Name it `SUPABASE_DB_URL` and paste the string.

   Keep this string private: it can change anything in your database. Without this secret, the site still publishes, but the database updates are skipped.
4. **Point the app at your project.** Open the main app (`sapphirekeep.v.html`), sign in as the artist and open Dev tools.
   - **Comments & ratings → Connect Supabase:**
     - Project URL: `https://mjlcmnqbwyqvvnepkzob.supabase.co`
     - Anon public key: from Supabase → Project Settings → API Keys → Legacy API keys, copy the `anon` `public` key (it starts with `eyJ`). The newer `sb_publishable_…` key also works for the database, but the passkey and backup-key routes need the `eyJ…` key.
   - **Alpha → address:** `https://purity-bot.github.io/sapphirekeep/alpha/`, so invite links and QR codes point to the hosted Alpha build.
   - **Sharing → site address:** `https://purity-bot.github.io/sapphirekeep/`
   - Do the same in the Alpha app (`sapphirekeep.alpha.html`): connect Supabase there too, so the invite door can check codes.
5. **Make yourself the artist on the server.** Sign up once in the app, then in Supabase → SQL Editor run the following, with your sign-in email:

   ```sql
   insert into public.owners (user_id) select id from auth.users where email = 'you@example.com' on conflict do nothing;
   ```

## Publishing

1. In the main app: Publish → **Website folder (.zip)**. Either unzip it into `site/` or commit the zip itself as `site.zip`.
2. In the Alpha app: Publish → **Website folder (.zip)**. Either unzip it into `alpha/` or commit it as `alpha.zip`. A zip with one folder inside also works.
3. Commit and push to `main`. You can also upload through GitHub's website (Add file → Upload files).

The workflow refuses to publish if the Alpha build is in `site/` or the main site is in `alpha/`. It warns, but still publishes, in these cases:

- Supabase isn't connected in an exported site.
- The invite links point somewhere other than `/alpha/`.
- The two builds use different Supabase projects.

Size limits:

- GitHub's website uploads files up to 25 MB.
- `git push` takes files up to 100 MB. Use Git LFS for anything larger.
- A Pages site can be up to 1 GB in total.

## Moving the release forward

Go to Actions → **Publish** → **Run workflow**. Running it republishes everything, and also does whichever of these you choose:

- **Move the Alpha round forward.** Testers on the old Alpha build are asked to open the new one at `/alpha/`. This only works when `/alpha/` already serves the next round's Alpha build: publish that first, then tick the box. The workflow refuses to move the round past the build that is live, because the build testers are on would then tell them to leave it.
- **Channel** (alpha, beta or public). Every build checks this. Choosing beta or public ends the Alpha round, and Alpha builds ask their testers to move on.
- **Message.** The banner text that goes with the update, up to 280 characters.

Nothing moves unless you choose it here. An ordinary push never changes the release.

## The edge function

The edge function `sapphirekeep-v` is deployed with JWT checking off, because it checks Stripe's signature and members' sign-ins itself. Add its secrets in Supabase → Edge Functions → Secrets:

| Secret | What it's for |
|---|---|
| `PASSKEY_PEPPER` | **Required** for passkey accounts and the 7-digit backup key. Use a long random string and never change it. |
| `STRIPE_WEBHOOK_SECRET` | Badge payments and store orders. In Stripe, point a webhook at `https://mjlcmnqbwyqvvnepkzob.supabase.co/functions/v1/sapphirekeep-v` and send `checkout.session.completed` and `invoice.paid`. |
| `RESEND_API_KEY` and `MAIL_FROM` | Emails for stem codes, licenses and sales. |
| `CRON_SECRET` | Then call `…/sapphirekeep-v/tick` every 10 minutes with the header `Authorization: Bearer <CRON_SECRET>`. |
| `RELAY_SECRET` and `RELAY_TRUSTED` | Sapphire Relay (see `sapphire-relay-worker.js`). |
| `ALLOWED_ORIGINS` | Your Pages address. Only your site may then call the account routes from a browser. |
