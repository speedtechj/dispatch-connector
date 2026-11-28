<?php

namespace App\Connector;

use App\Models\ConnectorEvent;
use App\Models\Mapping;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Support\Carbon;
use Throwable;

/**
 * How the connector is doing: for the Health page, connector:check and GET /api/v1/health.
 */
class Health
{
    public static function report(bool $withCms = true): array
    {
        $pairing = Pairing::current();
        $last = Settings::get('last_contact_at') ? Carbon::parse(Settings::get('last_contact_at')) : null;

        $cmsProblem = $withCms ? Cms::problem() : null;
        $grants = null;
        $missingTables = [];
        if ($withCms && ! $cmsProblem) {
            $missingTables = Cms::missingTables();
            try {
                $grants = Cms::grants();
            } catch (Throwable $e) {
                $cmsProblem = 'Cannot read the permissions: '.Cms::clean($e->getMessage());
            }
        }

        $online = $pairing && $last && $last->gt(now()->subMinutes(max(15, config('connector.pull_every_minutes') * 3)));

        $warnings = [];
        if (! Settings::locationCode()) {
            $warnings[] = 'No location code yet: run php artisan connector:install';
        }
        if (! Settings::cmsUserId()) {
            $warnings[] = 'The "Dispatch System" user of the CMS is not set: run php artisan connector:install';
        }
        if (! $pairing) {
            $warnings[] = 'Not paired with Dispatch System yet (Pairing and tokens → New pairing code)';
        }
        if ($cmsProblem) {
            $warnings[] = 'CMS database: '.$cmsProblem;
        }
        if ($missingTables) {
            $warnings[] = 'Missing tables in the CMS: '.implode(', ', $missingTables);
        }
        if ($grants && $grants->missing()) {
            $warnings[] = 'The MySQL user needs: '.implode(', ', $grants->missing()).' (php artisan connector:grants)';
        }
        if ($grants && $grants->extra()) {
            $warnings[] = 'The MySQL user may do more than needed: '.implode(', ', array_slice($grants->extra(), 0, 6));
        }
        if ($grants && $grants->checked() && Settings::on('allow_delete') && ! $grants->can('DELETE', 'invoicestatuses')) {
            $warnings[] = 'No DELETE on invoicestatuses: an undone status adds a row with the right status instead of removing the wrong one (php artisan connector:grants)';
        }
        $host = (string) parse_url((string) config('app.url'), PHP_URL_HOST);
        if (config('app.debug') && $host !== '' && ! preg_match('/(\.test|localhost|127\.0\.0\.1)$/', $host)) {
            $warnings[] = 'APP_DEBUG is on in .env: set APP_DEBUG=false on a live server (errors could show details)';
        }
        if (! Settings::get('setup_done_at') && User::query()->exists() && ! Settings::locationCode()) {
            $warnings[] = 'Setup is not finished: php artisan connector:setup-link';
        }
        $min = (string) Settings::get('dispatch_min_version');
        $latest = (string) Settings::get('dispatch_latest_version');
        if ($min !== '' && version_compare(config('connector.version'), $min, '<')) {
            $warnings[] = "Update needed: Dispatch System expects connector $min or newer (this is ".config('connector.version').'). Deploy the latest code in Plesk.';
        } elseif ($latest !== '' && version_compare(config('connector.version'), $latest, '<')) {
            $warnings[] = "A newer connector is out ($latest). Deploy it in Plesk when you can.";
        }
        $space = Storage::report();
        if ($space['free'] !== null && $space['free'] < 2 * 1024 ** 3) {
            $warnings[] = 'Less than 2 GB free on this server ('.Storage::human($space['free']).' left). Storage and archive shows what to remove.';
        }
        $used = $space['db'] + $space['backups'] + $space['archives'] + $space['logs'];
        if ($used > 1024 ** 3) {
            $warnings[] = 'The connector uses '.Storage::human($used).'. Archive old log lines (Storage and archive) to free space.';
        }
        $backup = Settings::get('last_backup_at');
        if (config('database.default') === 'sqlite' && (! $backup || Carbon::parse($backup)->lt(now()->subDays(2))) && Settings::get('setup_done_at')) {
            $warnings[] = 'No backup of the connector database in 2 days: is Scheduled Tasks on in Plesk (Laravel Toolkit)?';
        }
        if (Settings::on('ip_lock') && ! config('connector.allowed_ips')) {
            $warnings[] = "\"Only accept Dispatch System's IP\" is on, but DISPATCH_ALLOWED_IPS in .env is empty (no IP lock yet)";
        }
        if (config('connector.mode') === 'pull' && Settings::get('last_pull_error')) {
            $warnings[] = 'Last pull failed: '.Settings::get('last_pull_error');
        }

        $waiting = ConnectorEvent::query()->whereIn('result', ConnectorEvent::WAITING)
            ->selectRaw('result, count(*) as n')->groupBy('result')->pluck('n', 'result')->map(fn ($n) => (int) $n)->all();

        return [
            'ok' => ! $cmsProblem && ! $missingTables && (! $grants || ! $grants->missing()) && Settings::locationCode() && Settings::cmsUserId(),
            'online' => (bool) $online,
            'status' => ! $pairing ? 'Not paired' : ($online ? 'Online' : ($last ? 'No contact for '.$last->diffForHumans(null, true) : 'Waiting for Dispatch System')),
            'version' => config('connector.version'),
            'features' => ['track' => true, 'explain' => true, 'add_statuses' => true],
            'can_add_statuses' => $grants ? $grants->can('INSERT', 'trackstatuses') : null,
            'mode' => config('connector.mode') === 'pull' ? 'pull' : 'push',
            'mode_text' => config('connector.mode') === 'pull' ? 'Pull (every '.config('connector.pull_every_minutes').' min)' : 'Push (HTTPS)',
            'location' => ['code' => Settings::locationCode(), 'name' => Settings::get('location_name')],
            'cms' => [
                'ok' => $withCms ? ! $cmsProblem : null,
                'problem' => $cmsProblem,
                'database' => config('database.connections.cms.database'),
                'user' => config('database.connections.cms.username'),
                'dispatch_user' => Settings::get('cms_user_name'),
                'permissions' => $grants?->summary(),
            ],
            'paired' => $pairing ? [
                'with' => $pairing->dispatch_url, 'since' => $pairing->created_at?->toIso8601String(),
                'last_used' => $pairing->last_used_at?->toIso8601String(),
            ] : null,
            'rows_today' => ConnectorEvent::query()->where('result', 'saved')->where('written_at', '>=', now()->startOfDay())->count(),
            'last_received' => $last?->toIso8601String(),
            'last_received_text' => $last ? $last->diffForHumans() : 'never',
            'mapping_rows' => Mapping::query()->count(),
            'waiting' => $waiting,
            'last_backup' => $backup ? Carbon::parse($backup)->diffForHumans().' · '.number_format(((int) Settings::get('last_backup_size')) / 1024).' KB' : 'not yet',
            'explain' => Explain::available(),
            'speed_ms' => ($avg = ConnectorEvent::query()->whereNotNull('took_ms')->latest('id')->limit(200)->pluck('took_ms')->avg()) === null ? null : round($avg, 1),
            'warnings' => $warnings,
            'time' => now()->toIso8601String(),
        ];
    }
}
