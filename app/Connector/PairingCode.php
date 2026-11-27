<?php

namespace App\Connector;

use App\Models\AuditLog;
use App\Models\Pairing;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Str;

/**
 * The pairing code: 6 letters (K7Q-29M), valid 10 minutes, works once.
 * Typed in Dispatch System → Settings → Consolidator connections, which then
 * calls POST /api/v1/pair and gets the token and the secret (only that once).
 */
class PairingCode
{
    public const MINUTES = 10;

    public const MAX_WRONG = 5;

    protected const LETTERS = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; // no 0/O, 1/I

    public static function make(string $by = 'terminal'): string
    {
        $raw = '';
        for ($i = 0; $i < 6; $i++) {
            $raw .= static::LETTERS[random_int(0, strlen(static::LETTERS) - 1)];
        }
        Settings::set('pairing_code_hash', hash('sha256', $raw));
        Settings::set('pairing_code_expires', now()->addMinutes(static::MINUTES)->toIso8601String());
        Settings::set('pairing_code_wrong', 0);
        AuditLog::add('pairing', 'saved', ['who' => $by, 'message' => 'New pairing code made, valid '.static::MINUTES.' min']);

        return substr($raw, 0, 3).'-'.substr($raw, 3);
    }

    public static function expiresAt(): ?Carbon
    {
        $at = Settings::get('pairing_code_expires');

        return $at && Settings::get('pairing_code_hash') ? Carbon::parse($at) : null;
    }

    /** Checks the code and makes a new link. Returns [token, secret, pairing] or null. */
    public static function redeem(string $code, ?string $dispatchUrl, ?string $dispatchName, ?string $ip): ?array
    {
        $hash = Settings::get('pairing_code_hash');
        $expires = static::expiresAt();
        $clean = strtoupper(preg_replace('/[^A-Za-z0-9]/', '', $code));

        if (! $hash || ! $expires || $expires->isPast()) {
            AuditLog::add('pairing', 'refused', ['message' => 'Pairing refused: no valid code (make a new one)', 'ip' => $ip]);

            return null;
        }
        if (! hash_equals($hash, hash('sha256', $clean))) {
            $wrong = (int) Settings::get('pairing_code_wrong', 0) + 1;
            Settings::set('pairing_code_wrong', $wrong);
            if ($wrong >= static::MAX_WRONG) {
                Settings::forget('pairing_code_hash', 'pairing_code_expires');
            }
            AuditLog::add('pairing', 'refused', ['message' => "Pairing refused: wrong code ($wrong of ".static::MAX_WRONG.')', 'ip' => $ip]);

            return null;
        }

        $token = 'dsc_'.Str::random(48);
        $secret = Str::random(64);

        $pairing = DB::transaction(function () use ($token, $secret, $dispatchUrl, $dispatchName, $ip) {
            Pairing::query()->whereNull('revoked_at')->update(['revoked_at' => now()]);
            Settings::forget('pairing_code_hash', 'pairing_code_expires', 'pairing_code_wrong');

            return Pairing::query()->create([
                'key_id' => 'dsk_'.Str::lower(Str::random(24)),
                'token_hash' => Pairing::hashToken($token),
                'secret' => $secret,
                'dispatch_url' => $dispatchUrl ? mb_substr($dispatchUrl, 0, 250) : config('connector.dispatch_url'),
                'dispatch_name' => $dispatchName ? mb_substr($dispatchName, 0, 250) : 'Dispatch System',
                'paired_ip' => $ip,
            ]);
        });

        AuditLog::add('pairing', 'saved', ['message' => 'Paired with '.($pairing->dispatch_url ?: 'Dispatch System'), 'ip' => $ip]);

        return [$token, $secret, $pairing];
    }

    public static function revoke(string $by): int
    {
        $n = Pairing::query()->whereNull('revoked_at')->update(['revoked_at' => now()]);
        AuditLog::add('pairing', 'saved', ['who' => $by, 'message' => 'Pairing revoked: Dispatch System can no longer send']);

        return $n;
    }
}
