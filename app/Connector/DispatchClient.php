<?php

namespace App\Connector;

use App\Models\Pairing;
use Illuminate\Support\Facades\Http;
use RuntimeException;

/**
 * Calls Dispatch System from this connector (pull mode, hello, explain).
 * Signed with the pairing secret; Dispatch System's answer must be signed too.
 */
class DispatchClient
{
    public function __construct(protected Pairing $pairing) {}

    public static function make(): ?self
    {
        $p = Pairing::current();

        return $p ? new self($p) : null;
    }

    public function base(): string
    {
        return rtrim($this->pairing->dispatch_url ?: (string) config('connector.dispatch_url'), '/');
    }

    /**
     * @return array<mixed> the JSON answer
     *
     * @throws RuntimeException when it fails, is not signed, or Dispatch System does not have it (code 404)
     */
    public function call(string $method, string $path, ?array $data = null, int $timeout = 30): array
    {
        $url = $this->base().$path;
        $body = $data === null ? '' : json_encode($data, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
        $req = Http::withHeaders(Signature::headers($this->pairing->key_id, $this->pairing->secret, $method, $url, $body))->timeout($timeout);
        $res = $method === 'GET' ? $req->get($url) : $req->withBody($body, 'application/json')->post($url);

        if ($res->status() === 404) {
            throw new RuntimeException('Dispatch System does not have this yet', 404);
        }
        if (! $res->successful()) {
            throw new RuntimeException("Dispatch System answered HTTP {$res->status()} for $method ".parse_url($url, PHP_URL_PATH));
        }
        $time = (int) $res->header(Signature::TIME);
        if (abs(time() - $time) > config('connector.time_window_seconds')
            || ! Signature::valid($this->pairing->secret, $res->header(Signature::SIGN), $time, 'RESPONSE', (string) parse_url($url, PHP_URL_PATH), $res->body())) {
            throw new RuntimeException('The answer from Dispatch System has no valid signature (ignored)');
        }

        return $res->json() ?? [];
    }
}
