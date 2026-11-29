<?php

/*
| Dispatch connector settings. The secrets (CMS password) live only in .env on
| the consolidator's server. Switches that their staff may change (skip
| duplicates, IP lock, ...) are in the admin under Settings, not here.
*/

return [

    'version' => '2.7.0',

    // push: Dispatch System sends each event here (HTTPS + token + signature).
    // pull: this connector asks Dispatch System for new events every few minutes.
    'mode' => env('CONNECTOR_MODE', 'push'),

    'pull_every_minutes' => (int) env('CONNECTOR_PULL_EVERY', 5),

    'dispatch_url' => rtrim((string) env('DISPATCH_URL', 'https://wmsv2.icargoxpress.net'), '/'),

    // Comma separated IPs or ranges (203.0.113.24, 203.0.113.0/24). Used when
    // "Only accept Dispatch System's IP" is on in Settings.
    'allowed_ips' => array_values(array_filter(array_map('trim', explode(',', (string) env('DISPATCH_ALLOWED_IPS', ''))))),

    // A signed request older or newer than this is refused (clock difference).
    'time_window_seconds' => 300,

    // The most events in one request.
    'max_batch' => 200,

    // Stop working on a batch after this many seconds; the rest is answered "busy"
    // and Dispatch System sends it again (stays under PHP's 30 s limit on Plesk).
    'time_budget_seconds' => (float) env('CONNECTOR_TIME_BUDGET', 20),

    // Housekeeping (every night): how long the connector keeps its own history.
    'keep_audit_days' => (int) env('CONNECTOR_KEEP_AUDIT_DAYS', 730),
    'slim_events_after_days' => 90,
    'keep_events_days' => 730,

    // A box is written by one request at a time; another waits up to this long.
    'box_lock_wait_seconds' => 10,

    // Time zone of the place where the scan happens (date_update in the CMS).
    'event_timezone' => env('CONNECTOR_EVENT_TIMEZONE', 'Asia/Manila'),

    // Class names written in the CMS activity_log (Spatie), the same as their app.
    'activity' => [
        'log_name' => 'dispatch-system',
        'subject_type' => env('CMS_SUBJECT_TYPE', 'App\\Models\\Invoicestatus'),
        'status_subject_type' => env('CMS_STATUS_SUBJECT_TYPE', 'App\\Models\\Trackstatus'),
        'causer_type' => env('CMS_CAUSER_TYPE', 'App\\Models\\User'),
    ],

    // The consolidator's CMS database. Use a limited MySQL user:
    // php artisan connector:grants shows the exact commands.
    'cms' => [
        'driver' => env('CMS_DB_DRIVER', 'mysql'),
        'host' => env('CMS_DB_HOST', '127.0.0.1'),
        'port' => env('CMS_DB_PORT', '3306'),
        'database' => env('CMS_DB_DATABASE', ''),
        'username' => env('CMS_DB_USERNAME', ''),
        'password' => env('CMS_DB_PASSWORD', ''),
        'unix_socket' => env('CMS_DB_SOCKET', ''),
        'charset' => 'utf8mb4',
        'collation' => 'utf8mb4_unicode_ci',
        'prefix' => '',
        'prefix_indexes' => true,
        'strict' => false,
        'engine' => null,
        'options' => [],
    ],

];
