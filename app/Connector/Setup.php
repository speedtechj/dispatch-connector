<?php

namespace App\Connector;

use App\Models\AuditLog;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Str;
use Throwable;

/**
 * The browser setup (/setup): opened only with a one-time link from
 * `php artisan connector:setup-link` (or Admin → Settings → Run setup again),
 * locked again when finished.
 */
class Setup
{
    public const LINK_MINUTES = 30;

    public const SESSION = 'connector_setup_until';

    public const STEPS = [
        1 => ['Admin login', 'You, for /admin'],
        2 => ['CMS database', 'Their database, tested'],
        3 => ['Permissions', 'Checked for you'],
        4 => ['Consolidator', 'Code, user, branch'],
        5 => ['Connect to Dispatch', 'Pairing code'],
        6 => ['Done', 'Locked, running'],
    ];

    public static function makeLink(string $base, string $by): string
    {
        $token = Str::random(40);
        Settings::set('setup_token_hash', hash('sha256', $token));
        Settings::set('setup_token_expires', now()->addMinutes(static::LINK_MINUTES)->toIso8601String());
        AuditLog::add('install', 'saved', ['who' => $by, 'message' => 'Setup link made (valid '.static::LINK_MINUTES.' min, once)', 'ip' => null]);

        return rtrim($base, '/').'/setup/'.$token;
    }

    /** Uses the one-time token. True when it was valid (it cannot be used again). */
    public static function redeem(string $token): bool
    {
        $hash = Settings::get('setup_token_hash');
        $until = Settings::get('setup_token_expires');
        if (! $hash || ! $until || Carbon::parse($until)->isPast() || ! hash_equals($hash, hash('sha256', $token))) {
            return false;
        }
        Settings::forget('setup_token_hash', 'setup_token_expires');

        return true;
    }

    /** What is done, step by step (the wizard opens at the first step not done). */
    public static function status(): array
    {
        $cmsOk = false;
        $grantsOk = false;
        try {
            $cmsOk = filled(config('database.connections.cms.database')) && Cms::problem() === null && ! Cms::missingTables();
            $grantsOk = $cmsOk && ! Cms::grants()->missing();
        } catch (Throwable) {
            // shown on the step itself
        }

        return [
            1 => User::query()->exists(),
            2 => $cmsOk,
            3 => $grantsOk,
            4 => (bool) (Settings::locationCode() && Settings::cmsUserId()),
            5 => (bool) Pairing::current(),
            6 => (bool) Settings::get('setup_done_at'),
        ];
    }

    public static function firstOpen(array $status): int
    {
        foreach ($status as $n => $ok) {
            if (! $ok) {
                return $n;
            }
        }

        return 6;
    }

    /**
     * Tries a CMS connection with what was typed. Returns [null, info] when it works,
     * else [reason, null]. Nothing is saved here.
     */
    public static function tryCms(array $in): array
    {
        $cfg = array_merge(config('connector.cms'), array_filter([
            'host' => $in['host'] ?? null, 'port' => $in['port'] ?? null, 'database' => $in['database'] ?? null,
            'username' => $in['username'] ?? null, 'password' => $in['password'] ?? null,
        ], fn ($v) => $v !== null && $v !== ''));
        $cfg['driver'] = config('database.connections.cms.driver', 'mysql');
        config(['database.connections.cms_try' => $cfg]);
        DB::purge('cms_try');

        try {
            $db = DB::connection('cms_try');
            $db->getPdo();
            $missing = array_values(array_filter(Cms::NEEDS, fn ($t) => ! $db->getSchemaBuilder()->hasTable($t)));
            if ($missing) {
                return ['Connected, but these tables are missing: '.implode(', ', $missing).'. Is it the right database?', null];
            }
            $version = in_array($db->getDriverName(), ['mysql', 'mariadb'], true) ? 'MySQL '.$db->selectOne('select version() as v')->v : $db->getDriverName();

            return [null, $version.' · '.$db->table('trackstatuses')->count().' statuses · newest status row #'.number_format((int) $db->table('invoicestatuses')->max('id'))];
        } catch (Throwable $e) {
            $msg = $e->getMessage();
            if (filled($cfg['password'] ?? null)) {
                $msg = str_replace((string) $cfg['password'], '••••', $msg);
            }

            return [mb_substr(preg_replace('/\s*\(Connection: .*$/s', '', $msg), 0, 240), null];
        } finally {
            DB::purge('cms_try');
        }
    }

    /** Saves the CMS login in .env and uses it at once. */
    public static function saveCms(array $in): void
    {
        $pairs = [
            'CMS_DB_HOST' => $in['host'], 'CMS_DB_PORT' => $in['port'] ?: '3306',
            'CMS_DB_DATABASE' => $in['database'], 'CMS_DB_USERNAME' => $in['username'],
        ];
        if (filled($in['password'] ?? null)) {
            $pairs['CMS_DB_PASSWORD'] = $in['password'];
        }
        EnvFile::set($pairs);

        config([
            'database.connections.cms.host' => $in['host'], 'database.connections.cms.port' => $pairs['CMS_DB_PORT'],
            'database.connections.cms.database' => $in['database'], 'database.connections.cms.username' => $in['username'],
        ]);
        if (filled($in['password'] ?? null)) {
            config(['database.connections.cms.password' => $in['password']]);
        }
        DB::purge('cms');
    }
}
