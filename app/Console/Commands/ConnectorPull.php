<?php

namespace App\Console\Commands;

use App\Connector\EventProcessor;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Models\ConnectorEvent;
use App\Models\Pairing;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\Http;
use RuntimeException;
use Throwable;

/**
 * Pull mode (CONNECTOR_MODE=pull): asks Dispatch System for new events, writes
 * them, then sends the results back. Runs every few minutes (schedule).
 *
 *   GET  {DISPATCH_URL}/api/connector/v1/events?after=CURSOR&limit=100
 *   POST {DISPATCH_URL}/api/connector/v1/results  {results: [...]}
 * Both signed with the secret (X-Connector-Key / -Time / -Signature); the
 * answer of Dispatch System is signed too and checked here.
 */
class ConnectorPull extends Command
{
    protected $signature = 'connector:pull {--pages=10}';

    protected $description = 'Pull mode: get new events from Dispatch System and send back the results';

    public function handle(): int
    {
        if (config('connector.mode') !== 'pull') {
            $this->line('Mode is push (CONNECTOR_MODE in .env): nothing to pull.');

            return self::SUCCESS;
        }
        $pairing = Pairing::current();
        if (! $pairing) {
            $this->warn('Not paired with Dispatch System yet.');

            return self::FAILURE;
        }
        $base = rtrim($pairing->dispatch_url ?: config('connector.dispatch_url'), '/');

        try {
            $got = 0;
            for ($page = 0; $page < (int) $this->option('pages'); $page++) {
                $url = $base.'/api/connector/v1/events?'.http_build_query(['after' => Settings::get('pull_cursor', ''), 'limit' => 100]);
                $data = $this->signed($pairing, 'GET', $url, '');
                $events = $data['events'] ?? [];
                foreach (is_array($events) ? $events : [] as $e) {
                    EventProcessor::receive($e, 'pull', 'pull · signature ✓');
                    $got++;
                }
                if (filled($data['cursor'] ?? null)) {
                    Settings::set('pull_cursor', (string) $data['cursor']);
                }
                if (empty($data['more'])) {
                    break;
                }
            }

            $sent = $this->sendResults($pairing, $base);
            Settings::set('last_contact_at', now()->toIso8601String());
            Settings::forget('last_pull_error');
            $pairing->forceFill(['last_used_at' => now()])->save();
            $this->line("Pulled $got event(s), sent $sent result(s).");

            return self::SUCCESS;
        } catch (Throwable $e) {
            Settings::set('last_pull_error', mb_substr(now()->format('M j g:i A').': '.$e->getMessage(), 0, 240));
            $this->error($e->getMessage());

            return self::FAILURE;
        }
    }

    protected function sendResults(Pairing $pairing, string $base): int
    {
        $sent = 0;
        do {
            $batch = ConnectorEvent::query()->whereNull('reported_at')->orderBy('id')->limit(200)->get();
            if ($batch->isEmpty()) {
                break;
            }
            $body = json_encode(['results' => $batch->map->toResult()->values()], JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
            $this->signed($pairing, 'POST', $base.'/api/connector/v1/results', $body);
            ConnectorEvent::query()->whereKey($batch->modelKeys())->update(['reported_at' => now()]);
            $sent += $batch->count();
        } while ($batch->count() === 200);

        return $sent;
    }

    protected function signed(Pairing $pairing, string $method, string $url, string $body): array
    {
        $headers = Signature::headers($pairing->key_id, $pairing->secret, $method, $url, $body);
        $req = Http::withHeaders($headers)->timeout(30);
        $res = $method === 'GET' ? $req->get($url) : $req->withBody($body, 'application/json')->post($url);

        if (! $res->successful()) {
            throw new RuntimeException("Dispatch System answered HTTP {$res->status()} for $method ".parse_url($url, PHP_URL_PATH));
        }
        // The answer must be signed by Dispatch System with the same secret.
        $time = (int) $res->header(Signature::TIME);
        if (abs(time() - $time) > config('connector.time_window_seconds')
            || ! Signature::valid($pairing->secret, $res->header(Signature::SIGN), $time, 'RESPONSE', (string) parse_url($url, PHP_URL_PATH), $res->body())) {
            throw new RuntimeException('The answer from Dispatch System has no valid signature (ignored)');
        }

        return $res->json() ?? [];
    }
}
