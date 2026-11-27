# Install the connector on a consolidator's server (Plesk)

One connector per consolidator CMS. Server 1 has two (Forex Calgary and
iCargoXpress Montreal), each on its own subdomain, with its own .env and SQLite.

## 1 · Subdomain and code

1. Plesk → Websites & Domains → Add Subdomain, e.g. `connector.<their-domain>`.
   Document root: `<subdomain folder>/public`. Turn on SSL (Let's Encrypt).
2. Laravel Toolkit → Install application → from Git → the private GitHub repo
   `dispatch-connector` (add Plesk's deploy key in GitHub → Settings → Deploy keys).
   PHP 8.4. It runs `composer install`.

## 2 · Limited MySQL user for their CMS database

SSH to the server, then:

```bash
cd /var/www/vhosts/<their-domain>/connector.<their-domain>
cp .env.example .env
nano .env                      # set CMS_DB_DATABASE only for now
/opt/plesk/php/8.4/bin/php artisan key:generate
/opt/plesk/php/8.4/bin/php artisan connector:grants
```

Copy what it prints, run `plesk db` (MySQL as the admin), paste it with a long
new password. Then put the user and password in .env:

```
CMS_DB_HOST=localhost
CMS_DB_DATABASE=cmscalgary
CMS_DB_USERNAME=dispatch_connector
CMS_DB_PASSWORD=...            (type it here only; never in chat or git)
APP_ENV=production
APP_DEBUG=false
APP_URL=https://connector.<their-domain>
```

## 3 · Their CMS: one user named "Dispatch System"

Their staff add a normal user in their CMS admin (e.g. dispatch@<their-domain>).
It is the name shown as "updated by". Nobody signs in with it.

## 4 · Install

```bash
touch database/database.sqlite
/opt/plesk/php/8.4/bin/php artisan migrate --force
/opt/plesk/php/8.4/bin/php artisan connector:install
```

It checks the database, the tables and the permissions, asks the location code,
the "Dispatch System" user's email, the Philippines branch, the CMS time zone
and the connector admin login, then shows the **pairing code** (10 min).

## 5 · Schedule

Laravel Toolkit → Scheduled Tasks → on (runs `schedule:run` every minute).
It retries waiting events every 10 minutes, and pulls in pull mode.
No queue worker is needed.

## 6 · Pair

Dispatch System → Settings → Consolidator connections → connector URL + the code.

## Updates

On the Mac: run the next update script, `git push`. On Plesk: Laravel Toolkit →
Pull/Deploy (it runs composer install and migrate). Back up the subdomain folder:
it holds `database/database.sqlite` (the audit log).
