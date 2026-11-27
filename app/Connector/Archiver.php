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
