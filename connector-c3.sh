#!/usr/bin/env bash
# ------------------------------------------------------------------
# Dispatch connector — Connector C3: setup wizard in the browser, overload protections, load test
# Writes only the connector's own files; composer.json is not touched.
#
#   cd ~/Sites/dispatch-connector
#   bash ~/Downloads/connector-c3.sh
# ------------------------------------------------------------------
set -euo pipefail

ok()   { printf '\033[32m✓\033[0m %s\n' "$1"; }
step() { printf '\n\033[1;33m▶ %s\033[0m\n' "$1"; }
fail() { printf '\033[31m✗ %s\033[0m\n' "$1"; exit 1; }

[ -f artisan ] || fail "Run this inside the dispatch-connector folder (the one with 'artisan')."
grep -q '"filament/filament"' composer.json || fail "Filament is not in this project. Run connector-setup.sh first."
[ -f app/Providers/Filament/AdminPanelProvider.php ] || fail "No Filament panel yet. Run connector-setup.sh first."

STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="../dispatch-connector-backup-$STAMP.tar.gz"
step "1/5 Backup to $BACKUP"
tar -czf "$BACKUP" --exclude=vendor --exclude=node_modules --exclude=storage/logs .
ok "Backup made"

step "2/5 Writing 24 files"

# ---------------------------------------------------------------- app/Connector/EnvFile.php
mkdir -p 'app/Connector'
cat > 'app/Connector/EnvFile.php' <<'CONNECTOR_FILE_END_0'
<?php

namespace App\Connector;

use RuntimeException;

/**
 * Writes values into this connector's .env (used by the setup wizard, so
 * nobody has to edit the file by hand). Only the given keys change.
 */
class EnvFile
{
    public static function path(): string
    {
        return app()->environmentFilePath();
    }

    /** @param array<string, string|null> $values */
    public static function set(array $values): void
    {
        $path = static::path();
        if (! is_file($path)) {
            throw new RuntimeException('There is no .env file yet (run: php artisan connector:setup-link).');
        }
        if (! is_writable($path)) {
            throw new RuntimeException('The .env file cannot be written by the web server (check the file owner in Plesk).');
        }

        $text = (string) file_get_contents($path);
        foreach ($values as $key => $value) {
            if (! preg_match('/^[A-Z][A-Z0-9_]*$/', $key)) {
                throw new RuntimeException("Bad .env key: $key");
            }
            $line = $key.'='.static::quote((string) $value);
            $pattern = '/^'.preg_quote($key, '/').'=.*$/m';
            $text = preg_match($pattern, $text)
                ? preg_replace_callback($pattern, fn () => $line, $text, 1)
                : rtrim($text, "\n")."\n".$line."\n";
        }

        $tmp = $path.'.tmp-'.bin2hex(random_bytes(4));
        file_put_contents($tmp, $text);
        @chmod($tmp, fileperms($path) & 0777);
        rename($tmp, $path);
    }

    public static function get(string $key): ?string
    {
        $path = static::path();
        if (! is_file($path) || ! preg_match('/^'.preg_quote($key, '/').'=(.*)$/m', (string) file_get_contents($path), $m)) {
            return null;
        }
        $v = trim($m[1]);
        if (strlen($v) >= 2 && ($v[0] === '"' || $v[0] === "'") && $v[-1] === $v[0]) {
            $v = substr($v, 1, -1);
        }

        return $v;
    }

    /** Plain words stay plain; anything else is put in single quotes (no ${} expansion), or double quotes if it has a single quote. */
    public static function quote(string $value): string
    {
        if ($value === '' || preg_match('/^[A-Za-z0-9_.:\/@+-]+$/', $value)) {
            return $value;
        }
        if (! str_contains($value, "'") && ! str_contains($value, "\n")) {
            return "'".$value."'";
        }

        return '"'.str_replace(['\\', '"', '$', "\n"], ['\\\\', '\\"', '\\$', '\\n'], $value).'"';
    }
}
CONNECTOR_FILE_END_0

# ---------------------------------------------------------------- app/Connector/EventProcessor.php
mkdir -p 'app/Connector'
cat > 'app/Connector/EventProcessor.php' <<'CONNECTOR_FILE_END_1'
<?php

namespace App\Connector;

use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use Carbon\CarbonImmutable;
use Illuminate\Contracts\Cache\LockTimeoutException;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Validator;
use Throwable;

/**
 * Turns one event from Dispatch System into one new status row in the CMS.
 *
 * Event (JSON):
 *   id            unique event ID (the same ID twice is written once)
 *   code          ds.unloaded, ds.load.2, ds.delivered, ... (see docs/PROTOCOL.md)
 *   place         Tarlac, Visayas, ... (optional; picks a place mapping)
 *   label         "Transfer to warehouse · Tarlac" (shown in the log; name of a new status)
 *   invoice       their box number (generated or manual invoice)
 *   location_code the consolidator's location code (must be this connector's)
 *   at            when it happened (ISO 8601 with time zone)
 *   by            {name, role} the person in Dispatch System
 *   location      text for their "location" column (CAVITE HUB)
 *   trip          optional (kept for staff only)
 *   note          optional text for the customer (their "remarks" column)
 *   corrects      the event ID this one undoes, with reason (kept for staff only)
 */
class EventProcessor
{
    public static function rules(): array
    {
        return [
            'id' => ['required', 'string', 'max:64', 'regex:/^[A-Za-z0-9._:-]+$/'],
            'code' => ['required', 'string', 'max:80', 'regex:'.StatusResolver::CODE],
            'place' => ['nullable', 'string', 'max:60'],
            'label' => ['nullable', 'string', 'max:150'],
            'invoice' => ['required', 'string', 'max:40'],
            'location_code' => ['required', 'string', 'max:20'],
            'at' => ['required', 'date'],
            'by' => ['nullable', 'array'],
            'by.name' => ['nullable', 'string', 'max:100'],
            'by.role' => ['nullable', 'string', 'max:50'],
            'location' => ['nullable', 'string', 'max:191'],
            'trip' => ['nullable', 'string', 'max:50'],
            'note' => ['nullable', 'string', 'max:500'],
            'corrects' => ['nullable', 'string', 'max:64'],
            'reason' => ['nullable', 'string', 'max:200'],
        ];
    }

    /** One event as it arrives (push or pull). Returns the result for Dispatch System. */
    public static function receive(mixed $e, string $via, string $check): array
    {
        $e = is_array($e) ? $e : [];
        $v = Validator::make($e, static::rules());
        if ($v->fails()) {
            $why = 'Bad event: '.$v->errors()->first();
            AuditLog::add('refused', 'refused', [
                'event_id' => is_string($e['id'] ?? null) ? mb_substr($e['id'], 0, 64) : null,
                'invoice' => is_string($e['invoice'] ?? null) ? mb_substr($e['invoice'], 0, 40) : null,
                'check' => $check, 'message' => $why,
            ]);

            return ['id' => is_string($e['id'] ?? null) ? $e['id'] : null, 'result' => 'refused', 'message' => $why];
        }

        $event = ConnectorEvent::query()->where('event_id', $e['id'])->first();
        if ($event && in_array($event->result, ConnectorEvent::DONE, true)) {
            return $event->toResult() + ['duplicate' => true];
        }

        $event ??= ConnectorEvent::query()->create([
            'event_id' => $e['id'],
            'code' => $e['code'],
            'map_key' => StatusResolver::key($e['code'], $e['place'] ?? null),
            'invoice' => trim($e['invoice']),
            'result' => 'failed',
            'via' => $via,
            'payload' => $e,
            'corrects' => $e['corrects'] ?? null,
            'happened_at' => CarbonImmutable::parse($e['at'])->setTimezone(config('app.timezone')),
        ]);

        $mine = Settings::locationCode();
        if ($mine === null || strcasecmp(trim($e['location_code']), $mine) !== 0) {
            return static::finish($event, 'refused', $mine === null
                ? 'This connector has no location code yet (run php artisan connector:install)'
                : "Wrong consolidator: location code {$e['location_code']}, this connector is $mine", $check)->toResult();
        }

        return static::run($event, $check)->toResult();
    }

    /**
     * Works on a stored event (first time, retry, or after the mapping changed).
     * One box is written by one worker at a time (lock), so two scans of the
     * same box at the same second cannot both add a row.
     */
    public static function run(ConnectorEvent $ev, string $check = 'retry'): ConnectorEvent
    {
        $start = hrtime(true);
        $lock = Cache::lock('connector:box:'.static::boxKey($ev->invoice), 30);

        try {
            $lock->block((int) config('connector.box_lock_wait_seconds', 10));
            $ev = static::work($ev, $check);
        } catch (LockTimeoutException) {
            $ev = static::finish($ev, 'failed', 'Busy: this box is being written by another request; tried again later', $check);
        } finally {
            $lock->release();
        }

        $ev->forceFill(['took_ms' => (int) round((hrtime(true) - $start) / 1e6)])->save();

        return $ev;
    }

    public static function boxKey(string $invoice): string
    {
        return ltrim(trim($invoice), '0') ?: '0';
    }

    /** A newer status of the same box that Dispatch System already wrote (so an older event must not go on top). */
    protected static function newerSaved(ConnectorEvent $ev): ?ConnectorEvent
    {
        if (! $ev->happened_at) {
            return null;
        }

        return ConnectorEvent::query()
            ->whereIn('invoice', Cms::invoiceForms($ev->invoice))
            ->whereKeyNot($ev->getKey())
            ->where('result', 'saved')
            ->whereNull('corrected_by')
            ->whereNull('corrects')
            ->where('happened_at', '>', $ev->happened_at)
            ->orderByDesc('happened_at')
            ->first();
    }

    protected static function work(ConnectorEvent $ev, string $check): ConnectorEvent
    {
        $e = $ev->payload;
        $ev->attempts++;

        try {
            $userId = Settings::cmsUserId();
            if (! $userId) {
                return static::finish($ev, 'failed', 'The "Dispatch System" user of the CMS is not set (run php artisan connector:install)', $check);
            }

            $r = StatusResolver::resolve($e['code'], $e['place'] ?? null, $e['label'] ?? null);
            if ($r['skip']) {
                return static::finish($ev, 'skipped', $r['why'], $check);
            }
            if (! $r['status']) {
                return static::finish($ev, 'needs_mapping', $r['why'], $check);
            }
            $status = $r['status'];

            $latest = Cms::latestRow($e['invoice']);
            $base = $latest ?? Cms::bookingBase($e['invoice']);
            if (! $base) {
                return static::finish($ev, 'not_found', "Box {$e['invoice']} is not in the CMS", $check, $status);
            }

            $date = CarbonImmutable::parse($e['at'])->setTimezone(config('connector.event_timezone'))->toDateString();
            $orig = filled($e['corrects'] ?? null) ? ConnectorEvent::query()->where('event_id', $e['corrects'])->first() : null;

            if ($orig && $orig->corrected_by && $orig->corrected_by !== $ev->event_id) {
                return static::finish($ev, 'skipped', "Already undone by event {$orig->corrected_by}", $check, $status);
            }

            // Undo: remove our own wrong row (switch on + DELETE allowed), so the
            // customer sees only the right status. Rows of their staff are never touched.
            if ($orig && $orig->row_id && Settings::on('allow_delete')
                && Cms::grants()->can('DELETE', 'invoicestatuses') && Cms::deleteOwnRow($orig->row_id, $userId)) {
                $removed = $orig->row_id;
                $orig->update(['corrected_by' => $ev->event_id, 'message' => "Undone: row $removed removed"]);
                if (Settings::on('write_activity') && Cms::hasActivityLog()) {
                    try {
                        Cms::addActivity($removed, $userId, 'Wrong status row removed by Dispatch System (undone)', [
                            'old' => ['trackstatus_id' => $orig->trackstatus_id],
                            'dispatch' => ['event_id' => $e['id'], 'undoes' => $orig->event_id, 'by' => $e['by']['name'] ?? null,
                                'role' => $e['by']['role'] ?? null, 'reason' => $e['reason'] ?? null, 'at' => $e['at']],
                        ], 'deleted');
                    } catch (Throwable) {
                        // their own audit is optional
                    }
                }
                $latest = Cms::latestRow($e['invoice']);
                if ($latest && (int) $latest->trackstatus_id === (int) $status->id) {
                    return static::finish($ev, 'saved', "Wrong row $removed removed; the box is back to {$status->description}", $check, $status);
                }
                $base = $latest ?? $base;
            }

            // An old event that arrives late (a retry) must not show as the newest status.
            if (! $orig && ($newer = static::newerSaved($ev))) {
                $when = $newer->happened_at->setTimezone(config('connector.event_timezone'))->format('M j g:i A');

                return static::finish($ev, 'skipped', "Older than the box's newest status from Dispatch System ({$newer->code} at $when)", $check, $status);
            }

            // The box already has this status today (typed by their staff, or sent before): no second row.
            if (! $orig && Settings::on('skip_same_day') && ($same = Cms::sameStatusOn($base, (int) $status->id, $date))) {
                $who = (int) $same->user_id === $userId ? 'already sent by Dispatch System' : 'already typed by staff';

                return static::finish($ev, 'skipped', "The box already has this status today ($who)", $check, $status);
            }

            $rowId = Cms::addRow($base, (int) $status->id, $date, static::remarks($e, $orig), $e['location'] ?? null, $userId);

            $note = $r['created'] ? "New status #{$status->id} added to their list" : null;
            if (Settings::on('write_activity') && Cms::hasActivityLog()) {
                try {
                    Cms::addActivity($rowId, $userId, "Status \"{$status->description}\" added by Dispatch System", [
                        'attributes' => [
                            'trackstatus_id' => (int) $status->id, 'date_update' => $date,
                            'generated_invoice' => $base->generated_invoice, 'location' => $e['location'] ?? null,
                        ],
                        'dispatch' => [
                            'event_id' => $e['id'], 'by' => $e['by']['name'] ?? null, 'role' => $e['by']['role'] ?? null,
                            'trip' => $e['trip'] ?? null, 'at' => $e['at'], 'corrects' => $e['corrects'] ?? null,
                            'reason' => $e['reason'] ?? null,
                        ],
                    ]);
                } catch (Throwable $t) {
                    $note = trim(($note ? $note.'; ' : '').'activity_log not written: '.Cms::clean($t->getMessage()));
                }
            }

            if ($orig) {
                $orig->update(['corrected_by' => $ev->event_id]);
                $note = trim(($note ? $note.'; ' : '').(isset($removed) ? "Wrong row $removed removed" : 'Wrong row kept (no DELETE permission or switch off): the right status was added after it'));
            }

            return static::finish($ev, 'saved', $note, $check, $status, $rowId);
        } catch (Throwable $t) {
            report($t);

            return static::finish($ev, 'failed', Cms::clean($t->getMessage()), $check);
        }
    }

    /**
     * Text for their "remarks" column. Customers may see it on their tracking
     * page, so it is kept plain: only a note meant for the customer, never the
     * name of the driver or office person, the trip, or the word "mistake".
     * Who did it is kept for staff in activity_log and the connector's audit log.
     */
    public static function remarks(array $e, ?ConnectorEvent $orig): ?string
    {
        $note = trim((string) ($e['note'] ?? ''));

        return $note === '' ? null : mb_substr($note, 0, 1000);
    }

    protected static function finish(ConnectorEvent $ev, string $result, ?string $message, string $check, ?object $status = null, ?int $rowId = null): ConnectorEvent
    {
        $ev->fill([
            'result' => $result,
            'message' => $message === null ? null : mb_substr($message, 0, 250),
            'trackstatus_id' => $status?->id,
            'row_id' => $result === 'saved' ? $rowId : null,
            'written_at' => $result === 'saved' ? now() : $ev->written_at,
            'reported_at' => null,
        ])->save();

        $e = $ev->payload;
        $label = $status ? "{$status->description} #{$status->id}" : ($e['label'] ?? $ev->map_key);
        if (filled($e['corrects'] ?? null)) {
            $label = 'Correction → '.$label;
        }
        if ($result === 'saved' && $rowId) {
            $label .= " (row $rowId)";
        }

        AuditLog::add('event', $result, [
            'event_id' => $ev->event_id,
            'invoice' => $ev->invoice,
            'status' => $label,
            'who' => implode(' · ', array_filter([$e['by']['name'] ?? null, $e['by']['role'] ?? null, filled($e['trip'] ?? null) ? 'Trip '.$e['trip'] : null])) ?: null,
            'check' => $check,
            'message' => $message,
        ]);

        return $ev;
    }
}
CONNECTOR_FILE_END_1

# ---------------------------------------------------------------- app/Connector/Health.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Health.php' <<'CONNECTOR_FILE_END_2'
<?php

namespace App\Connector;

use App\Models\ConnectorEvent;
use App\Models\Mapping;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Support\Carbon;
use Throwable;

/**
 * How the connector is doing: for the Health page, connector:check and GET /api/v1/health.
 */
class Health
{
    public static function report(bool $withCms = true): array
    {
        $pairing = Pairing::current();
        $last = Settings::get('last_contact_at') ? Carbon::parse(Settings::get('last_contact_at')) : null;

        $cmsProblem = $withCms ? Cms::problem() : null;
        $grants = null;
        $missingTables = [];
        if ($withCms && ! $cmsProblem) {
            $missingTables = Cms::missingTables();
            try {
                $grants = Cms::grants();
            } catch (Throwable $e) {
                $cmsProblem = 'Cannot read the permissions: '.Cms::clean($e->getMessage());
            }
        }

        $online = $pairing && $last && $last->gt(now()->subMinutes(max(15, config('connector.pull_every_minutes') * 3)));

        $warnings = [];
        if (! Settings::locationCode()) {
            $warnings[] = 'No location code yet: run php artisan connector:install';
        }
        if (! Settings::cmsUserId()) {
            $warnings[] = 'The "Dispatch System" user of the CMS is not set: run php artisan connector:install';
        }
        if (! $pairing) {
            $warnings[] = 'Not paired with Dispatch System yet (Pairing and tokens → New pairing code)';
        }
        if ($cmsProblem) {
            $warnings[] = 'CMS database: '.$cmsProblem;
        }
        if ($missingTables) {
            $warnings[] = 'Missing tables in the CMS: '.implode(', ', $missingTables);
        }
        if ($grants && $grants->missing()) {
            $warnings[] = 'The MySQL user needs: '.implode(', ', $grants->missing()).' (php artisan connector:grants)';
        }
        if ($grants && $grants->extra()) {
            $warnings[] = 'The MySQL user may do more than needed: '.implode(', ', array_slice($grants->extra(), 0, 6));
        }
        if ($grants && $grants->checked() && Settings::on('allow_delete') && ! $grants->can('DELETE', 'invoicestatuses')) {
            $warnings[] = 'No DELETE on invoicestatuses: an undone status adds a row with the right status instead of removing the wrong one (php artisan connector:grants)';
        }
        $host = (string) parse_url((string) config('app.url'), PHP_URL_HOST);
        if (config('app.debug') && $host !== '' && ! preg_match('/(\.test|localhost|127\.0\.0\.1)$/', $host)) {
            $warnings[] = 'APP_DEBUG is on in .env: set APP_DEBUG=false on a live server (errors could show details)';
        }
        if (! Settings::get('setup_done_at') && User::query()->exists() && ! Settings::locationCode()) {
            $warnings[] = 'Setup is not finished: php artisan connector:setup-link';
        }
        if (Settings::on('ip_lock') && ! config('connector.allowed_ips')) {
            $warnings[] = "\"Only accept Dispatch System's IP\" is on, but DISPATCH_ALLOWED_IPS in .env is empty (no IP lock yet)";
        }
        if (config('connector.mode') === 'pull' && Settings::get('last_pull_error')) {
            $warnings[] = 'Last pull failed: '.Settings::get('last_pull_error');
        }

        $waiting = ConnectorEvent::query()->whereIn('result', ConnectorEvent::WAITING)
            ->selectRaw('result, count(*) as n')->groupBy('result')->pluck('n', 'result')->map(fn ($n) => (int) $n)->all();

        return [
            'ok' => ! $cmsProblem && ! $missingTables && (! $grants || ! $grants->missing()) && Settings::locationCode() && Settings::cmsUserId(),
            'online' => (bool) $online,
            'status' => ! $pairing ? 'Not paired' : ($online ? 'Online' : ($last ? 'No contact for '.$last->diffForHumans(null, true) : 'Waiting for Dispatch System')),
            'version' => config('connector.version'),
            'mode' => config('connector.mode') === 'pull' ? 'pull' : 'push',
            'mode_text' => config('connector.mode') === 'pull' ? 'Pull (every '.config('connector.pull_every_minutes').' min)' : 'Push (HTTPS)',
            'location' => ['code' => Settings::locationCode(), 'name' => Settings::get('location_name')],
            'cms' => [
                'ok' => $withCms ? ! $cmsProblem : null,
                'problem' => $cmsProblem,
                'database' => config('database.connections.cms.database'),
                'user' => config('database.connections.cms.username'),
                'dispatch_user' => Settings::get('cms_user_name'),
                'permissions' => $grants?->summary(),
            ],
            'paired' => $pairing ? [
                'with' => $pairing->dispatch_url, 'since' => $pairing->created_at?->toIso8601String(),
                'last_used' => $pairing->last_used_at?->toIso8601String(),
            ] : null,
            'rows_today' => ConnectorEvent::query()->where('result', 'saved')->where('written_at', '>=', now()->startOfDay())->count(),
            'last_received' => $last?->toIso8601String(),
            'last_received_text' => $last ? $last->diffForHumans() : 'never',
            'mapping_rows' => Mapping::query()->count(),
            'waiting' => $waiting,
            'speed_ms' => ($avg = ConnectorEvent::query()->whereNotNull('took_ms')->latest('id')->limit(200)->pluck('took_ms')->avg()) === null ? null : round($avg, 1),
            'warnings' => $warnings,
            'time' => now()->toIso8601String(),
        ];
    }
}
CONNECTOR_FILE_END_2

# ---------------------------------------------------------------- app/Connector/Setup.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Setup.php' <<'CONNECTOR_FILE_END_3'
<?php

namespace App\Connector;

use App\Models\AuditLog;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Str;
use Throwable;

/**
 * The browser setup (/setup): opened only with a one-time link from
 * `php artisan connector:setup-link` (or Admin → Settings → Run setup again),
 * locked again when finished.
 */
class Setup
{
    public const LINK_MINUTES = 30;

    public const SESSION = 'connector_setup_until';

    public const STEPS = [
        1 => ['Admin login', 'You, for /admin'],
        2 => ['CMS database', 'Their database, tested'],
        3 => ['Permissions', 'Checked for you'],
        4 => ['Consolidator', 'Code, user, branch'],
        5 => ['Connect to Dispatch', 'Pairing code'],
        6 => ['Done', 'Locked, running'],
    ];

    public static function makeLink(string $base, string $by): string
    {
        $token = Str::random(40);
        Settings::set('setup_token_hash', hash('sha256', $token));
        Settings::set('setup_token_expires', now()->addMinutes(static::LINK_MINUTES)->toIso8601String());
        AuditLog::add('install', 'saved', ['who' => $by, 'message' => 'Setup link made (valid '.static::LINK_MINUTES.' min, once)', 'ip' => null]);

        return rtrim($base, '/').'/setup/'.$token;
    }

    /** Uses the one-time token. True when it was valid (it cannot be used again). */
    public static function redeem(string $token): bool
    {
        $hash = Settings::get('setup_token_hash');
        $until = Settings::get('setup_token_expires');
        if (! $hash || ! $until || Carbon::parse($until)->isPast() || ! hash_equals($hash, hash('sha256', $token))) {
            return false;
        }
        Settings::forget('setup_token_hash', 'setup_token_expires');

        return true;
    }

    /** What is done, step by step (the wizard opens at the first step not done). */
    public static function status(): array
    {
        $cmsOk = false;
        $grantsOk = false;
        try {
            $cmsOk = filled(config('database.connections.cms.database')) && Cms::problem() === null && ! Cms::missingTables();
            $grantsOk = $cmsOk && ! Cms::grants()->missing();
        } catch (Throwable) {
            // shown on the step itself
        }

        return [
            1 => User::query()->exists(),
            2 => $cmsOk,
            3 => $grantsOk,
            4 => (bool) (Settings::locationCode() && Settings::cmsUserId()),
            5 => (bool) Pairing::current(),
            6 => (bool) Settings::get('setup_done_at'),
        ];
    }

    public static function firstOpen(array $status): int
    {
        foreach ($status as $n => $ok) {
            if (! $ok) {
                return $n;
            }
        }

        return 6;
    }

    /**
     * Tries a CMS connection with what was typed. Returns [null, info] when it works,
     * else [reason, null]. Nothing is saved here.
     */
    public static function tryCms(array $in): array
    {
        $cfg = array_merge(config('connector.cms'), array_filter([
            'host' => $in['host'] ?? null, 'port' => $in['port'] ?? null, 'database' => $in['database'] ?? null,
            'username' => $in['username'] ?? null, 'password' => $in['password'] ?? null,
        ], fn ($v) => $v !== null && $v !== ''));
        $cfg['driver'] = config('database.connections.cms.driver', 'mysql');
        config(['database.connections.cms_try' => $cfg]);
        DB::purge('cms_try');

        try {
            $db = DB::connection('cms_try');
            $db->getPdo();
            $missing = array_values(array_filter(Cms::NEEDS, fn ($t) => ! $db->getSchemaBuilder()->hasTable($t)));
            if ($missing) {
                return ['Connected, but these tables are missing: '.implode(', ', $missing).'. Is it the right database?', null];
            }
            $version = in_array($db->getDriverName(), ['mysql', 'mariadb'], true) ? 'MySQL '.$db->selectOne('select version() as v')->v : $db->getDriverName();

            return [null, $version.' · '.$db->table('trackstatuses')->count().' statuses · newest status row #'.number_format((int) $db->table('invoicestatuses')->max('id'))];
        } catch (Throwable $e) {
            $msg = $e->getMessage();
            if (filled($cfg['password'] ?? null)) {
                $msg = str_replace((string) $cfg['password'], '••••', $msg);
            }

            return [mb_substr(preg_replace('/\s*\(Connection: .*$/s', '', $msg), 0, 240), null];
        } finally {
            DB::purge('cms_try');
        }
    }

    /** Saves the CMS login in .env and uses it at once. */
    public static function saveCms(array $in): void
    {
        $pairs = [
            'CMS_DB_HOST' => $in['host'], 'CMS_DB_PORT' => $in['port'] ?: '3306',
            'CMS_DB_DATABASE' => $in['database'], 'CMS_DB_USERNAME' => $in['username'],
        ];
        if (filled($in['password'] ?? null)) {
            $pairs['CMS_DB_PASSWORD'] = $in['password'];
        }
        EnvFile::set($pairs);

        config([
            'database.connections.cms.host' => $in['host'], 'database.connections.cms.port' => $pairs['CMS_DB_PORT'],
            'database.connections.cms.database' => $in['database'], 'database.connections.cms.username' => $in['username'],
        ]);
        if (filled($in['password'] ?? null)) {
            config(['database.connections.cms.password' => $in['password']]);
        }
        DB::purge('cms');
    }
}
CONNECTOR_FILE_END_3

# ---------------------------------------------------------------- app/Console/Commands/ConnectorSetupLink.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorSetupLink.php' <<'CONNECTOR_FILE_END_4'
<?php

namespace App\Console\Commands;

use App\Connector\EnvFile;
use App\Connector\Setup;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Str;

/**
 * The only command needed on their server (Plesk → Laravel Toolkit → Artisan).
 * Makes .env, the key and the SQLite the first time, updates the tables,
 * then gives a one-time link to the setup wizard.
 */
class ConnectorSetupLink extends Command
{
    protected $signature = 'connector:setup-link {--url= : The connector address, e.g. https://connector.forexcalgary.ca}';

    protected $description = 'Prepare the connector and give a one-time link (30 min) to the setup wizard in the browser';

    public function handle(): int
    {
        $env = base_path('.env');
        if (! is_file($env)) {
            copy(base_path('.env.example'), $env);
            EnvFile::set(['APP_ENV' => 'production', 'APP_DEBUG' => 'false']);
            $this->line('  ✓ .env made from .env.example (production, no debug)');
        }
        if (blank(EnvFile::get('APP_KEY'))) {
            EnvFile::set(['APP_KEY' => 'base64:'.base64_encode(random_bytes(32))]);
            $this->line('  ✓ App key made');
        }
        $sqlite = database_path('database.sqlite');
        if (config('database.default') === 'sqlite' && ! is_file($sqlite) && blank(env('DB_DATABASE'))) {
            touch($sqlite);
            $this->line('  ✓ Own database made: database/database.sqlite');
        }
        Artisan::call('migrate', ['--force' => true]);
        $this->line('  ✓ Own database tables up to date');

        $url = (string) ($this->option('url') ?: config('app.url'));
        $local = $url === '' || Str::contains($url, ['localhost', '127.0.0.1']) && ! $this->option('url');
        $link = Setup::makeLink($local ? 'https://YOUR-CONNECTOR-ADDRESS' : $url, 'terminal');

        $this->newLine();
        $this->line('  Open this link in the browser (valid '.Setup::LINK_MINUTES.' minutes, works once):');
        $this->newLine();
        $this->line("  <options=bold>$link</>");
        if ($local) {
            $this->newLine();
            $this->line('  Put your connector address in place of https://YOUR-CONNECTOR-ADDRESS,');
            $this->line('  or run again with: php artisan connector:setup-link --url=https://connector.example.com');
        }

        return self::SUCCESS;
    }
}
CONNECTOR_FILE_END_4

# ---------------------------------------------------------------- app/Console/Commands/ConnectorSimulate.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorSimulate.php' <<'CONNECTOR_FILE_END_5'
<?php

namespace App\Console\Commands;

use App\Connector\Cms;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Models\ConnectorEvent;
use Illuminate\Console\Command;
use Illuminate\Http\Client\Response;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Storage;
use Illuminate\Support\Str;

/**
 * LOCAL TEST ONLY: acts like Dispatch System. Pairs with this connector and
 * sends real signed webhooks to it (APP_URL), so you can test against a copy
 * of a CMS before Part 47 exists. Refuses to run when APP_ENV=production.
 *
 *   php artisan connector:simulate statuses
 *   php artisan connector:simulate map ds.unloaded=6 ds.load.1=7 ds.delivered=15
 *   php artisan connector:simulate send --invoice=0110457 --code=ds.delivered
 *   php artisan connector:simulate send --invoice=0110457 --code=ds.delivered --twice
 *   php artisan connector:simulate undo --invoice=0110457 --code=ds.load.1
 *   php artisan connector:simulate send --invoice=0110457 --code=ds.delivered --location-code=07
 *   php artisan connector:simulate load --count=2000 --code=ds.unloaded      (real boxes of the CMS copy)
 *   php artisan connector:simulate cleanup                                  (removes the rows the test added)
 */
class ConnectorSimulate extends Command
{
    protected $signature = 'connector:simulate
        {action=send : pair | statuses | map | send | undo | rows | load | cleanup}
        {pairs?* : for map: key=their_status_id (ds.delivered=15)}
        {--invoice= : Their box number}
        {--code=ds.delivered : Our event code}
        {--place= : Place (Tarlac, Visayas...)}
        {--label= : Label shown in the log}
        {--note= : Text for the customer (remarks)}
        {--by=Test Driver : Person in Dispatch System}
        {--role=driver}
        {--location= : Their location column (CAVITE HUB)}
        {--location-code= : Default: this connector\'s code}
        {--twice : Send the same event two times (duplicate test)}
        {--url= : Connector address (default APP_URL)}
        {--count=500 : load: how many boxes}
        {--batch=200 : load: events per request (like Dispatch System)}';

    protected $description = 'LOCAL TEST ONLY: act like Dispatch System and send signed webhooks to this connector';

    protected const FILE = 'connector-simulate.json';

    public function handle(): int
    {
        if (app()->isProduction()) {
            $this->error('connector:simulate is for local testing only (APP_ENV=production).');

            return self::FAILURE;
        }

        return match ($this->argument('action')) {
            'pair' => $this->pair() ? self::SUCCESS : self::FAILURE,
            'statuses' => $this->statuses(),
            'map' => $this->map(),
            'send' => $this->send(),
            'undo' => $this->send(undo: true),
            'rows' => $this->rows((string) $this->option('invoice')),
            'load' => $this->load_test(),
            'cleanup' => $this->cleanup(),
            default => $this->bad('Unknown action. Use: pair, statuses, map, send, undo, rows, load, cleanup'),
        };
    }

    // ───────────────────────── actions

    protected function pair(): bool
    {
        $code = PairingCode::make('simulate');
        $res = $this->http()->post($this->base().'/api/v1/pair', [
            'code' => $code, 'dispatch_url' => 'https://simulated-dispatch.test', 'dispatch_name' => 'Simulated Dispatch System',
        ]);
        if ($res->status() !== 201) {
            $this->error("Pairing failed (HTTP {$res->status()}): ".Str::limit($res->body(), 300));

            return false;
        }
        $this->save(['token' => $res->json('token'), 'secret' => $res->json('secret'), 'url' => $this->base()]);
        $this->info("Paired as a simulated Dispatch System with code $code (token kept in storage/app/private/".self::FILE.').');

        return true;
    }

    protected function statuses(): int
    {
        $res = $this->signed('GET', '/api/v1/statuses');
        if (! $res?->successful()) {
            return $this->failed($res);
        }
        $ph = $res->json('ph_branch_id');
        $map = collect($res->json('mapping'))->keyBy('trackstatus_id');
        $this->table(['id', 'Their status', 'Active', 'Mapped from'], collect($res->json('statuses'))
            ->where('branch_id', $ph)
            ->map(fn ($s) => [$s['id'], $s['description'], $s['is_active'] ? 'yes' : 'no', $map->get($s['id'])['key'] ?? ''])
            ->values()->all());

        return self::SUCCESS;
    }

    protected function map(): int
    {
        $pairs = $this->argument('pairs');
        if (! $pairs) {
            return $this->bad('Give key=id pairs, e.g. connector:simulate map ds.unloaded=6 ds.load.1=7 ds.delivered=15 ds.waiting_next_try=skip');
        }
        $now = $this->signed('GET', '/api/v1/statuses');
        if (! $now?->successful()) {
            return $this->failed($now);
        }
        // PUT replaces the whole mapping, so start from what is there now.
        $rows = collect($now->json('mapping'))->keyBy('key')->map(fn ($m) => ['key' => $m['key'], 'trackstatus_id' => $m['trackstatus_id'], 'skip' => (bool) $m['skip']]);
        foreach ($pairs as $pair) {
            [$key, $id] = array_pad(explode('=', $pair, 2), 2, '');
            $rows[$key] = ['key' => $key, 'trackstatus_id' => $id === 'skip' ? null : (int) $id, 'skip' => $id === 'skip'];
        }

        $res = $this->signed('PUT', '/api/v1/mapping', ['rows' => $rows->values()->all()]);
        if (! $res?->successful()) {
            return $this->failed($res);
        }
        $this->info("Mapping saved ({$res->json('saved')} rows). Waiting events sent again: {$res->json('retried')}.");

        return self::SUCCESS;
    }

    protected function send(bool $undo = false): int
    {
        $invoice = trim((string) $this->option('invoice'));
        if ($invoice === '') {
            return $this->bad('Add --invoice=THEIR_BOX_NUMBER (e.g. --invoice=0110457)');
        }

        $last = $this->load()['last'][$invoice] ?? null;
        if ($undo && ! $last) {
            return $this->bad("Nothing sent for box $invoice yet in this test, so nothing to undo.");
        }

        $event = array_filter([
            'id' => 'sim-'.Str::lower((string) Str::ulid()),
            'code' => $this->option('code'),
            'place' => $this->option('place'),
            'label' => $this->option('label') ?? Str::of($this->option('code'))->after('ds.')->replace(['_', '.'], ' ')->title()->toString(),
            'invoice' => $invoice,
            'location_code' => $this->option('location-code') ?? Settings::locationCode() ?? '01',
            'at' => now()->toIso8601String(),
            'by' => ['name' => $undo ? 'Test Office' : $this->option('by'), 'role' => $undo ? 'office' : $this->option('role')],
            'location' => $this->option('location'),
            'trip' => $undo ? null : 'SIM-'.now()->format('His'),
            'note' => $this->option('note'),
            'corrects' => $undo ? $last : null,
            'reason' => $undo ? 'tapped by mistake (test)' : null,
        ], fn ($v) => $v !== null && $v !== '');

        $times = $this->option('twice') ? 2 : 1;
        for ($i = 1; $i <= $times; $i++) {
            $res = $this->signed('POST', '/api/v1/events', ['events' => [$event]]);
            if (! $res?->successful()) {
                return $this->failed($res);
            }
            $r = $res->json('results.0');
            $this->line(sprintf(
                '  %s %s → <options=bold>%s</>%s%s',
                $times > 1 ? "#$i" : '',
                $undo ? "undo of $last" : $event['code'],
                $r['result'],
                ! empty($r['duplicate']) ? ' (duplicate: same event id, nothing new)' : '',
                $r['message'] ? ' · '.$r['message'] : '',
            ));
        }

        $data = $this->load();
        if ($undo) {
            unset($data['last'][$invoice]); // one undo per sent event
        } elseif (($r['result'] ?? '') === 'saved') {
            $data['last'][$invoice] = $event['id'];
        }
        $this->save($data);

        return $this->rows($invoice);
    }

    /**
     * Load test: the newest N boxes of the CMS copy get one event each, sent in
     * batches like Dispatch System's Outbox (one request at a time).
     */
    protected function load_test(): int
    {
        $count = max(1, min(10000, (int) $this->option('count')));
        $batch = max(1, min((int) config('connector.max_batch'), (int) $this->option('batch')));
        $boxes = Cms::db()->table('invoicestatuses')->select('generated_invoice')->groupBy('generated_invoice')
            ->orderByRaw('max(id) desc')->limit($count)->pluck('generated_invoice');
        if ($boxes->isEmpty()) {
            return $this->bad('No boxes in the CMS copy.');
        }
        $this->line("  Sending {$boxes->count()} × {$this->option('code')} in batches of {$batch}…");

        $tally = [];
        $all = microtime(true);
        $run = 'load-'.now()->format('His');
        $boxes->chunk($batch)->values()->each(function ($chunk, $i) use (&$tally, $run) {
            $events = $chunk->values()->map(fn ($inv, $n) => [
                'id' => 'sim-'.$run.'-'.$i.'-'.$n, 'code' => $this->option('code'), 'label' => 'Load test',
                'invoice' => (string) $inv, 'location_code' => Settings::locationCode() ?? '01',
                'at' => now()->toIso8601String(), 'by' => ['name' => 'Load test', 'role' => 'test'],
                'location' => $this->option('location'),
            ])->all();
            $t = microtime(true);
            $res = $this->signed('POST', '/api/v1/events', ['events' => $events]);
            $ms = (int) round((microtime(true) - $t) * 1000);
            $counts = collect($res?->json('results') ?? [])->countBy('result')->all();
            foreach ($counts as $k => $n) {
                $tally[$k] = ($tally[$k] ?? 0) + $n;
            }
            $this->line(sprintf('  batch %d · %d events · HTTP %s · %d ms · %s', $i + 1, count($events), $res?->status() ?? '—', $ms,
                collect($counts)->map(fn ($n, $k) => "$k $n")->implode(', ')));
        });

        $secs = round(microtime(true) - $all, 1);
        $this->newLine();
        $this->info("  Done: {$boxes->count()} events in {$secs} s · ".collect($tally)->map(fn ($n, $k) => "$k $n")->implode(' · '));
        $this->line('  The test rows are only in this CMS copy. Remove them with: php artisan connector:simulate cleanup');

        return self::SUCCESS;
    }

    /** Removes from the CMS copy every row that a simulated event added. */
    protected function cleanup(): int
    {
        $userId = Settings::cmsUserId();
        $events = ConnectorEvent::query()->where('event_id', 'like', 'sim-%')->whereNotNull('row_id')->get();
        $removed = 0;
        foreach ($events as $ev) {
            $removed += $userId && Cms::deleteOwnRow($ev->row_id, $userId) ? 1 : 0;
            $ev->forceFill(['row_id' => null, 'message' => 'Test row removed (simulate cleanup)'])->save();
        }
        $this->info("  Removed $removed test row(s) from the CMS copy.");

        return self::SUCCESS;
    }

    /** The newest status rows of a box in the CMS copy (to see what the customer would see). */
    protected function rows(string $invoice): int
    {
        if ($invoice === '') {
            return $this->bad('Add --invoice=THEIR_BOX_NUMBER');
        }
        $latest = Cms::latestRow($invoice);
        if (! $latest) {
            $this->warn("  Box $invoice has no status rows in the CMS.");

            return self::SUCCESS;
        }
        $rows = Cms::db()->table('invoicestatuses as i')
            ->leftJoin('trackstatuses as t', 't.id', '=', 'i.trackstatus_id')
            ->where('i.generated_invoice', $latest->generated_invoice)
            ->orderByDesc('i.id')->limit(6)
            ->get(['i.id', 'i.date_update', 't.description', 'i.user_id', 'i.location', 'i.remarks']);

        $this->newLine();
        $this->line("  Box {$latest->generated_invoice} in the CMS (newest first, as the customer's tracking would show):");
        $this->table(['row', 'date', 'status', 'by user', 'location', 'remarks'], $rows->map(fn ($r) => [
            $r->id, substr((string) $r->date_update, 0, 10), $r->description,
            (int) $r->user_id === Settings::cmsUserId() ? 'Dispatch System' : '#'.$r->user_id,
            $r->location ?? '', Str::limit((string) $r->remarks, 40),
        ])->all());

        return self::SUCCESS;
    }

    // ───────────────────────── helpers

    protected function signed(string $method, string $path, ?array $data = null): ?Response
    {
        $creds = $this->load();
        if (empty($creds['token']) || ($creds['url'] ?? null) !== $this->base()) {
            if (! $this->pair()) {
                return null;
            }
            $creds = $this->load();
        }
        $body = $data === null ? '' : json_encode($data, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
        $time = time();
        $req = $this->http()->withHeaders([
            'Authorization' => 'Bearer '.$creds['token'],
            Signature::TIME => (string) $time,
            Signature::SIGN => Signature::make($creds['secret'], $time, $method, $path, $body),
        ]);
        $url = $this->base().$path;

        $res = $method === 'GET' ? $req->get($url) : $req->withBody($body, 'application/json')->send($method, $url);
        if ($res->status() === 401) { // token revoked or the connector was paired again: pair once more
            $this->save(['last' => $creds['last'] ?? []]);
            $this->warn('  The test token was refused; pairing again…');
            if (! $this->pair()) {
                return $res;
            }

            return $this->signed($method, $path, $data);
        }

        return $res;
    }

    protected function http()
    {
        $local = preg_match('/^https?:\/\/(localhost|127\.0\.0\.1|[^\/]+\.test)(:\d+)?$/', $this->base()) === 1;

        // Herd's own certificate is not known to PHP; skip the check only for local addresses.
        return Http::acceptJson()->timeout(30)->withOptions($local ? ['verify' => false] : []);
    }

    protected function base(): string
    {
        return rtrim((string) ($this->option('url') ?: config('app.url')), '/');
    }

    protected function load(): array
    {
        $raw = Storage::disk('local')->get(self::FILE);

        return $raw ? (json_decode($raw, true) ?: []) : [];
    }

    protected function save(array $data): void
    {
        Storage::disk('local')->put(self::FILE, json_encode($data + ['last' => $this->load()['last'] ?? []], JSON_PRETTY_PRINT));
    }

    protected function failed(?Response $res): int
    {
        if ($res) {
            $this->error("The connector answered HTTP {$res->status()}: ".Str::limit($res->body(), 400));
            if (in_array($res->status(), [404, 0], true)) {
                $this->line('  Is APP_URL right? It must be the address this connector opens at (https://dispatch-connector.test).');
            }
        }

        return self::FAILURE;
    }

    protected function bad(string $message): int
    {
        $this->error($message);

        return self::FAILURE;
    }
}
CONNECTOR_FILE_END_5

# ---------------------------------------------------------------- app/Filament/Pages/SettingsPage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/SettingsPage.php' <<'CONNECTOR_FILE_END_6'
<?php

namespace App\Filament\Pages;

use App\Connector\Settings;
use App\Connector\Setup;
use App\Models\AuditLog;
use Filament\Actions\Action;
use Filament\Notifications\Notification;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Illuminate\Support\Facades\Auth;

class SettingsPage extends Page
{
    protected static ?string $title = 'Settings';

    protected static ?string $slug = 'settings';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedAdjustmentsHorizontal;

    protected static ?int $navigationSort = 5;

    protected string $view = 'filament.pages.settings';

    protected function getHeaderActions(): array
    {
        return [
            Action::make('setup')->label('Run setup again')->icon(Heroicon::OutlinedWrenchScrewdriver)->color('gray')
                ->requiresConfirmation()
                ->modalHeading('Open the setup wizard?')
                ->modalDescription('To change the CMS database, the location code, the "Dispatch System" user or pair again. Nothing changes until you save a step.')
                ->action(fn () => redirect()->to(Setup::makeLink(request()->root(), Auth::user()->email))),
        ];
    }

    public function toggle(string $key): void
    {
        abort_unless(array_key_exists($key, Settings::SWITCHES), 404);
        $on = ! Settings::on($key);
        Settings::set($key, $on);
        AuditLog::add('setting', 'saved', [
            'who' => Auth::user()?->email,
            'message' => Settings::SWITCHES[$key][0].': '.($on ? 'on' : 'off'),
        ]);
        Notification::make()->title(Settings::SWITCHES[$key][0].': '.($on ? 'on' : 'off'))->success()->send();
    }

    protected function getViewData(): array
    {
        return [
            'switches' => collect(Settings::SWITCHES)->map(fn ($s, $k) => ['key' => $k, 'title' => $s[0], 'help' => $s[1], 'on' => Settings::on($k)]),
            'env' => [
                ['CONNECTOR_MODE', config('connector.mode'), 'push or pull'],
                ['DISPATCH_URL', config('connector.dispatch_url'), ''],
                ['DISPATCH_ALLOWED_IPS', implode(', ', config('connector.allowed_ips')) ?: '(empty)', 'for the IP lock'],
                ['CMS_DB_DATABASE', config('database.connections.cms.database') ?: '(empty)', ''],
                ['CMS_DB_USERNAME', config('database.connections.cms.username') ?: '(empty)', 'limited user'],
                ['CMS_DB_PASSWORD', filled(config('database.connections.cms.password')) ? '••••••••' : '(empty)', 'never sent to Dispatch System'],
            ],
        ];
    }
}
CONNECTOR_FILE_END_6

# ---------------------------------------------------------------- app/Http/Controllers/Connector/ApiController.php
mkdir -p 'app/Http/Controllers/Connector'
cat > 'app/Http/Controllers/Connector/ApiController.php' <<'CONNECTOR_FILE_END_7'
<?php

namespace App\Http\Controllers\Connector;

use App\Connector\Cms;
use App\Connector\EventProcessor;
use App\Connector\Health;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\StatusResolver;
use App\Http\Controllers\Controller;
use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;

/**
 * What Dispatch System calls. All but /pair need the token and the signature
 * (see App\Http\Middleware\DispatchAuth and docs/PROTOCOL.md).
 */
class ApiController extends Controller
{
    /** POST /api/v1/pair  {code, dispatch_url?, dispatch_name?}  → token + secret, once. */
    public function pair(Request $request): JsonResponse
    {
        $data = $request->validate([
            'code' => ['required', 'string', 'max:20'],
            'dispatch_url' => ['nullable', 'url', 'max:250'],
            'dispatch_name' => ['nullable', 'string', 'max:250'],
        ]);

        $done = PairingCode::redeem($data['code'], $data['dispatch_url'] ?? null, $data['dispatch_name'] ?? null, $request->ip());
        if (! $done) {
            return response()->json(['message' => 'Wrong or expired pairing code. Make a new code on the connector.'], 422);
        }
        [$token, $secret, $pairing] = $done;
        Settings::set('last_contact_at', now()->toIso8601String());

        return response()->json([
            'token' => $token,
            'secret' => $secret,
            'key_id' => $pairing->key_id,
            'connector' => $this->about(),
        ], 201);
    }

    /** GET /api/v1/health */
    public function health(): JsonResponse
    {
        return response()->json(Health::report());
    }

    /** GET /api/v1/statuses → their status list (to make the mapping in Dispatch System). */
    public function statuses(): JsonResponse
    {
        return response()->json([
            'connector' => $this->about(),
            'ph_branch_id' => Settings::phBranchId(),
            'statuses' => Cms::statuses(),
            'mapping' => Mapping::query()->orderBy('key')->get(['key', 'trackstatus_id', 'skip', 'source']),
        ]);
    }

    /** PUT /api/v1/mapping  {rows: [{key, trackstatus_id, skip}]}  → replaces the whole copy. */
    public function mapping(Request $request): JsonResponse
    {
        $data = $request->validate([
            'rows' => ['present', 'array', 'max:500'],
            'rows.*.key' => ['required', 'string', 'max:140', 'regex:'.StatusResolver::KEY, 'distinct'],
            'rows.*.trackstatus_id' => ['nullable', 'integer', 'min:1'],
            'rows.*.skip' => ['nullable', 'boolean'],
        ]);

        $ph = Settings::phBranchId();
        $ids = collect($data['rows'])->pluck('trackstatus_id')->filter()->unique()->values();
        $found = $ids->isEmpty() ? collect() : Cms::db()->table('trackstatuses')->whereIn('id', $ids)->get()->keyBy('id');
        $errors = [];
        foreach ($data['rows'] as $i => $r) {
            $id = $r['trackstatus_id'] ?? null;
            if (! $id) {
                continue;
            }
            $s = $found->get($id);
            if (! $s) {
                $errors["rows.$i.trackstatus_id"] = ["Their status #$id does not exist"];
            } elseif ((int) $s->branch_id !== $ph) {
                $errors["rows.$i.trackstatus_id"] = ["#$id {$s->description} is not a Philippines status (branch $ph)"];
            } elseif (! $s->is_active) {
                $errors["rows.$i.trackstatus_id"] = ["#$id {$s->description} is turned off in their CMS"];
            }
        }
        if ($errors) {
            return response()->json(['message' => 'Some statuses cannot be used', 'errors' => $errors], 422);
        }

        DB::transaction(function () use ($data) {
            Mapping::query()->delete();
            foreach ($data['rows'] as $r) {
                Mapping::query()->create([
                    'key' => $r['key'], 'trackstatus_id' => $r['trackstatus_id'] ?? null,
                    'skip' => (bool) ($r['skip'] ?? false), 'source' => 'dispatch',
                ]);
            }
        });
        AuditLog::add('mapping', 'saved', [
            'check' => $request->attributes->get('check'),
            'message' => 'Mapping updated by Dispatch System ('.count($data['rows']).' rows)',
        ]);

        // Events that waited for a mapping go now (the rest by the next retry).
        $done = 0;
        foreach (ConnectorEvent::query()->where('result', 'needs_mapping')->orderBy('id')->limit(200)->get() as $ev) {
            EventProcessor::run($ev, 'mapping changed');
            $done++;
        }

        return response()->json(['saved' => count($data['rows']), 'retried' => $done]);
    }

    /** POST /api/v1/events  {events: [...]}  → one result per event, same order. */
    public function events(Request $request): JsonResponse
    {
        $events = $request->input('events');
        if (! is_array($events) || ! array_is_list($events)) {
            return response()->json(['message' => 'Send {"events": [ ... ]}'], 422);
        }
        if (count($events) > config('connector.max_batch')) {
            return response()->json(['message' => 'At most '.config('connector.max_batch').' events per request'], 413);
        }

        // One batch at a time: a second batch while one is running is told to come back.
        $lock = Cache::lock('connector:events', 120);
        if (! $lock->get()) {
            return response()->json(['message' => 'Busy with another batch. Send again in a few seconds.'], 503)->header('Retry-After', '15');
        }

        try {
            $check = (string) $request->attributes->get('check');
            $start = microtime(true);
            $budget = (float) config('connector.time_budget_seconds');
            $busy = 0;
            $results = [];
            foreach ($events as $e) {
                // Stop before PHP's time limit: the rest is answered "busy" and sent again (nothing is stored for them).
                if (microtime(true) - $start > $budget) {
                    $busy++;
                    $results[] = ['id' => is_array($e) && is_string($e['id'] ?? null) ? $e['id'] : null, 'result' => 'busy', 'message' => 'Not done yet: send again'];

                    continue;
                }
                $results[] = EventProcessor::receive($e, 'push', $check);
            }
        } finally {
            $lock->release();
        }

        $res = response()->json(['results' => $results]);

        return $busy ? $res->header('Retry-After', '10') : $res;
    }

    /** GET /api/v1/results?since=ISO  → events whose result changed (retries, mapping). */
    public function results(Request $request): JsonResponse
    {
        $request->validate(['since' => ['required', 'date']]);
        $since = Carbon::parse($request->query('since'));

        $rows = ConnectorEvent::query()->where('updated_at', '>', $since)->orderBy('updated_at')->limit(500)->get();

        return response()->json([
            'results' => $rows->map->toResult()->values(),
            'until' => $rows->last()?->updated_at?->toIso8601String() ?? $since->toIso8601String(),
        ]);
    }

    protected function about(): array
    {
        return [
            'name' => config('app.name'),
            'version' => config('connector.version'),
            'mode' => config('connector.mode'),
            'location_code' => Settings::locationCode(),
            'location_name' => Settings::get('location_name'),
        ];
    }
}
CONNECTOR_FILE_END_7

# ---------------------------------------------------------------- app/Http/Controllers/Connector/SetupController.php
mkdir -p 'app/Http/Controllers/Connector'
cat > 'app/Http/Controllers/Connector/SetupController.php' <<'CONNECTOR_FILE_END_8'
<?php

namespace App\Http\Controllers\Connector;

use App\Connector\Cms;
use App\Connector\EnvFile;
use App\Connector\Grants;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Setup;
use App\Http\Controllers\Controller;
use App\Models\AuditLog;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Str;
use Illuminate\Validation\Rules\Password;
use Illuminate\View\View;
use Throwable;

/**
 * The 6-step setup wizard (board 78). Opens only with the one-time link.
 */
class SetupController extends Controller
{
    /** GET /setup/{token}: the one-time link. */
    public function enter(Request $request, string $token): RedirectResponse|View
    {
        if (! Setup::redeem($token)) {
            return view('setup.closed', ['why' => 'This setup link is wrong, used or older than '.Setup::LINK_MINUTES.' minutes. Make a new one: php artisan connector:setup-link (or Admin → Settings → Run setup again).']);
        }
        $request->session()->regenerate();
        $request->session()->put(Setup::SESSION, now()->addHours(2)->getTimestamp());
        Settings::forget('setup_done_at');

        // Remember the real address of this connector (used in the pairing step).
        $root = $request->root();
        if (! Str::contains($root, ['localhost', '127.0.0.1']) && config('app.url') !== $root) {
            try {
                EnvFile::set(['APP_URL' => $root]);
                config(['app.url' => $root]);
            } catch (Throwable) {
                // not needed to go on
            }
        }
        AuditLog::add('install', 'saved', ['message' => 'Setup opened with the one-time link']);

        return redirect('/setup');
    }

    /** GET /setup?step=N */
    public function show(Request $request): View
    {
        $status = Setup::status();
        $open = Setup::firstOpen($status);
        $step = (int) $request->query('step', $open);
        $step = max(1, min($step, $open));

        $data = ['step' => $step, 'status' => $status, 'open' => $open, 'steps' => Setup::STEPS];

        if ($step === 2) {
            $data['db'] = [
                'host' => config('database.connections.cms.host') ?: 'localhost',
                'port' => config('database.connections.cms.port') ?: '3306',
                'database' => config('database.connections.cms.database'),
                'username' => config('database.connections.cms.username'),
                'has_password' => filled(config('database.connections.cms.password')),
            ];
        }
        if ($step === 3) {
            try {
                $g = Cms::grants();
                $data['grants'] = $g;
                $data['checks'] = [
                    ['Read their tables ('.count(Cms::NEEDS).')', 'SELECT', collect(Cms::NEEDS)->every(fn ($t) => $g->can('SELECT', $t))],
                    ['Add status rows · invoicestatuses', 'INSERT', $g->can('INSERT', 'invoicestatuses')],
                    ['Add to their own audit · activity_log', 'INSERT', ! Cms::hasActivityLog() || $g->can('INSERT', 'activity_log'), ! Cms::hasActivityLog() ? 'no activity_log table: skipped' : null],
                    ['Remove its own wrong row · invoicestatuses', 'DELETE', $g->can('DELETE', 'invoicestatuses'), 'optional: without it, a row with the right status is added instead'],
                    ['Cannot change their rows', 'no UPDATE', ! $g->checked() || ! $g->can('UPDATE', 'invoicestatuses'), 'more than needed, but works'],
                    ['Cannot drop or alter tables', 'no DROP/ALTER', ! $g->checked() || (! $g->can('DROP', 'invoicestatuses') && ! $g->can('ALTER', 'invoicestatuses')), 'more than needed, but works'],
                ];
                $data['sql'] = Grants::guide((string) config('database.connections.cms.database'), Grants::suggestedUser((string) config('database.connections.cms.username')));
            } catch (Throwable $e) {
                $data['problem'] = Cms::clean($e->getMessage());
            }
        }
        if ($step === 4) {
            $q = trim((string) $request->query('q', 'dispatch'));
            $data['q'] = $q;
            $data['codes'] = Cms::locationCodes();
            $users = Cms::db()->table('users')
                ->where(fn ($w) => $w->where('email', 'like', "%$q%")->orWhere('first_name', 'like', "%$q%")->orWhere('last_name', 'like', "%$q%"))
                ->orderBy('first_name')->limit(12)->get(['id', 'first_name', 'last_name', 'email', 'is_active']);
            if (Settings::cmsUserId() && ! $users->contains('id', Settings::cmsUserId())) {
                $users->prepend(Cms::db()->table('users')->where('id', Settings::cmsUserId())->first(['id', 'first_name', 'last_name', 'email', 'is_active']));
            }
            $data['users'] = $users->filter();
            $data['branches'] = Cms::db()->table('trackstatuses')->selectRaw('branch_id, count(*) as n, sum(is_active) as active')->groupBy('branch_id')->orderBy('branch_id')->get()
                ->map(fn ($b) => (object) ['id' => (int) $b->branch_id, 'n' => (int) $b->n, 'active' => (int) $b->active,
                    'sample' => Cms::db()->table('trackstatuses')->where('branch_id', $b->branch_id)->where('is_active', 1)->orderBy('id')->limit(3)->pluck('description')->implode(' · ')]);
            $data['zones'] = ['America/Edmonton' => 'America/Edmonton (Calgary, Edmonton)', 'America/Toronto' => 'America/Toronto (Montreal, Toronto)', 'America/Vancouver' => 'America/Vancouver', 'America/Winnipeg' => 'America/Winnipeg', 'Asia/Manila' => 'Asia/Manila', 'UTC' => 'UTC'];
        }
        if ($step === 5) {
            $data['address'] = rtrim((string) config('app.url'), '/');
            $data['code'] = $request->session()->get('setup_pair_code');
            $data['expires'] = PairingCode::expiresAt();
            if (! $status[5] && (! $data['code'] || ! $data['expires'] || $data['expires']->isPast())) {
                $data['code'] = PairingCode::make('setup');
                $data['expires'] = PairingCode::expiresAt();
                $request->session()->put('setup_pair_code', $data['code']);
            }
            $data['pairing'] = Pairing::current();
        }
        if ($step === 6) {
            $data['summary'] = [
                ['Admin login', User::query()->orderBy('id')->value('email')],
                ['CMS database', config('database.connections.cms.database').' ✓'],
                ['Permissions', Cms::grants()->summary()],
                ['Location code', Settings::locationCode().' · '.Settings::get('location_name')],
                ['Shown in their CMS as', Settings::get('cms_user_name')],
                ['Philippines statuses', 'branch '.Settings::phBranchId()],
                ['Dispatch System', Pairing::current() ? 'paired ✓ '.parse_url((string) Pairing::current()->dispatch_url, PHP_URL_HOST) : 'not yet'],
            ];
        }

        return view('setup.wizard', $data);
    }

    /** POST /setup */
    public function save(Request $request): RedirectResponse
    {
        return match ($request->input('action')) {
            'admin' => $this->admin($request),
            'cms' => $this->cms($request),
            'consolidator' => $this->consolidator($request),
            'new_code' => $this->newCode($request),
            'finish' => $this->finish($request),
            default => back(),
        };
    }

    /** GET /setup/status: the pairing step asks every 3 seconds. */
    public function status(): JsonResponse
    {
        $p = Pairing::current();

        return response()->json(['paired' => (bool) $p, 'with' => $p ? parse_url((string) $p->dispatch_url, PHP_URL_HOST) : null]);
    }

    protected function admin(Request $request): RedirectResponse
    {
        $data = $request->validate([
            'name' => ['required', 'string', 'max:100'],
            'email' => ['required', 'email', 'max:190', 'unique:users,email'],
            'password' => ['required', 'confirmed', Password::min(12)],
        ]);
        User::query()->create($data);
        AuditLog::add('install', 'saved', ['who' => $data['email'], 'message' => 'Admin login made in setup']);

        return redirect('/setup?step=2');
    }

    protected function cms(Request $request): RedirectResponse
    {
        $in = $request->validate([
            'host' => ['required', 'string', 'max:190'],
            'port' => ['nullable', 'integer', 'between:1,65535'],
            'database' => ['required', 'string', 'max:255'], // a MySQL name (64), or a file path in tests
            'username' => ['required', 'string', 'max:80'],
            'password' => ['nullable', 'string', 'max:200'],
        ]);
        [$problem, $info] = Setup::tryCms($in);
        if ($problem) {
            return redirect('/setup?step=2')->withInput($request->except('password'))->with('bad', $problem);
        }
        try {
            Setup::saveCms($in);
        } catch (Throwable $e) {
            return redirect('/setup?step=2')->withInput($request->except('password'))->with('bad', $e->getMessage());
        }
        AuditLog::add('install', 'saved', ['message' => "CMS database set: {$in['database']} as {$in['username']}"]);

        return redirect('/setup?step=2')->with('good', 'Connected and saved · '.$info);
    }

    protected function consolidator(Request $request): RedirectResponse
    {
        $codes = Cms::locationCodes();
        $data = $request->validate([
            'location_code' => ['required', 'string', 'in:'.implode(',', array_map(fn ($c) => str_replace(',', '', (string) $c), array_keys($codes)))],
            'cms_user_id' => ['required', 'integer'],
            'ph_branch_id' => ['required', 'integer'],
            'cms_timezone' => ['required', 'timezone:all'],
        ]);
        $user = Cms::db()->table('users')->where('id', $data['cms_user_id'])->first(['id', 'first_name', 'last_name', 'email']);
        if (! $user) {
            return back()->with('bad', 'That user is not in their CMS.');
        }

        Settings::set('location_code', $data['location_code']);
        Settings::set('location_name', $codes[$data['location_code']]);
        Settings::set('cms_user_id', $user->id);
        Settings::set('cms_user_name', Cms::userName($user));
        Settings::set('cms_user_email', $user->email);
        Settings::set('ph_branch_id', $data['ph_branch_id']);
        Settings::set('cms_timezone', $data['cms_timezone']);
        AuditLog::add('install', 'saved', ['message' => "Installed: location {$data['location_code']}, CMS user #{$user->id}, branch {$data['ph_branch_id']}"]);

        return redirect('/setup?step=5');
    }

    protected function newCode(Request $request): RedirectResponse
    {
        $request->session()->put('setup_pair_code', PairingCode::make('setup'));

        return redirect('/setup?step=5');
    }

    protected function finish(Request $request): RedirectResponse
    {
        $status = Setup::status();
        foreach ([1, 2, 3, 4] as $n) {
            if (! $status[$n]) {
                return redirect('/setup?step='.$n)->with('bad', 'This step is not done yet.');
            }
        }
        Settings::set('setup_done_at', now()->toIso8601String());
        AuditLog::add('install', 'saved', ['message' => 'Setup finished and locked'.($status[5] ? '' : ' (not paired yet)')]);
        $request->session()->forget([Setup::SESSION, 'setup_pair_code']);

        return redirect('/admin');
    }
}
CONNECTOR_FILE_END_8

# ---------------------------------------------------------------- app/Http/Middleware/SetupOpen.php
mkdir -p 'app/Http/Middleware'
cat > 'app/Http/Middleware/SetupOpen.php' <<'CONNECTOR_FILE_END_9'
<?php

namespace App\Http\Middleware;

use App\Connector\Setup;
use Closure;
use Illuminate\Http\Request;
use Symfony\Component\HttpFoundation\Response;

/** /setup works only after the one-time link opened it in this browser (2 hours). */
class SetupOpen
{
    public function handle(Request $request, Closure $next): Response
    {
        $until = (int) $request->session()->get(Setup::SESSION, 0);
        if ($until < now()->getTimestamp()) {
            return response()->view('setup.closed', ['why' => 'Setup is closed. Open it with a new link: php artisan connector:setup-link (or Admin → Settings → Run setup again).'], 403);
        }

        return $next($request);
    }
}
CONNECTOR_FILE_END_9

# ---------------------------------------------------------------- app/Models/ConnectorEvent.php
mkdir -p 'app/Models'
cat > 'app/Models/ConnectorEvent.php' <<'CONNECTOR_FILE_END_10'
<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;

/**
 * One event from Dispatch System. The event ID is unique, so the same event
 * sent twice is written to the CMS only once.
 */
class ConnectorEvent extends Model
{
    public const DONE = ['saved', 'skipped', 'refused'];

    public const WAITING = ['needs_mapping', 'not_found', 'failed'];

    protected $table = 'connector_events';

    protected $fillable = [
        'event_id', 'code', 'map_key', 'invoice', 'result', 'message', 'trackstatus_id', 'row_id',
        'corrects', 'corrected_by', 'via', 'payload', 'attempts', 'happened_at', 'written_at', 'reported_at', 'took_ms',
    ];

    protected function casts(): array
    {
        return [
            'payload' => 'array', 'happened_at' => 'datetime', 'written_at' => 'datetime',
            'reported_at' => 'datetime', 'row_id' => 'integer', 'trackstatus_id' => 'integer',
        ];
    }

    /** What Dispatch System gets back for this event. */
    public function toResult(): array
    {
        return [
            'id' => $this->event_id,
            'result' => $this->result,
            'message' => $this->message,
            'trackstatus_id' => $this->trackstatus_id,
            'row_id' => $this->row_id,
            'updated_at' => $this->updated_at?->toIso8601String(),
        ];
    }
}
CONNECTOR_FILE_END_10

# ---------------------------------------------------------------- app/Providers/ConnectorServiceProvider.php
mkdir -p 'app/Providers'
cat > 'app/Providers/ConnectorServiceProvider.php' <<'CONNECTOR_FILE_END_11'
<?php

namespace App\Providers;

use App\Models\AuditLog;
use Illuminate\Auth\Events\Failed;
use Illuminate\Auth\Events\Login;
use Illuminate\Cache\RateLimiting\Limit;
use Illuminate\Console\Scheduling\Schedule;
use Illuminate\Http\Middleware\TrustProxies;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\Event;
use Illuminate\Support\Facades\RateLimiter;
use Illuminate\Support\Facades\Route;
use Illuminate\Support\ServiceProvider;

/**
 * Wires the connector into Laravel: the CMS database connection, SQLite
 * settings, the API routes, limits, the schedule and the login log.
 */
class ConnectorServiceProvider extends ServiceProvider
{
    public function register(): void
    {
        // Second database: the consolidator's CMS (MySQL), from CMS_DB_* in .env.
        if (! config('database.connections.cms')) {
            config(['database.connections.cms' => config('connector.cms')]);
        }

        // The connector's own SQLite: WAL (reads and writes at the same time) and a wait instead of "database is locked".
        $sqlite = config('database.connections.sqlite');
        if (config('database.default') === 'sqlite' && is_array($sqlite) && ($sqlite['database'] ?? '') !== ':memory:') {
            config([
                'database.connections.sqlite.busy_timeout' => $sqlite['busy_timeout'] ?? 10000,
                'database.connections.sqlite.journal_mode' => $sqlite['journal_mode'] ?? 'wal',
                'database.connections.sqlite.synchronous' => $sqlite['synchronous'] ?? 'normal',
            ]);
        }
    }

    public function boot(): void
    {
        // Plesk: nginx in front of Apache/PHP on the same server.
        TrustProxies::at(['127.0.0.1', '::1']);

        RateLimiter::for('connector', fn (Request $r) => Limit::perMinute(240)->by((string) $r->ip()));
        RateLimiter::for('connector-pair', fn (Request $r) => Limit::perMinute(20)->by((string) $r->ip()));

        Route::prefix('api/v1')->middleware('api')->group(base_path('routes/connector.php'));
        Route::middleware('web')->group(base_path('routes/connector-web.php'));

        $this->callAfterResolving(Schedule::class, function (Schedule $schedule) {
            $schedule->command('connector:retry')->everyTenMinutes()->withoutOverlapping();
            if (config('connector.mode') === 'pull') {
                $every = max(1, min(30, (int) config('connector.pull_every_minutes')));
                $schedule->command('connector:pull')->cron("*/$every * * * *")->withoutOverlapping();
            }
        });

        Event::listen(Login::class, fn (Login $e) => AuditLog::add('login', 'saved', [
            'who' => $e->user->email ?? null, 'message' => 'Signed in to the connector admin',
        ]));
        Event::listen(Failed::class, fn (Failed $e) => AuditLog::add('login', 'refused', [
            'who' => mb_substr((string) ($e->credentials['email'] ?? ''), 0, 100), 'message' => 'Wrong email or password',
        ]));
    }
}
CONNECTOR_FILE_END_11

# ---------------------------------------------------------------- config/connector.php
mkdir -p 'config'
cat > 'config/connector.php' <<'CONNECTOR_FILE_END_12'
<?php

/*
| Dispatch connector settings. The secrets (CMS password) live only in .env on
| the consolidator's server. Switches that their staff may change (skip
| duplicates, IP lock, ...) are in the admin under Settings, not here.
*/

return [

    'version' => '2.1.0',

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

    // A box is written by one request at a time; another waits up to this long.
    'box_lock_wait_seconds' => 10,

    // Time zone of the place where the scan happens (date_update in the CMS).
    'event_timezone' => env('CONNECTOR_EVENT_TIMEZONE', 'Asia/Manila'),

    // Class names written in the CMS activity_log (Spatie), the same as their app.
    'activity' => [
        'log_name' => 'dispatch-system',
        'subject_type' => env('CMS_SUBJECT_TYPE', 'App\\Models\\Invoicestatus'),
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
CONNECTOR_FILE_END_12

# ---------------------------------------------------------------- database/migrations/2026_11_28_100000_connector_speed.php
mkdir -p 'database/migrations'
cat > 'database/migrations/2026_11_28_100000_connector_speed.php' <<'CONNECTOR_FILE_END_13'
<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

/** How long each event took (Health shows the speed). */
return new class extends Migration
{
    public function up(): void
    {
        Schema::table('connector_events', function (Blueprint $table) {
            $table->unsignedInteger('took_ms')->nullable();
        });
    }

    public function down(): void
    {
        Schema::table('connector_events', function (Blueprint $table) {
            $table->dropColumn('took_ms');
        });
    }
};
CONNECTOR_FILE_END_13

# ---------------------------------------------------------------- docs/INSTALL.md
mkdir -p 'docs'
cat > 'docs/INSTALL.md' <<'CONNECTOR_FILE_END_14'
# Install the connector on a consolidator's server (Plesk) · no terminal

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
CONNECTOR_FILE_END_14

# ---------------------------------------------------------------- docs/PROTOCOL.md
mkdir -p 'docs'
cat > 'docs/PROTOCOL.md' <<'CONNECTOR_FILE_END_15'
# Dispatch connector · protocol (version 2)

How Dispatch System and a consolidator's connector talk. The connector lives on
the consolidator's server, next to their CMS, and is the only thing that writes
to their database (new rows in `invoicestatuses`, and `activity_log`).

## Signing (every request except /pair)

```
X-Connector-Time:      1795813200                       (unix seconds, ±300 s)
X-Connector-Signature: sha256=<hex>
  <hex> = HMAC_SHA256(secret, time + "\n" + METHOD + "\n" + /path?query + "\n" + sha256_hex(body))
```

- **Push** (Dispatch → connector) also sends `Authorization: Bearer <token>`.
- **Pull** (connector → Dispatch) sends `X-Connector-Key: <key_id>` instead (the
  connector keeps only a hash of the token). Dispatch signs its **answer** the
  same way with METHOD = `RESPONSE` and the request path (no query); the
  connector refuses an answer without a valid signature.
- Optional IP lock on the connector: `DISPATCH_ALLOWED_IPS` + the switch in Settings.

## Pairing

1. On the connector: `php artisan connector:install` (or Admin → Pairing and tokens → New pairing code)
   shows a code like `K7Q-29M` (10 minutes, works once, 5 wrong tries stop it).
2. Dispatch System → Settings → Consolidator connections: connector URL + code.
3. Dispatch calls `POST /api/v1/pair` `{code, dispatch_url, dispatch_name}` →
   `201 {token, secret, key_id, connector: {name, version, mode, location_code, location_name}}`.
   Token and secret are shown only this once; Dispatch keeps them encrypted.
   A new pairing revokes the old one.

## Connector endpoints (push mode, all signed)

| Method | Path | Body / query | Answer |
|---|---|---|---|
| GET | /api/v1/health | | status, mode, version, location, CMS check, warnings |
| GET | /api/v1/statuses | | `{statuses: [{id, branch_id, description, is_active, is_broker, code}], ph_branch_id, mapping}` |
| PUT | /api/v1/mapping | `{rows: [{key, trackstatus_id, skip}]}` | replaces the whole copy; `{saved, retried}` |
| POST | /api/v1/events | `{events: [event, …]}` (max 200) | `{results: [{id, result, message, trackstatus_id, row_id}]}` same order |
| GET | /api/v1/results | `?since=ISO8601` | events whose result changed (retries, mapping) |

## Pull mode (`CONNECTOR_MODE=pull`) — endpoints on Dispatch System

| Method | Path | Answer |
|---|---|---|
| GET | /api/connector/v1/events?after=CURSOR&limit=100 | `{events: [...], cursor: "…", more: bool}` |
| POST | /api/connector/v1/results | body `{results: [...]}` |

## Event

```json
{
  "id": "01JD5W3K7Q-29M",            // unique; the same id twice is written once
  "code": "ds.delivered",            // see the list below
  "place": "Tarlac",                 // optional: picks a place mapping (ds.transfer@tarlac)
  "label": "Transfer to warehouse · Tarlac",
  "invoice": "0110457",              // their generated or manual invoice (leading 0 optional)
  "location_code": "01",             // must be this connector's location code
  "at": "2026-11-27T15:42:00+08:00",
  "by": {"name": "Juan Dela Cruz", "role": "driver"},
  "location": "CAVITE HUB",          // their "location" column
  "trip": "011399", "note": null,
  "corrects": null, "reason": null   // undo: id of the wrong event + why
}
```

Codes (Dispatch System owns this list; the consolidator maps each one):

```
ds.unloaded                 Unload container (place: warehouse)
ds.transfer                 Transfer to warehouse (place: Tarlac, Isabela, Benguet, Region 2)
ds.return_to_warehouse      Return to warehouse
ds.to_port / ds.sailing / ds.arrived_port     Sea shipment (place: Visayas, Mindanao)
ds.partner_hub              Arrived at partner hub (place: Oriental Mindoro, Masbate, …)
ds.to_agent / ds.at_agent   Handed to / arrived at agent (place: Palawan)
ds.load.1 / ds.load.2 / ds.load.3              Load on truck, 1st/2nd/3rd try
ds.back_to_hub.2 / ds.back_to_hub.3            Not delivered, back to hub
ds.delivered / ds.delivered_damaged
ds.waiting_next_try / ds.correction
```

Mapping key = `code` or `code@place` (place in lower case, spaces → `_`).
Lookup order: exact place → any place → their status whose `code` column is the key
→ a new status (only if "Let Dispatch System add new statuses" is on) → waits as `needs_mapping`.

## Results

| result | meaning | Dispatch System should |
|---|---|---|
| saved | row added (`row_id`) | done |
| skipped | the box already has it today, or mapping says Don't send | done |
| refused | bad event, or another consolidator's location code | fix and send a new event |
| needs_mapping | no status for this key yet | map it; the connector sends it right after |
| not_found | box not in their CMS yet | nothing; retried every 10 min for 7 days |
| failed | database error, or the box was busy | nothing; retried |
| busy | not done: the batch hit the time limit (20 s) | send the same event again (nothing stored) |

Overload: one batch at a time per connector (a second one gets `503` with
`Retry-After: 15`); a batch stops after 20 s and answers the rest `busy`
(`Retry-After: 10`); one box is written by one request at a time; an event
older than the newest status Dispatch System already wrote for that box is
`skipped`, so a late retry never shows as the newest status.

## What the customer sees

Their tracking page shows the status and the `remarks` column, so the connector
keeps it plain: `remarks` holds only `note` (text meant for the customer).
Names, roles, trip numbers and reasons go to their `activity_log` and the
connector's audit log (for staff), never to `remarks`.

Undo (`corrects`): with "Remove its own wrong row when Dispatch System undoes a
status" on (default) and DELETE granted on `invoicestatuses`, the wrong row is
removed (only a row the connector added, checked by id and the Dispatch System
user) and the right status is added if it is not already the newest. Without
DELETE, a plain row with the right status is added after it, with no
"correction" text. Dispatch System also holds Delivered / Unload / Transfer for
10 minutes before sending, so most mistakes never reach the CMS.

The box already has the same status on the same day (any row, staff or
Dispatch): the event is `skipped`.
CONNECTOR_FILE_END_15

# ---------------------------------------------------------------- resources/views/filament/pages/health.blade.php
mkdir -p 'resources/views/filament/pages'
cat > 'resources/views/filament/pages/health.blade.php' <<'CONNECTOR_FILE_END_16'
<x-filament-panels::page>
    @include('filament.pages.partials.style')
    <div class="dc">
        <div class="dc-grid">
            @foreach ($cards as [$label, $value, $class])
                <span class="dc-card"><small>{{ $label }}</small><b class="{{ $class }}">{{ $value }}</b></span>
            @endforeach
        </div>

        <span class="dc-note is-good">Everything Dispatch System sends shows below in Audit log. Nothing here can change the CMS except adding status rows.</span>

        @foreach ($h['warnings'] as $w)
            <span class="dc-note is-warn">! {{ $w }}</span>
        @endforeach

        <div class="dc-list">
            <span class="dc-row"><span>Location code</span><b>{{ $h['location']['code'] ? $h['location']['code'].' · '.$h['location']['name'] : '—' }}</b></span>
            <span class="dc-row"><span>CMS database</span><b class="{{ $h['cms']['ok'] ? '' : 'is-bad' }}">{{ $h['cms']['ok'] ? '✓' : '✗' }} {{ $h['cms']['database'] ?: '—' }}</b></span>
            <span class="dc-row"><span>What the database user may do</span><b>{{ $h['cms']['permissions'] ?? '—' }}</b></span>
            <span class="dc-row"><span>Shown in the CMS as</span><b>{{ $h['cms']['dispatch_user'] ?? '—' }}</b></span>
            <span class="dc-row"><span>Speed (last 200 events)</span><b>{{ $h['speed_ms'] === null ? '—' : $h['speed_ms'].' ms per event' }}</b></span>
            <span class="dc-row"><span>Waiting events</span><b>{{ collect($h['waiting'])->map(fn ($n, $k) => str_replace('_', ' ', $k).' '.$n)->implode(' · ') ?: 'none' }}</b></span>
        </div>
    </div>
</x-filament-panels::page>
CONNECTOR_FILE_END_16

# ---------------------------------------------------------------- resources/views/setup/closed.blade.php
mkdir -p 'resources/views/setup'
cat > 'resources/views/setup/closed.blade.php' <<'CONNECTOR_FILE_END_17'
@extends('setup.layout')
@section('body')
<div class="frame"><main>
  <span class="kicker">Setup</span>
  <h1>Setup is closed</h1>
  <p class="lead">{{ $why }}</p>
  <div class="foot"><a class="btn btn-plain" href="/admin">Open the admin</a></div>
</main></div>
@endsection
CONNECTOR_FILE_END_17

# ---------------------------------------------------------------- resources/views/setup/layout.blade.php
mkdir -p 'resources/views/setup'
cat > 'resources/views/setup/layout.blade.php' <<'CONNECTOR_FILE_END_18'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Dispatch connector · setup</title>
<style>
  :root { --navy: #0e2433; --signal: #f6be00; --ink: #111a21; --mist: #f3f5f7; --line: #e2e8f0; --muted: #64748b; --good: #17895e; --bad: #d64236; --warn: #8a6400; }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--mist); color: var(--navy); font: 15px/1.5 ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; }
  a { color: inherit; }
  .shell { max-width: 1240px; margin: 32px auto; padding: 0 20px; }
  .frame { display: flex; overflow: hidden; border-radius: 18px; background: #fff; box-shadow: 0 30px 60px -34px rgb(14 36 51 / .45), 0 0 0 1px var(--line); }
  .bar { display: flex; align-items: center; justify-content: space-between; margin-bottom: 14px; }
  .bar b { font-size: 18px; font-weight: 900; } .bar small { color: var(--muted); }
  aside { flex: 0 0 280px; padding: 18px; border-right: 1px solid var(--line); background: #fbfcfd; display: flex; flex-direction: column; gap: 4px; }
  .st { display: flex; align-items: center; gap: 12px; padding: 10px 12px; border-radius: 12px; text-decoration: none; }
  .st.is-cur { background: #fff; box-shadow: 0 1px 2px rgb(0 0 0 / .06), 0 0 0 1px var(--line); }
  .st.is-locked { opacity: .5; pointer-events: none; }
  .dot { flex: 0 0 28px; height: 28px; border-radius: 50%; display: grid; place-items: center; font-size: 12.5px; font-weight: 900; background: #e2e8f0; color: var(--muted); }
  .is-done .dot { background: var(--good); color: #fff; } .is-cur .dot { background: var(--signal); color: var(--ink); }
  .st b { display: block; font-size: 14px; } .st small { display: block; font-size: 12px; color: var(--muted); }
  main { flex: 1; min-width: 0; padding: 32px 36px; display: flex; flex-direction: column; gap: 20px; min-height: 640px; }
  .kicker { font-size: 12.5px; font-weight: 700; color: var(--muted); } h1 { margin: 2px 0 4px; font-size: 26px; font-weight: 900; letter-spacing: -.01em; } .lead { margin: 0; color: var(--muted); max-width: 70ch; }
  .grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 16px; max-width: 780px; }
  label { display: flex; flex-direction: column; gap: 6px; } label span { font-size: 13px; font-weight: 700; } label small, .help { font-size: 12.5px; color: var(--muted); }
  input, select { width: 100%; padding: 11px 13px; border-radius: 11px; border: 0; box-shadow: inset 0 0 0 1px #cbd5e1; font: inherit; background: #fff; color: var(--navy); }
  input:focus-visible, select:focus-visible, button:focus-visible, a:focus-visible { outline: 3px solid var(--signal); outline-offset: 2px; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  .btn { display: inline-flex; align-items: center; gap: 8px; height: 44px; padding: 0 20px; border: 0; border-radius: 12px; font: inherit; font-weight: 800; font-size: 14px; cursor: pointer; text-decoration: none; white-space: nowrap; flex-shrink: 0; }
  .btn-go { background: var(--signal); color: var(--ink); } .btn-dark { background: var(--navy); color: #fff; } .btn-plain { background: #fff; box-shadow: inset 0 0 0 1px #cbd5e1; color: var(--navy); }
  .btn[disabled] { background: #e2e8f0; color: #94a3b8; cursor: not-allowed; }
  .foot { margin-top: auto; display: flex; align-items: center; gap: 12px; border-top: 1px solid #f1f5f9; padding-top: 20px; } .foot .right { margin-left: auto; }
  .note { padding: 12px 16px; border-radius: 12px; font-size: 13.5px; max-width: 880px; }
  .note.good { background: rgb(23 137 94 / .08); color: #0f6e4a; box-shadow: inset 0 0 0 1px rgb(23 137 94 / .2); }
  .note.bad { background: rgb(214 66 54 / .08); color: #a5281f; box-shadow: inset 0 0 0 1px rgb(214 66 54 / .3); }
  .note.warn { background: #fff6d6; color: var(--warn); box-shadow: inset 0 0 0 1px rgb(246 190 0 / .4); }
  .note.plain { background: #f6f8fa; color: #475569; box-shadow: inset 0 0 0 1px var(--line); }
  .checks { display: flex; flex-direction: column; gap: 6px; max-width: 880px; }
  .check { display: flex; align-items: center; gap: 12px; padding: 11px 16px; border-radius: 12px; font-size: 14px; }
  .check.ok { background: rgb(23 137 94 / .06); box-shadow: inset 0 0 0 1px rgb(23 137 94 / .2); } .check.no { background: rgb(214 66 54 / .07); color: #a5281f; box-shadow: inset 0 0 0 1px rgb(214 66 54 / .3); } .check.soft { background: #fff6d6; color: var(--warn); box-shadow: inset 0 0 0 1px rgb(246 190 0 / .35); }
  .check b { width: 18px; text-align: center; } .check span { flex: 1; } .check small { opacity: .8; font-size: 12.5px; }
  pre { margin: 0; padding: 14px 16px; border-radius: 12px; background: #0b1620; color: #d9e4ea; font: 12.5px/1.6 ui-monospace, SFMono-Regular, Menlo, monospace; white-space: pre-wrap; }
  details { max-width: 880px; } summary { cursor: pointer; font-weight: 700; padding: 6px 0; }
  .pick { display: flex; flex-direction: column; gap: 6px; padding: 10px; border-radius: 12px; box-shadow: inset 0 0 0 1px #cbd5e1; max-width: 880px; }
  .opt { display: flex; flex-direction: row; align-items: center; gap: 10px; padding: 9px 12px; border-radius: 10px; cursor: pointer; font-size: 14px; }
  .search { display: flex; gap: 8px; }
  .opt:has(input:checked) { background: #e8f1fb; } .opt input { width: auto; box-shadow: none; } .opt small { margin-left: auto; color: #94a3b8; }
  .cards { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 12px; max-width: 880px; }
  .card { display: flex; flex-direction: row; align-items: flex-start; gap: 10px; padding: 14px 16px; border-radius: 12px; cursor: pointer; box-shadow: inset 0 0 0 2px var(--line); }
  .card:has(input:checked) { background: #e8f1fb; box-shadow: inset 0 0 0 2px var(--navy); } .card input { width: auto; box-shadow: none; margin-top: 3px; }
  .card b { display: block; font-size: 14.5px; } .card small { color: var(--muted); font-size: 12.5px; }
  .pair { display: grid; grid-template-columns: 1.1fr 1fr; gap: 18px; max-width: 1000px; }
  .dark { display: flex; flex-direction: column; gap: 14px; padding: 24px; border-radius: 16px; background: var(--navy); color: #fff; }
  .dark > span { display: flex; flex-direction: column; gap: 6px; }
  .dark small { color: #93a7b4; font-size: 12px; } .dark .y { color: var(--signal); font-weight: 700; font-size: 12.5px; }
  .copyrow { display: flex; align-items: center; justify-content: space-between; gap: 8px; padding: 8px 12px; border-radius: 10px; background: rgb(255 255 255 / .1); font: 14px ui-monospace, Menlo, monospace; word-break: break-all; }
  .copy { flex-shrink: 0; border: 0; border-radius: 6px; padding: 3px 8px; background: rgb(255 255 255 / .16); color: #fff; font-weight: 700; font-size: 11.5px; cursor: pointer; }
  .code { display: block; font: 900 44px/1 ui-monospace, Menlo, monospace; letter-spacing: .14em; color: var(--signal); }
  .wait { display: flex; flex-direction: column; gap: 10px; padding: 24px; border-radius: 16px; background: #f6f8fa; box-shadow: inset 0 0 0 1px var(--line); }
  .wait.ok { background: rgb(23 137 94 / .08); box-shadow: inset 0 0 0 1px rgb(23 137 94 / .3); } .wait b { font-size: 18px; }
  @media (max-width: 860px) { .frame { flex-direction: column; } aside { flex-basis: auto; flex-direction: row; overflow-x: auto; } .st small { display: none; } .grid, .cards, .pair { grid-template-columns: 1fr; } main { padding: 24px 20px; } }
  @media (prefers-reduced-motion: reduce) { * { transition: none !important; } }
</style>
</head>
<body>
<div class="shell">
  <div class="bar"><b>Dispatch connector · setup</b><small>{{ request()->getHost() }}</small></div>
  @yield('body')
</div>
</body>
</html>
CONNECTOR_FILE_END_18

# ---------------------------------------------------------------- resources/views/setup/wizard.blade.php
mkdir -p 'resources/views/setup'
cat > 'resources/views/setup/wizard.blade.php' <<'CONNECTOR_FILE_END_19'
@extends('setup.layout')
@php
    $leads = [
        1 => "The login for this connector's admin page. Made here, not in a terminal.",
        2 => 'Where their CMS keeps its data. Use a MySQL user for the connector (step 3 shows how to make one).',
        3 => 'Read from MySQL itself. The connector needs to read, add status rows, and remove its own wrong rows. Nothing more.',
        4 => 'Read from their CMS: pick, do not type.',
        5 => 'Links this connector with Dispatch System. The code works once and stops after 10 minutes.',
        6 => 'Everything is set. Finish to lock this setup.',
    ];
@endphp
@section('body')
<div class="frame">
  <aside>
    @foreach ($steps as $n => [$t, $d])
      @php $cls = $n === $step ? 'is-cur' : ($status[$n] && $n < 6 ? 'is-done' : ''); if ($n > $open) $cls .= ' is-locked'; @endphp
      <a class="st {{ $cls }}" href="/setup?step={{ $n }}" @if ($n === $step) aria-current="step" @endif>
        <span class="dot">{{ $status[$n] && $n < 6 && $n !== $step ? '✓' : $n }}</span>
        <span><b>{{ $t }}</b><small>{{ $d }}</small></span>
      </a>
    @endforeach
  </aside>

  <main>
    <div>
      <span class="kicker">Step {{ $step }} of 6</span>
      <h1>{{ $steps[$step][0] }}</h1>
      <p class="lead">{{ $leads[$step] }}</p>
    </div>

    @if (session('good'))<div class="note good">✓ {{ session('good') }}</div>@endif
    @if (session('bad'))<div class="note bad">✗ {{ session('bad') }}</div>@endif
    @if ($errors->any())<div class="note bad">✗ {{ $errors->first() }}</div>@endif

    {{-- 1 · Admin login --}}
    @if ($step === 1)
      @if ($status[1])
        <div class="note good">✓ An admin login is already made. Go on, or add another one below.</div>
      @endif
      <form method="post" action="/setup" id="f">
        @csrf <input type="hidden" name="action" value="admin">
        <div class="grid">
          <label><span>Your name</span><input name="name" value="{{ old('name') }}" required autocomplete="name"></label>
          <label><span>Email</span><input type="email" name="email" value="{{ old('email') }}" required autocomplete="email"></label>
          <label><span>Password</span><input type="password" name="password" required minlength="12" autocomplete="new-password"><small>At least 12 letters</small></label>
          <label><span>Type it again</span><input type="password" name="password_confirmation" required autocomplete="new-password"></label>
        </div>
      </form>
      <div class="foot">
        @if ($status[1])<a class="btn btn-plain" href="/setup?step=2">Skip →</a>@endif
        <button class="btn btn-go right" form="f">{{ $status[1] ? 'Add this admin' : 'Next →' }}</button>
      </div>
    @endif

    {{-- 2 · CMS database --}}
    @if ($step === 2)
      <form method="post" action="/setup" id="f">
        @csrf <input type="hidden" name="action" value="cms">
        <div class="grid">
          <label><span>Server</span><input class="mono" name="host" value="{{ old('host', $db['host']) }}" required><small>Same server as the CMS: leave localhost</small></label>
          <label><span>Port</span><input class="mono" name="port" value="{{ old('port', $db['port']) }}" inputmode="numeric"><small>Usually 3306</small></label>
          <label><span>Database</span><input class="mono" name="database" value="{{ old('database', $db['database']) }}" required placeholder="cmscalgary"><small>Plesk → Databases shows the name</small></label>
          <label><span>MySQL user</span><input class="mono" name="username" value="{{ old('username', $db['username']) }}" required placeholder="dispatch_connector"><small>Not root, not the CMS app's own user</small></label>
          <label><span>Password</span><input class="mono" type="password" name="password" autocomplete="new-password" placeholder="{{ $db['has_password'] ? '•••••••• (saved, leave empty to keep)' : '' }}"><small>From Plesk → User Management</small></label>
        </div>
      </form>
      <div class="note plain">Saved only in this server's .env. Never shown again on screen and never sent to Dispatch System.</div>
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=1">← Back</a>
        <button class="btn btn-dark" form="f">{{ $status[2] ? 'Test again and save' : 'Test connection and save' }}</button>
        @if ($status[2])<a class="btn btn-go right" href="/setup?step=3">Next →</a>@else<button class="btn right" disabled>Next →</button>@endif
      </div>
    @endif

    {{-- 3 · Permissions --}}
    @if ($step === 3)
      @isset($problem)
        <div class="note bad">✗ {{ $problem }}</div>
      @else
        @unless ($grants->checked())
          <div class="note warn">This database is not MySQL, so the permissions cannot be read. Go on.</div>
        @endunless
        <div class="checks">
          @foreach ($checks as $c)
            @php [$t, $why, $ok] = $c; $soft = $c[3] ?? null; $need = in_array($why, ['SELECT', 'INSERT'], true) && ! str_contains($t, 'activity'); @endphp
            <div class="check {{ $ok ? 'ok' : ($need ? 'no' : 'soft') }}"><b>{{ $ok ? '✓' : ($need ? '✗' : '!') }}</b><span>{{ $t }}</span><small>{{ $ok ? $why : ($soft ?? $why) }}</small></div>
          @endforeach
        </div>
        @if ($grants->missing() || ! $grants->can('DELETE', 'invoicestatuses'))
          <div class="note warn">
            <b>{{ $grants->missing() ? 'Fix it one of two ways, then press Check again' : 'Optional: allow it to remove its own wrong row' }}</b>
            <details open>
              <summary>Easy: the Plesk screen</summary>
              <ol style="margin: 4px 0 0; padding-left: 20px">
                <li>Plesk → Databases → {{ config('database.connections.cms.database') }} → <b>User Management</b> → Add Database User</li>
                <li>Name <b>dispatch_connector</b>, a long password (then use it in step 2)</li>
                <li>Role <b>Custom</b>: tick only <b>SELECT, INSERT, DELETE</b> → OK</li>
              </ol>
              <small>Easy, but INSERT and DELETE then cover all their tables. The connector still only adds status rows and removes its own wrong rows.</small>
            </details>
            <details>
              <summary>Strict: plesk db (only the tables it needs)</summary>
              <pre id="sql">{{ $sql }}</pre>
              <button type="button" class="btn btn-plain" style="height: 34px; margin-top: 8px" onclick="navigator.clipboard.writeText(document.getElementById('sql').innerText); this.textContent = '✓ Copied'">⧉ Copy</button>
              <small> SSH → <span class="mono">plesk db</span> → paste.</small>
            </details>
          </div>
        @endif
      @endisset
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=2">← Back</a>
        <a class="btn btn-dark" href="/setup?step=3">↻ Check again</a>
        @if ($status[3])<a class="btn btn-go right" href="/setup?step=4">Next →</a>@else<button class="btn right" disabled>Next →</button>@endif
      </div>
    @endif

    {{-- 4 · Consolidator --}}
    @if ($step === 4)
      <form method="post" action="/setup" id="f">
        @csrf <input type="hidden" name="action" value="consolidator">
        <div class="grid">
          <label><span>Location code (from their locationcodes)</span>
            <select name="location_code" required>
              @foreach ($codes as $c => $place)<option value="{{ $c }}" @selected(old('location_code', \App\Connector\Settings::locationCode()) == $c)>{{ $c }} · {{ $place }}</option>@endforeach
            </select>
            <small>Must be the same code as in Dispatch System → Consolidators.</small></label>
          <label><span>Their time zone (CMS app)</span>
            <select name="cms_timezone">
              @foreach ($zones as $z => $zl)<option value="{{ $z }}" @selected(\App\Connector\Settings::cmsTimezone() === $z)>{{ $zl }}</option>@endforeach
            </select>
            <small>Scan dates use Manila time.</small></label>
        </div>

        <div style="display: flex; flex-direction: column; gap: 8px; margin-top: 18px; max-width: 880px">
          <span style="font-size: 13px; font-weight: 700">Shown as "updated by" in their CMS</span>
          <div class="search"><input form="s" name="q" value="{{ $q }}" placeholder="Search their users (name or email)" aria-label="Search their users"><button form="s" class="btn btn-plain">⌕ Search</button></div>
          <div class="pick">
            @forelse ($users as $u)
              <label class="opt"><input type="radio" name="cms_user_id" value="{{ $u->id }}" required @checked(old('cms_user_id', \App\Connector\Settings::cmsUserId()) == $u->id)><b>{{ trim($u->first_name.' '.$u->last_name) }}</b><span style="color: #64748b">{{ $u->email }}</span><small>#{{ $u->id }}</small></label>
            @empty
              <span class="help" style="padding: 6px 8px">No user matches "{{ $q }}".</span>
            @endforelse
          </div>
          <small class="help">Not in the list? Their staff add a user named <b>Dispatch System</b> in their CMS admin (Users → Add), then search again. Nobody signs in with it.</small>
        </div>

        <div style="display: flex; flex-direction: column; gap: 8px; margin-top: 18px">
          <span style="font-size: 13px; font-weight: 700">Which statuses are the Philippines ones?</span>
          <div class="cards">
            @foreach ($branches as $b)
              <label class="card"><input type="radio" name="ph_branch_id" value="{{ $b->id }}" @checked(\App\Connector\Settings::phBranchId() === $b->id)><span><b>Branch {{ $b->id }} · {{ $b->active }} active</b><small>{{ $b->sample }}</small></span></label>
            @endforeach
          </div>
        </div>
      </form>
      <form method="get" action="/setup" id="s"><input type="hidden" name="step" value="4"></form>
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=3">← Back</a>
        <button class="btn btn-go right" form="f">Save and next →</button>
      </div>
    @endif

    {{-- 5 · Connect to Dispatch --}}
    @if ($step === 5)
      <div class="pair">
        <div class="dark">
          <span class="y">Type these two in Dispatch System → Settings → Consolidator connections</span>
          <span><small>Connector address</small>
            <span class="copyrow"><span id="addr">{{ $address }}</span><button type="button" class="copy" onclick="navigator.clipboard.writeText(document.getElementById('addr').innerText); this.textContent = '✓'">⧉ Copy</button></span></span>
          @if ($pairing)
            <span><small>Pairing code</small><span class="code" style="font-size: 26px">used ✓</span></span>
          @else
            <span><small>Pairing code · works once · until {{ $expires?->setTimezone(\App\Connector\Settings::cmsTimezone())->format('g:i A') }}</small><span class="code">{{ $code }}</span></span>
          @endif
        </div>
        <div class="wait {{ $pairing ? 'ok' : '' }}" id="wait">
          <b>{{ $pairing ? '✓ Paired with Dispatch System' : '◌ Waiting for Dispatch System…' }}</b>
          <span style="color: #475569; font-size: 13.5px">{{ $pairing ? (parse_url((string) $pairing->dispatch_url, PHP_URL_HOST) ?: 'Dispatch System').' · '.$pairing->created_at->diffForHumans() : 'Nothing to do here: once the code is typed in Dispatch System, this page turns green by itself.' }}</span>
          @unless ($pairing)
            <form method="post" action="/setup">@csrf<input type="hidden" name="action" value="new_code"><button class="btn btn-plain" style="height: 36px">New code</button></form>
          @endunless
        </div>
      </div>
      <div class="note plain">Dispatch System then reads their statuses and opens the mapping with ✨ suggestions. You can also finish now and pair later (Admin → Pairing and tokens).</div>
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=4">← Back</a>
        <a class="btn {{ $pairing ? 'btn-go' : 'btn-plain' }} right" href="/setup?step=6">{{ $pairing ? 'Next →' : 'Pair later →' }}</a>
      </div>
      @unless ($pairing)
        <script>
          setInterval(async () => {
            try { const r = await fetch('/setup/status', { headers: { Accept: 'application/json' } }); if ((await r.json()).paired) location.reload(); } catch (e) {}
          }, 3000);
        </script>
      @endunless
    @endif

    {{-- 6 · Done --}}
    @if ($step === 6)
      <div class="checks">
        @foreach ($summary as [$t, $v])<div class="check ok"><b>✓</b><span>{{ $t }}</span><small style="opacity: 1; font-weight: 700">{{ $v }}</small></div>@endforeach
      </div>
      <div class="note plain">Finishing locks this setup. To change something later: Admin → Settings → Run setup again (admins only). Turn on Scheduled Tasks in Plesk's Laravel Toolkit: it retries waiting events every 10 minutes.</div>
      <form method="post" action="/setup" id="f">@csrf<input type="hidden" name="action" value="finish"></form>
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=5">← Back</a>
        <button class="btn btn-go right" form="f">Finish and open the admin →</button>
      </div>
    @endif
  </main>
</div>
@endsection
CONNECTOR_FILE_END_19

# ---------------------------------------------------------------- routes/connector-web.php
mkdir -p 'routes'
cat > 'routes/connector-web.php' <<'CONNECTOR_FILE_END_20'
<?php

use App\Http\Controllers\Connector\SetupController;
use App\Http\Middleware\SetupOpen;
use Illuminate\Support\Facades\Route;

/*
| The setup wizard (browser). Loaded by App\Providers\ConnectorServiceProvider.
*/

Route::get('setup/status', [SetupController::class, 'status'])->middleware(SetupOpen::class);
Route::get('setup/{token}', [SetupController::class, 'enter'])->where('token', '[A-Za-z0-9]{40}')->middleware('throttle:connector-pair');
Route::get('setup', [SetupController::class, 'show'])->middleware(SetupOpen::class);
Route::post('setup', [SetupController::class, 'save'])->middleware([SetupOpen::class, 'throttle:connector-pair']);
CONNECTOR_FILE_END_20

# ---------------------------------------------------------------- tests/Feature/ConnectorSetupTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorSetupTest.php' <<'CONNECTOR_FILE_END_21'
<?php

namespace Tests\Feature;

use App\Connector\Settings;
use App\Connector\Setup;
use App\Filament\Pages\SettingsPage;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;

class ConnectorSetupTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected string $dir;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        // A private .env for these tests (the wizard writes to it).
        $this->dir = sys_get_temp_dir().'/conn-env-'.uniqid();
        mkdir($this->dir);
        file_put_contents($this->dir.'/.env', "APP_NAME=Test\nCMS_DB_HOST=127.0.0.1\nCMS_DB_DATABASE=\nCMS_DB_USERNAME=\nCMS_DB_PASSWORD=\n");
        $this->app->useEnvironmentPath($this->dir);
        // The CMS copy lives in a file so the wizard can open it again with what was typed.
        touch($this->dir.'/cms.sqlite');
        $this->setUpFakeCms($this->dir.'/cms.sqlite');
        config(['database.connections.cms.database' => '', 'database.connections.cms.username' => '']);
    }

    protected function tearDown(): void
    {
        parent::tearDown();
        foreach (array_merge(glob($this->dir.'/*') ?: [], glob($this->dir.'/.env*') ?: []) as $f) {
            @unlink($f);
        }
        @rmdir($this->dir);
    }

    protected function open(): void
    {
        $link = Setup::makeLink('http://localhost', 'test');
        $this->get(parse_url($link, PHP_URL_PATH))->assertRedirect('/setup');
    }

    public function test_setup_needs_the_one_time_link(): void
    {
        $this->get('/setup')->assertStatus(403)->assertSee('Setup is closed');
        $this->get('/setup/'.str_repeat('a', 40))->assertOk()->assertSee('wrong, used or older');

        $link = Setup::makeLink('http://localhost', 'test');
        $this->get(parse_url($link, PHP_URL_PATH))->assertRedirect('/setup');
        $this->get('/setup')->assertOk()->assertSee('Step 1 of 6');

        $this->flushSession();
        $this->get(parse_url($link, PHP_URL_PATH))->assertOk()->assertSee('wrong, used or older'); // once only
    }

    public function test_setup_link_command_prepares_and_prints_a_link(): void
    {
        $this->artisan('connector:setup-link', ['--url' => 'https://connector.forexcalgary.ca'])
            ->expectsOutputToContain('https://connector.forexcalgary.ca/setup/')
            ->assertSuccessful();
        $this->assertNotNull(Settings::get('setup_token_hash'));
    }

    public function test_the_six_steps_set_everything_without_a_terminal(): void
    {
        $this->open();

        // 1 · admin
        $this->post('/setup', ['action' => 'admin', 'name' => 'Forex IT', 'email' => 'it@forex.test', 'password' => 'long-password-123', 'password_confirmation' => 'long-password-123'])
            ->assertRedirect('/setup?step=2');
        $this->assertTrue(User::query()->where('email', 'it@forex.test')->exists());

        // 2 · CMS database: a wrong one is refused, the right one is tested and saved in .env
        $this->post('/setup', ['action' => 'cms', 'host' => 'localhost', 'database' => $this->dir.'/nothing-here.sqlite', 'username' => 'dispatch_connector', 'password' => 'p@ss w0rd!'])
            ->assertSessionHas('bad');
        $this->post('/setup', ['action' => 'cms', 'host' => 'localhost', 'port' => 3306, 'database' => $this->dir.'/cms.sqlite', 'username' => 'dispatch_connector', 'password' => 'p@ss w0rd!'])
            ->assertSessionHas('good');
        $env = file_get_contents($this->dir.'/.env');
        $this->assertStringContainsString('CMS_DB_DATABASE='.$this->dir.'/cms.sqlite', $env);
        $this->assertStringContainsString("CMS_DB_PASSWORD='p@ss w0rd!'", $env);
        $this->get('/setup?step=2')->assertDontSee('p@ss w0rd!');

        // 3 · permissions (not MySQL here: nothing to check)
        $this->get('/setup?step=3')->assertOk()->assertSee('Read their tables');

        // 4 · consolidator: picked from their CMS
        $this->get('/setup?step=4&q=dispatch')->assertOk()->assertSee('01 · Forex Calgary')->assertSee('dispatch@cms.test')->assertDontSee('staff@cms.test');
        $this->post('/setup', ['action' => 'consolidator', 'location_code' => '01', 'cms_user_id' => 88, 'ph_branch_id' => 2, 'cms_timezone' => 'America/Toronto'])
            ->assertRedirect('/setup?step=5');
        Settings::flush();
        $this->assertSame('01', Settings::locationCode());
        $this->assertSame(88, Settings::cmsUserId());
        $this->assertSame('America/Toronto', Settings::cmsTimezone());

        // 5 · pairing code shown; turns green once Dispatch System uses it
        $page = $this->get('/setup?step=5')->assertOk()->assertSee('Waiting for Dispatch System');
        preg_match('/<span class="code">([A-Z0-9]{3}-[A-Z0-9]{3})<\/span>/', $page->getContent(), $m);
        $this->getJson('/setup/status')->assertJson(['paired' => false]);
        $this->postJson('/api/v1/pair', ['code' => $m[1], 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
        $this->getJson('/setup/status')->assertJson(['paired' => true, 'with' => 'wmsv2.icargoxpress.net']);

        // 6 · finish locks it
        $this->get('/setup?step=6')->assertOk()->assertSee('01 · Forex Calgary')->assertSee('paired ✓');
        $this->post('/setup', ['action' => 'finish'])->assertRedirect('/admin');
        $this->assertNotNull(Settings::get('setup_done_at'));
        $this->get('/setup')->assertStatus(403);
    }

    public function test_cannot_skip_ahead(): void
    {
        $this->open();
        $this->get('/setup?step=5')->assertOk()->assertSee('Step 1 of 6');
        $this->post('/setup', ['action' => 'finish'])->assertRedirect('/setup?step=1');
    }

    public function test_admin_can_run_setup_again(): void
    {
        $user = User::factory()->create();
        Livewire::actingAs($user)->test(SettingsPage::class)
            ->callAction('setup')->assertRedirectContains('/setup/');
        $this->assertNotNull(Settings::get('setup_token_hash'));
    }
}
CONNECTOR_FILE_END_21

# ---------------------------------------------------------------- tests/Feature/ConnectorSimulateTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorSimulateTest.php' <<'CONNECTOR_FILE_END_22'
<?php

namespace Tests\Feature;

use App\Connector\Grants;
use App\Connector\Settings;
use App\Models\ConnectorEvent;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Storage;
use Tests\Support\FakeCms;
use Tests\TestCase;

/**
 * connector:simulate sends real signed requests; here they are routed into this
 * app, so the whole way (pair → map → webhook → CMS row) is tested.
 */
class ConnectorSimulateTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        Storage::fake('local');
        $this->setUpFakeCms();
        $this->installFake();
        config(['app.url' => 'https://dispatch-connector.test']);

        Http::fake(function (Request $req) {
            $headers = collect($req->headers())->map(fn ($v) => $v[0])->all();
            $uri = parse_url($req->url(), PHP_URL_PATH);
            $res = $this->call($req->method(), $uri, [], [], [], $this->transformHeadersToServerVars($headers), $req->body());

            return Http::response($res->getContent(), $res->getStatusCode());
        });
    }

    public function test_pairs_maps_sends_and_undoes_like_dispatch_system(): void
    {
        $this->artisan('connector:simulate', ['action' => 'map', 'pairs' => ['ds.load.1=7', 'ds.delivered=15']])
            ->expectsOutputToContain('Mapping saved (2 rows)')->assertSuccessful();

        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--code' => 'ds.load.1'])->assertSuccessful();
        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--code' => 'ds.delivered', '--twice' => true])
            ->expectsOutputToContain('duplicate: same event id')->assertSuccessful();
        $this->assertSame([1, 7, 15], $this->cmsRows()->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());

        $this->artisan('connector:simulate', ['action' => 'undo', '--invoice' => '0110457', '--code' => 'ds.load.1'])->assertSuccessful();
        $this->assertSame([1, 7], $this->cmsRows()->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());

        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--location-code' => '07'])
            ->expectsOutputToContain('Wrong consolidator')->assertSuccessful();
        $this->assertSame(4, ConnectorEvent::query()->count()); // the duplicate is not stored twice
    }

    public function test_load_test_sends_batches_and_cleanup_removes_the_test_rows(): void
    {
        $db = DB::connection('cms');
        $base = (array) $db->table('invoicestatuses')->first();
        unset($base['id']);
        foreach (range(1, 7) as $n) {
            $db->table('invoicestatuses')->insert(['generated_invoice' => '09000'.$n] + $base);
        }
        $this->artisan('connector:simulate', ['action' => 'map', 'pairs' => ['ds.unloaded=6']])->assertSuccessful();

        $this->artisan('connector:simulate', ['action' => 'load', '--count' => 6, '--batch' => 4, '--code' => 'ds.unloaded'])
            ->expectsOutputToContain('batch 2 · 2 events')
            ->expectsOutputToContain('Done: 6 events')->assertSuccessful();
        $this->assertSame(6, $db->table('invoicestatuses')->where('trackstatus_id', 6)->count());

        $this->artisan('connector:simulate', ['action' => 'cleanup'])->expectsOutputToContain('Removed 6 test row(s)')->assertSuccessful();
        $this->assertSame(0, $db->table('invoicestatuses')->where('trackstatus_id', 6)->count());
    }

    public function test_refuses_to_run_in_production(): void
    {
        $this->app->detectEnvironment(fn () => 'production');
        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '1'])->assertFailed();
    }

    public function test_grants_never_suggest_root(): void
    {
        $this->assertSame('dispatch_connector', Grants::suggestedUser('root'));
        $this->assertSame('dispatch_connector', Grants::suggestedUser(''));
        $this->assertSame('cms_reader', Grants::suggestedUser('cms_reader'));
    }
}
CONNECTOR_FILE_END_22

# ---------------------------------------------------------------- tests/Feature/ConnectorTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorTest.php' <<'CONNECTOR_FILE_END_23'
<?php

namespace Tests\Feature;

use App\Connector\Grants;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Filament\Pages\SettingsPage;
use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Testing\TestResponse;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;

class ConnectorTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected string $token;

    protected string $secret;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        $this->setUpFakeCms();
        $this->installFake();
        $this->travelTo(now()->setTimezone('UTC')->setDate(2026, 11, 27)->setTime(7, 44)); // 3:44 PM in Manila
    }

    protected function pair(): void
    {
        $code = PairingCode::make('test');
        $res = $this->postJson('/api/v1/pair', ['code' => $code, 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
        $this->token = $res->json('token');
        $this->secret = $res->json('secret');
    }

    protected function signed(string $method, string $uri, array $data = [], ?int $time = null, ?string $secret = null): TestResponse
    {
        $body = $method === 'GET' ? '' : json_encode($data);
        $time ??= time();
        $headers = [
            'Authorization' => 'Bearer '.$this->token,
            Signature::TIME => (string) $time,
            Signature::SIGN => Signature::make($secret ?? $this->secret, $time, $method, $uri, $body),
            'Accept' => 'application/json',
            'Content-Type' => 'application/json',
        ];

        return $this->call($method, $uri, [], [], [], $this->transformHeadersToServerVars($headers), $body);
    }

    protected function event(array $over = []): array
    {
        return array_replace_recursive([
            'id' => 'ev-'.uniqid(),
            'code' => 'ds.delivered',
            'label' => 'Delivered',
            'invoice' => '0110457',
            'location_code' => '01',
            'at' => '2026-11-27T15:42:00+08:00',
            'by' => ['name' => 'Juan Dela Cruz', 'role' => 'driver'],
            'trip' => '011399',
            'location' => 'CAVITE HUB',
        ], $over);
    }

    protected function map(array $rows): void
    {
        foreach ($rows as $key => $id) {
            Mapping::query()->create(['key' => $key, 'trackstatus_id' => $id === 'skip' ? null : $id, 'skip' => $id === 'skip']);
        }
    }

    public function test_pairing_code_works_once_and_gives_token_and_secret(): void
    {
        $code = PairingCode::make('test');
        $res = $this->postJson('/api/v1/pair', ['code' => strtolower($code)])->assertCreated();
        $this->assertStringStartsWith('dsc_', $res->json('token'));
        $this->assertSame(64, strlen($res->json('secret')));
        $this->assertSame('01', $res->json('connector.location_code'));

        $pairing = Pairing::current();
        $this->assertSame(hash('sha256', $res->json('token')), $pairing->token_hash);
        $this->assertNotSame($res->json('secret'), DB::table('connector_pairings')->value('secret')); // encrypted

        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422); // once only
    }

    public function test_pairing_code_expires_and_stops_after_five_wrong_tries(): void
    {
        $code = PairingCode::make('test');
        for ($i = 0; $i < 5; $i++) {
            $this->postJson('/api/v1/pair', ['code' => 'AAA-AAA'])->assertStatus(422);
        }
        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422);

        $code = PairingCode::make('test');
        $this->travel(11)->minutes();
        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422);
        $this->assertSame(7, AuditLog::query()->where('kind', 'pairing')->where('result', 'refused')->count());
    }

    public function test_requests_need_token_time_and_signature(): void
    {
        $this->pair();

        $this->getJson('/api/v1/health')->assertStatus(401);
        $this->signed('GET', '/api/v1/health', [], null, 'wrong-secret')->assertStatus(401);
        $this->signed('GET', '/api/v1/health', [], time() - 600)->assertStatus(401);
        $this->signed('GET', '/api/v1/health')->assertOk()->assertJsonPath('location.code', '01')->assertJsonPath('cms.ok', true);

        $checks = AuditLog::query()->where('kind', 'refused')->pluck('check')->all();
        $this->assertSame(['token ✗', 'token ✓ signature ✗', 'token ✓ time ✗ (clock off 10 min)'], $checks);
    }

    public function test_ip_lock_refuses_other_ips(): void
    {
        $this->pair();
        config(['connector.allowed_ips' => ['203.0.113.24']]);
        $this->signed('GET', '/api/v1/health')->assertStatus(403);
        $this->assertSame('IP ✗ (127.0.0.1)', AuditLog::query()->latest('id')->value('check'));

        config(['connector.allowed_ips' => ['127.0.0.0/8']]);
        $this->signed('GET', '/api/v1/health')->assertOk();

        Settings::set('ip_lock', false);
        config(['connector.allowed_ips' => ['203.0.113.24']]);
        $this->signed('GET', '/api/v1/health')->assertOk();
    }

    public function test_revoked_token_is_refused(): void
    {
        $this->pair();
        PairingCode::revoke('test');
        $this->signed('GET', '/api/v1/health')->assertStatus(401);
    }

    public function test_delivered_event_adds_one_row_as_the_dispatch_user_and_activity_log(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $ev = $this->event(['note' => 'Received by family']);

        $res = $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertOk();
        $res->assertJsonPath('results.0.result', 'saved')->assertJsonPath('results.0.trackstatus_id', 15);

        $row = $this->cmsRows()->last();
        $this->assertSame(15, (int) $row->trackstatus_id);
        $this->assertSame(88, (int) $row->user_id);
        $this->assertSame('2026-11-27', substr($row->date_update, 0, 10));
        $this->assertSame('Received by family', $row->remarks); // customer text only: no names, no trip
        $this->assertSame('CAVITE HUB', $row->location);
        $this->assertSame(900, (int) $row->booking_id);
        $this->assertSame(now('America/Edmonton')->format('Y-m-d H:i:s'), $row->created_at); // their app time zone

        $act = DB::connection('cms')->table('activity_log')->first();
        $this->assertSame((int) $row->id, (int) $act->subject_id);
        $this->assertSame(88, (int) $act->causer_id);
        $this->assertSame('Juan Dela Cruz', json_decode($act->properties, true)['dispatch']['by']);

        $log = AuditLog::query()->where('kind', 'event')->first();
        $this->assertSame("Delivered #15 (row {$row->id})", $log->status);
        $this->assertSame('Juan Dela Cruz · driver · Trip 011399', $log->who);
        $this->assertSame('token ✓ signature ✓', $log->check);

        // The same event again (Dispatch retried): no second row.
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.duplicate', true);
        $this->assertCount(2, $this->cmsRows());
    }

    public function test_skips_a_status_the_box_already_has_today(): void
    {
        $this->pair();
        $this->map(['ds.unloaded' => 6]);
        $staff = (array) $this->cmsRows()->first();
        unset($staff['id']);
        DB::connection('cms')->table('invoicestatuses')->insert(['trackstatus_id' => 6, 'user_id' => 67, 'date_update' => '2026-11-27'] + $staff);

        $res = $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]]);
        $res->assertJsonPath('results.0.result', 'skipped');
        $this->assertStringContainsString('already typed by staff', $res->json('results.0.message'));
        $this->assertCount(2, $this->cmsRows());

        // Also when it is not the newest row any more (staff typed Unloaded, then Loaded).
        $this->map(['ds.load.1' => 7]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.load.1'])]])->assertJsonPath('results.0.result', 'saved');
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]])->assertJsonPath('results.0.result', 'skipped');
        $this->assertCount(3, $this->cmsRows());

        Settings::set('skip_same_day', false);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]])->assertJsonPath('results.0.result', 'saved');
    }

    public function test_place_mapping_wins_over_any_place_and_skip_rows_are_not_sent(): void
    {
        $this->pair();
        $this->map(['ds.transfer' => 45, 'ds.transfer@tarlac' => 35, 'ds.waiting_next_try' => 'skip']);

        $r = $this->signed('POST', '/api/v1/events', ['events' => [
            $this->event(['code' => 'ds.transfer', 'place' => 'Tarlac']),
            $this->event(['code' => 'ds.transfer', 'place' => 'Isabela']),
            $this->event(['code' => 'ds.waiting_next_try']),
        ]])->json('results');

        $this->assertSame([35, 45], array_column(array_slice($r, 0, 2), 'trackstatus_id'));
        $this->assertSame('skipped', $r[2]['result']);
        $this->assertCount(3, $this->cmsRows());
    }

    public function test_waits_for_mapping_then_sends_when_dispatch_saves_the_mapping(): void
    {
        $this->pair();
        $ev = $this->event(['code' => 'ds.load', 'place' => null, 'label' => 'Load on truck · 2nd try']);
        $ev['code'] = 'ds.load.2';
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.result', 'needs_mapping');

        // Branch 1 (abroad) and turned-off statuses cannot be used.
        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 1]]])->assertStatus(422);
        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 22]]])->assertStatus(422);

        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 51], ['key' => 'ds.delivered', 'trackstatus_id' => 15]]])
            ->assertOk()->assertJson(['saved' => 2, 'retried' => 1]);

        $this->assertSame('saved', ConnectorEvent::query()->where('event_id', $ev['id'])->value('result'));
        $this->assertSame(51, (int) $this->cmsRows()->last()->trackstatus_id);

        // Dispatch System can ask what changed since.
        $this->signed('GET', '/api/v1/results?since='.urlencode(now()->subMinute()->toIso8601String()))
            ->assertOk()->assertJsonPath('results.0.id', $ev['id'])->assertJsonPath('results.0.result', 'saved');
    }

    public function test_their_status_code_maps_by_itself_and_new_statuses_only_when_allowed(): void
    {
        $this->pair();
        DB::connection('cms')->table('trackstatuses')->where('id', 53)->update(['code' => 'ds.back_to_hub.2']);

        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.back_to_hub.2'])]])->assertJsonPath('results.0.trackstatus_id', 53);
        $this->assertSame('code', Mapping::query()->where('key', 'ds.back_to_hub.2')->value('source'));

        $new = $this->event(['code' => 'ds.delivered_damaged', 'label' => 'Delivered · damaged (signed)']);
        $this->signed('POST', '/api/v1/events', ['events' => [$new]])->assertJsonPath('results.0.result', 'needs_mapping');

        Settings::set('allow_create', true);
        $this->artisan('connector:retry')->assertSuccessful();
        $status = DB::connection('cms')->table('trackstatuses')->where('code', 'ds.delivered_damaged')->first();
        $this->assertSame('Delivered · damaged (signed)', $status->description);
        $this->assertSame(2, (int) $status->branch_id);
        $this->assertSame(88, (int) $status->user_id);
        $this->assertSame('saved', ConnectorEvent::query()->where('event_id', $new['id'])->value('result'));
    }

    public function test_box_not_in_cms_waits_and_a_new_booking_is_found_on_retry(): void
    {
        $this->pair();
        $this->map(['ds.unloaded' => 6]);
        $ev = $this->event(['code' => 'ds.unloaded', 'invoice' => '112115']);
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.result', 'not_found');

        DB::connection('cms')->table('bookings')->insert(['id' => 901, 'booking_invoice' => '0112115', 'manual_invoice' => null, 'sender_id' => 201, 'receiver_id' => 300, 'receiveraddress_id' => 500, 'boxtype_id' => 2, 'batch_id' => 78]);
        $this->artisan('connector:retry')->expectsOutput('Tried 1 waiting event(s), 1 saved.');

        $row = $this->cmsRows('0112115')->first();
        $this->assertSame(901, (int) $row->booking_id);
        $this->assertSame(21, (int) $row->provincephil_id);
        $this->assertSame(6, (int) $row->trackstatus_id);
    }

    public function test_another_consolidators_event_and_bad_events_are_refused(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $r = $this->signed('POST', '/api/v1/events', ['events' => [
            $this->event(['location_code' => '07']),
            ['id' => 'x', 'code' => 'DELIVERED'],
        ]])->json('results');

        $this->assertSame('refused', $r[0]['result']);
        $this->assertStringContainsString('Wrong consolidator', $r[0]['message']);
        $this->assertSame('refused', $r[1]['result']);
        $this->assertCount(1, $this->cmsRows());
    }

    public function test_undo_removes_our_wrong_row_so_the_customer_sees_a_clean_history(): void
    {
        $this->pair();
        $this->map(['ds.load.1' => 7, 'ds.delivered' => 15]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.load.1', 'at' => '2026-11-27T08:10:00+08:00'])]]);
        $wrong = $this->event(['code' => 'ds.delivered']);
        $this->signed('POST', '/api/v1/events', ['events' => [$wrong]]);
        $this->assertCount(3, $this->cmsRows());

        $fix = $this->event(['code' => 'ds.load.1', 'corrects' => $wrong['id'], 'reason' => 'tapped by mistake', 'by' => ['name' => 'Ramon', 'role' => 'office'], 'at' => '2026-11-27T16:05:00+08:00']);
        $this->signed('POST', '/api/v1/events', ['events' => [$fix]])->assertJsonPath('results.0.result', 'saved');

        $rows = $this->cmsRows();
        $this->assertCount(2, $rows); // the wrong Delivered is gone; Loaded is the newest again
        $this->assertSame([1, 7], $rows->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());
        $this->assertSame($fix['id'], ConnectorEvent::query()->where('event_id', $wrong['id'])->value('corrected_by'));
        $this->assertStringContainsString('removed', AuditLog::query()->where('event_id', $fix['id'])->value('message'));
        $this->assertSame('deleted', DB::connection('cms')->table('activity_log')->latest('id')->value('event'));

        // The same undo again (a second event for the same wrong one): nothing more happens.
        $again = $this->event(['code' => 'ds.load.1', 'corrects' => $wrong['id']]);
        $this->signed('POST', '/api/v1/events', ['events' => [$again]])->assertJsonPath('results.0.result', 'skipped');
        $this->assertCount(2, $this->cmsRows());

        // A row typed by their staff is never removed, even if an event points at it.
        $staffRow = DB::connection('cms')->table('invoicestatuses')->where('id', 1)->first();
        $this->assertNotNull($staffRow);
    }

    public function test_undo_without_delete_adds_a_plain_row_with_the_right_status(): void
    {
        $this->pair();
        Settings::set('allow_delete', false);
        $this->map(['ds.delivered' => 15, 'ds.load.2' => 51]);
        $wrong = $this->event(['code' => 'ds.delivered']);
        $this->signed('POST', '/api/v1/events', ['events' => [$wrong]]);

        $fix = $this->event(['code' => 'ds.load.2', 'corrects' => $wrong['id'], 'reason' => 'tapped by mistake', 'by' => ['name' => 'Ramon', 'role' => 'office']]);
        $this->signed('POST', '/api/v1/events', ['events' => [$fix]])->assertJsonPath('results.0.result', 'saved');

        $rows = $this->cmsRows();
        $this->assertCount(3, $rows); // nothing deleted
        $this->assertSame(51, (int) $rows->last()->trackstatus_id);
        $this->assertNull($rows->last()->remarks); // no "mistake", no names for the customer
        $this->assertSame('Correction → Loaded to truck - 2nd attempt #51 (row 3)', AuditLog::query()->where('event_id', $fix['id'])->value('status'));
        $this->assertSame('tapped by mistake', json_decode(DB::connection('cms')->table('activity_log')->latest('id')->value('properties'), true)['dispatch']['reason']);
    }

    public function test_an_old_event_arriving_late_does_not_show_as_the_newest(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $unload = $this->event(['code' => 'ds.unloaded', 'at' => '2026-11-27T08:00:00+08:00']); // not mapped yet: waits
        $this->signed('POST', '/api/v1/events', ['events' => [$unload]])->assertJsonPath('results.0.result', 'needs_mapping');
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['at' => '2026-11-27T15:00:00+08:00'])]])->assertJsonPath('results.0.result', 'saved');

        // Now Unloaded gets a mapping and is tried again: it is older than Delivered, so no row on top.
        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.unloaded', 'trackstatus_id' => 6], ['key' => 'ds.delivered', 'trackstatus_id' => 15]]])->assertOk();
        $ev = ConnectorEvent::query()->where('event_id', $unload['id'])->first();
        $this->assertSame('skipped', $ev->result);
        $this->assertStringContainsString("Older than the box's newest status", $ev->message);
        $this->assertSame(15, (int) $this->cmsRows()->last()->trackstatus_id);
    }

    public function test_one_batch_at_a_time_and_a_time_limit(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);

        $lock = Cache::lock('connector:events', 60);
        $lock->get();
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]])->assertStatus(503)->assertHeader('Retry-After', '15');
        $lock->release();

        config(['connector.time_budget_seconds' => 0]);
        $ev = $this->event();
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertOk()->assertHeader('Retry-After', '10')
            ->assertJsonPath('results.0.result', 'busy');
        $this->assertSame(0, ConnectorEvent::query()->count()); // nothing stored: sent again later

        config(['connector.time_budget_seconds' => 20]);
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.result', 'saved');
        $this->assertNotNull(ConnectorEvent::query()->value('took_ms'));
    }

    public function test_a_box_being_written_elsewhere_waits_and_is_tried_again(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        config(['connector.box_lock_wait_seconds' => 0]);
        $lock = Cache::lock('connector:box:110457', 30);
        $lock->get();
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]])->assertJsonPath('results.0.result', 'failed');
        $lock->release();

        $this->artisan('connector:retry')->expectsOutput('Tried 1 waiting event(s), 1 saved.');
        $this->assertCount(2, $this->cmsRows());
    }

    public function test_install_command_sets_location_and_user_and_gives_a_pairing_code(): void
    {
        Settings::forget('location_code', 'cms_user_id');
        config(['database.connections.cms.database' => 'cmscalgary', 'database.connections.cms.username' => 'dispatch_connector']);
        User::factory()->create();

        $this->artisan('connector:install', ['--location' => '01', '--cms-user-email' => 'dispatch@cms.test', '--ph-branch' => 2, '--cms-timezone' => 'America/Edmonton', '--no-interaction' => true])
            ->expectsOutputToContain('Pairing code (10 min, once)')
            ->assertSuccessful();

        Settings::flush();
        $this->assertSame('01', Settings::locationCode());
        $this->assertSame(88, Settings::cmsUserId());
        $this->assertSame('Dispatch System', Settings::get('cms_user_name'));
        $this->assertNotNull(PairingCode::expiresAt());

        $this->artisan('connector:install', ['--location' => '99', '--cms-user-email' => 'dispatch@cms.test', '--no-interaction' => true])->assertFailed();
    }

    public function test_grants_are_read_and_extra_rights_are_listed(): void
    {
        $g = new Grants([
            'GRANT USAGE ON *.* TO `dispatch_connector`@`localhost`',
            'GRANT SELECT ON `cmscalgary`.* TO `dispatch_connector`@`localhost`',
            'GRANT INSERT ON `cmscalgary`.`invoicestatuses` TO `dispatch_connector`@`localhost`',
            'GRANT INSERT ON `cmscalgary`.`activity_log` TO `dispatch_connector`@`localhost`',
        ], 'cmscalgary');
        $this->assertSame([], $g->missing());
        $this->assertSame([], $g->extra());
        $this->assertFalse($g->can('DELETE', 'invoicestatuses'));
        $this->assertSame('SELECT (6 tables) · INSERT invoicestatuses, activity_log · no UPDATE · no DELETE', $g->summary());

        $all = new Grants(['GRANT ALL PRIVILEGES ON `cms\_calgary`.* TO `u`@`%`'], 'cms_calgary');
        $this->assertSame([], $all->missing());
        $this->assertSame(['ALL PRIVILEGES on cms\_calgary'], $all->extra());

        $none = new Grants(['GRANT SELECT ON `other`.* TO `u`@`%`'], 'cmscalgary');
        $this->assertContains('INSERT on invoicestatuses', $none->missing());
        $this->assertStringContainsString("GRANT INSERT ON `cmscalgary`.`invoicestatuses` TO 'dispatch_connector'@'localhost';", Grants::guide('cmscalgary'));
        $this->assertStringContainsString("\nGRANT DELETE ON `cmscalgary`.`invoicestatuses` TO 'dispatch_connector'@'localhost';", Grants::guide('cmscalgary'));

        // DELETE on invoicestatuses is expected (switch on by default), not "more than needed".
        $withDelete = new Grants(['GRANT SELECT ON `cmscalgary`.* TO `u`@`localhost`', 'GRANT INSERT, DELETE ON `cmscalgary`.`invoicestatuses` TO `u`@`localhost`'], 'cmscalgary');
        $this->assertSame([], $withDelete->extra());
    }

    public function test_pull_mode_gets_events_and_sends_results_back(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        config(['connector.mode' => 'pull']);
        $pairing = Pairing::current();
        $ev = $this->event();

        $answer = function (string $path, array $data) use ($pairing) {
            $body = json_encode($data);
            $t = time();

            return Http::response($body, 200, [Signature::TIME => (string) $t, Signature::SIGN => Signature::make($pairing->secret, $t, 'RESPONSE', $path, $body)]);
        };
        Http::fake([
            '*/api/connector/v1/events*' => $answer('/api/connector/v1/events', ['events' => [$ev], 'cursor' => 'c-1', 'more' => false]),
            '*/api/connector/v1/results' => $answer('/api/connector/v1/results', ['ok' => true]),
        ]);

        $this->artisan('connector:pull')->expectsOutput('Pulled 1 event(s), sent 1 result(s).')->assertSuccessful();
        $this->assertSame('c-1', Settings::get('pull_cursor'));
        $this->assertSame(15, (int) $this->cmsRows()->last()->trackstatus_id);

        Http::assertSent(function ($req) use ($pairing) {
            return $req->hasHeader(Signature::KEY, $pairing->key_id)
                && Signature::valid($pairing->secret, $req->header(Signature::SIGN)[0], (int) $req->header(Signature::TIME)[0], $req->method(),
                    parse_url($req->url(), PHP_URL_PATH).(parse_url($req->url(), PHP_URL_QUERY) ? '?'.parse_url($req->url(), PHP_URL_QUERY) : ''), $req->body());
        });

    }

    public function test_pull_ignores_an_answer_without_a_valid_signature(): void
    {
        $this->pair();
        config(['connector.mode' => 'pull']);
        Http::fake(['*' => Http::response(json_encode(['events' => [$this->event()]]), 200)]);

        $this->artisan('connector:pull')->assertFailed();
        $this->assertStringContainsString('no valid signature', Settings::get('last_pull_error'));
        $this->assertSame(0, ConnectorEvent::query()->count());
    }

    public function test_admin_pages_open_and_settings_toggle(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15, 'ds.waiting_next_try' => 'skip']);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]]);
        $user = User::factory()->create();

        $this->actingAs($user)->get('/admin')->assertOk()->assertSee('Rows added today')->assertSee('Push (HTTPS)')->assertSee('● Online', false);
        $this->get('/admin/audit-log')->assertOk()->assertSee('0110457')->assertSee('Juan Dela Cruz · driver · Trip 011399');
        $this->get('/admin/status-mapping')->assertOk()->assertSee('ds.delivered')->assertSee('#15 Delivered')->assertSee("Don't send");
        $this->get('/admin/pairing')->assertOk()->assertSee('Paired with Dispatch System')->assertSee('wmsv2.icargoxpress.net');
        $this->get('/admin/settings')->assertOk()->assertSee('Remove its own wrong row when Dispatch System undoes a status');

        Livewire::actingAs($user)->test(SettingsPage::class)->call('toggle', 'allow_create');
        $this->assertTrue(Settings::on('allow_create'));
        $this->assertSame('Let Dispatch System add new statuses: on', AuditLog::query()->where('kind', 'setting')->value('message'));
    }

    public function test_audit_log_cannot_be_changed(): void
    {
        $log = AuditLog::add('event', 'saved', ['message' => 'x']);
        $this->expectException(\LogicException::class);
        $log->update(['result' => 'refused']);
    }
}
CONNECTOR_FILE_END_23

# Register the connector's service provider (once).
php -r '$f = "bootstrap/providers.php"; $s = file_get_contents($f); if (strpos($s, "ConnectorServiceProvider") === false) { $s = preg_replace("/return\s*\[/", "return [\n    App\\Providers\\ConnectorServiceProvider::class,", $s, 1); file_put_contents($f, $s); }'
grep -q ConnectorServiceProvider bootstrap/providers.php || fail "Could not add ConnectorServiceProvider to bootstrap/providers.php"
ok "Files written"

step "3/5 Own database (SQLite): new tables"
[ -f database/database.sqlite ] || touch database/database.sqlite
php artisan migrate --force --no-interaction
php artisan filament:assets --no-interaction >/dev/null
php artisan optimize:clear >/dev/null
ok "Migrated"

step "4/5 Tests"
php artisan test --filter=Connector || fail "Some tests failed: send the red text."

step "5/5 Git commit"
git add -A
git commit -qm "Connector C3: setup wizard in the browser, overload protections, load test" && ok "Committed ($(git rev-parse --short HEAD))"
echo "  Push to GitHub when ready:  git push"

printf '\n\033[1;32mDone.\033[0m Backup: %s\n' "$BACKUP"
echo "  Try it on this Mac:  php artisan serve  → http://127.0.0.1:8000/admin"
echo "  Commands:  php artisan connector:install | connector:grants | connector:check | connector:pair"
