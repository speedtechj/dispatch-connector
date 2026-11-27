<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;
use LogicException;

/**
 * Read-only history. Lines are only added, never changed or deleted.
 */
class AuditLog extends Model
{
    public const UPDATED_AT = null;

    protected $table = 'connector_audit_logs';

    protected $fillable = ['kind', 'event_id', 'invoice', 'status', 'who', 'check', 'result', 'message', 'ip', 'created_at'];

    protected function casts(): array
    {
        return ['created_at' => 'datetime'];
    }

    public static function add(string $kind, string $result, array $fields = []): self
    {
        foreach (['status', 'who', 'check', 'message'] as $f) {
            if (isset($fields[$f])) {
                $fields[$f] = mb_substr((string) $fields[$f], 0, 250);
            }
        }

        return static::create(['kind' => $kind, 'result' => $result, 'ip' => $fields['ip'] ?? request()?->ip()] + $fields);
    }

    protected static function booted(): void
    {
        static::updating(fn () => throw new LogicException('The audit log is read only.'));
        static::deleting(fn () => throw new LogicException('The audit log is read only.'));
    }
}
