# Test the connector on your Mac (before Part 47)

Uses a local copy of a CMS database. Never point this at a real server.

1. Import the dump into local MySQL as `cmscalgary`; set `CMS_DB_*` in .env
   and `APP_URL=https://dispatch-connector.test` (Herd), then
   `php artisan config:clear && php artisan connector:install`.
2. Act like Dispatch System:

```bash
php artisan connector:simulate statuses                         # their statuses + what is mapped
php artisan connector:simulate map ds.unloaded=6 ds.load.1=7 ds.delivered=15 ds.waiting_next_try=skip
php artisan connector:simulate send --invoice=0110457 --code=ds.load.1 --location="CAVITE HUB"
php artisan connector:simulate send --invoice=0110457 --code=ds.delivered --note="Received by family"
php artisan connector:simulate send --invoice=0110457 --code=ds.delivered --twice      # duplicate
php artisan connector:simulate undo --invoice=0110457 --code=ds.load.1                 # wrong Delivered removed
php artisan connector:simulate send --invoice=0110457 --location-code=07               # refused
php artisan connector:simulate send --invoice=9999999                                  # not found
php artisan connector:simulate rows --invoice=0110457                                  # what the customer sees
```

Each `send` prints the result and the newest rows of the box. Everything also
shows in Admin → Audit log. The command refuses to run when APP_ENV=production.

Tracking (what Dispatch System's "Consolidator tracking" panel will get):

```bash
php artisan connector:simulate track --invoice=0110457
```
