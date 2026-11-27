<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Builder;
use Illuminate\Database\Eloquent\Model;

/**
 * The link with Dispatch System: a token (stored as a hash) and a signing
 * secret (stored encrypted with APP_KEY). Made by the pairing code.
 */
class Pairing extends Model
{
    protected $table = 'connector_pairings';

    protected $fillable = ['key_id', 'token_hash', 'secret', 'dispatch_url', 'dispatch_name', 'paired_ip', 'last_used_at', 'revoked_at'];

    protected $hidden = ['token_hash', 'secret'];

    protected function casts(): array
    {
        return ['secret' => 'encrypted', 'last_used_at' => 'datetime', 'revoked_at' => 'datetime'];
    }

    public function scopeActive(Builder $q): Builder
    {
        return $q->whereNull('revoked_at');
    }

    public static function current(): ?self
    {
        return static::active()->latest('id')->first();
    }

    public static function hashToken(string $token): string
    {
        return hash('sha256', $token);
    }

    public static function findByToken(?string $token): ?self
    {
        if (! is_string($token) || ! str_starts_with($token, 'dsc_') || strlen($token) > 120) {
            return null;
        }

        return static::active()->where('token_hash', static::hashToken($token))->first();
    }
}
