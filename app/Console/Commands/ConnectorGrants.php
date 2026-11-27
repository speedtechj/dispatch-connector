<?php

namespace App\Console\Commands;

use App\Connector\Grants;
use Illuminate\Console\Command;

class ConnectorGrants extends Command
{
    protected $signature = 'connector:grants {--user= : MySQL user name (default: CMS_DB_USERNAME or dispatch_connector)} {--host=localhost}';

    protected $description = 'Show the MySQL commands for the limited CMS user (run once as the MySQL admin)';

    public function handle(): int
    {
        $db = (string) config('database.connections.cms.database') ?: 'THEIR_CMS_DATABASE';
        $user = $this->option('user') ?: Grants::suggestedUser((string) config('database.connections.cms.username'));

        $this->line('  On their server: SSH, then <options=bold>plesk db</> (opens MySQL as the admin), then paste:');
        $this->newLine();
        foreach (explode("\n", Grants::guide($db, $user, (string) $this->option('host'))) as $l) {
            $this->line("    $l");
        }
        $this->newLine();
        $this->line('  Then put the same user and password in .env (CMS_DB_USERNAME, CMS_DB_PASSWORD) and run: php artisan connector:install');

        return self::SUCCESS;
    }
}
