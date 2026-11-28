#!/usr/bin/env bash
# ------------------------------------------------------------------
# Dispatch connector — Connector C7: tracking API (read only)
# Writes only the connector's own files; composer.json is not touched.
#
#   cd ~/Sites/dispatch-connector
#   bash ~/Downloads/connector-c7.sh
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

step "2/5 Writing 9 files"

# ---------------------------------------------------------------- app/Connector/Health.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Health.php' <<'CONNECTOR_FILE_END_0'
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
        $min = (string) Settings::get('dispatch_min_version');
        $latest = (string) Settings::get('dispatch_latest_version');
        if ($min !== '' && version_compare(config('connector.version'), $min, '<')) {
            $warnings[] = "Update needed: Dispatch System expects connector $min or newer (this is ".config('connector.version').'). Deploy the latest code in Plesk.';
        } elseif ($latest !== '' && version_compare(config('connector.version'), $latest, '<')) {
            $warnings[] = "A newer connector is out ($latest). Deploy it in Plesk when you can.";
        }
        $space = Storage::report();
        if ($space['free'] !== null && $space['free'] < 2 * 1024 ** 3) {
            $warnings[] = 'Less than 2 GB free on this server ('.Storage::human($space['free']).' left). Storage and archive shows what to remove.';
        }
        $used = $space['db'] + $space['backups'] + $space['archives'] + $space['logs'];
        if ($used > 1024 ** 3) {
            $warnings[] = 'The connector uses '.Storage::human($used).'. Archive old log lines (Storage and archive) to free space.';
        }
        $backup = Settings::get('last_backup_at');
        if (config('database.default') === 'sqlite' && (! $backup || Carbon::parse($backup)->lt(now()->subDays(2))) && Settings::get('setup_done_at')) {
            $warnings[] = 'No backup of the connector database in 2 days: is Scheduled Tasks on in Plesk (Laravel Toolkit)?';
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
            'features' => ['track' => true, 'explain' => true],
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
            'last_backup' => $backup ? Carbon::parse($backup)->diffForHumans().' · '.number_format(((int) Settings::get('last_backup_size')) / 1024).' KB' : 'not yet',
            'explain' => Explain::available(),
            'speed_ms' => ($avg = ConnectorEvent::query()->whereNotNull('took_ms')->latest('id')->limit(200)->pluck('took_ms')->avg()) === null ? null : round($avg, 1),
            'warnings' => $warnings,
            'time' => now()->toIso8601String(),
        ];
    }
}
CONNECTOR_FILE_END_0

# ---------------------------------------------------------------- app/Connector/Tracking.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Tracking.php' <<'CONNECTOR_FILE_END_1'
<?php

namespace App\Connector;

use Illuminate\Support\Collection;

/**
 * Read-only: a box's status history in their CMS, as their tracking page
 * shows it (for Dispatch System's "Consolidator tracking" panel).
 * Only statuses, dates, location and remarks. No sender or receiver details,
 * and no names of their staff (only "staff" or "dispatch").
 */
class Tracking
{
    public const MAX_ROWS = 100;

    public const MAX_BATCH = 500;

    /** One box, newest first. */
    public static function box(string $invoice): array
    {
        $latest = Cms::latestRow($invoice);
        if (! $latest) {
            return ['invoice' => $invoice, 'found' => false, 'rows' => []];
        }
        $rows = static::rowsFor([$latest->generated_invoice], static::MAX_ROWS);

        return [
            'invoice' => $invoice,
            'found' => true,
            'generated_invoice' => $latest->generated_invoice,
            'manual_invoice' => $latest->manual_invoice,
            'rows' => $rows->values()->all(),
        ];
    }

    /**
     * Many boxes at once (a container): the newest status of each.
     *
     * @param  list<string>  $invoices
     */
    public static function latest(array $invoices): array
    {
        $invoices = array_values(array_unique(array_filter(array_map(fn ($i) => trim((string) $i), $invoices))));
        // every way a number may be written → the box asked for
        $ask = [];
        foreach ($invoices as $inv) {
            foreach (Cms::invoiceForms($inv) as $form) {
                $ask[$form] ??= $inv;
            }
        }

        $found = [];
        foreach (array_chunk(array_keys($ask), 400) as $chunk) {
            Cms::db()->table('invoicestatuses as i')
                ->leftJoin('trackstatuses as t', 't.id', '=', 'i.trackstatus_id')
                ->where(fn ($q) => $q->whereIn('i.generated_invoice', $chunk)->orWhereIn('i.manual_invoice', $chunk))
                ->orderByDesc('i.id')
                ->get(['i.id', 'i.generated_invoice', 'i.manual_invoice', 'i.trackstatus_id', 'i.date_update', 'i.user_id', 'i.location', 't.description', 't.branch_id'])
                ->each(function ($r) use ($ask, &$found) {
                    $inv = $ask[$r->generated_invoice] ?? $ask[$r->manual_invoice] ?? null;
                    if ($inv !== null && ! isset($found[$inv])) {
                        $found[$inv] = static::row($r);
                    }
                });
        }

        return collect($invoices)->mapWithKeys(fn ($inv) => [$inv => isset($found[$inv])
            ? ['found' => true, 'latest' => $found[$inv]]
            : ['found' => false, 'latest' => null]])->all();
    }

    /** @param list<string> $generated */
    protected static function rowsFor(array $generated, int $limit): Collection
    {
        return Cms::db()->table('invoicestatuses as i')
            ->leftJoin('trackstatuses as t', 't.id', '=', 'i.trackstatus_id')
            ->whereIn('i.generated_invoice', $generated)
            ->orderByDesc('i.id')->limit($limit)
            ->get(['i.id', 'i.generated_invoice', 'i.trackstatus_id', 'i.date_update', 'i.user_id', 'i.location', 'i.remarks', 't.description', 't.branch_id'])
            ->map(fn ($r) => static::row($r, true));
    }

    protected static function row(object $r, bool $withRemarks = false): array
    {
        $row = [
            'row_id' => (int) $r->id,
            'date' => substr((string) $r->date_update, 0, 10),
            'status_id' => (int) $r->trackstatus_id,
            'status' => $r->description ?? null,
            'abroad' => $r->branch_id !== null && (int) $r->branch_id !== Settings::phBranchId(),
            'by' => (int) $r->user_id === Settings::cmsUserId() ? 'dispatch' : 'staff',
            'location' => $r->location,
        ];
        if ($withRemarks) {
            $row['remarks'] = $r->remarks;
        }

        return $row;
    }
}
CONNECTOR_FILE_END_1

# ---------------------------------------------------------------- app/Console/Commands/ConnectorSimulate.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorSimulate.php' <<'CONNECTOR_FILE_END_2'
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
 *   php artisan connector:simulate track --invoice=0110457                  (what Dispatch System's tracking panel gets)
 */
class ConnectorSimulate extends Command
{
    protected $signature = 'connector:simulate
        {action=send : pair | statuses | map | send | undo | rows | load | cleanup | track}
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
            'track' => $this->track(),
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

    /** Asks the tracking API like Dispatch System's "Consolidator tracking" panel will. */
    protected function track(): int
    {
        $invoice = trim((string) $this->option('invoice'));
        if ($invoice === '') {
            return $this->bad('Add --invoice=THEIR_BOX_NUMBER');
        }
        $res = $this->signed('GET', '/api/v1/track?'.http_build_query(['invoice' => $invoice]));
        if (! $res?->successful()) {
            return $this->failed($res);
        }
        if (! $res->json('found')) {
            $this->warn("  Box $invoice is not in their CMS.");

            return self::SUCCESS;
        }
        $this->line('  Box '.$res->json('generated_invoice').($res->json('manual_invoice') ? ' · manual '.$res->json('manual_invoice') : '').' (as their tracking shows it):');
        $this->table(['date', 'status', 'by', 'location', 'remarks'], collect($res->json('rows'))->map(fn ($r) => [
            $r['date'], $r['status'].($r['abroad'] ? '  (abroad/customs)' : ''), $r['by'], $r['location'] ?? '', Str::limit((string) ($r['remarks'] ?? ''), 40),
        ])->all());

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
CONNECTOR_FILE_END_2

# ---------------------------------------------------------------- app/Http/Controllers/Connector/ApiController.php
mkdir -p 'app/Http/Controllers/Connector'
cat > 'app/Http/Controllers/Connector/ApiController.php' <<'CONNECTOR_FILE_END_3'
<?php

namespace App\Http\Controllers\Connector;

use App\Connector\Cms;
use App\Connector\EventProcessor;
use App\Connector\Health;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\StatusResolver;
use App\Connector\Tracking;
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

    /** GET /api/v1/track?invoice=0110457  → that box's history in their CMS (read only). */
    public function track(Request $request): JsonResponse
    {
        $data = $request->validate(['invoice' => ['required', 'string', 'max:40']]);

        return response()->json(Tracking::box($data['invoice']));
    }

    /** POST /api/v1/track  {invoices: [...]} (up to 500)  → the newest status of each box. */
    public function trackMany(Request $request): JsonResponse
    {
        $data = $request->validate([
            'invoices' => ['required', 'array', 'max:'.Tracking::MAX_BATCH],
            'invoices.*' => ['required', 'string', 'max:40'],
        ]);

        return response()->json(['boxes' => Tracking::latest($data['invoices'])]);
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
CONNECTOR_FILE_END_3

# ---------------------------------------------------------------- config/connector.php
mkdir -p 'config'
cat > 'config/connector.php' <<'CONNECTOR_FILE_END_4'
<?php

/*
| Dispatch connector settings. The secrets (CMS password) live only in .env on
| the consolidator's server. Switches that their staff may change (skip
| duplicates, IP lock, ...) are in the admin under Settings, not here.
*/

return [

    'version' => '2.4.0',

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
CONNECTOR_FILE_END_4

# ---------------------------------------------------------------- docs/LOCAL-TEST.md
mkdir -p 'docs'
cat > 'docs/LOCAL-TEST.md' <<'CONNECTOR_FILE_END_5'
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
CONNECTOR_FILE_END_5

# ---------------------------------------------------------------- docs/PROTOCOL.md
mkdir -p 'docs'
cat > 'docs/PROTOCOL.md' <<'CONNECTOR_FILE_END_6'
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
| GET | /api/v1/track | `?invoice=0110457` | that box's history in their CMS, newest first (max 100): `{found, generated_invoice, manual_invoice, rows: [{row_id, date, status_id, status, abroad, by: staff|dispatch, location, remarks}]}` |
| POST | /api/v1/track | `{invoices: [...]}` (max 500) | the newest status of each: `{boxes: {"0110457": {found, latest: {row_id, date, status_id, status, abroad, by, location}}}}` |

Tracking is read only and needs push mode (Dispatch System must reach the connector).
It sends no sender or receiver details and no staff names (only `staff` or `dispatch`).

## Pull mode (`CONNECTOR_MODE=pull`) — endpoints on Dispatch System

| Method | Path | Answer |
|---|---|---|
| GET | /api/connector/v1/events?after=CURSOR&limit=100 | `{events: [...], cursor: "…", more: bool}` |
| POST | /api/connector/v1/results | body `{results: [...]}` |

Also on Dispatch System (signed the same way, both modes; optional — a 404 just means "not offered"):

| Method | Path | Answer |
|---|---|---|
| GET | /api/connector/v1/hello | `{latest_version, min_version, features: {explain: bool}}` (asked every hour) |
| POST | /api/connector/v1/explain | body `{topic: health|audit, text, version, location_code}` → `{answer}` or `{message}` (AI, with Dispatch System's key and limits) |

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
CONNECTOR_FILE_END_6

# ---------------------------------------------------------------- routes/connector.php
mkdir -p 'routes'
cat > 'routes/connector.php' <<'CONNECTOR_FILE_END_7'
<?php

use App\Http\Controllers\Connector\ApiController;
use App\Http\Middleware\DispatchAuth;
use Illuminate\Support\Facades\Route;

/*
| The connector API (prefix /api/v1). Loaded by App\Providers\ConnectorServiceProvider.
*/

Route::post('pair', [ApiController::class, 'pair'])->middleware('throttle:connector-pair');

Route::middleware(['throttle:connector', DispatchAuth::class])->group(function () {
    Route::get('health', [ApiController::class, 'health']);
    Route::get('statuses', [ApiController::class, 'statuses']);
    Route::put('mapping', [ApiController::class, 'mapping']);
    Route::post('events', [ApiController::class, 'events']);
    Route::get('results', [ApiController::class, 'results']);
    Route::get('track', [ApiController::class, 'track']);
    Route::post('track', [ApiController::class, 'trackMany']);
});
CONNECTOR_FILE_END_7

# ---------------------------------------------------------------- tests/Feature/ConnectorTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorTest.php' <<'CONNECTOR_FILE_END_8'
<?php

namespace Tests\Feature;

use App\Connector\Grants;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Filament\Pages\AuditLogPage;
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

    public function test_audit_log_search_and_sort(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]]);
        AuditLog::add('event', 'saved', ['invoice' => '0999999', 'status' => 'Old', 'created_at' => now()->subDays(40)]);
        $user = User::factory()->create();

        $page = Livewire::actingAs($user)->test(AuditLogPage::class);
        $page->searchTable('0110457')->assertCanSeeTableRecords(AuditLog::query()->where('invoice', '0110457')->get())
            ->assertCanNotSeeTableRecords(AuditLog::query()->where('invoice', '0999999')->get());
        $page->searchTable('Juan Dela Cruz')->assertCountTableRecords(1);
        $page->searchTable(now('America/Edmonton')->subDays(40)->format('M j'))->assertCountTableRecords(1);
        $page->searchTable('')->sortTable('created_at', 'asc')->assertSuccessful();
        $page->searchTable('token ✓')->assertCountTableRecords(1);
    }

    public function test_tracking_reads_a_box_history_without_personal_details(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['note' => 'Received by family'])]]);
        $db = DB::connection('cms');
        $base = (array) $db->table('invoicestatuses')->first();
        unset($base['id']);
        $db->table('invoicestatuses')->insert(['generated_invoice' => '0110999', 'manual_invoice' => '302999', 'trackstatus_id' => 6, 'user_id' => 67, 'date_update' => '2026-11-20', 'location' => 'CAVITE HUB'] + $base);

        $this->getJson('/api/v1/track?invoice=0110457')->assertStatus(401); // needs the token and signature

        $res = $this->signed('GET', '/api/v1/track?invoice=110457')->assertOk(); // leading zero dropped
        $res->assertJsonPath('found', true)->assertJsonPath('generated_invoice', '0110457')->assertJsonPath('manual_invoice', '302286');
        $rows = $res->json('rows');
        $this->assertSame(['Delivered', 'Shipped out from Warehouse'], array_column($rows, 'status'));
        $this->assertSame(['dispatch', 'staff'], array_column($rows, 'by'));
        $this->assertSame([false, true], array_column($rows, 'abroad'));
        $this->assertSame('Received by family', $rows[0]['remarks']);
        $this->assertSame(['row_id', 'date', 'status_id', 'status', 'abroad', 'by', 'location', 'remarks'], array_keys($rows[0]));

        $this->signed('GET', '/api/v1/track?invoice=302999')->assertJsonPath('generated_invoice', '0110999'); // by manual invoice
        $this->signed('GET', '/api/v1/track?invoice=9999999')->assertJsonPath('found', false);

        $many = $this->signed('POST', '/api/v1/track', ['invoices' => ['0110457', '110999', '9999999']])->assertOk()->json('boxes');
        $this->assertSame('Delivered', $many['0110457']['latest']['status']);
        $this->assertSame('Unloaded in Philippine Warehouse', $many['110999']['latest']['status']);
        $this->assertSame('staff', $many['110999']['latest']['by']);
        $this->assertFalse($many['9999999']['found']);

        $this->signed('POST', '/api/v1/track', ['invoices' => array_fill(0, 501, '1')])->assertStatus(422);
    }

    public function test_audit_log_cannot_be_changed(): void
    {
        $log = AuditLog::add('event', 'saved', ['message' => 'x']);
        $this->expectException(\LogicException::class);
        $log->update(['result' => 'refused']);
    }
}
CONNECTOR_FILE_END_8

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
git commit -qm "Connector C7: tracking API (read only)" && ok "Committed ($(git rev-parse --short HEAD))"
echo "  Push to GitHub when ready:  git push"

printf '\n\033[1;32mDone.\033[0m Backup: %s\n' "$BACKUP"
echo "  Try it on this Mac:  php artisan serve  → http://127.0.0.1:8000/admin"
echo "  Commands:  php artisan connector:install | connector:grants | connector:check | connector:pair"
