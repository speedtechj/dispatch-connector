<?php

namespace App\Console\Commands;

use App\Connector\PairingCode;
use Illuminate\Console\Command;

class ConnectorPair extends Command
{
    protected $signature = 'connector:pair {--revoke : Stop the current link instead}';

    protected $description = 'Make a new pairing code (10 minutes, once) or revoke the link with Dispatch System';

    public function handle(): int
    {
        if ($this->option('revoke')) {
            PairingCode::revoke('terminal');
            $this->info('Revoked. Dispatch System can no longer send until you pair again.');

            return self::SUCCESS;
        }
        $this->line('  Pairing code: <options=bold>'.PairingCode::make('terminal').'</>  (valid '.PairingCode::MINUTES.' min, works once)');
        $this->line('  Type it in Dispatch System → Settings → Consolidator connections.');

        return self::SUCCESS;
    }
}
