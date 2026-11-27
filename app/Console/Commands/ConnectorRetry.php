<?php

namespace App\Console\Commands;

use App\Connector\EventProcessor;
use App\Models\ConnectorEvent;
use Illuminate\Console\Command;

/**
 * Tries again the events that waited: box not in the CMS yet, no mapping yet,
 * or a database error. Runs every 10 minutes (schedule); gives up after 7 days.
 */
class ConnectorRetry extends Command
{
    protected $signature = 'connector:retry {--limit=300}';

    protected $description = 'Try again the events that are waiting (not found, needs mapping, failed)';

    public function handle(): int
    {
        $n = 0;
        $saved = 0;
        ConnectorEvent::query()
            ->whereIn('result', ConnectorEvent::WAITING)
            ->where('created_at', '>=', now()->subDays(7))
            ->where('attempts', '<', 200)
            ->orderBy('id')->limit((int) $this->option('limit'))
            ->each(function (ConnectorEvent $ev) use (&$n, &$saved) {
                $n++;
                $saved += EventProcessor::run($ev, 'retry')->result === 'saved' ? 1 : 0;
            });

        $this->line("Tried $n waiting event(s), $saved saved.");

        return self::SUCCESS;
    }
}
