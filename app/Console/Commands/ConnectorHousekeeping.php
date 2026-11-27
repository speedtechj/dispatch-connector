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
