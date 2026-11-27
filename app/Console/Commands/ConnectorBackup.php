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
