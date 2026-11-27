#!/usr/bin/env bash
# ------------------------------------------------------------------
# Dispatch connector — Connector C4: box lookup, AI explain through Dispatch, nightly backup and housekeeping, version check
# Writes only the connector's own files; composer.json is not touched.
#
#   cd ~/Sites/dispatch-connector
#   bash ~/Downloads/connector-c4.sh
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

step "2/5 Writing 22 files"

# ---------------------------------------------------------------- app/Connector/DispatchClient.php
mkdir -p 'app/Connector'
cat > 'app/Connector/DispatchClient.php' <<'CONNECTOR_FILE_END_0'
<?php

namespace App\Connector;

use App\Models\Pairing;
use Illuminate\Support\Facades\Http;
use RuntimeException;

/**
 * Calls Dispatch System from this connector (pull mode, hello, explain).
 * Signed with the pairing secret; Dispatch System's answer must be signed too.
 */
class DispatchClient
{
    public function __construct(protected Pairing $pairing) {}

    public static function make(): ?self
    {
        $p = Pairing::current();

        return $p ? new self($p) : null;
    }

    public function base(): string
    {
        return rtrim($this->pairing->dispatch_url ?: (string) config('connector.dispatch_url'), '/');
    }

    /**
     * @return array<mixed> the JSON answer
     *
     * @throws RuntimeException when it fails, is not signed, or Dispatch System does not have it (code 404)
     */
    public function call(string $method, string $path, ?array $data = null, int $timeout = 30): array
    {
        $url = $this->base().$path;
        $body = $data === null ? '' : json_encode($data, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
        $req = Http::withHeaders(Signature::headers($this->pairing->key_id, $this->pairing->secret, $method, $url, $body))->timeout($timeout);
        $res = $method === 'GET' ? $req->get($url) : $req->withBody($body, 'application/json')->post($url);

        if ($res->status() === 404) {
            throw new RuntimeException('Dispatch System does not have this yet', 404);
        }
        if (! $res->successful()) {
            throw new RuntimeException("Dispatch System answered HTTP {$res->status()} for $method ".parse_url($url, PHP_URL_PATH));
        }
        $time = (int) $res->header(Signature::TIME);
        if (abs(time() - $time) > config('connector.time_window_seconds')
            || ! Signature::valid($this->pairing->secret, $res->header(Signature::SIGN), $time, 'RESPONSE', (string) parse_url($url, PHP_URL_PATH), $res->body())) {
            throw new RuntimeException('The answer from Dispatch System has no valid signature (ignored)');
        }

        return $res->json() ?? [];
    }
}
CONNECTOR_FILE_END_0

# ---------------------------------------------------------------- app/Connector/Explain.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Explain.php' <<'CONNECTOR_FILE_END_1'
<?php

namespace App\Connector;

use App\Models\AuditLog;
use Illuminate\Support\Facades\Cache;
use Throwable;

/**
 * "✨ Explain": the connector asks Dispatch System, Dispatch System asks the AI
 * (its own key, its own limits). No AI key on this server. Only the warning or
 * the log line is sent: box number, status, codes, times. No names or addresses.
 */
class Explain
{
    public static function available(): bool
    {
        return (bool) (static::features()['explain'] ?? false);
    }

    public static function features(): array
    {
        return json_decode((string) Settings::get('dispatch_features', '{}'), true) ?: [];
    }

    /** @return array{ok: bool, text: string} */
    public static function ask(string $topic, string $text): array
    {
        $text = mb_substr(trim($text), 0, 1500);
        $key = 'connector:explain:'.sha1($topic.'|'.$text);
        if ($hit = Cache::get($key)) {
            return ['ok' => true, 'text' => $hit];
        }
        $client = DispatchClient::make();
        if (! $client) {
            return ['ok' => false, 'text' => 'Not paired with Dispatch System yet.'];
        }

        try {
            $res = $client->call('POST', '/api/connector/v1/explain', [
                'topic' => $topic, 'text' => $text,
                'version' => config('connector.version'), 'location_code' => Settings::locationCode(),
            ], 40);
        } catch (Throwable $e) {
            return ['ok' => false, 'text' => $e->getCode() === 404
                ? 'AI Explain is not on in Dispatch System yet.'
                : 'Could not get an answer: '.mb_substr($e->getMessage(), 0, 200)];
        }

        $answer = trim(mb_substr((string) ($res['answer'] ?? ''), 0, 2500));
        if ($answer === '') {
            return ['ok' => false, 'text' => (string) ($res['message'] ?? 'Dispatch System gave no answer (limit reached or AI off).')];
        }
        Cache::put($key, $answer, now()->addDay());
        AuditLog::add('explain', 'saved', ['who' => auth()->user()?->email, 'message' => 'AI explain: '.mb_substr($text, 0, 120)]);

        return ['ok' => true, 'text' => $answer];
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
        $min = (string) Settings::get('dispatch_min_version');
        $latest = (string) Settings::get('dispatch_latest_version');
        if ($min !== '' && version_compare(config('connector.version'), $min, '<')) {
            $warnings[] = "Update needed: Dispatch System expects connector $min or newer (this is ".config('connector.version').'). Deploy the latest code in Plesk.';
        } elseif ($latest !== '' && version_compare(config('connector.version'), $latest, '<')) {
            $warnings[] = "A newer connector is out ($latest). Deploy it in Plesk when you can.";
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
CONNECTOR_FILE_END_2

# ---------------------------------------------------------------- app/Console/Commands/ConnectorBackup.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorBackup.php' <<'CONNECTOR_FILE_END_3'
<?php

namespace App\Console\Commands;

use App\Connector\Settings;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;

/**
 * A copy of the connector's own SQLite (log, mapping, pairing) every day,
 * kept 7 days in storage/app/backups. Safe while the connector works (VACUUM INTO).
 */
class ConnectorBackup extends Command
{
    protected $signature = 'connector:backup {--keep=7 : How many daily copies to keep}';

    protected $description = 'Copy the connector\'s own SQLite database (kept 7 days)';

    public function handle(): int
    {
        $db = DB::connection();
        $file = (string) config('database.connections.'.$db->getName().'.database');
        if ($db->getDriverName() !== 'sqlite' || $file === '' || $file === ':memory:') {
            $this->line('Not a SQLite file: nothing to copy (back up the database another way).');

            return self::SUCCESS;
        }

        $dir = storage_path('app/backups');
        File::ensureDirectoryExists($dir, 0750);
        $target = $dir.'/connector-'.now()->format('Y-m-d').'.sqlite';
        if (is_file($target)) {
            unlink($target);
        }
        $db->statement('VACUUM INTO ?', [$target]);
        @chmod($target, 0640);

        $copies = collect(File::glob($dir.'/connector-*.sqlite'))->sort()->values();
        foreach ($copies->slice(0, max(0, $copies->count() - max(1, (int) $this->option('keep')))) as $old) {
            File::delete($old);
        }

        Settings::set('last_backup_at', now()->toIso8601String());
        Settings::set('last_backup_size', (string) filesize($target));
        $this->line('Copied to storage/app/backups/'.basename($target).' ('.number_format(filesize($target) / 1024).' KB). Kept: '.min($copies->count(), (int) $this->option('keep')).'.');

        return self::SUCCESS;
    }
}
CONNECTOR_FILE_END_3

# ---------------------------------------------------------------- app/Console/Commands/ConnectorHello.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorHello.php' <<'CONNECTOR_FILE_END_4'
<?php

namespace App\Console\Commands;

use App\Connector\DispatchClient;
use App\Connector\Settings;
use Illuminate\Console\Command;
use Throwable;

/**
 * Asks Dispatch System (every hour) which connector version it expects and
 * what it offers (for example AI Explain). Health shows when an update is needed.
 */
class ConnectorHello extends Command
{
    protected $signature = 'connector:hello';

    protected $description = 'Ask Dispatch System which version it expects and what it offers';

    public function handle(): int
    {
        $client = DispatchClient::make();
        if (! $client) {
            $this->line('Not paired yet.');

            return self::SUCCESS;
        }

        try {
            $res = $client->call('GET', '/api/connector/v1/hello', null, 20);
            Settings::set('dispatch_features', json_encode((array) ($res['features'] ?? [])));
            Settings::set('dispatch_latest_version', (string) ($res['latest_version'] ?? ''));
            Settings::set('dispatch_min_version', (string) ($res['min_version'] ?? ''));
            Settings::set('dispatch_hello_at', now()->toIso8601String());
            $this->line('Dispatch System: latest '.($res['latest_version'] ?? '?').', features: '.implode(', ', array_keys(array_filter((array) ($res['features'] ?? [])))));
        } catch (Throwable $e) {
            if ($e->getCode() === 404) { // an older Dispatch System: nothing extra
                Settings::set('dispatch_features', '{}');
                Settings::set('dispatch_hello_at', now()->toIso8601String());
                $this->line('Dispatch System has no hello yet (nothing extra offered).');

                return self::SUCCESS;
            }
            $this->warn($e->getMessage());

            return self::FAILURE;
        }

        return self::SUCCESS;
    }
}
CONNECTOR_FILE_END_4

# ---------------------------------------------------------------- app/Console/Commands/ConnectorHousekeeping.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorHousekeeping.php' <<'CONNECTOR_FILE_END_5'
<?php

namespace App\Console\Commands;

use Illuminate\Console\Command;
use Illuminate\Support\Facades\DB;

/**
 * Keeps the connector's SQLite small (runs every night):
 *  - audit log lines older than 2 years are removed (the only time lines go away)
 *  - events older than 90 days keep only id, code, box and time (not the whole message)
 *  - events older than 2 years are removed
 *  - SQLite is tidied (optimize; vacuum on Sundays)
 */
class ConnectorHousekeeping extends Command
{
    protected $signature = 'connector:housekeeping {--vacuum : Also compact the file now}';

    protected $description = 'Remove very old log lines and keep the connector database small';

    public function handle(): int
    {
        $keepAudit = (int) config('connector.keep_audit_days', 730);
        $slimAfter = (int) config('connector.slim_events_after_days', 90);
        $keepEvents = (int) config('connector.keep_events_days', 730);

        $audit = DB::table('connector_audit_logs')->where('created_at', '<', now()->subDays($keepAudit))->delete();
        $events = DB::table('connector_events')->where('created_at', '<', now()->subDays($keepEvents))->delete();

        $slim = 0;
        DB::table('connector_events')->where('created_at', '<', now()->subDays($slimAfter))
            ->whereRaw('length(payload) > 220')->orderBy('id')
            ->chunkById(500, function ($rows) use (&$slim) {
                foreach ($rows as $r) {
                    $p = json_decode($r->payload, true) ?: [];
                    $keep = array_intersect_key($p, array_flip(['id', 'code', 'place', 'invoice', 'location_code', 'at', 'corrects']));
                    DB::table('connector_events')->where('id', $r->id)->update(['payload' => json_encode($keep)]);
                    $slim++;
                }
            });

        if (DB::connection()->getDriverName() === 'sqlite') {
            DB::statement('PRAGMA optimize');
            if (($this->option('vacuum') || now()->isSunday()) && DB::transactionLevel() === 0) {
                DB::statement('VACUUM');
            }
        }

        $this->line("Removed $audit audit line(s) and $events event(s) older than the limits; slimmed $slim old event(s).");

        return self::SUCCESS;
    }
}
CONNECTOR_FILE_END_5

# ---------------------------------------------------------------- app/Console/Commands/ConnectorPull.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorPull.php' <<'CONNECTOR_FILE_END_6'
<?php

namespace App\Console\Commands;

use App\Connector\DispatchClient;
use App\Connector\EventProcessor;
use App\Connector\Settings;
use App\Models\ConnectorEvent;
use App\Models\Pairing;
use Illuminate\Console\Command;
use Throwable;

/**
 * Pull mode (CONNECTOR_MODE=pull): asks Dispatch System for new events, writes
 * them, then sends the results back. Runs every few minutes (schedule).
 *
 *   GET  {DISPATCH_URL}/api/connector/v1/events?after=CURSOR&limit=100
 *   POST {DISPATCH_URL}/api/connector/v1/results  {results: [...]}
 * Both signed with the secret (X-Connector-Key / -Time / -Signature); the
 * answer of Dispatch System is signed too and checked here.
 */
class ConnectorPull extends Command
{
    protected $signature = 'connector:pull {--pages=10}';

    protected $description = 'Pull mode: get new events from Dispatch System and send back the results';

    public function handle(): int
    {
        if (config('connector.mode') !== 'pull') {
            $this->line('Mode is push (CONNECTOR_MODE in .env): nothing to pull.');

            return self::SUCCESS;
        }
        $pairing = Pairing::current();
        if (! $pairing) {
            $this->warn('Not paired with Dispatch System yet.');

            return self::FAILURE;
        }
        $client = new DispatchClient($pairing);

        try {
            $got = 0;
            for ($page = 0; $page < (int) $this->option('pages'); $page++) {
                $data = $client->call('GET', '/api/connector/v1/events?'.http_build_query(['after' => Settings::get('pull_cursor', ''), 'limit' => 100]));
                $events = $data['events'] ?? [];
                foreach (is_array($events) ? $events : [] as $e) {
                    EventProcessor::receive($e, 'pull', 'pull · signature ✓');
                    $got++;
                }
                if (filled($data['cursor'] ?? null)) {
                    Settings::set('pull_cursor', (string) $data['cursor']);
                }
                if (empty($data['more'])) {
                    break;
                }
            }

            $sent = $this->sendResults($client);
            Settings::set('last_contact_at', now()->toIso8601String());
            Settings::forget('last_pull_error');
            $pairing->forceFill(['last_used_at' => now()])->save();
            $this->line("Pulled $got event(s), sent $sent result(s).");

            return self::SUCCESS;
        } catch (Throwable $e) {
            Settings::set('last_pull_error', mb_substr(now()->format('M j g:i A').': '.$e->getMessage(), 0, 240));
            $this->error($e->getMessage());

            return self::FAILURE;
        }
    }

    protected function sendResults(DispatchClient $client): int
    {
        $sent = 0;
        do {
            $batch = ConnectorEvent::query()->whereNull('reported_at')->orderBy('id')->limit(200)->get();
            if ($batch->isEmpty()) {
                break;
            }
            $client->call('POST', '/api/connector/v1/results', ['results' => $batch->map->toResult()->values()->all()]);
            ConnectorEvent::query()->whereKey($batch->modelKeys())->update(['reported_at' => now()]);
            $sent += $batch->count();
        } while ($batch->count() === 200);

        return $sent;
    }
}
CONNECTOR_FILE_END_6

# ---------------------------------------------------------------- app/Filament/Pages/AuditLogPage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/AuditLogPage.php' <<'CONNECTOR_FILE_END_7'
<?php

namespace App\Filament\Pages;

use App\Connector\Explain;
use App\Connector\Settings;
use App\Models\AuditLog;
use Filament\Actions\Action;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Filament\Tables\Columns\TextColumn;
use Filament\Tables\Concerns\InteractsWithTable;
use Filament\Tables\Contracts\HasTable;
use Filament\Tables\Filters\SelectFilter;
use Filament\Tables\Table;
use Symfony\Component\HttpFoundation\StreamedResponse;

/** Read only: every event, refusal, login and change. */
class AuditLogPage extends Page implements HasTable
{
    use InteractsWithTable;

    public const RESULTS = [
        'saved' => 'Saved', 'skipped' => 'Skipped', 'not_found' => 'Not found', 'needs_mapping' => 'Needs mapping',
        'refused' => 'Refused', 'failed' => 'Failed',
    ];

    public const KINDS = [
        'event' => 'Event', 'refused' => 'Refused request', 'pairing' => 'Pairing', 'mapping' => 'Mapping',
        'setting' => 'Settings', 'login' => 'Login', 'install' => 'Install', 'explain' => 'AI explain',
    ];

    protected static ?string $title = 'Audit log';

    protected static ?string $slug = 'audit-log';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedClipboardDocumentList;

    protected static ?int $navigationSort = 3;

    protected ?string $subheading = 'Read only: no edit, no delete. Each saved line is also written to their activity_log (the CMS audit they already have).';

    protected string $view = 'filament.pages.audit-log';

    public function table(Table $table): Table
    {
        return $table
            ->query(AuditLog::query())
            ->defaultSort('id', 'desc')
            ->searchPlaceholder('Box, person, date…')
            ->columns([
                TextColumn::make('created_at')->label('Received')->dateTime('M j · g:i A', Settings::cmsTimezone())->sortable(query: fn ($q, $dir) => $q->orderBy('id', $dir))
                    ->searchable(query: fn ($q, $s) => $q->where('created_at', 'like', '%'.str_replace(['%', '_'], ['\%', '\_'], $s).'%')),
                TextColumn::make('invoice')->label('Box')->fontFamily('mono')->weight('bold')->placeholder('—')->searchable(),
                TextColumn::make('status')->label('Status (row)')->wrap()
                    ->state(fn (AuditLog $r) => $r->status ?? (self::KINDS[$r->kind] ?? ucfirst($r->kind)))
                    ->color(fn (AuditLog $r) => $r->status === null ? 'gray' : null)
                    ->description(fn (AuditLog $r) => in_array($r->kind, ['event', 'refused'], true) ? null : $r->message),
                TextColumn::make('who')->label('Who (Dispatch side)')->placeholder(fn (AuditLog $r) => $r->kind === 'refused' ? 'unknown' : '—')->wrap()->searchable(),
                TextColumn::make('check')->label('Check')->size('xs')->color('gray')->placeholder('—')
                    ->description(fn (AuditLog $r) => in_array($r->kind, ['event', 'refused'], true) ? $r->message : null)->wrap()->searchable(['check', 'message', 'ip']),
                TextColumn::make('result')->label('Result')->badge()
                    ->formatStateUsing(fn (string $state) => self::RESULTS[$state] ?? ucfirst($state))
                    ->color(fn (string $state) => match ($state) {
                        'saved' => 'success', 'skipped' => 'gray', 'not_found', 'needs_mapping' => 'warning', default => 'danger',
                    }),
            ])
            ->filters([
                SelectFilter::make('result')->options(self::RESULTS),
                SelectFilter::make('kind')->label('Kind')->options(self::KINDS),
            ])
            ->headerActions([
                Action::make('csv')->label('Export CSV')->icon(Heroicon::OutlinedArrowDownTray)->color('gray')
                    ->action(fn () => $this->csv()),
            ])
            ->recordActions([
                Action::make('explain')->label('Explain')->icon(Heroicon::OutlinedSparkles)->color('gray')->size('sm')
                    ->visible(fn (AuditLog $r) => Explain::available() && $r->result !== 'saved')
                    ->modalHeading('✨ Explain')->modalSubmitAction(false)->modalCancelActionLabel('Close')
                    ->modalContent(function (AuditLog $r) {
                        $line = trim(implode(' · ', array_filter([$r->invoice ? 'Box '.$r->invoice : null, $r->status, $r->check, self::RESULTS[$r->result] ?? $r->result, $r->message])));
                        $a = Explain::ask('audit', $line);

                        return view('filament.pages.partials.explain', ['line' => $line, 'answer' => $a]);
                    }),
            ])
            ->paginated([25, 50, 100])
            ->emptyStateHeading('Nothing yet')
            ->emptyStateDescription('Events from Dispatch System show here as soon as they arrive.');
    }

    public function csv(): StreamedResponse
    {
        $query = $this->getFilteredSortedTableQuery();

        return response()->streamDownload(function () use ($query) {
            $out = fopen('php://output', 'w');
            fputcsv($out, ['Received', 'Kind', 'Box', 'Status (row)', 'Who', 'Check', 'Result', 'Message', 'IP', 'Event ID']);
            $query->clone()->reorder('id', 'desc')->chunk(500, function ($rows) use ($out) {
                foreach ($rows as $r) {
                    fputcsv($out, array_map(fn ($v) => is_string($v) && preg_match('/^[=+\-@]/', $v) ? "'".$v : $v, [
                        $r->created_at?->setTimezone(Settings::cmsTimezone())->format('Y-m-d H:i:s'), $r->kind, $r->invoice, $r->status, $r->who, $r->check,
                        self::RESULTS[$r->result] ?? $r->result, $r->message, $r->ip, $r->event_id,
                    ]));
                }
            });
            fclose($out);
        }, 'connector-audit-'.now()->format('Y-m-d-His').'.csv', ['Content-Type' => 'text/csv']);
    }
}
CONNECTOR_FILE_END_7

# ---------------------------------------------------------------- app/Filament/Pages/BoxLookupPage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/BoxLookupPage.php' <<'CONNECTOR_FILE_END_8'
<?php

namespace App\Filament\Pages;

use App\Connector\Cms;
use App\Connector\Settings;
use App\Models\ConnectorEvent;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Livewire\Attributes\Url;
use Throwable;

/**
 * One box: its status history in the CMS (what the customer sees) next to
 * everything Dispatch System sent for it and what the connector did.
 */
class BoxLookupPage extends Page
{
    protected static ?string $title = 'Box lookup';

    protected static ?string $slug = 'box-lookup';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedMagnifyingGlass;

    protected static ?int $navigationSort = 2;

    protected string $view = 'filament.pages.box-lookup';

    #[Url(as: 'box')]
    public string $box = '';

    public string $draft = '';

    public function mount(): void
    {
        $this->draft = $this->box;
    }

    public function find(): void
    {
        $this->box = mb_substr(trim($this->draft), 0, 30);
    }

    protected function getViewData(): array
    {
        if ($this->box === '') {
            return ['searched' => false];
        }
        $userId = Settings::cmsUserId();
        $tz = Settings::cmsTimezone();

        $rows = collect();
        $problem = null;
        $latest = null;
        try {
            $latest = Cms::latestRow($this->box);
            if ($latest) {
                $rows = Cms::db()->table('invoicestatuses as i')
                    ->leftJoin('trackstatuses as t', 't.id', '=', 'i.trackstatus_id')
                    ->where('i.generated_invoice', $latest->generated_invoice)
                    ->orderByDesc('i.id')->limit(40)
                    ->get(['i.id', 'i.date_update', 'i.created_at', 't.description', 't.branch_id', 'i.user_id', 'i.location', 'i.remarks'])
                    ->map(fn ($r) => [
                        'id' => $r->id, 'date' => substr((string) $r->date_update, 0, 10), 'status' => $r->description ?? '#?',
                        'by' => (int) $r->user_id === $userId ? 'Dispatch System' : 'their staff (#'.$r->user_id.')',
                        'ours' => (int) $r->user_id === $userId, 'abroad' => (int) $r->branch_id !== Settings::phBranchId(),
                        'location' => $r->location, 'remarks' => $r->remarks,
                    ]);
            }
        } catch (Throwable $e) {
            $problem = Cms::clean($e->getMessage());
        }

        $events = ConnectorEvent::query()->whereIn('invoice', Cms::invoiceForms($this->box))->latest('id')->limit(40)->get()
            ->map(fn (ConnectorEvent $e) => [
                'at' => $e->happened_at?->setTimezone($tz)->format('M j · g:i A'),
                'got' => $e->created_at?->setTimezone($tz)->format('M j · g:i A'),
                'code' => $e->map_key, 'label' => $e->payload['label'] ?? null,
                'who' => trim(($e->payload['by']['name'] ?? '').(isset($e->payload['by']['role']) ? ' · '.$e->payload['by']['role'] : '')),
                'result' => $e->result, 'message' => $e->message, 'row' => $e->row_id,
                'undone' => (bool) $e->corrected_by,
            ]);

        return [
            'searched' => true, 'rows' => $rows, 'events' => $events, 'problem' => $problem,
            'invoice' => $latest->generated_invoice ?? $this->box, 'manual' => $latest->manual_invoice ?? null,
        ];
    }
}
CONNECTOR_FILE_END_8

# ---------------------------------------------------------------- app/Filament/Pages/Health.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/Health.php' <<'CONNECTOR_FILE_END_9'
<?php

namespace App\Filament\Pages;

use App\Connector\Explain;
use App\Connector\Health as HealthReport;
use Filament\Pages\Dashboard;
use Filament\Support\Icons\Heroicon;

/** Home page of the connector admin. */
class Health extends Dashboard
{
    protected static ?string $title = 'Health';

    protected static ?string $navigationLabel = 'Health';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedHeart;

    protected static ?int $navigationSort = 1;

    protected string $view = 'filament.pages.health';

    /** AI answers for the warnings, by their text. */
    public array $answers = [];

    public function explain(int $i): void
    {
        $w = HealthReport::report()['warnings'][$i] ?? null;
        if ($w === null) {
            return;
        }
        $this->answers[md5($w)] = Explain::ask('health', $w);
    }

    protected function getViewData(): array
    {
        $h = HealthReport::report();

        return [
            'h' => $h,
            'cards' => [
                ['Status', ($h['online'] ? '● ' : '○ ').$h['status'], $h['online'] ? 'is-good' : ($h['paired'] ? 'is-warn' : 'is-bad')],
                ['Mode', $h['mode_text'], ''],
                ['Version', $h['version'], ''],
                ['Rows added today', number_format($h['rows_today']), ''],
                ['Last received', $h['last_received_text'], ''],
                ['Database user', $h['cms']['user'] ?: '—', ''],
            ],
        ];
    }
}
CONNECTOR_FILE_END_9

# ---------------------------------------------------------------- app/Filament/Pages/PairingPage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/PairingPage.php' <<'CONNECTOR_FILE_END_10'
<?php

namespace App\Filament\Pages;

use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Models\Pairing;
use Filament\Actions\Action;
use Filament\Notifications\Notification;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Illuminate\Support\Facades\Auth;

class PairingPage extends Page
{
    protected static ?string $title = 'Pairing and tokens';

    protected static ?string $slug = 'pairing';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedKey;

    protected static ?int $navigationSort = 5;

    protected string $view = 'filament.pages.pairing';

    /** The code just made (shown once on this screen). */
    public ?string $code = null;

    public function newCodeAction(): Action
    {
        return Action::make('newCode')->label('New pairing code')->color('gray')
            ->requiresConfirmation(fn () => (bool) Pairing::current())
            ->modalHeading('Make a new pairing code?')
            ->modalDescription('When the code is used, the current link stops and Dispatch System gets a new token.')
            ->action(function () {
                $this->code = PairingCode::make(Auth::user()->email);
            });
    }

    public function revokeAction(): Action
    {
        return Action::make('revoke')->label('Revoke')->color('danger')
            ->visible(fn () => (bool) Pairing::current())
            ->requiresConfirmation()
            ->modalHeading('Revoke the link with Dispatch System?')
            ->modalDescription('Dispatch System can no longer send statuses until you pair again with a new code.')
            ->action(function () {
                PairingCode::revoke(Auth::user()->email);
                $this->code = null;
                Notification::make()->title('Revoked')->success()->send();
            });
    }

    protected function getViewData(): array
    {
        $expires = PairingCode::expiresAt()?->setTimezone(Settings::cmsTimezone());

        return [
            'pairing' => Pairing::current(),
            'expires' => $this->code && $expires?->isFuture() ? $expires : null,
            'waiting' => ! $this->code && $expires?->isFuture() ? $expires : null,
        ];
    }
}
CONNECTOR_FILE_END_10

# ---------------------------------------------------------------- app/Filament/Pages/SettingsPage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/SettingsPage.php' <<'CONNECTOR_FILE_END_11'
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

    protected static ?int $navigationSort = 6;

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
CONNECTOR_FILE_END_11

# ---------------------------------------------------------------- app/Filament/Pages/StatusMappingPage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/StatusMappingPage.php' <<'CONNECTOR_FILE_END_12'
<?php

namespace App\Filament\Pages;

use App\Connector\Cms;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Throwable;

/** Read only here: the mapping is made in Dispatch System and sent to the connector. */
class StatusMappingPage extends Page
{
    protected static ?string $title = 'Status mapping (read only here)';

    protected static ?string $navigationLabel = 'Status mapping';

    protected static ?string $slug = 'status-mapping';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedArrowsRightLeft;

    protected static ?int $navigationSort = 4;

    protected string $view = 'filament.pages.status-mapping';

    protected function getViewData(): array
    {
        try {
            $their = collect(Cms::statuses())->keyBy('id');
            $problem = null;
        } catch (Throwable $e) {
            $their = collect();
            $problem = Cms::clean($e->getMessage());
        }

        $rows = Mapping::query()->orderBy('key')->get()->map(function (Mapping $m) use ($their) {
            $s = $m->trackstatus_id ? $their->get($m->trackstatus_id) : null;

            return [
                'key' => $m->key,
                'their' => $m->skip ? "Don't send" : ($s ? '#'.$s['id'].' '.$s['description'] : ($m->trackstatus_id ? '#'.$m->trackstatus_id.' (not found)' : '—')),
                'class' => $m->skip ? 'is-off' : ($m->trackstatus_id && (! $s || ! $s['is_active']) ? 'is-bad' : ''),
                'source' => ['code' => 'by their status code', 'created' => 'added by Dispatch System'][$m->source] ?? null,
            ];
        });

        return [
            'rows' => $rows,
            'problem' => $problem,
            'waiting' => ConnectorEvent::query()->where('result', 'needs_mapping')->selectRaw('map_key, count(*) as n')->groupBy('map_key')->pluck('n', 'map_key'),
        ];
    }
}
CONNECTOR_FILE_END_12

# ---------------------------------------------------------------- app/Providers/ConnectorServiceProvider.php
mkdir -p 'app/Providers'
cat > 'app/Providers/ConnectorServiceProvider.php' <<'CONNECTOR_FILE_END_13'
<?php

namespace App\Providers;

use App\Connector\Settings;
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
            $schedule->command('connector:hello')->hourly();
            $tz = rescue(fn () => Settings::cmsTimezone(), 'UTC', false); // their server's night
            $schedule->command('connector:backup')->dailyAt('02:50')->timezone($tz);
            $schedule->command('connector:housekeeping')->dailyAt('03:10')->timezone($tz)->withoutOverlapping();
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
CONNECTOR_FILE_END_13

# ---------------------------------------------------------------- app/Providers/Filament/AdminPanelProvider.php
mkdir -p 'app/Providers/Filament'
cat > 'app/Providers/Filament/AdminPanelProvider.php' <<'CONNECTOR_FILE_END_14'
<?php

namespace App\Providers\Filament;

use App\Filament\Pages\AuditLogPage;
use App\Filament\Pages\BoxLookupPage;
use App\Filament\Pages\Health;
use App\Filament\Pages\PairingPage;
use App\Filament\Pages\SettingsPage;
use App\Filament\Pages\StatusMappingPage;
use Filament\Auth\MultiFactor\App\AppAuthentication;
use Filament\Http\Middleware\Authenticate;
use Filament\Http\Middleware\AuthenticateSession;
use Filament\Http\Middleware\DisableBladeIconComponents;
use Filament\Http\Middleware\DispatchServingFilamentEvent;
use Filament\Panel;
use Filament\PanelProvider;
use Filament\Support\Colors\Color;
use Illuminate\Cookie\Middleware\AddQueuedCookiesToResponse;
use Illuminate\Cookie\Middleware\EncryptCookies;
use Illuminate\Foundation\Http\Middleware\VerifyCsrfToken;
use Illuminate\Routing\Middleware\SubstituteBindings;
use Illuminate\Session\Middleware\StartSession;
use Illuminate\View\Middleware\ShareErrorsFromSession;

/**
 * The connector admin (/admin). No sign-up page: admins are made in the terminal.
 */
class AdminPanelProvider extends PanelProvider
{
    public function panel(Panel $panel): Panel
    {
        return $panel
            ->default()
            ->id('admin')
            ->path('admin')
            ->login()
            ->profile(isSimple: false)
            ->multiFactorAuthentication([AppAuthentication::make()->recoverable()])
            ->brandName('Dispatch connector')
            ->colors([
                'primary' => Color::hex('#f6be00'),   // same yellow as Dispatch System
                'gray' => Color::Slate,
                'success' => Color::hex('#17895e'),
                'danger' => Color::hex('#d64236'),
            ])
            ->pages([Health::class, BoxLookupPage::class, AuditLogPage::class, StatusMappingPage::class, PairingPage::class, SettingsPage::class])
            ->middleware([
                EncryptCookies::class,
                AddQueuedCookiesToResponse::class,
                StartSession::class,
                AuthenticateSession::class,
                ShareErrorsFromSession::class,
                VerifyCsrfToken::class,
                SubstituteBindings::class,
                DisableBladeIconComponents::class,
                DispatchServingFilamentEvent::class,
            ])
            ->authMiddleware([Authenticate::class]);
    }
}
CONNECTOR_FILE_END_14

# ---------------------------------------------------------------- config/connector.php
mkdir -p 'config'
cat > 'config/connector.php' <<'CONNECTOR_FILE_END_15'
<?php

/*
| Dispatch connector settings. The secrets (CMS password) live only in .env on
| the consolidator's server. Switches that their staff may change (skip
| duplicates, IP lock, ...) are in the admin under Settings, not here.
*/

return [

    'version' => '2.2.0',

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
CONNECTOR_FILE_END_15

# ---------------------------------------------------------------- docs/PROTOCOL.md
mkdir -p 'docs'
cat > 'docs/PROTOCOL.md' <<'CONNECTOR_FILE_END_16'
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
CONNECTOR_FILE_END_16

# ---------------------------------------------------------------- resources/views/filament/pages/box-lookup.blade.php
mkdir -p 'resources/views/filament/pages'
cat > 'resources/views/filament/pages/box-lookup.blade.php' <<'CONNECTOR_FILE_END_17'
<x-filament-panels::page>
    @include('filament.pages.partials.style')
    <div class="dc">
        <form wire:submit="find" class="dc-search">
            <input type="text" wire:model="draft" placeholder="Box number (generated or manual invoice)" aria-label="Box number" autofocus>
            <button type="submit" class="dc-btn">⌕ Find</button>
        </form>
        <p class="dc-help">Left: what their customer sees (their CMS). Right: what Dispatch System sent for this box and what the connector did.</p>

        @if ($searched)
            @if ($problem)
                <span class="dc-note is-warn">! CMS database: {{ $problem }}</span>
            @endif
            <div class="dc-two">
                <section class="dc-list">
                    <b class="dc-h">Their CMS · box {{ $invoice }}@if ($manual) · manual {{ $manual }}@endif</b>
                    @forelse ($rows as $r)
                        <div class="dc-line {{ $r['ours'] ? 'is-ours' : '' }}">
                            <span class="dc-line__top"><b>{{ $r['status'] }}</b><small>{{ $r['date'] }} · row {{ $r['id'] }}</small></span>
                            <small>{{ $r['by'] }}@if ($r['location']) · {{ $r['location'] }}@endif @if ($r['abroad']) · abroad/customs status @endif</small>
                            @if ($r['remarks'])<small class="dc-remark">"{{ $r['remarks'] }}"</small>@endif
                        </div>
                    @empty
                        <span class="dc-note is-warn">No status rows for this box in their CMS.</span>
                    @endforelse
                </section>
                <section class="dc-list">
                    <b class="dc-h">From Dispatch System · {{ $events->count() }} event(s)</b>
                    @forelse ($events as $e)
                        <div class="dc-line">
                            <span class="dc-line__top"><b>{{ $e['label'] ?? $e['code'] }}</b><span class="dc-pill is-{{ $e['undone'] ? 'undone' : $e['result'] }}">{{ $e['undone'] ? 'Undone' : (\App\Filament\Pages\AuditLogPage::RESULTS[$e['result']] ?? $e['result']) }}</span></span>
                            <small>Happened {{ $e['at'] }} · received {{ $e['got'] }}@if ($e['who']) · {{ $e['who'] }}@endif @if ($e['row']) · row {{ $e['row'] }}@endif @if ($e['undone']) · undone later @endif</small>
                            @if ($e['message'])<small>{{ $e['message'] }}</small>@endif
                        </div>
                    @empty
                        <span class="dc-note is-warn">Nothing from Dispatch System for this box yet.</span>
                    @endforelse
                </section>
            </div>
        @endif
    </div>
</x-filament-panels::page>
CONNECTOR_FILE_END_17

# ---------------------------------------------------------------- resources/views/filament/pages/health.blade.php
mkdir -p 'resources/views/filament/pages'
cat > 'resources/views/filament/pages/health.blade.php' <<'CONNECTOR_FILE_END_18'
<x-filament-panels::page>
    @include('filament.pages.partials.style')
    <div class="dc">
        <div class="dc-grid">
            @foreach ($cards as [$label, $value, $class])
                <span class="dc-card"><small>{{ $label }}</small><b class="{{ $class }}">{{ $value }}</b></span>
            @endforeach
        </div>

        <span class="dc-note is-good">Everything Dispatch System sends shows below in Audit log. Nothing here can change the CMS except adding status rows.</span>

        @foreach ($h['warnings'] as $i => $w)
            <div class="dc-note is-warn dc-warn">
                <span class="dc-warn__row"><span>! {{ $w }}</span>
                    @if ($h['explain'])
                        <button type="button" class="dc-ai" wire:click="explain({{ $i }})" wire:loading.attr="disabled" wire:target="explain({{ $i }})">
                            <span wire:loading.remove wire:target="explain({{ $i }})">✨ Explain</span><span wire:loading wire:target="explain({{ $i }})">Asking…</span>
                        </button>
                    @endif
                </span>
                @if ($a = $this->answers[md5($w)] ?? null)
                    <span class="dc-answer {{ $a['ok'] ? '' : 'is-off' }}">{{ $a['text'] }}</span>
                @endif
            </div>
        @endforeach

        <div class="dc-list">
            <span class="dc-row"><span>Location code</span><b>{{ $h['location']['code'] ? $h['location']['code'].' · '.$h['location']['name'] : '—' }}</b></span>
            <span class="dc-row"><span>CMS database</span><b class="{{ $h['cms']['ok'] ? '' : 'is-bad' }}">{{ $h['cms']['ok'] ? '✓' : '✗' }} {{ $h['cms']['database'] ?: '—' }}</b></span>
            <span class="dc-row"><span>What the database user may do</span><b>{{ $h['cms']['permissions'] ?? '—' }}</b></span>
            <span class="dc-row"><span>Shown in the CMS as</span><b>{{ $h['cms']['dispatch_user'] ?? '—' }}</b></span>
            <span class="dc-row"><span>Last backup of this database</span><b>{{ $h['last_backup'] }}</b></span>
            <span class="dc-row"><span>Speed (last 200 events)</span><b>{{ $h['speed_ms'] === null ? '—' : $h['speed_ms'].' ms per event' }}</b></span>
            <span class="dc-row"><span>Waiting events</span><b>{{ collect($h['waiting'])->map(fn ($n, $k) => str_replace('_', ' ', $k).' '.$n)->implode(' · ') ?: 'none' }}</b></span>
        </div>
    </div>
</x-filament-panels::page>
CONNECTOR_FILE_END_18

# ---------------------------------------------------------------- resources/views/filament/pages/partials/explain.blade.php
mkdir -p 'resources/views/filament/pages/partials'
cat > 'resources/views/filament/pages/partials/explain.blade.php' <<'CONNECTOR_FILE_END_19'
@include('filament.pages.partials.style')
<div class="dc">
    <span class="dc-row"><code style="white-space: normal">{{ $line }}</code></span>
    <span class="dc-answer {{ $answer['ok'] ? '' : 'is-off' }}">{{ $answer['text'] }}</span>
    <p class="dc-help">Asked through Dispatch System. Only this line was sent: no names, phones or addresses.</p>
</div>
CONNECTOR_FILE_END_19

# ---------------------------------------------------------------- resources/views/filament/pages/partials/style.blade.php
mkdir -p 'resources/views/filament/pages/partials'
cat > 'resources/views/filament/pages/partials/style.blade.php' <<'CONNECTOR_FILE_END_20'
{{-- Small styles for the connector pages (no build step needed). --}}
<style>
    .dc { --navy: #0e2433; --muted: #64748b; --line: #e2e8f0; --soft: #f6f8fa; --good: #17895e; --bad: #d64236; --warn: #8a6400;
          display: flex; flex-direction: column; gap: 1rem; color: var(--navy); }
    .dark .dc { --navy: #e6edf2; --muted: #94a3b8; --line: rgb(255 255 255 / .1); --soft: rgb(255 255 255 / .04); }
    .dc-grid { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: .75rem; }
    @media (max-width: 900px) { .dc-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); } }
    @media (max-width: 560px) { .dc-grid { grid-template-columns: 1fr; } }
    .dc-card { display: flex; flex-direction: column; gap: .25rem; padding: 1rem; border-radius: .75rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-card small { font-size: 12px; color: var(--muted); }
    .dc-card b { font-size: 17px; font-weight: 700; }
    .dc-card b.is-good { color: var(--good); } .dc-card b.is-bad { color: var(--bad); } .dc-card b.is-warn { color: var(--warn); }
    .dc-note { padding: .75rem 1rem; border-radius: .75rem; font-size: 13.5px; }
    .dc-note.is-good { background: rgb(23 137 94 / .08); color: #0f6e4a; box-shadow: inset 0 0 0 1px rgb(23 137 94 / .2); }
    .dc-note.is-warn { background: #fff6d6; color: var(--warn); box-shadow: inset 0 0 0 1px rgb(246 190 0 / .35); }
    .dark .dc-note.is-good { color: #5fd3a2; } .dark .dc-note.is-warn { background: rgb(246 190 0 / .1); color: #f6be00; }
    .dc-warn { display: flex; flex-direction: column; gap: .5rem; }
    .dc-warn__row { display: flex; align-items: center; justify-content: space-between; gap: 1rem; }
    .dc-ai { flex-shrink: 0; padding: .3rem .7rem; border-radius: .5rem; font-size: 12.5px; font-weight: 700; color: #4b33c9; background: #fff; box-shadow: inset 0 0 0 1px rgb(124 92 255 / .35); cursor: pointer; white-space: nowrap; }
    .dc-ai:disabled { opacity: .6; cursor: wait; }
    .dc-answer { padding: .6rem .8rem; border-radius: .5rem; background: #f4f1ff; color: #2e2466; font-size: 13px; line-height: 1.5; white-space: pre-line; }
    .dc-answer.is-off { background: #fff; color: var(--muted); }
    .dark .dc-answer { background: rgb(124 92 255 / .12); color: #ddd6fe; }
    .dc-search { display: flex; gap: .5rem; max-width: 640px; }
    .dc-search input { flex: 1; padding: .7rem .9rem; border-radius: .75rem; border: 0; box-shadow: inset 0 0 0 1px #cbd5e1; font: inherit; font-size: 15px; background: #fff; color: #0e2433; }
    .dc-search input:focus-visible, .dc-btn:focus-visible { outline: 3px solid #f6be00; outline-offset: 2px; }
    .dc-btn { padding: 0 1.1rem; border-radius: .75rem; border: 0; font-weight: 800; background: #f6be00; color: #111a21; cursor: pointer; }
    .dc-two { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 1.25rem; }
    @media (max-width: 900px) { .dc-two { grid-template-columns: 1fr; } }
    .dc-h { font-size: 14px; }
    .dc-line { display: flex; flex-direction: column; gap: .15rem; padding: .65rem .9rem; border-radius: .6rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); font-size: 13.5px; }
    .dc-line.is-ours { box-shadow: inset 3px 0 0 #0e2433, inset 0 0 0 1px var(--line); }
    .dc-line small { color: var(--muted); font-size: 12.5px; }
    .dc-line__top { display: flex; align-items: center; justify-content: space-between; gap: .75rem; }
    .dc-remark { font-style: italic; }
    .dc-pill { flex-shrink: 0; padding: .1rem .55rem; border-radius: 9999px; font-size: 11.5px; font-weight: 800; background: #f1f5f9; color: #64748b; }
    .dc-pill.is-saved { background: rgb(23 137 94 / .12); color: #17895e; } .dc-pill.is-refused, .dc-pill.is-failed { background: rgb(214 66 54 / .12); color: #d64236; }
    .dc-pill.is-not_found, .dc-pill.is-needs_mapping { background: #fff6d6; color: #8a6400; }
    .dc-help { font-size: 13px; color: var(--muted); margin: 0; }
    .dc-list { display: flex; flex-direction: column; gap: .375rem; }
    .dc-row { display: flex; align-items: center; justify-content: space-between; gap: 1rem; padding: .5rem 1rem; border-radius: .5rem; font-size: 13px; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-row code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12.5px; }
    .dc-row .is-off { color: var(--muted); font-style: italic; }
    .dc-row .is-bad { color: var(--bad); }
    .dc-pair { display: flex; align-items: center; gap: .75rem; padding: 1rem; border-radius: .75rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); flex-wrap: wrap; }
    .dc-pair > span { display: flex; flex-direction: column; flex: 1; min-width: 16rem; }
    .dc-pair b { font-size: 14px; } .dc-pair small { font-size: 12.5px; color: var(--muted); }
    .dc-code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 30px; font-weight: 900; letter-spacing: .12em; }
    .dc-switch { display: flex; align-items: center; gap: .75rem; width: 100%; padding: .75rem 1rem; border-radius: .75rem; text-align: left; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); cursor: pointer; }
    .dc-switch:focus-visible { outline: 2px solid #f6be00; outline-offset: 2px; }
    .dc-switch > span:first-child { display: flex; flex-direction: column; flex: 1; }
    .dc-switch b { font-size: 14px; } .dc-switch small { font-size: 12.5px; color: var(--muted); }
    .dc-track { position: relative; flex-shrink: 0; width: 2.75rem; height: 1.5rem; border-radius: 9999px; background: #cbd5e1; transition: background .15s; }
    .dc-track::after { content: ''; position: absolute; top: .125rem; left: .125rem; width: 1.25rem; height: 1.25rem; border-radius: 9999px; background: #fff; box-shadow: 0 1px 2px rgb(0 0 0 / .25); transition: left .15s; }
    .dc-track.is-on { background: var(--good); } .dc-track.is-on::after { left: 1.375rem; }
    .dc-env { margin: 0; padding: 1rem 1.25rem; border-radius: .75rem; font: 13px/1.7 ui-monospace, SFMono-Regular, Menlo, monospace; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); overflow-x: auto; }
    .dc-env span { color: var(--muted); }
    .dc-mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-weight: 700; }
    @media (prefers-reduced-motion: reduce) { .dc-track, .dc-track::after { transition: none; } }
</style>
CONNECTOR_FILE_END_20

# ---------------------------------------------------------------- tests/Feature/ConnectorExtrasTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorExtrasTest.php' <<'CONNECTOR_FILE_END_21'
<?php

namespace Tests\Feature;

use App\Connector\EventProcessor;
use App\Connector\Explain;
use App\Connector\Health;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Filament\Pages\Health as HealthPage;
use App\Models\AuditLog;
use App\Models\Mapping;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Illuminate\Support\Facades\Http;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;

class ConnectorExtrasTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        $this->setUpFakeCms();
        $this->installFake();
        $this->postJson('/api/v1/pair', ['code' => PairingCode::make('test'), 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
    }

    /** A Dispatch System answer, signed like the real one. */
    protected function answer(string $path, array $data, int $status = 200)
    {
        $body = json_encode($data);
        $t = time();

        return Http::response($body, $status, [Signature::TIME => (string) $t, Signature::SIGN => Signature::make(Pairing::current()->secret, $t, 'RESPONSE', $path, $body)]);
    }

    public function test_box_lookup_shows_their_rows_and_what_dispatch_sent(): void
    {
        Mapping::query()->create(['key' => 'ds.delivered', 'trackstatus_id' => 15]);
        EventProcessor::receive(['id' => 'e1', 'code' => 'ds.delivered', 'label' => 'Delivered', 'invoice' => '0110457', 'location_code' => '01', 'at' => now()->toIso8601String(), 'by' => ['name' => 'Juan', 'role' => 'driver']], 'push', 'token ✓ signature ✓');
        $user = User::factory()->create();

        $this->actingAs($user)->get('/admin/box-lookup?box=110457')->assertOk()
            ->assertSee('Their CMS · box 0110457')->assertSee('manual 302286')
            ->assertSee('Shipped out from Warehouse')->assertSee('Dispatch System')
            ->assertSee('From Dispatch System · 1 event(s)')->assertSee('Juan · driver');
        $this->get('/admin/box-lookup?box=9999999')->assertOk()->assertSee('No status rows for this box');
    }

    public function test_housekeeping_removes_very_old_lines_and_slims_old_events(): void
    {
        DB::table('connector_audit_logs')->insert(['kind' => 'event', 'result' => 'saved', 'created_at' => now()->subYears(3)]);
        DB::table('connector_audit_logs')->insert(['kind' => 'event', 'result' => 'saved', 'created_at' => now()->subDays(10)]);
        $base = ['code' => 'ds.delivered', 'map_key' => 'ds.delivered', 'invoice' => '1', 'result' => 'saved', 'via' => 'push'];
        $long = json_encode(['id' => 'x', 'code' => 'ds.delivered', 'invoice' => '1', 'at' => '2026-01-01', 'by' => ['name' => str_repeat('A', 200)], 'note' => 'n']);
        DB::table('connector_events')->insert($base + ['event_id' => 'old', 'payload' => $long, 'created_at' => now()->subYears(3)]);
        DB::table('connector_events')->insert($base + ['event_id' => 'mid', 'payload' => $long, 'created_at' => now()->subDays(120)]);
        DB::table('connector_events')->insert($base + ['event_id' => 'new', 'payload' => $long, 'created_at' => now()->subDays(5)]);

        $this->artisan('connector:housekeeping')->expectsOutputToContain('Removed 1 audit line(s) and 1 event(s)')->assertSuccessful();

        $this->assertSame(['mid', 'new'], DB::table('connector_events')->orderBy('id')->pluck('event_id')->all());
        $this->assertArrayNotHasKey('by', json_decode(DB::table('connector_events')->where('event_id', 'mid')->value('payload'), true));
        $this->assertArrayHasKey('by', json_decode(DB::table('connector_events')->where('event_id', 'new')->value('payload'), true));
    }

    public function test_backup_copies_the_sqlite_file_and_keeps_seven(): void
    {
        $this->artisan('connector:backup')->expectsOutputToContain('nothing to copy')->assertSuccessful(); // tests use :memory:

        $file = sys_get_temp_dir().'/conn-backup-'.uniqid().'.sqlite';
        touch($file);
        config(['database.connections.backup_test' => ['driver' => 'sqlite', 'database' => $file, 'prefix' => '']]);
        $this->artisan('migrate', ['--force' => true, '--database' => 'backup_test']);
        config(['database.default' => 'backup_test']);
        $dir = storage_path('app/backups');
        File::ensureDirectoryExists($dir);
        foreach (range(1, 8) as $d) {
            touch($dir.'/connector-2020-01-0'.min($d, 9).'.sqlite');
        }

        $this->artisan('connector:backup')->expectsOutputToContain('Copied to storage/app/backups/connector-'.now()->format('Y-m-d').'.sqlite')->assertSuccessful();
        $this->assertCount(7, File::glob($dir.'/connector-*.sqlite'));
        $this->assertFileExists($dir.'/connector-'.now()->format('Y-m-d').'.sqlite');

        config(['database.default' => 'sqlite']);
        DB::purge('backup_test');
        File::deleteDirectory($dir);
        @unlink($file);
    }

    public function test_hello_turns_on_explain_and_warns_about_an_old_version(): void
    {
        Http::fake(['*/api/connector/v1/hello' => $this->answer('/api/connector/v1/hello', ['latest_version' => '2.3.0', 'min_version' => '9.0.0', 'features' => ['explain' => true]])]);
        $this->artisan('connector:hello')->assertSuccessful();

        $this->assertTrue(Explain::available());
        $this->assertStringContainsString('Update needed', implode(' ', Health::report()['warnings']));
    }

    public function test_an_older_dispatch_system_without_hello_means_no_explain(): void
    {
        Http::fake(['*' => Http::response('', 404)]);
        $this->artisan('connector:hello')->assertSuccessful();
        $this->assertFalse(Explain::available());

        $user = User::factory()->create();
        $this->actingAs($user)->get('/admin')->assertOk()->assertDontSee('✨ Explain');
    }

    public function test_explain_asks_dispatch_and_shows_the_answer(): void
    {
        Settings::set('dispatch_features', json_encode(['explain' => true]));
        Http::fake(['*/api/connector/v1/explain' => $this->answer('/api/connector/v1/explain', ['answer' => 'Ilagay ang IP ng Dispatch System sa DISPATCH_ALLOWED_IPS sa .env.'])]);
        $user = User::factory()->create();

        $this->actingAs($user)->get('/admin')->assertSee('✨ Explain');
        $warnings = Health::report()['warnings'];
        $i = array_search(collect($warnings)->first(fn ($w) => str_contains($w, 'DISPATCH_ALLOWED_IPS')), $warnings, true);

        Livewire::actingAs($user)->test(HealthPage::class)->call('explain', $i)->assertSee('Ilagay ang IP ng Dispatch System');

        Http::assertSent(fn ($r) => str_ends_with($r->url(), '/api/connector/v1/explain') && $r['topic'] === 'health' && str_contains($r['text'], 'DISPATCH_ALLOWED_IPS'));
        $this->assertSame(1, AuditLog::query()->where('kind', 'explain')->count());

        // Asked again: from the cache, no second call (no extra cost).
        Explain::ask('health', $warnings[$i]);
        Http::assertSentCount(1);
    }
}
CONNECTOR_FILE_END_21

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
git commit -qm "Connector C4: box lookup, AI explain through Dispatch, nightly backup and housekeeping, version check" && ok "Committed ($(git rev-parse --short HEAD))"
echo "  Push to GitHub when ready:  git push"

printf '\n\033[1;32mDone.\033[0m Backup: %s\n' "$BACKUP"
echo "  Try it on this Mac:  php artisan serve  → http://127.0.0.1:8000/admin"
echo "  Commands:  php artisan connector:install | connector:grants | connector:check | connector:pair"
