<?php

namespace App\Connector;

/**
 * The signature on every request between Dispatch System and the connector.
 *
 *   X-Connector-Time:      unix seconds
 *   X-Connector-Signature: sha256=HMAC_SHA256(secret, time \n METHOD \n /path?query \n sha256(body))
 *
 * Push (Dispatch → connector): Authorization: Bearer <token> + the two headers.
 * Pull (connector → Dispatch):  X-Connector-Key: <key id> + the two headers
 * (the connector keeps only a hash of the token, so it signs with the secret).
 */
class Signature
{
    public const TIME = 'X-Connector-Time';

    public const SIGN = 'X-Connector-Signature';

    public const KEY = 'X-Connector-Key';

    public static function make(string $secret, int $time, string $method, string $path, string $body): string
    {
        $path = '/'.ltrim($path, '/');
        $base = $time."\n".strtoupper($method)."\n".$path."\n".hash('sha256', $body);

        return 'sha256='.hash_hmac('sha256', $base, $secret);
    }

    public static function valid(string $secret, ?string $given, int $time, string $method, string $path, string $body): bool
    {
        return is_string($given) && hash_equals(static::make($secret, $time, $method, $path, $body), $given);
    }

    /** Headers for a request we send (pull mode). */
    public static function headers(string $keyId, string $secret, string $method, string $url, string $body): array
    {
        $time = time();
        $query = parse_url($url, PHP_URL_QUERY);
        $path = (parse_url($url, PHP_URL_PATH) ?: '/').($query ? '?'.$query : '');

        return [
            static::KEY => $keyId,
            static::TIME => (string) $time,
            static::SIGN => static::make($secret, $time, $method, $path, $body),
            'Accept' => 'application/json',
        ];
    }
}
