<?php

namespace App\Connector;

use App\Models\Setting;
use Illuminate\Support\Facades\Schema;

/**
 * The connector's remembered values and the switches shown in Settings.
 */
class Settings
{
    /** The switches in the admin (key => [title, help, default]). Same order as the screen. */
    public const SWITCHES = [
        'skip_same_day' => [
            'Skip a status the box already has today',
            'If their staff also typed it, no double row (shown in the log).',
            true,
        ],
        'write_activity' => [
            'Also write to activity_log',
            'So their own audit shows who updated, like their staff.',
            true,
        ],
        'ip_lock' => [
            "Only accept Dispatch System's IP",
            'Extra lock on top of the token and the signature. The IPs are in .env (DISPATCH_ALLOWED_IPS).',
            true,
        ],
        'share_staff_names' => [
            'Share staff names with Dispatch System',
            'On: Dispatch System\'s tracking panel shows who updated each status (their staff user\'s name). Off: it shows only "their staff".',
            true,
        ],
        'allow_create' => [
            'Let Dispatch System add new statuses',
            'Off: their staff add new statuses in their CMS and map them. On: added automatically (branch Philippines, active). Needs INSERT on trackstatuses.',
            false,
        ],
        'allow_delete' => [
            'Remove its own wrong row when Dispatch System undoes a status',
            'On: the customer sees only the right status, no "correction" line. Only rows this connector added, never their staff\'s. Needs DELETE on invoicestatuses; without it, a plain row with the right status is added instead.',
            true,
        ],
    ];

    protected const DEFAULTS = [
        'ph_branch_id' => '2',
        'cms_timezone' => 'America/Edmonton',
    ];

    protected static array $cache = [];

    public static function get(string $key, mixed $default = null): ?string
    {
        if (! array_key_exists($key, static::$cache)) {
            static::$cache[$key] = Schema::hasTable('connector_settings')
                ? Setting::query()->whereKey($key)->value('value')
                : null;
        }

        return static::$cache[$key] ?? $default ?? (static::DEFAULTS[$key] ?? null);
    }

    public static function set(string $key, mixed $value): void
    {
        $value = is_bool($value) ? ($value ? '1' : '0') : ($value === null ? null : (string) $value);
        Setting::query()->updateOrCreate(['key' => $key], ['value' => $value]);
        static::$cache[$key] = $value;
    }

    public static function forget(string ...$keys): void
    {
        Setting::query()->whereIn('key', $keys)->delete();
        foreach ($keys as $k) {
            unset(static::$cache[$k]);
        }
    }

    public static function on(string $switch): bool
    {
        $v = static::get($switch);

        return $v === null ? (bool) (static::SWITCHES[$switch][2] ?? false) : $v === '1';
    }

    public static function flush(): void
    {
        static::$cache = [];
    }

    public static function locationCode(): ?string
    {
        return static::get('location_code');
    }

    public static function cmsUserId(): ?int
    {
        $id = static::get('cms_user_id');

        return $id === null ? null : (int) $id;
    }

    public static function phBranchId(): int
    {
        return (int) static::get('ph_branch_id');
    }

    public static function cmsTimezone(): string
    {
        return static::get('cms_timezone');
    }
}
