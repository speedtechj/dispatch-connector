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
        $this->table(['date', 'status', 'updated by', 'location', 'remarks'], collect($res->json('rows'))->map(fn ($r) => [
            $r['date'], $r['status'].($r['abroad'] ? '  (abroad/customs)' : ''), $r['by_name'] ?? $r['by'], $r['location'] ?? '', Str::limit((string) ($r['remarks'] ?? ''), 40),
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
