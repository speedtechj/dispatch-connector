<?php

namespace App\Console\Commands;

use App\Connector\EnvFile;
use App\Connector\Setup;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Str;

/**
 * The only command needed on their server (Plesk → Laravel Toolkit → Artisan).
 * Makes .env, the key and the SQLite the first time, updates the tables,
 * then gives a one-time link to the setup wizard.
 */
class ConnectorSetupLink extends Command
{
    protected $signature = 'connector:setup-link {--url= : The connector address, e.g. https://connector.forexcalgary.ca}';

    protected $description = 'Prepare the connector and give a one-time link (30 min) to the setup wizard in the browser';

    public function handle(): int
    {
        $env = base_path('.env');
        if (! is_file($env)) {
            copy(base_path('.env.example'), $env);
            EnvFile::set(['APP_ENV' => 'production', 'APP_DEBUG' => 'false']);
            $this->line('  ✓ .env made from .env.example (production, no debug)');
        }
        if (blank(EnvFile::get('APP_KEY'))) {
            EnvFile::set(['APP_KEY' => 'base64:'.base64_encode(random_bytes(32))]);
            $this->line('  ✓ App key made');
        }
        $sqlite = database_path('database.sqlite');
        if (config('database.default') === 'sqlite' && ! is_file($sqlite) && blank(env('DB_DATABASE'))) {
            touch($sqlite);
            $this->line('  ✓ Own database made: database/database.sqlite');
        }
        Artisan::call('migrate', ['--force' => true]);
        $this->line('  ✓ Own database tables up to date');

        $url = (string) ($this->option('url') ?: config('app.url'));
        $local = $url === '' || Str::contains($url, ['localhost', '127.0.0.1']) && ! $this->option('url');
        $link = Setup::makeLink($local ? 'https://YOUR-CONNECTOR-ADDRESS' : $url, 'terminal');

        $this->newLine();
        $this->line('  Open this link in the browser (valid '.Setup::LINK_MINUTES.' minutes, works once):');
        $this->newLine();
        $this->line("  <options=bold>$link</>");
        if ($local) {
            $this->newLine();
            $this->line('  Put your connector address in place of https://YOUR-CONNECTOR-ADDRESS,');
            $this->line('  or run again with: php artisan connector:setup-link --url=https://connector.example.com');
        }

        return self::SUCCESS;
    }
}
