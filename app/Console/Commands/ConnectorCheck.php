<?php

namespace App\Console\Commands;

use App\Connector\Health;
use Illuminate\Console\Command;

class ConnectorCheck extends Command
{
    protected $signature = 'connector:check';

    protected $description = 'Show how the connector is doing (the same as the Health page)';

    public function handle(): int
    {
        $h = Health::report();
        $this->table(['', ''], [
            ['Status', $h['status']],
            ['Mode', $h['mode_text']],
            ['Version', $h['version']],
            ['Location code', trim(($h['location']['code'] ?? '—').' · '.($h['location']['name'] ?? ''), ' ·')],
            ['CMS database', ($h['cms']['ok'] ? '✓ ' : '✗ ').$h['cms']['database'].' as '.$h['cms']['user']],
            ['Permissions', $h['cms']['permissions'] ?? '—'],
            ['"Dispatch System" user', $h['cms']['dispatch_user'] ?? '—'],
            ['Rows added today', $h['rows_today']],
            ['Last received', $h['last_received_text']],
            ['Waiting', collect($h['waiting'])->map(fn ($n, $k) => "$k $n")->implode(', ') ?: 'none'],
        ]);
        foreach ($h['warnings'] as $w) {
            $this->warn("  ! $w");
        }

        return $h['ok'] ? self::SUCCESS : self::FAILURE;
    }
}
