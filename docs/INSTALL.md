# Install the connector on a consolidator's server (Plesk) · no terminal

> **Help inside the connector (English and Tagalog):** Admin → Help, or the "?" on each page. During the setup, "Need help? / Tulong" in each step opens the install part, before anyone can sign in.

One connector per consolidator CMS. Server 1 has two (Forex Calgary and
iCargoXpress Montreal), each on its own subdomain, with its own .env and SQLite.

## In Plesk (3 clicks, once)

1. **Websites & Domains → Add Subdomain**, e.g. `connector.<their-domain>`.
   Document root: `<subdomain folder>/public`. SSL (Let's Encrypt) on. PHP 8.4.
2. **Laravel Toolkit → Install application → from Git**: the private repo
   `dispatch-connector` (add Plesk's deploy key in GitHub → Settings → Deploy keys).
   Turn on **Scheduled Tasks** (retries waiting events every 10 minutes).
3. **Laravel Toolkit → Artisan →** `connector:setup-link --url=https://connector.<their-domain>`
   It makes .env (production, no debug), the key, the SQLite and its tables, and
   prints a one-time link (30 min).

## In the browser: the setup wizard (6 steps)

Open the link. Each step is tested before Next:

1. Admin login for /admin
2. CMS database (server, database, MySQL user, password) → Test connection and save
3. Permissions: read from MySQL. If something is missing it shows the Plesk screen
   to use, or the exact `GRANT` lines to paste in `plesk db`
4. Location code, the "Dispatch System" user of their CMS, Philippines branch, time zone
5. Pairing code: type it in Dispatch System → Settings → Consolidator connections
6. Done: the setup locks itself

Their staff make one CMS user named "Dispatch System" first (Users → Add). Nobody signs in with it.

To change something later: Admin → Settings → Run setup again.

## Updates

On the Mac: run the next update script, `git push`. On Plesk: Laravel Toolkit →
Pull/Deploy, then Artisan → `migrate --force`. Back up the subdomain folder:
it holds `database/database.sqlite` (the audit log).

## Terminal (still works)

`php artisan connector:install`, `connector:grants`, `connector:check`, `connector:pair`.
