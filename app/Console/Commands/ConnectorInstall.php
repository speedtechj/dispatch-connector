<?php

namespace App\Console\Commands;

use App\Connector\Cms;
use App\Connector\Grants;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Models\AuditLog;
use App\Models\User;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\DB;
use Throwable;

use function Laravel\Prompts\confirm;
use function Laravel\Prompts\password;
use function Laravel\Prompts\select;
use function Laravel\Prompts\text;

/**
 * php artisan connector:install — run once on the consolidator's server
 * (again any time to check, or to change the location code / CMS user).
 */
class ConnectorInstall extends Command
{
    protected $signature = 'connector:install
        {--location= : Their location code (from their locationcodes table)}
        {--cms-user-email= : Email of the "Dispatch System" user they made in their CMS admin}
        {--ph-branch= : Branch id of their Philippines statuses (usually 2)}
        {--cms-timezone= : Time zone of their CMS app (America/Edmonton, America/Toronto, ...)}';

    protected $description = 'Set up the Dispatch connector: checks the CMS database and gives the pairing code';

    public function handle(): int
    {
        $this->newLine();
        $this->line('  <options=bold>Dispatch connector '.config('connector.version').' · install</>');
        $this->newLine();

        // 0 · own SQLite
        try {
            DB::connection()->getPdo();
            if (DB::connection()->getDriverName() === 'sqlite') {
                $mode = DB::connection()->selectOne('pragma journal_mode')->journal_mode ?? '?';
                $this->ok('Own database (SQLite)', basename((string) config('database.connections.sqlite.database'))." · journal $mode");
            } else {
                $this->ok('Own database', DB::connection()->getDriverName());
            }
        } catch (Throwable $e) {
            return $this->bad('Own database', $e->getMessage().' — run: php artisan migrate');
        }

        // 1 · CMS connection
        $cfg = config('database.connections.cms');
        if (blank($cfg['database'] ?? null) || blank($cfg['username'] ?? null)) {
            return $this->bad('Check the CMS database', 'CMS_DB_DATABASE / CMS_DB_USERNAME / CMS_DB_PASSWORD are empty in .env');
        }
        if ($problem = Cms::problem()) {
            return $this->bad('Check the CMS database', $problem);
        }
        $this->ok('Check the CMS database', "connected as {$cfg['username']} · ".(Cms::isMysql() ? 'MySQL ' : '').Cms::version()." · {$cfg['database']}");

        // 2 · tables
        if ($missing = Cms::missingTables()) {
            return $this->bad('Check the tables it needs', 'missing: '.implode(', ', $missing).' (is this the right database?)');
        }
        $this->ok('Check the tables it needs', implode(', ', Cms::NEEDS).(Cms::hasActivityLog() ? ', activity_log' : ' (no activity_log: their own audit is skipped)'));

        // 3 · permissions
        $g = Cms::grants();
        if ($g->missing()) {
            $this->bad('Check what this user may do', 'missing: '.implode(', ', $g->missing()));
            $this->guide();

            return self::FAILURE;
        }
        $this->ok('Check what this user may do', $g->summary());
        foreach ($g->extra() as $extra) {
            $this->warn("     ! more than needed: $extra (php artisan connector:grants shows the safe setup)");
        }

        // 4 · location code
        $codes = Cms::locationCodes();
        if (! $codes) {
            return $this->bad('Location code', 'their locationcodes table is empty');
        }
        $code = $this->option('location') ?? (count($codes) === 1 && $this->option('no-interaction') ? array_key_first($codes) : null);
        if ($code === null) {
            $code = select(
                label: 'Which location code is this consolidator? (the same as in Dispatch System → Consolidators)',
                options: collect($codes)->mapWithKeys(fn ($place, $c) => [$c => "$c · $place"])->all(),
                default: Settings::locationCode() ?? array_key_first($codes),
            );
        }
        if (! array_key_exists($code, $codes)) {
            return $this->bad('Location code', "\"$code\" is not in their locationcodes (".implode(', ', array_keys($codes)).')');
        }
        Settings::set('location_code', $code);
        Settings::set('location_name', $codes[$code]);
        $this->ok('Location code', "$code · {$codes[$code]} (events with another code are refused)");

        // 5 · the "Dispatch System" user of the CMS
        $email = $this->option('cms-user-email');
        $user = null;
        while (! $user) {
            $email ??= text(
                label: 'Email of the "Dispatch System" user they made in their CMS admin',
                hint: 'Their staff make this user once (like a staff account). It is shown as the one who updated.',
                default: (string) Settings::get('cms_user_email'),
                required: true,
            );
            $user = Cms::userByEmail($email);
            if (! $user) {
                if ($this->option('no-interaction')) {
                    return $this->bad('Pick the "Dispatch System" user of the CMS', "no CMS user with email $email");
                }
                $this->warn("     No user with $email in their CMS. Ask them to make it first, then type it again.");
                $email = null;
            }
        }
        Settings::set('cms_user_id', $user->id);
        Settings::set('cms_user_name', Cms::userName($user));
        Settings::set('cms_user_email', $user->email);
        $this->ok('Pick the "Dispatch System" user of the CMS', "#{$user->id} ".Cms::userName($user).($user->is_active ? '' : ' (turned off in their CMS)'));

        // 6 · statuses
        $branches = Cms::db()->table('trackstatuses')->selectRaw('branch_id, count(*) as n')->groupBy('branch_id')->pluck('n', 'branch_id')->all();
        $ph = $this->option('ph-branch') ?? (count($branches) > 1 && ! $this->option('no-interaction')
            ? select(
                label: 'Which branch are the Philippines statuses? (the other is abroad/customs, left to them)',
                options: collect($branches)->mapWithKeys(fn ($n, $b) => [$b => "branch $b · $n statuses · e.g. ".Cms::db()->table('trackstatuses')->where('branch_id', $b)->orderBy('id')->value('description')])->all(),
                default: (string) Settings::phBranchId(),
            ) : Settings::phBranchId());
        Settings::set('ph_branch_id', (int) $ph);
        $active = Cms::db()->table('trackstatuses')->where('branch_id', (int) $ph)->where('is_active', 1)->count();
        $this->ok('Read their statuses', "$active active, branch $ph (Philippines) · the other branch is left to them");

        $tz = $this->option('cms-timezone') ?? ($this->option('no-interaction') ? Settings::cmsTimezone() : text(
            label: 'Time zone of their CMS app (for created_at)',
            default: Settings::cmsTimezone(),
            hint: 'Calgary/Edmonton: America/Edmonton · Montreal: America/Toronto',
        ));
        if (! in_array($tz, timezone_identifiers_list(), true)) {
            return $this->bad('Time zone', "\"$tz\" is not a time zone name");
        }
        Settings::set('cms_timezone', $tz);
        $this->ok('Time zone', "created_at in $tz · date of the scan in ".config('connector.event_timezone'));

        // 7 · admin of this connector
        if (! User::query()->exists()) {
            if ($this->option('no-interaction')) {
                $this->warn('     No admin user yet: php artisan make:filament-user');
            } else {
                $this->line('  Admin login for this connector (/admin):');
                $name = text('Name', required: true);
                $mail = text('Email', required: true, validate: fn ($v) => filter_var($v, FILTER_VALIDATE_EMAIL) ? null : 'Type an email');
                $pass = password('Password (at least 12 letters)', required: true, validate: fn ($v) => strlen($v) >= 12 ? null : 'At least 12 letters');
                User::query()->create(['name' => $name, 'email' => $mail, 'password' => $pass]);
                $this->ok('Admin user', $mail);
            }
        } else {
            $this->ok('Admin user', User::query()->count().' admin(s) already');
        }

        AuditLog::add('install', 'saved', ['message' => "Installed: location $code, CMS user #{$user->id}, branch $ph", 'ip' => null]);

        // 8 · pairing code
        if ($this->option('no-interaction') || confirm('Make the pairing code now?', true)) {
            $pin = PairingCode::make('install');
            $this->ok('Pairing code (10 min, once)', "<options=bold>$pin</>  → type it in Dispatch System → Settings → Consolidator connections");
        }

        $this->newLine();
        $this->line('  <fg=green;options=bold>✓ Installed.</> Open '.rtrim((string) config('app.url'), '/').'/admin · mode: '.config('connector.mode'));

        return self::SUCCESS;
    }

    protected function ok(string $step, string $detail): void
    {
        $this->line("  <fg=green>✓</> <options=bold>$step</>");
        $this->line("     <fg=gray>$detail</>");
    }

    protected function bad(string $step, string $detail): int
    {
        $this->line("  <fg=red>✗</> <options=bold>$step</>");
        $this->line("     <fg=red>$detail</>");

        return self::FAILURE;
    }

    protected function guide(): void
    {
        $this->newLine();
        $this->line('  Their IT runs this once as the MySQL admin (Plesk: SSH, then <options=bold>plesk db</>):');
        $this->newLine();
        foreach (explode("\n", Grants::guide((string) config('database.connections.cms.database'), Grants::suggestedUser((string) config('database.connections.cms.username')))) as $l) {
            $this->line("    $l");
        }
        $this->newLine();
    }
}
