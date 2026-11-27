<?php

namespace App\Providers;

use App\Connector\Settings;
use App\Models\AuditLog;
use Illuminate\Auth\Events\Failed;
use Illuminate\Auth\Events\Login;
use Illuminate\Cache\RateLimiting\Limit;
use Illuminate\Console\Scheduling\Schedule;
use Illuminate\Http\Middleware\TrustProxies;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\Event;
use Illuminate\Support\Facades\RateLimiter;
use Illuminate\Support\Facades\Route;
use Illuminate\Support\ServiceProvider;

/**
 * Wires the connector into Laravel: the CMS database connection, SQLite
 * settings, the API routes, limits, the schedule and the login log.
 */
class ConnectorServiceProvider extends ServiceProvider
{
    public function register(): void
    {
        // Second database: the consolidator's CMS (MySQL), from CMS_DB_* in .env.
        if (! config('database.connections.cms')) {
            config(['database.connections.cms' => config('connector.cms')]);
        }

        // The connector's own SQLite: WAL (reads and writes at the same time) and a wait instead of "database is locked".
        $sqlite = config('database.connections.sqlite');
        if (config('database.default') === 'sqlite' && is_array($sqlite) && ($sqlite['database'] ?? '') !== ':memory:') {
            config([
                'database.connections.sqlite.busy_timeout' => $sqlite['busy_timeout'] ?? 10000,
                'database.connections.sqlite.journal_mode' => $sqlite['journal_mode'] ?? 'wal',
                'database.connections.sqlite.synchronous' => $sqlite['synchronous'] ?? 'normal',
            ]);
        }
    }

    public function boot(): void
    {
        // One log file a day, kept N days (Storage and archive → Backups → Keep), unless .env asks otherwise.
        if (env('LOG_STACK', 'single') === 'single') {
            config([
                'logging.channels.stack.channels' => ['daily'],
                'logging.channels.daily.days' => (int) rescue(fn () => Settings::get('keep_log_days', '14'), 14, false),
            ]);
        }
        // Archive files can be bigger than Livewire's 12 MB default.
        config(['livewire.temporary_file_upload.rules' => ['required', 'file', 'max:512000']]);

        // Plesk: nginx in front of Apache/PHP on the same server.
        TrustProxies::at(['127.0.0.1', '::1']);

        RateLimiter::for('connector', fn (Request $r) => Limit::perMinute(240)->by((string) $r->ip()));
        RateLimiter::for('connector-pair', fn (Request $r) => Limit::perMinute(20)->by((string) $r->ip()));

        Route::prefix('api/v1')->middleware('api')->group(base_path('routes/connector.php'));
        Route::middleware('web')->group(base_path('routes/connector-web.php'));

        $this->callAfterResolving(Schedule::class, function (Schedule $schedule) {
            $schedule->command('connector:retry')->everyTenMinutes()->withoutOverlapping();
            $schedule->command('connector:hello')->hourly();
            $tz = rescue(fn () => Settings::cmsTimezone(), 'UTC', false); // their server's night
            $schedule->command('connector:backup')->dailyAt('02:50')->timezone($tz);
            $schedule->command('connector:housekeeping')->dailyAt('03:10')->timezone($tz)->withoutOverlapping();
            if (config('connector.mode') === 'pull') {
                $every = max(1, min(30, (int) config('connector.pull_every_minutes')));
                $schedule->command('connector:pull')->cron("*/$every * * * *")->withoutOverlapping();
            }
        });

        Event::listen(Login::class, fn (Login $e) => AuditLog::add('login', 'saved', [
            'who' => $e->user->email ?? null, 'message' => 'Signed in to the connector admin',
        ]));
        Event::listen(Failed::class, fn (Failed $e) => AuditLog::add('login', 'refused', [
            'who' => mb_substr((string) ($e->credentials['email'] ?? ''), 0, 100), 'message' => 'Wrong email or password',
        ]));
    }
}
