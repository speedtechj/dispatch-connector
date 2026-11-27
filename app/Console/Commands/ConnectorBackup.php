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
