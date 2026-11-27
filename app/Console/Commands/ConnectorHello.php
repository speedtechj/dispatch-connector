<?php

namespace App\Console\Commands;

use App\Connector\DispatchClient;
use App\Connector\Settings;
use Illuminate\Console\Command;
use Throwable;

/**
 * Asks Dispatch System (every hour) which connector version it expects and
 * what it offers (for example AI Explain). Health shows when an update is needed.
 */
class ConnectorHello extends Command
{
    protected $signature = 'connector:hello';

    protected $description = 'Ask Dispatch System which version it expects and what it offers';

    public function handle(): int
    {
        $client = DispatchClient::make();
        if (! $client) {
            $this->line('Not paired yet.');

            return self::SUCCESS;
        }

        try {
            $res = $client->call('GET', '/api/connector/v1/hello', null, 20);
            Settings::set('dispatch_features', json_encode((array) ($res['features'] ?? [])));
            Settings::set('dispatch_latest_version', (string) ($res['latest_version'] ?? ''));
            Settings::set('dispatch_min_version', (string) ($res['min_version'] ?? ''));
            Settings::set('dispatch_hello_at', now()->toIso8601String());
            $this->line('Dispatch System: latest '.($res['latest_version'] ?? '?').', features: '.implode(', ', array_keys(array_filter((array) ($res['features'] ?? [])))));
        } catch (Throwable $e) {
            if ($e->getCode() === 404) { // an older Dispatch System: nothing extra
                Settings::set('dispatch_features', '{}');
                Settings::set('dispatch_hello_at', now()->toIso8601String());
                $this->line('Dispatch System has no hello yet (nothing extra offered).');

                return self::SUCCESS;
            }
            $this->warn($e->getMessage());

            return self::FAILURE;
        }

        return self::SUCCESS;
    }
}
