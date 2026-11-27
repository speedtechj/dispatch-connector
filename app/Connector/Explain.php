<?php

namespace App\Connector;

use App\Models\AuditLog;
use Illuminate\Support\Facades\Cache;
use Throwable;

/**
 * "✨ Explain": the connector asks Dispatch System, Dispatch System asks the AI
 * (its own key, its own limits). No AI key on this server. Only the warning or
 * the log line is sent: box number, status, codes, times. No names or addresses.
 */
class Explain
{
    public static function available(): bool
    {
        return (bool) (static::features()['explain'] ?? false);
    }

    public static function features(): array
    {
        return json_decode((string) Settings::get('dispatch_features', '{}'), true) ?: [];
    }

    /** @return array{ok: bool, text: string} */
    public static function ask(string $topic, string $text): array
    {
        $text = mb_substr(trim($text), 0, 1500);
        $key = 'connector:explain:'.sha1($topic.'|'.$text);
        if ($hit = Cache::get($key)) {
            return ['ok' => true, 'text' => $hit];
        }
        $client = DispatchClient::make();
        if (! $client) {
            return ['ok' => false, 'text' => 'Not paired with Dispatch System yet.'];
        }

        try {
            $res = $client->call('POST', '/api/connector/v1/explain', [
                'topic' => $topic, 'text' => $text,
                'version' => config('connector.version'), 'location_code' => Settings::locationCode(),
            ], 40);
        } catch (Throwable $e) {
            return ['ok' => false, 'text' => $e->getCode() === 404
                ? 'AI Explain is not on in Dispatch System yet.'
                : 'Could not get an answer: '.mb_substr($e->getMessage(), 0, 200)];
        }

        $answer = trim(mb_substr((string) ($res['answer'] ?? ''), 0, 2500));
        if ($answer === '') {
            return ['ok' => false, 'text' => (string) ($res['message'] ?? 'Dispatch System gave no answer (limit reached or AI off).')];
        }
        Cache::put($key, $answer, now()->addDay());
        AuditLog::add('explain', 'saved', ['who' => auth()->user()?->email, 'message' => 'AI explain: '.mb_substr($text, 0, 120)]);

        return ['ok' => true, 'text' => $answer];
    }
}
