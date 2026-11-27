#!/usr/bin/env bash
# ------------------------------------------------------------------
# Dispatch connector — Connector C6: storage and archive, compressed backups, keep choices, daily logs
# Writes only the connector's own files; composer.json is not touched.
#
#   cd ~/Sites/dispatch-connector
#   bash ~/Downloads/connector-c6.sh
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

step "2/5 Writing 17 files"

# ---------------------------------------------------------------- app/Connector/Archiver.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Archiver.php' <<'CONNECTOR_FILE_END_0'
<?php

namespace App\Connector;

use App\Models\Archive;
use App\Models\AuditLog;
use Carbon\CarbonImmutable;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Illuminate\Support\Str;
use PDO;
use RuntimeException;
use ZipArchive;

/**
 * Archives the connector's own old log lines (events + audit) into a .zip that
 * the admin downloads; then those lines can be removed from the server.
 * The zip holds: archive.sqlite, events.csv, audit.csv and manifest.json (with
 * a sha256 for each file, so a changed file is noticed when it is opened again).
 * Their CMS is never touched.
 */
class Archiver
{
    public const KEEP_FILE_DAYS = 7;

    public const FILES = ['manifest.json', 'archive.sqlite', 'events.csv', 'audit.csv'];

    protected const EVENT_COLS = ['id', 'event_id', 'code', 'map_key', 'invoice', 'result', 'message', 'trackstatus_id', 'row_id', 'corrects', 'corrected_by', 'via', 'payload', 'attempts', 'happened_at', 'written_at', 'reported_at', 'took_ms', 'created_at', 'updated_at'];

    protected const AUDIT_COLS = ['id', 'kind', 'event_id', 'invoice', 'status', 'who', 'check', 'result', 'message', 'ip', 'created_at'];

    /** @return array{0: CarbonImmutable, 1: CarbonImmutable} the UTC range [from, to) for a choice */
    public static function range(string $period, ?string $from = null, ?string $to = null): array
    {
        $tz = Settings::cmsTimezone();
        $end = match ($period) {
            '3m' => now($tz)->subMonthsNoOverflow(3)->startOfDay(),
            '6m' => now($tz)->subMonthsNoOverflow(6)->startOfDay(),
            '1y' => now($tz)->subYear()->startOfDay(),
            default => CarbonImmutable::parse((string) $to, $tz)->addDay()->startOfDay(),
        };
        $start = $period === 'pick'
            ? CarbonImmutable::parse((string) $from, $tz)->startOfDay()
            : CarbonImmutable::parse(static::oldest() ?? $end, 'UTC')->setTimezone($tz)->startOfDay();

        return [CarbonImmutable::parse($start)->utc(), CarbonImmutable::parse($end)->utc()];
    }

    public static function oldest(): ?string
    {
        return collect([DB::table('connector_events')->min('created_at'), DB::table('connector_audit_logs')->min('created_at')])->filter()->min();
    }

    /** @return array{events: int, audit: int, bytes: int, zip: int} */
    public static function preview(CarbonImmutable $from, CarbonImmutable $to): array
    {
        $ev = DB::table('connector_events')->where('created_at', '>=', $from)->where('created_at', '<', $to);
        $au = DB::table('connector_audit_logs')->where('created_at', '>=', $from)->where('created_at', '<', $to);
        $events = (clone $ev)->count();
        $audit = (clone $au)->count();
        $bytes = (int) ((clone $ev)->sum(DB::raw('length(payload) + 260')) + (clone $au)->sum(DB::raw("length(coalesce(status, '')) + length(coalesce(who, '')) + length(coalesce(message, '')) + 160")));

        return ['events' => $events, 'audit' => $audit, 'bytes' => $bytes, 'zip' => (int) ($bytes * 0.18)];
    }

    public static function make(CarbonImmutable $from, CarbonImmutable $to, string $by): Archive
    {
        $tz = Settings::cmsTimezone();
        $dir = storage_path('app/archives');
        File::ensureDirectoryExists($dir, 0750);
        $tmp = storage_path('app/archive-tmp/'.Str::random(12));
        File::ensureDirectoryExists($tmp, 0750);

        try {
            $maxEvent = (int) DB::table('connector_events')->max('id');
            $maxAudit = (int) DB::table('connector_audit_logs')->max('id');

            $pdo = new PDO('sqlite:'.$tmp.'/archive.sqlite');
            $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
            $pdo->exec('CREATE TABLE connector_events ('.implode(', ', array_map(fn ($c) => '"'.$c.'"'.($c === 'id' ? ' INTEGER PRIMARY KEY' : ''), self::EVENT_COLS)).')');
            $pdo->exec('CREATE TABLE connector_audit_logs ('.implode(', ', array_map(fn ($c) => '"'.$c.'"'.($c === 'id' ? ' INTEGER PRIMARY KEY' : ''), self::AUDIT_COLS)).')');
            $pdo->exec('CREATE INDEX a_invoice ON connector_audit_logs (invoice)');

            $counts = [];
            foreach (['connector_events' => [self::EVENT_COLS, $maxEvent, 'events.csv'], 'connector_audit_logs' => [self::AUDIT_COLS, $maxAudit, 'audit.csv']] as $table => [$cols, $max, $csvName]) {
                $ins = $pdo->prepare('INSERT INTO '.$table.' ("'.implode('", "', $cols).'") VALUES ('.implode(', ', array_fill(0, count($cols), '?')).')');
                $csv = fopen($tmp.'/'.$csvName, 'w');
                fputcsv($csv, $cols);
                $n = 0;
                $pdo->beginTransaction();
                DB::table($table)->where('created_at', '>=', $from)->where('created_at', '<', $to)->where('id', '<=', $max)
                    ->orderBy('id')->chunkById(1000, function ($rows) use ($ins, $csv, $cols, &$n) {
                        foreach ($rows as $r) {
                            $vals = array_map(fn ($c) => $r->{$c} ?? null, $cols);
                            $ins->execute($vals);
                            fputcsv($csv, array_map(fn ($v) => is_string($v) && preg_match('/^[=+\-@]/', $v) ? "'".$v : $v, $vals));
                            $n++;
                        }
                    });
                $pdo->commit();
                fclose($csv);
                $counts[$table] = $n;
            }
            $pdo = null;

            $manifest = [
                'what' => 'Dispatch connector archive (its own log; their CMS is not in here)',
                'connector' => config('app.name'), 'version' => config('connector.version'),
                'location_code' => Settings::locationCode(), 'location_name' => Settings::get('location_name'),
                'from' => $from->setTimezone($tz)->toDateString(), 'to' => $to->setTimezone($tz)->subSecond()->toDateString(), 'time_zone' => $tz,
                'events' => $counts['connector_events'], 'audit_lines' => $counts['connector_audit_logs'],
                'made_by' => $by, 'made_at' => now()->toIso8601String(),
                'files' => collect(['archive.sqlite', 'events.csv', 'audit.csv'])->mapWithKeys(fn ($f) => [$f => hash_file('sha256', $tmp.'/'.$f)])->all(),
            ];
            file_put_contents($tmp.'/manifest.json', json_encode($manifest, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE));

            $name = 'connector-archive-'.Str::slug((string) Settings::locationCode() ?: 'x').'-'.$manifest['from'].'_'.$manifest['to'].'-'.now()->format('His').'.zip';
            $zip = new ZipArchive;
            if ($zip->open($dir.'/'.$name, ZipArchive::CREATE | ZipArchive::OVERWRITE) !== true) {
                throw new RuntimeException('Could not make the zip file in storage/app/archives');
            }
            foreach (self::FILES as $f) {
                $zip->addFile($tmp.'/'.$f, $f);
            }
            $zip->close();
            @chmod($dir.'/'.$name, 0640);

            $archive = Archive::query()->create([
                'file' => $name, 'from_date' => $manifest['from'], 'to_date' => $manifest['to'],
                'events' => $manifest['events'], 'audit_lines' => $manifest['audit_lines'],
                'max_event_id' => $maxEvent, 'max_audit_id' => $maxAudit,
                'size' => filesize($dir.'/'.$name), 'sha256' => hash_file('sha256', $dir.'/'.$name), 'made_by' => $by,
            ]);
            AuditLog::add('archive', 'saved', ['who' => $by, 'message' => "Archive made: {$archive->label()} · {$archive->events} events + {$archive->audit_lines} audit lines · {$name} · sha256 ".substr($archive->sha256, 0, 12)]);

            return $archive;
        } finally {
            File::deleteDirectory($tmp);
        }
    }

    /** Removes the archived lines from the server (only after the file was downloaded). */
    public static function deleteRows(Archive $a, string $by): array
    {
        if (! $a->downloaded_at) {
            throw new RuntimeException('Download the archive file first.');
        }
        if ($a->rows_deleted_at) {
            return [0, 0];
        }
        $tz = Settings::cmsTimezone();
        $from = CarbonImmutable::parse($a->from_date->toDateString(), $tz)->startOfDay()->utc();
        $to = CarbonImmutable::parse($a->to_date->toDateString(), $tz)->addDay()->startOfDay()->utc();

        [$ev, $au] = DB::transaction(fn () => [
            DB::table('connector_events')->where('created_at', '>=', $from)->where('created_at', '<', $to)->where('id', '<=', $a->max_event_id)->delete(),
            DB::table('connector_audit_logs')->where('created_at', '>=', $from)->where('created_at', '<', $to)->where('id', '<=', $a->max_audit_id)->delete(),
        ]);
        $a->update(['rows_deleted_at' => now()]);
        // Give the space back to the disk (SQLite keeps it otherwise). Takes a few seconds on a big file.
        if (DB::connection()->getDriverName() === 'sqlite' && DB::transactionLevel() === 0) {
            rescue(fn () => DB::statement('VACUUM'), null, false);
        }
        AuditLog::add('archive', 'saved', ['who' => $by, 'message' => "Archived lines deleted from the server: {$a->label()} · $ev events + $au audit lines · file {$a->file} · sha256 ".substr($a->sha256, 0, 12)]);

        return [$ev, $au];
    }

    /**
     * Opens an archive .zip to look at it (nothing goes back into the database).
     *
     * @return array{dir: string, manifest: array, ok: bool, problem: ?string}
     */
    public static function open(string $zipPath): array
    {
        $dir = storage_path('app/archive-view/'.Str::random(16));
        File::ensureDirectoryExists($dir, 0750);
        $zip = new ZipArchive;
        if ($zip->open($zipPath) !== true) {
            return ['dir' => $dir, 'manifest' => [], 'ok' => false, 'problem' => 'This is not a zip file.'];
        }
        $names = [];
        for ($i = 0; $i < $zip->numFiles; $i++) {
            $names[] = $zip->getNameIndex($i);
        }
        if (array_diff($names, self::FILES) || array_diff(self::FILES, $names)) {
            $zip->close();

            return ['dir' => $dir, 'manifest' => [], 'ok' => false, 'problem' => 'This zip is not a connector archive (other files inside).'];
        }
        foreach (self::FILES as $f) {
            copy('zip://'.$zipPath.'#'.$f, $dir.'/'.$f); // by name only: no folders from the zip
        }
        $zip->close();

        $manifest = json_decode((string) file_get_contents($dir.'/manifest.json'), true) ?: [];
        foreach (($manifest['files'] ?? []) as $f => $sum) {
            if (! in_array($f, self::FILES, true) || ! hash_equals((string) $sum, hash_file('sha256', $dir.'/'.$f))) {
                return ['dir' => $dir, 'manifest' => $manifest, 'ok' => false, 'problem' => "The file $f was changed after the archive was made (checksum does not match)."];
            }
        }

        return ['dir' => $dir, 'manifest' => $manifest, 'ok' => count($manifest['files'] ?? []) === 3, 'problem' => count($manifest['files'] ?? []) === 3 ? null : 'The archive has no checksums.'];
    }

    /** Nightly: archive files 7 days after their lines left the server, and old opened copies. */
    public static function cleanup(): int
    {
        $n = 0;
        foreach (Archive::query()->whereNotNull('rows_deleted_at')->whereNull('file_removed_at')->where('rows_deleted_at', '<', now()->subDays(self::KEEP_FILE_DAYS))->get() as $a) {
            File::delete($a->path());
            $a->update(['file_removed_at' => now()]);
            $n++;
        }
        foreach (is_dir(storage_path('app/archive-view')) ? File::directories(storage_path('app/archive-view')) : [] as $d) {
            if (filemtime($d) < now()->subDay()->getTimestamp()) {
                File::deleteDirectory($d);
            }
        }

        return $n;
    }
}
CONNECTOR_FILE_END_0

# ---------------------------------------------------------------- app/Connector/Health.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Health.php' <<'CONNECTOR_FILE_END_1'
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
CONNECTOR_FILE_END_1

# ---------------------------------------------------------------- app/Connector/Storage.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Storage.php' <<'CONNECTOR_FILE_END_2'
<?php

namespace App\Connector;

use Illuminate\Support\Facades\File;

/** How much space the connector uses, and how much the server has left. */
class Storage
{
    public static function dbBytes(): int
    {
        $f = (string) config('database.connections.'.config('database.default').'.database');
        if ($f === '' || $f === ':memory:' || ! is_file($f)) {
            return 0;
        }

        return (int) collect([$f, $f.'-wal', $f.'-shm'])->filter(fn ($x) => is_file($x))->sum(fn ($x) => filesize($x));
    }

    public static function dirBytes(string $dir): int
    {
        return is_dir($dir) ? (int) collect(File::allFiles($dir))->sum(fn ($f) => $f->getSize()) : 0;
    }

    public static function report(): array
    {
        $free = @disk_free_space(base_path());
        $total = @disk_total_space(base_path());

        return [
            'free' => $free === false ? null : (int) $free,
            'total' => $total === false ? null : (int) $total,
            'db' => static::dbBytes(),
            'backups' => static::dirBytes(storage_path('app/backups')),
            'archives' => static::dirBytes(storage_path('app/archives')),
            'logs' => static::dirBytes(storage_path('logs')),
        ];
    }

    public static function human(?int $bytes): string
    {
        if ($bytes === null) {
            return '?';
        }
        foreach (['B', 'KB', 'MB', 'GB', 'TB'] as $i => $u) {
            if ($bytes < 1024 ** ($i + 1) || $u === 'TB') {
                return ($i === 0 ? $bytes : number_format($bytes / 1024 ** $i, $i >= 3 ? 1 : 0)).' '.$u;
            }
        }

        return $bytes.' B';
    }
}
CONNECTOR_FILE_END_2

# ---------------------------------------------------------------- app/Console/Commands/ConnectorBackup.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorBackup.php' <<'CONNECTOR_FILE_END_3'
<?php

namespace App\Console\Commands;

use App\Connector\Settings;
use App\Connector\Storage;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;

/**
 * A copy of the connector's own SQLite (log, mapping, pairing) every day,
 * kept 7 days in storage/app/backups. Safe while the connector works (VACUUM INTO).
 */
class ConnectorBackup extends Command
{
    protected $signature = 'connector:backup {--keep= : How many daily copies to keep (default: Storage and archive → Backups)}';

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
        $keep = max(1, (int) ($this->option('keep') ?: Settings::get('keep_backups', '7')));
        $raw = $dir.'/connector-'.now()->format('Y-m-d').'.sqlite';
        $target = $raw.'.gz';
        File::delete([$raw, $target]);
        $db->statement('VACUUM INTO ?', [$raw]);

        // Compress (about 10× smaller), then remove the plain copy.
        $in = fopen($raw, 'rb');
        $out = gzopen($target, 'wb6');
        while (! feof($in)) {
            gzwrite($out, (string) fread($in, 1 << 20));
        }
        fclose($in);
        gzclose($out);
        $plain = filesize($raw);
        File::delete($raw);
        @chmod($target, 0640);

        // Keep the newest N (also removes old uncompressed copies from before C6).
        $copies = collect(File::glob($dir.'/connector-*.sqlite*'))->sort()->values();
        foreach ($copies->slice(0, max(0, $copies->count() - $keep)) as $old) {
            File::delete($old);
        }

        Settings::set('last_backup_at', now()->toIso8601String());
        Settings::set('last_backup_size', (string) filesize($target));
        $this->line('Copied to storage/app/backups/'.basename($target).' ('.Storage::human(filesize($target)).', '.Storage::human($plain).' before compressing). Kept: '.min($copies->count(), $keep).'.');

        return self::SUCCESS;
    }
}
CONNECTOR_FILE_END_3

# ---------------------------------------------------------------- app/Console/Commands/ConnectorHousekeeping.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorHousekeeping.php' <<'CONNECTOR_FILE_END_4'
<?php

namespace App\Console\Commands;

use App\Connector\Archiver;
use App\Connector\Settings;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\DB;

/**
 * Keeps the connector's SQLite small (runs every night):
 *  - audit log lines older than the "keep" choice (2 years by default) are removed
 *    (archive them first in Storage and archive to keep them)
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
        $keepAudit = (int) (Settings::get('keep_audit_days') ?: config('connector.keep_audit_days', 730));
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

        $files = Archiver::cleanup();

        $this->line("Removed $audit audit line(s) and $events event(s) older than the limits; slimmed $slim old event(s).".($files ? " Removed $files old archive file(s) from the server." : ''));

        return self::SUCCESS;
    }
}
CONNECTOR_FILE_END_4

# ---------------------------------------------------------------- app/Filament/Pages/AuditLogPage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/AuditLogPage.php' <<'CONNECTOR_FILE_END_5'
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
use Illuminate\Database\Eloquent\Builder;
use Illuminate\Support\Carbon;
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
        'setting' => 'Settings', 'login' => 'Login', 'install' => 'Install', 'explain' => 'AI explain', 'archive' => 'Archive',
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
            ->splitSearchTerms(false) // "Juan Dela Cruz" and "Nov 27" are one search, not words
            ->columns([
                TextColumn::make('created_at')->label('Received')->dateTime('M j · g:i A', Settings::cmsTimezone())->sortable(query: fn (Builder $query, string $direction) => $query->orderBy('id', $direction))
                    ->searchable(query: fn (Builder $query, string $search) => static::searchDate($query, $search)),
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

    /** "Nov 27", "2026-11-27", "27/11" find that day (in their time zone); anything else is matched as text. */
    public static function searchDate(Builder $query, string $search): Builder
    {
        $search = trim($search);
        if (preg_match('/\d/', $search) && preg_match('/^[A-Za-z]{3,9}\.? \d{1,2}$|^\d{4}-\d{1,2}-\d{1,2}$|^\d{1,2}[\/-]\d{1,2}([\/-]\d{2,4})?$/', $search)) {
            try {
                $day = Carbon::parse($search, Settings::cmsTimezone());

                return $query->whereBetween('created_at', [$day->copy()->startOfDay()->utc(), $day->copy()->endOfDay()->utc()]);
            } catch (\Throwable) {
                // not a date: fall through
            }
        }

        return $query->where('created_at', 'like', '%'.str_replace(['%', '_'], ['\%', '\_'], $search).'%');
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

    protected static ?int $navigationSort = 7;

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

# ---------------------------------------------------------------- app/Filament/Pages/StoragePage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/StoragePage.php' <<'CONNECTOR_FILE_END_7'
<?php

namespace App\Filament\Pages;

use App\Connector\Archiver;
use App\Connector\Settings;
use App\Connector\Storage;
use App\Models\Archive;
use App\Models\AuditLog;
use Filament\Notifications\Notification;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Livewire\Features\SupportFileUploads\TemporaryUploadedFile;
use Livewire\WithFileUploads;
use Symfony\Component\HttpFoundation\BinaryFileResponse;
use Symfony\Component\HttpFoundation\StreamedResponse;
use Throwable;

/**
 * Storage and archive (board 82): the space used, archive old log lines to your
 * computer and remove them from the server, open an archive file again, backups.
 */
class StoragePage extends Page
{
    use WithFileUploads;

    public const KEEPS = [
        'keep_backups' => ['Daily backups to keep', 'Older copies are deleted each night.', ['3' => '3', '7' => '7', '14' => '14'], '7'],
        'keep_audit_days' => ['Audit log on the server', 'Older lines are deleted at night. Archive them first if you want to keep them.', ['182' => '6 months', '365' => '1 year', '730' => '2 years', '1825' => '5 years'], '730'],
        'keep_log_days' => ['Log files (errors)', 'One file a day.', ['7' => '7 days', '14' => '14 days', '30' => '30 days'], '14'],
    ];

    protected static ?string $title = 'Storage and archive';

    protected static ?string $slug = 'storage';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedArchiveBox;

    protected static ?int $navigationSort = 6;

    protected string $view = 'filament.pages.storage';

    public string $tab = 'arc';

    public string $period = '6m';

    public ?string $from = null;

    public ?string $to = null;

    public ?int $made = null;

    public bool $saved = false;

    /** @var TemporaryUploadedFile|null */
    public $upload = null;

    public ?string $viewDir = null;

    public array $viewManifest = [];

    public ?string $viewProblem = null;

    public string $q = '';

    public int $pageNo = 1;

    public function setTab(string $tab): void
    {
        $this->tab = in_array($tab, ['arc', 'open', 'back'], true) ? $tab : 'arc';
    }

    public function setPeriod(string $p): void
    {
        if (in_array($p, ['3m', '6m', '1y', 'pick'], true)) {
            $this->period = $p;
            $this->made = null;
            $this->saved = false;
        }
    }

    protected function range(): ?array
    {
        if ($this->period === 'pick' && (! $this->from || ! $this->to || $this->from > $this->to)) {
            return null;
        }

        return Archiver::range($this->period, $this->from, $this->to);
    }

    public function makeArchive(): void
    {
        $r = $this->range();
        if (! $r) {
            Notification::make()->title('Pick both dates first')->warning()->send();

            return;
        }
        $p = Archiver::preview(...$r);
        if (! $p['events'] && ! $p['audit']) {
            Notification::make()->title('Nothing to archive in that period')->warning()->send();

            return;
        }
        $this->made = Archiver::make($r[0], $r[1], (string) Auth::user()?->email)->id;
        $this->saved = false;
    }

    public function download(int $id): ?BinaryFileResponse
    {
        $a = Archive::query()->find($id);
        if (! $a || ! is_file($a->path())) {
            Notification::make()->title('The file is no longer on the server: use your own copy')->warning()->send();

            return null;
        }
        $a->update(['downloaded_at' => $a->downloaded_at ?? now()]);
        AuditLog::add('archive', 'saved', ['who' => Auth::user()?->email, 'message' => 'Archive downloaded: '.$a->file]);

        return response()->download($a->path(), $a->file, ['Content-Type' => 'application/zip']);
    }

    public function deleteRows(int $id): void
    {
        $a = Archive::query()->find($id);
        if (! $a || ! $this->saved) {
            return;
        }
        try {
            [$ev, $au] = Archiver::deleteRows($a, (string) Auth::user()?->email);
            Notification::make()->title("Deleted $ev events and $au audit lines from the server")->success()->send();
            $this->saved = false;
        } catch (Throwable $e) {
            Notification::make()->title($e->getMessage())->danger()->send();
        }
    }

    // ───────────────────────── open an archive (look only)

    public function updatedUpload(): void
    {
        $this->validate(['upload' => ['required', 'file', 'max:512000']]);
        $this->openZip($this->upload->getRealPath());
        $this->upload->delete();
        $this->upload = null;
    }

    public function openServer(int $id): void
    {
        $a = Archive::query()->find($id);
        if ($a && is_file($a->path())) {
            $this->tab = 'open';
            $this->openZip($a->path());
        }
    }

    protected function openZip(string $path): void
    {
        $this->closeView();
        $r = Archiver::open($path);
        $this->viewDir = $r['dir'];
        $this->viewManifest = $r['manifest'];
        $this->viewProblem = $r['problem'];
        $this->q = '';
        $this->pageNo = 1;
        if (! $r['ok']) {
            File::deleteDirectory($r['dir']);
            $this->viewDir = null;
        }
    }

    public function closeView(): void
    {
        if ($this->viewDir && $this->safeDir()) {
            File::deleteDirectory($this->viewDir);
        }
        $this->viewDir = null;
        $this->viewManifest = [];
        $this->viewProblem = null;
    }

    public function updatedQ(): void
    {
        $this->pageNo = 1;
    }

    public function pageTo(int $n): void
    {
        $this->pageNo = max(1, $n);
    }

    protected function safeDir(): bool
    {
        $base = realpath(storage_path('app/archive-view'));
        $dir = $this->viewDir ? realpath($this->viewDir) : false;

        return $base && $dir && str_starts_with($dir, $base.DIRECTORY_SEPARATOR) && is_file($dir.'/archive.sqlite');
    }

    protected function viewQuery()
    {
        config(['database.connections.archive_view' => ['driver' => 'sqlite', 'database' => realpath($this->viewDir).'/archive.sqlite', 'prefix' => '']]);
        DB::purge('archive_view');
        $q = DB::connection('archive_view')->table('connector_audit_logs');
        if (($s = trim($this->q)) !== '') {
            $like = '%'.str_replace(['%', '_'], ['\%', '\_'], $s).'%';
            $q->where(fn ($w) => $w->where('invoice', 'like', $like)->orWhere('status', 'like', $like)->orWhere('who', 'like', $like)->orWhere('check', 'like', $like)->orWhere('message', 'like', $like));
        }

        return $q;
    }

    public function csvView(): ?StreamedResponse
    {
        if (! $this->safeDir()) {
            return null;
        }
        $q = $this->viewQuery()->orderBy('id');

        return response()->streamDownload(function () use ($q) {
            $out = fopen('php://output', 'w');
            fputcsv($out, ['Received (UTC)', 'Kind', 'Box', 'Status (row)', 'Who', 'Check', 'Result', 'Message', 'IP', 'Event ID']);
            $q->chunk(1000, function ($rows) use ($out) {
                foreach ($rows as $r) {
                    fputcsv($out, array_map(fn ($v) => is_string($v) && preg_match('/^[=+\-@]/', $v) ? "'".$v : $v, [$r->created_at, $r->kind, $r->invoice, $r->status, $r->who, $r->check, $r->result, $r->message, $r->ip, $r->event_id]));
                }
            });
            fclose($out);
        }, 'archive-lines.csv', ['Content-Type' => 'text/csv']);
    }

    // ───────────────────────── backups

    public function downloadBackup(string $name): ?BinaryFileResponse
    {
        $path = $this->backupPath($name);

        return $path ? response()->download($path, $name) : null;
    }

    public function deleteBackup(string $name): void
    {
        if ($path = $this->backupPath($name)) {
            File::delete($path);
            AuditLog::add('setting', 'saved', ['who' => Auth::user()?->email, 'message' => 'Backup deleted: '.$name]);
        }
    }

    protected function backupPath(string $name): ?string
    {
        $name = basename($name);
        $path = storage_path('app/backups/'.$name);

        return preg_match('/^connector-\d{4}-\d{2}-\d{2}\.sqlite(\.gz)?$/', $name) && is_file($path) ? $path : null;
    }

    public function setKeep(string $key, string $value): void
    {
        if (! isset(self::KEEPS[$key]) || ! array_key_exists($value, self::KEEPS[$key][2])) {
            return;
        }
        Settings::set($key, $value);
        AuditLog::add('setting', 'saved', ['who' => Auth::user()?->email, 'message' => self::KEEPS[$key][0].': '.self::KEEPS[$key][2][$value]]);
    }

    protected function getViewData(): array
    {
        $space = Storage::report();
        $tz = Settings::cmsTimezone();
        $data = ['space' => $space, 'tz' => $tz];

        $range = $this->range();
        $data['preview'] = $range ? Archiver::preview(...$range) : null;
        $data['rangeText'] = $range ? $range[0]->setTimezone($tz)->format('M j, Y').' – '.$range[1]->setTimezone($tz)->subSecond()->format('M j, Y') : 'pick both dates';
        $data['madeArchive'] = $this->made ? Archive::query()->find($this->made) : null;
        $data['archives'] = Archive::query()->latest('id')->limit(20)->get();
        $data['periods'] = [
            '3m' => ['Older than 3 months', 'before '.now($tz)->subMonthsNoOverflow(3)->format('M j, Y')],
            '6m' => ['Older than 6 months', 'before '.now($tz)->subMonthsNoOverflow(6)->format('M j, Y')],
            '1y' => ['Older than 1 year', 'before '.now($tz)->subYear()->format('M j, Y')],
            'pick' => ['Pick dates', 'from – to'],
        ];

        if ($this->tab === 'open' && $this->viewDir && $this->safeDir()) {
            $q = $this->viewQuery();
            $total = (clone $q)->count();
            $data['viewTotal'] = $total;
            $data['viewRows'] = $q->orderByDesc('id')->forPage($this->pageNo, 50)->get();
            $data['viewPages'] = max(1, (int) ceil($total / 50));
        }

        $data['backups'] = collect(is_dir(storage_path('app/backups')) ? File::glob(storage_path('app/backups/connector-*.sqlite*')) : [])
            ->sortDesc()->values()->map(fn ($f) => ['name' => basename($f), 'size' => Storage::human(filesize($f)), 'at' => Carbon::createFromTimestamp(filemtime($f))->setTimezone($tz)->format('M j, Y g:i A')]);
        $data['keeps'] = collect(self::KEEPS)->map(fn ($k, $key) => ['title' => $k[0], 'help' => $k[1], 'opts' => $k[2], 'now' => (string) Settings::get($key, $k[3])]);

        return $data;
    }
}
CONNECTOR_FILE_END_7

# ---------------------------------------------------------------- app/Models/Archive.php
mkdir -p 'app/Models'
cat > 'app/Models/Archive.php' <<'CONNECTOR_FILE_END_8'
<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;

class Archive extends Model
{
    protected $table = 'connector_archives';

    protected $fillable = ['file', 'from_date', 'to_date', 'events', 'audit_lines', 'max_event_id', 'max_audit_id', 'size', 'sha256', 'made_by', 'downloaded_at', 'rows_deleted_at', 'file_removed_at'];

    protected function casts(): array
    {
        return ['from_date' => 'date', 'to_date' => 'date', 'downloaded_at' => 'datetime', 'rows_deleted_at' => 'datetime', 'file_removed_at' => 'datetime'];
    }

    public function path(): string
    {
        return storage_path('app/archives/'.basename($this->file));
    }

    public function label(): string
    {
        return $this->from_date->format('M j, Y').' – '.$this->to_date->format('M j, Y');
    }
}
CONNECTOR_FILE_END_8

# ---------------------------------------------------------------- app/Providers/ConnectorServiceProvider.php
mkdir -p 'app/Providers'
cat > 'app/Providers/ConnectorServiceProvider.php' <<'CONNECTOR_FILE_END_9'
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
        // One log file a day, kept N days (Storage and archive → Backups → Keep), unless .env asks otherwise.
        if (env('LOG_STACK', 'single') === 'single') {
            config([
                'logging.channels.stack.channels' => ['daily'],
                'logging.channels.daily.days' => (int) rescue(fn () => Settings::get('keep_log_days', '14'), 14, false),
            ]);
        }
        // Archive files can be bigger than Livewire's 12 MB default.
        config(['livewire.temporary_file_upload.rules' => ['required', 'file', 'max:512000']]);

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
CONNECTOR_FILE_END_9

# ---------------------------------------------------------------- app/Providers/Filament/AdminPanelProvider.php
mkdir -p 'app/Providers/Filament'
cat > 'app/Providers/Filament/AdminPanelProvider.php' <<'CONNECTOR_FILE_END_10'
<?php

namespace App\Providers\Filament;

use App\Filament\Pages\AuditLogPage;
use App\Filament\Pages\BoxLookupPage;
use App\Filament\Pages\Health;
use App\Filament\Pages\PairingPage;
use App\Filament\Pages\SettingsPage;
use App\Filament\Pages\StatusMappingPage;
use App\Filament\Pages\StoragePage;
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
            ->pages([Health::class, BoxLookupPage::class, AuditLogPage::class, StatusMappingPage::class, PairingPage::class, StoragePage::class, SettingsPage::class])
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
CONNECTOR_FILE_END_10

# ---------------------------------------------------------------- config/connector.php
mkdir -p 'config'
cat > 'config/connector.php' <<'CONNECTOR_FILE_END_11'
<?php

/*
| Dispatch connector settings. The secrets (CMS password) live only in .env on
| the consolidator's server. Switches that their staff may change (skip
| duplicates, IP lock, ...) are in the admin under Settings, not here.
*/

return [

    'version' => '2.3.0',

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
CONNECTOR_FILE_END_11

# ---------------------------------------------------------------- database/migrations/2026_11_28_200000_connector_archives.php
mkdir -p 'database/migrations'
cat > 'database/migrations/2026_11_28_200000_connector_archives.php' <<'CONNECTOR_FILE_END_12'
<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

/** Archives of old log lines (Storage and archive page). */
return new class extends Migration
{
    public function up(): void
    {
        Schema::create('connector_archives', function (Blueprint $table) {
            $table->id();
            $table->string('file');                      // storage/app/archives/…zip
            $table->date('from_date');
            $table->date('to_date');
            $table->unsignedInteger('events')->default(0);
            $table->unsignedInteger('audit_lines')->default(0);
            $table->unsignedBigInteger('max_event_id')->default(0);   // only lines that existed when the file was made
            $table->unsignedBigInteger('max_audit_id')->default(0);
            $table->unsignedBigInteger('size')->default(0);
            $table->string('sha256', 64);
            $table->string('made_by')->nullable();
            $table->timestamp('downloaded_at')->nullable();
            $table->timestamp('rows_deleted_at')->nullable();
            $table->timestamp('file_removed_at')->nullable();
            $table->timestamps();
        });
    }

    public function down(): void
    {
        Schema::dropIfExists('connector_archives');
    }
};
CONNECTOR_FILE_END_12

# ---------------------------------------------------------------- resources/views/filament/pages/partials/style.blade.php
mkdir -p 'resources/views/filament/pages/partials'
cat > 'resources/views/filament/pages/partials/style.blade.php' <<'CONNECTOR_FILE_END_13'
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
    .dc-grid--4 { grid-template-columns: repeat(4, minmax(0, 1fr)); }
    @media (max-width: 1100px) { .dc-grid--4 { grid-template-columns: repeat(2, minmax(0, 1fr)); } }
    .dc-bar { height: .45rem; border-radius: 9999px; background: #e2e8f0; overflow: hidden; }
    .dc-bar > span { display: block; height: 100%; border-radius: 9999px; }
    .is-good { } .dc-bar .is-good { background: var(--good); } .dc-bar .is-warn { background: #f6be00; } .dc-bar .is-blue { background: #2f6fb0; } .dc-bar .is-gray { background: #94a3b8; }
    .dc-tabs { display: flex; gap: .5rem; flex-wrap: wrap; }
    .dc-tab { height: 2.4rem; padding: 0 1rem; border-radius: .75rem; font-size: 13.5px; font-weight: 700; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); color: var(--navy); cursor: pointer; }
    .dc-tab.is-on { background: #0e2433; color: #fff; box-shadow: none; }
    .dc-two--wide { grid-template-columns: minmax(0, 1.15fr) minmax(0, 1fr); align-items: start; }
    .dc-box { display: flex; flex-direction: column; gap: .75rem; padding: 1.4rem; border-radius: 1rem; box-shadow: inset 0 0 0 1px var(--line); }
    .dc-h2 { font-size: 17px; font-weight: 800; }
    .dc-step { font-size: 13px; font-weight: 700; margin-top: .25rem; }
    .dc-choice { display: flex; flex-direction: column; align-items: flex-start; gap: .1rem; padding: .6rem .75rem; border-radius: .75rem; text-align: left; background: #fff; box-shadow: inset 0 0 0 1px var(--line); cursor: pointer; color: var(--navy); }
    .dc-choice b { font-size: 13.5px; } .dc-choice small { font-size: 11.5px; color: var(--muted); }
    .dc-choice.is-on { background: #e8f1fb; box-shadow: inset 0 0 0 2px #0e2433; }
    .dark .dc-choice, .dark .dc-choice.is-on { background: transparent; }
    .dc-mini { display: flex; flex-direction: column; padding: .5rem .75rem; border-radius: .5rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-mini small { font-size: 11.5px; color: var(--muted); } .dc-mini b { font-size: 14.5px; }
    .dc-inline { display: flex; align-items: center; gap: .6rem; flex-wrap: wrap; }
    .dc-btn2 { height: 2.6rem; padding: 0 1.1rem; border: 0; border-radius: .75rem; font-weight: 800; font-size: 13.5px; cursor: pointer; }
    .dc-btn2.is-dark { background: #0e2433; color: #fff; } .dc-btn2.is-go { background: #f6be00; color: #111a21; } .dc-btn2.is-done { background: var(--good); color: #fff; }
    .dc-btn2.is-red { background: var(--bad); color: #fff; } .dc-btn2.is-off, .dc-btn2:disabled { background: #e2e8f0; color: #94a3b8; cursor: not-allowed; }
    .dc-btn3 { padding: .35rem .7rem; border-radius: .5rem; font-size: 12.5px; font-weight: 700; background: #fff; box-shadow: inset 0 0 0 1px var(--line); color: var(--navy); cursor: pointer; }
    .dc-btn3:disabled { opacity: .5; cursor: not-allowed; } .dc-btn3.is-red-t { color: var(--bad); }
    .dc-file { display: flex; align-items: center; gap: .75rem; padding: .75rem 1rem; border-radius: .75rem; background: var(--soft); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-file__icon { font-size: 22px; } .dc-file__name { display: flex; flex-direction: column; flex: 1; min-width: 0; }
    .dc-file__name b { font-family: ui-monospace, Menlo, monospace; font-size: 13px; word-break: break-all; } .dc-file__name small { font-size: 12px; color: var(--muted); }
    .dc-tick { display: flex; align-items: center; gap: .75rem; padding: .75rem 1rem; border-radius: .75rem; box-shadow: inset 0 0 0 1px var(--line); font-size: 13.5px; cursor: pointer; }
    .dc-tick.is-on { background: rgb(23 137 94 / .06); box-shadow: inset 0 0 0 1px rgb(23 137 94 / .3); } .dc-tick.is-off { opacity: .55; cursor: not-allowed; }
    .dc-note.is-plain { background: var(--soft); color: var(--muted); box-shadow: inset 0 0 0 1px var(--line); }
    .dc-mono-s { font-family: ui-monospace, Menlo, monospace; font-size: 12px; }
    .dc-muted { color: var(--muted); font-size: 12.5px; }
    .dc-dates { display: flex; gap: 1rem; } .dc-dates input, .dc-input { padding: .5rem .7rem; border-radius: .6rem; border: 0; box-shadow: inset 0 0 0 1px #cbd5e1; font: inherit; background: #fff; color: #0e2433; }
    .dc-input { flex: 1; min-width: 14rem; }
    .dc-drop { display: flex; flex-direction: column; align-items: center; justify-content: center; gap: .35rem; height: 160px; border-radius: 1rem; border: 2px dashed #cbd5e1; background: var(--soft); cursor: pointer; text-align: center; }
    .dc-drop:focus-within { outline: 3px solid #f6be00; } .dc-drop__icon { font-size: 26px; } .dc-drop small { color: var(--muted); font-size: 12.5px; }
    .dc-sr { position: absolute; width: 1px; height: 1px; opacity: 0; }
    .dc-table { border-radius: .75rem; box-shadow: inset 0 0 0 1px var(--line); overflow: hidden; }
    .dc-tr { display: grid; grid-template-columns: 1.1fr .7fr 1.5fr 1.4fr 1.3fr .7fr; gap: .5rem; align-items: center; padding: .55rem 1rem; border-top: 1px solid var(--line); font-size: 13px; }
    .dc-th { border-top: 0; background: var(--soft); font-size: 12px; font-weight: 700; color: var(--muted); }
    .dc-brow { display: grid; grid-template-columns: minmax(0, 1.3fr) minmax(0, 1fr) auto; }
    .dc-nowrap { flex-wrap: nowrap; }
    .dc-keep { display: flex; flex-direction: column; gap: .4rem; }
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
CONNECTOR_FILE_END_13

# ---------------------------------------------------------------- resources/views/filament/pages/storage.blade.php
mkdir -p 'resources/views/filament/pages'
cat > 'resources/views/filament/pages/storage.blade.php' <<'CONNECTOR_FILE_END_14'
<x-filament-panels::page>
    @include('filament.pages.partials.style')
    @php
        $h = fn ($b) => \App\Connector\Storage::human($b);
        $pct = fn ($a, $b) => $b ? max(2, min(100, round($a / $b * 100))) : 0;
        $used = $space['db'] + $space['backups'] + $space['archives'] + $space['logs'];
    @endphp
    <div class="dc">
        <div class="dc-grid dc-grid--4">
            <span class="dc-card"><small>Free on this server</small><b class="{{ $space['free'] !== null && $space['free'] < 2 * 1024 ** 3 ? 'is-bad' : '' }}">{{ $h($space['free']) }}</b>
                <span class="dc-bar"><span class="is-good" style="width: {{ $pct($space['free'] ?? 0, $space['total']) }}%"></span></span><small>of {{ $h($space['total']) }} disk · shared with their CMS</small></span>
            <span class="dc-card"><small>Connector database</small><b>{{ $h($space['db']) }}</b>
                <span class="dc-bar"><span class="{{ $space['db'] > 400 * 1024 ** 2 ? 'is-warn' : 'is-good' }}" style="width: {{ $pct($space['db'], 1024 ** 3) }}%"></span></span><small>events + audit log</small></span>
            <span class="dc-card"><small>Backups and archives</small><b>{{ $h($space['backups'] + $space['archives']) }}</b>
                <span class="dc-bar"><span class="is-blue" style="width: {{ $pct($space['backups'] + $space['archives'], 1024 ** 3) }}%"></span></span><small>{{ $backups->count() }} compressed backup(s) · archives not yet removed</small></span>
            <span class="dc-card"><small>Logs</small><b>{{ $h($space['logs']) }}</b>
                <span class="dc-bar"><span class="is-gray" style="width: {{ $pct($space['logs'], 100 * 1024 ** 2) }}%"></span></span><small>one file a day · {{ $keeps['keep_log_days']['opts'][$keeps['keep_log_days']['now']] ?? '' }} kept</small></span>
        </div>

        <div class="dc-tabs">
            @foreach (['arc' => 'Archive', 'open' => 'Open an archive file', 'back' => 'Backups'] as $k => $t)
                <button type="button" wire:click="setTab('{{ $k }}')" class="dc-tab {{ $tab === $k ? 'is-on' : '' }}">{{ $t }}</button>
            @endforeach
        </div>

        @if ($tab === 'arc')
            <div class="dc-two dc-two--wide">
                <section class="dc-box">
                    <b class="dc-h2">Archive old log lines</b>
                    <p class="dc-help">Only the connector's own log (events and audit lines). Their CMS, the box statuses the customer sees, is never touched.</p>
                    <span class="dc-step">1 · Which lines</span>
                    <div class="dc-grid dc-grid--4">
                        @foreach ($periods as $k => [$t, $d])
                            <button type="button" wire:click="setPeriod('{{ $k }}')" class="dc-choice {{ $period === $k ? 'is-on' : '' }}"><b>{{ $t }}</b><small>{{ $d }}</small></button>
                        @endforeach
                    </div>
                    @if ($period === 'pick')
                        <div class="dc-dates"><label>From <input type="date" wire:model.live="from"></label><label>To <input type="date" wire:model.live="to"></label></div>
                    @endif
                    @if ($preview)
                        <div class="dc-grid dc-grid--4">
                            <span class="dc-mini"><small>Period</small><b>{{ $rangeText }}</b></span>
                            <span class="dc-mini"><small>Events</small><b>{{ number_format($preview['events']) }}</b></span>
                            <span class="dc-mini"><small>Audit lines</small><b>{{ number_format($preview['audit']) }}</b></span>
                            <span class="dc-mini"><small>Archive file</small><b>≈ {{ $h($preview['zip']) }}</b></span>
                        </div>
                    @endif

                    <span class="dc-step">2 · Make the archive file</span>
                    <span class="dc-inline">
                        <button type="button" wire:click="makeArchive" wire:loading.attr="disabled" class="dc-btn2 {{ $madeArchive ? 'is-done' : 'is-dark' }}">
                            <span wire:loading.remove wire:target="makeArchive">{{ $madeArchive ? '✓ Archive file made' : 'Make the archive' }}</span><span wire:loading wire:target="makeArchive">Making…</span>
                        </button>
                        <small class="dc-help">.zip with the lines as a small SQLite file, the same as CSV for Excel, and checksums</small>
                    </span>

                    @if ($madeArchive && ! $madeArchive->rows_deleted_at)
                        <span class="dc-step">3 · Download it to your computer</span>
                        <span class="dc-file">
                            <span class="dc-file__icon">🗜</span>
                            <span class="dc-file__name"><b>{{ $madeArchive->file }}</b><small>{{ $h($madeArchive->size) }} · {{ number_format($madeArchive->events) }} events + {{ number_format($madeArchive->audit_lines) }} audit lines · sha256 {{ substr($madeArchive->sha256, 0, 12) }}…</small></span>
                            <button type="button" wire:click="download({{ $madeArchive->id }})" class="dc-btn2 {{ $madeArchive->downloaded_at ? 'is-done' : 'is-go' }}">{{ $madeArchive->downloaded_at ? '✓ Downloaded' : '⬇ Download' }}</button>
                        </span>

                        <span class="dc-step">4 · Delete these lines from the server</span>
                        <label class="dc-tick {{ $saved ? 'is-on' : '' }} {{ $madeArchive->downloaded_at ? '' : 'is-off' }}">
                            <input type="checkbox" wire:model.live="saved" @disabled(! $madeArchive->downloaded_at)>
                            <span>I have the file saved on my computer (or a drive). I know these lines leave the server.</span>
                        </label>
                        <span class="dc-inline">
                            <button type="button" wire:click="deleteRows({{ $madeArchive->id }})" wire:confirm="Delete {{ number_format($madeArchive->events) }} events and {{ number_format($madeArchive->audit_lines) }} audit lines from the server?" class="dc-btn2 {{ $madeArchive->downloaded_at && $saved ? 'is-red' : 'is-off' }}" @disabled(! $madeArchive->downloaded_at || ! $saved)>Delete {{ number_format($madeArchive->events) }} events and {{ number_format($madeArchive->audit_lines) }} audit lines</button>
                            <small class="dc-help">{{ ! $madeArchive->downloaded_at ? 'Download the file first.' : (! $saved ? 'Tick the box first.' : 'Their CMS is not touched.') }}</small>
                        </span>
                    @elseif ($madeArchive && $madeArchive->rows_deleted_at)
                        <span class="dc-note is-good">✓ Deleted from the server. One line was kept in the audit log: who, when, the period, how many lines, the file name and its checksum. The file stays here {{ \App\Connector\Archiver::KEEP_FILE_DAYS }} more days.</span>
                    @endif
                </section>

                <section class="dc-box">
                    <b class="dc-h2">Archives made</b>
                    @forelse ($archives as $a)
                        <div class="dc-line">
                            <span class="dc-line__top"><b>{{ $a->label() }}</b>
                                <span class="dc-pill {{ $a->rows_deleted_at ? 'is-saved' : '' }}">{{ $a->rows_deleted_at ? 'Deleted from server' : ($a->downloaded_at ? 'Downloaded' : 'Not downloaded yet') }}</span></span>
                            <small>Made {{ $a->created_at->setTimezone($tz)->format('M j, Y') }} by {{ $a->made_by }} · {{ number_format($a->events) }} events + {{ number_format($a->audit_lines) }} audit lines · {{ $h($a->size) }}</small>
                            <small class="dc-mono-s">sha256 {{ substr($a->sha256, 0, 16) }}…</small>
                            <span class="dc-inline">
                                @if (! $a->file_removed_at)
                                    <button type="button" wire:click="download({{ $a->id }})" class="dc-btn3">⬇ Download again</button>
                                    <button type="button" wire:click="openServer({{ $a->id }})" class="dc-btn3">Open</button>
                                    <small class="dc-help">{{ $a->rows_deleted_at ? 'File removed from the server '.$a->rows_deleted_at->addDays(\App\Connector\Archiver::KEEP_FILE_DAYS)->setTimezone($tz)->format('M j') : '' }}</small>
                                @else
                                    <small class="dc-help">File no longer on the server: use your copy.</small>
                                @endif
                            </span>
                        </div>
                    @empty
                        <span class="dc-note is-plain">No archives yet.</span>
                    @endforelse
                </section>
            </div>
        @endif

        @if ($tab === 'open')
            <section class="dc-box">
                <b class="dc-h2">Open an archive file (look only)</b>
                @if ($viewProblem)
                    <span class="dc-note is-warn">! {{ $viewProblem }}</span>
                @endif
                @if (! $viewDir)
                    <label class="dc-drop">
                        <input type="file" wire:model="upload" accept=".zip,application/zip" class="dc-sr">
                        <span class="dc-drop__icon">⇪</span>
                        <b wire:loading.remove wire:target="upload">Choose a connector-archive-….zip</b><b wire:loading wire:target="upload">Opening…</b>
                        <small>It is read here and shown below. Nothing goes back into the database: no space used.</small>
                    </label>
                    @error('upload')<span class="dc-note is-warn">! {{ $message }}</span>@enderror
                @else
                    <span class="dc-note is-good dc-inline">✓ <b>{{ $viewManifest['location_name'] ?? '' }} · {{ $viewManifest['from'] ?? '' }} – {{ $viewManifest['to'] ?? '' }}</b> · {{ number_format($viewManifest['audit_lines'] ?? 0) }} audit lines · {{ number_format($viewManifest['events'] ?? 0) }} events · made by {{ $viewManifest['made_by'] ?? '?' }} · checksums match (file not changed)
                        <button type="button" wire:click="closeView" class="dc-btn3" style="margin-left: auto">Close file</button></span>
                    <span class="dc-inline"><input type="search" wire:model.live.debounce.400ms="q" placeholder="Box, person, status…" class="dc-input" aria-label="Search in the archive"><button type="button" wire:click="csvView" class="dc-btn3">⬇ CSV of these</button><small class="dc-help">{{ number_format($viewTotal ?? 0) }} line(s)</small></span>
                    <div class="dc-table">
                        <div class="dc-tr dc-th"><span>Received</span><span>Box</span><span>Status (row)</span><span>Who (Dispatch side)</span><span>Check</span><span>Result</span></div>
                        @forelse ($viewRows ?? [] as $r)
                            <div class="dc-tr"><span class="dc-muted">{{ $r->created_at ? \Illuminate\Support\Carbon::parse($r->created_at, 'UTC')->setTimezone($tz)->format('M j, Y · g:i A') : '' }}</span><b class="dc-mono-s">{{ $r->invoice ?? '—' }}</b><span>{{ $r->status ?? $r->kind }}</span><span>{{ $r->who ?? '—' }}</span><span class="dc-muted">{{ $r->check }}@if ($r->message)<br>{{ $r->message }}@endif</span><span><span class="dc-pill is-{{ $r->result }}">{{ \App\Filament\Pages\AuditLogPage::RESULTS[$r->result] ?? $r->result }}</span></span></div>
                        @empty
                            <div class="dc-tr"><span class="dc-muted">Nothing matches.</span></div>
                        @endforelse
                    </div>
                    @if (($viewPages ?? 1) > 1)
                        <span class="dc-inline"><button type="button" wire:click="pageTo({{ $pageNo - 1 }})" class="dc-btn3" @disabled($pageNo <= 1)>← Newer</button><small class="dc-help">Page {{ $pageNo }} of {{ $viewPages }}</small><button type="button" wire:click="pageTo({{ $pageNo + 1 }})" class="dc-btn3" @disabled($pageNo >= $viewPages)>Older →</button></span>
                    @endif
                @endif
                <p class="dc-help">Also opens in Excel (the CSV inside the zip) or in the free "DB Browser for SQLite". Big files: raise upload_max_filesize in Plesk → PHP Settings if the upload stops.</p>
            </section>
        @endif

        @if ($tab === 'back')
            <div class="dc-two dc-two--wide">
                <section class="dc-box">
                    <b class="dc-h2">Daily backups (compressed)</b>
                    @forelse ($backups as $b)
                        <span class="dc-row dc-brow"><b class="dc-mono-s">{{ $b['name'] }}</b><span class="dc-muted">{{ $b['size'] }} · {{ $b['at'] }}</span>
                            <span class="dc-inline dc-nowrap"><button type="button" wire:click="downloadBackup('{{ $b['name'] }}')" class="dc-btn3">⬇</button><button type="button" wire:click="deleteBackup('{{ $b['name'] }}')" wire:confirm="Delete {{ $b['name'] }}?" class="dc-btn3 is-red-t">Delete</button></span></span>
                    @empty
                        <span class="dc-note is-plain">No backups yet. They are made every night (Plesk → Laravel Toolkit → Scheduled Tasks on).</span>
                    @endforelse
                </section>
                <section class="dc-box">
                    <b class="dc-h2">Keep</b>
                    @foreach ($keeps as $key => $k)
                        <span class="dc-keep"><b>{{ $k['title'] }}</b>
                            <span class="dc-inline">@foreach ($k['opts'] as $v => $t)<button type="button" wire:click="setKeep('{{ $key }}', '{{ $v }}')" class="dc-tab {{ $k['now'] === (string) $v ? 'is-on' : '' }}">{{ $t }}</button>@endforeach</span>
                            <small class="dc-help">{{ $k['help'] }}</small></span>
                    @endforeach
                    <span class="dc-note is-warn">Health warns when the server has less than 2 GB free, or the connector uses more than 1 GB.</span>
                </section>
            </div>
        @endif
    </div>
</x-filament-panels::page>
CONNECTOR_FILE_END_14

# ---------------------------------------------------------------- tests/Feature/ConnectorExtrasTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorExtrasTest.php' <<'CONNECTOR_FILE_END_15'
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
        $this->app->useStoragePath($tmpStorage = sys_get_temp_dir().'/conn-storage-'.uniqid()); // never the real backups
        $dir = storage_path('app/backups');
        File::ensureDirectoryExists($dir);
        foreach (range(1, 8) as $d) {
            touch($dir.'/connector-2020-01-0'.min($d, 9).'.sqlite');
        }

        try {
            $this->artisan('connector:backup')->expectsOutputToContain('Copied to storage/app/backups/connector-'.now()->format('Y-m-d').'.sqlite.gz')->assertSuccessful();
            $this->assertCount(7, File::glob($dir.'/connector-*.sqlite*'));
            $this->assertFileExists($dir.'/connector-'.now()->format('Y-m-d').'.sqlite.gz');
        } finally {
            config(['database.default' => 'sqlite']);
            DB::purge('backup_test');
            File::deleteDirectory($tmpStorage);
            @unlink($file);
        }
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
CONNECTOR_FILE_END_15

# ---------------------------------------------------------------- tests/Feature/ConnectorStorageTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorStorageTest.php' <<'CONNECTOR_FILE_END_16'
<?php

namespace Tests\Feature;

use App\Connector\Archiver;
use App\Connector\Settings;
use App\Filament\Pages\StoragePage;
use App\Models\Archive;
use App\Models\AuditLog;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\UploadedFile;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;
use ZipArchive;

class ConnectorStorageTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected User $user;

    protected string $storage;

    protected function setUp(): void
    {
        parent::setUp();
        // Its own storage folder: the project's real backups and archives are never touched.
        $this->storage = sys_get_temp_dir().'/conn-storage-'.uniqid();
        File::ensureDirectoryExists($this->storage.'/app');
        File::ensureDirectoryExists($this->storage.'/framework/cache');
        $this->app->useStoragePath($this->storage);
        Settings::flush();
        $this->setUpFakeCms();
        $this->installFake();
        $this->user = User::factory()->create(['email' => 'it@forex.test']);
        foreach ([400, 300, 100, 20] as $days) {
            $at = now()->subDays($days);
            DB::table('connector_events')->insert(['event_id' => "e$days", 'code' => 'ds.delivered', 'map_key' => 'ds.delivered', 'invoice' => "01$days", 'result' => 'saved', 'via' => 'push', 'payload' => '{"id":"e'.$days.'"}', 'created_at' => $at, 'updated_at' => $at]);
            DB::table('connector_audit_logs')->insert(['kind' => 'event', 'invoice' => "01$days", 'status' => 'Delivered #15', 'who' => "Driver $days", 'result' => 'saved', 'created_at' => $at]);
        }
    }

    protected function tearDown(): void
    {
        File::deleteDirectory($this->storage);
        parent::tearDown();
    }

    public function test_archive_download_then_delete_only_the_archived_lines(): void
    {
        $page = Livewire::actingAs($this->user)->test(StoragePage::class)->call('setPeriod', '6m')
            ->assertSee('Older than 6 months')->call('makeArchive');

        $a = Archive::query()->first();
        $this->assertSame([2, 2], [$a->events, $a->audit_lines]); // the 400- and 300-day-old lines
        $this->assertFileExists($a->path());

        // The zip: 4 files, checksums in the manifest.
        $zip = new ZipArchive;
        $zip->open($a->path());
        $this->assertSame(4, $zip->numFiles);
        $manifest = json_decode($zip->getFromName('manifest.json'), true);
        $zip->close();
        $this->assertSame('01', $manifest['location_code']);
        $this->assertArrayHasKey('archive.sqlite', $manifest['files']);

        // Cannot delete before downloading and ticking.
        $page->call('deleteRows', $a->id);
        $this->assertSame(4, DB::table('connector_events')->count());

        $page->call('download', $a->id)->assertFileDownloaded($a->file);
        $page->set('saved', true)->call('deleteRows', $a->id);

        $this->assertSame(['e100', 'e20'], DB::table('connector_events')->orderBy('id')->pluck('event_id')->all());
        $this->assertSame(0, DB::table('connector_audit_logs')->where('who', 'Driver 400')->count());
        $this->assertNotNull($a->fresh()->rows_deleted_at);
        $this->assertStringContainsString('Archived lines deleted from the server', AuditLog::query()->where('kind', 'archive')->latest('id')->value('message'));
        $this->assertSame(1, DB::connection('cms')->table('invoicestatuses')->count()); // their CMS untouched

        // The file leaves the server 7 days later.
        $this->travel(8)->days();
        Archiver::cleanup();
        $this->assertFileDoesNotExist($a->path());
        $this->assertNotNull($a->fresh()->file_removed_at);
    }

    public function test_open_an_archive_file_to_look_and_a_changed_file_is_refused(): void
    {
        [$from, $to] = Archiver::range('6m');
        $a = Archiver::make($from, $to, 'it@forex.test');
        $copy = sys_get_temp_dir().'/arc-'.uniqid().'.zip';
        copy($a->path(), $copy);

        $page = Livewire::actingAs($this->user)->test(StoragePage::class)->call('setTab', 'open')
            ->set('upload', UploadedFile::fake()->createWithContent('archive.zip', file_get_contents($copy)))
            ->assertSee('checksums match')->assertSee('Driver 300')->assertSee('2 line(s)');
        $page->set('q', 'Driver 400')->assertSee('1 line(s)')->assertDontSee('Driver 300');
        $page->call('closeView')->assertSee('Choose a connector-archive');

        // Change one file inside: refused.
        $zip = new ZipArchive;
        $zip->open($copy);
        $zip->addFromString('events.csv', "changed\n");
        $zip->close();
        Livewire::actingAs($this->user)->test(StoragePage::class)->call('setTab', 'open')
            ->set('upload', UploadedFile::fake()->createWithContent('archive.zip', file_get_contents($copy)))
            ->assertSee('was changed after the archive was made');
        @unlink($copy);
    }

    public function test_backups_are_compressed_and_keep_choices_are_saved(): void
    {
        $file = sys_get_temp_dir().'/conn-st-'.uniqid().'.sqlite';
        touch($file);
        config(['database.connections.st_test' => ['driver' => 'sqlite', 'database' => $file, 'prefix' => '']]);
        $this->artisan('migrate', ['--force' => true, '--database' => 'st_test']);
        config(['database.default' => 'st_test']);
        File::ensureDirectoryExists(storage_path('app/backups'));
        touch(storage_path('app/backups/connector-2020-01-01.sqlite')); // an old plain copy from before C6
        DB::table('connector_settings')->insert(['key' => 'keep_backups', 'value' => '3']);

        $name = 'connector-'.now()->format('Y-m-d').'.sqlite.gz';
        try {
            $this->artisan('connector:backup')->expectsOutputToContain('.sqlite.gz')->assertSuccessful();
            $this->assertFileExists(storage_path('app/backups/'.$name));
            $this->assertSame('SQLite format 3', substr(gzdecode(file_get_contents(storage_path('app/backups/'.$name))), 0, 15));
        } finally {
            config(['database.default' => 'sqlite']);
            DB::purge('st_test');
            @unlink($file);
        }

        Livewire::actingAs($this->user)->test(StoragePage::class)->call('setTab', 'back')->assertSee($name)
            ->call('setKeep', 'keep_audit_days', '365')->call('setKeep', 'keep_audit_days', '9999')
            ->call('downloadBackup', $name)->assertFileDownloaded($name)
            ->call('downloadBackup', '../../.env')->assertNoFileDownloaded()
            ->call('deleteBackup', $name);
        Settings::flush();
        $this->assertSame('365', Settings::get('keep_audit_days'));
        $this->assertFileDoesNotExist(storage_path('app/backups/'.$name));
    }

    public function test_page_shows_the_space(): void
    {
        $this->actingAs($this->user)->get('/admin/storage')->assertOk()
            ->assertSee('Free on this server')->assertSee('Connector database')->assertSee('Archive old log lines');
    }
}
CONNECTOR_FILE_END_16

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
git commit -qm "Connector C6: storage and archive, compressed backups, keep choices, daily logs" && ok "Committed ($(git rev-parse --short HEAD))"
echo "  Push to GitHub when ready:  git push"

printf '\n\033[1;32mDone.\033[0m Backup: %s\n' "$BACKUP"
echo "  Try it on this Mac:  php artisan serve  → http://127.0.0.1:8000/admin"
echo "  Commands:  php artisan connector:install | connector:grants | connector:check | connector:pair"
