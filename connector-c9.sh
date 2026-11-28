#!/usr/bin/env bash
# ------------------------------------------------------------------
# Dispatch connector — Connector C9 · add standard statuses
# Writes only the connector's own files; composer.json is not touched.
#
#   cd ~/Sites/dispatch-connector
#   bash ~/Downloads/connector-c9.sh
# ------------------------------------------------------------------
set -euo pipefail

ok()   { printf '\033[32m✓\033[0m %s\n' "$1"; }
step() { printf '\n\033[1;33m▶ %s\033[0m\n' "$1"; }
fail() { printf '\033[31m✗ %s\033[0m\n' "$1"; exit 1; }

[ -f artisan ] || fail "Run this inside the dispatch-connector folder (the one with 'artisan')."
grep -q '"filament/filament"' composer.json || fail "Filament is not in this project. Run connector-setup.sh first."
[ -f app/Providers/Filament/AdminPanelProvider.php ] || fail "No Filament panel yet. Run connector-setup.sh first."

STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="../dispatch-connector-backup-$STAMP.tar.gz"
step "1/5 Backup to $BACKUP"
tar -czf "$BACKUP" --exclude=vendor --exclude=node_modules --exclude=storage/logs .
ok "Backup made"

step "2/5 Writing 8 files"

# ---------------------------------------------------------------- app/Connector/Cms.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Cms.php' <<'CONNECTOR_FILE_END_0'
<?php

namespace App\Connector;

use Illuminate\Database\Connection;
use Illuminate\Support\Facades\DB;
use Throwable;

/**
 * The consolidator's CMS database (connection "cms"). The connector only reads,
 * and adds rows to invoicestatuses (and activity_log). It never changes their tables.
 */
class Cms
{
    /** Tables the connector reads. activity_log is optional. */
    public const NEEDS = ['invoicestatuses', 'trackstatuses', 'bookings', 'receiveraddresses', 'users', 'locationcodes'];

    public static function db(): Connection
    {
        return DB::connection('cms');
    }

    /** null when fine, else the reason it cannot connect. */
    public static function problem(): ?string
    {
        try {
            static::db()->getPdo();

            return null;
        } catch (Throwable $e) {
            return static::clean($e->getMessage());
        }
    }

    public static function isMysql(): bool
    {
        return static::db()->getDriverName() === 'mysql' || static::db()->getDriverName() === 'mariadb';
    }

    public static function version(): string
    {
        try {
            return static::isMysql() ? (string) static::db()->selectOne('select version() as v')->v : static::db()->getDriverName();
        } catch (Throwable) {
            return '?';
        }
    }

    public static function hasTable(string $table): bool
    {
        try {
            return static::db()->getSchemaBuilder()->hasTable($table);
        } catch (Throwable) {
            return false;
        }
    }

    /** @return list<string> tables from NEEDS that are not there */
    public static function missingTables(): array
    {
        return array_values(array_filter(static::NEEDS, fn ($t) => ! static::hasTable($t)));
    }

    public static function hasActivityLog(): bool
    {
        return static::hasTable('activity_log');
    }

    // ───────────────────────── statuses

    /** All their statuses (both branches). */
    public static function statuses(): array
    {
        return static::db()->table('trackstatuses')
            ->orderBy('branch_id')->orderBy('id')
            ->get(['id', 'branch_id', 'is_broker', 'code', 'description', 'is_active'])
            ->map(fn ($s) => [
                'id' => (int) $s->id, 'branch_id' => (int) $s->branch_id, 'is_broker' => (bool) $s->is_broker,
                'code' => $s->code, 'description' => $s->description, 'is_active' => (bool) $s->is_active,
            ])->all();
    }

    public static function status(int $id): ?object
    {
        return static::db()->table('trackstatuses')->where('id', $id)->first();
    }

    /** A usable status (Philippines branch and active) whose code is the key. */
    public static function statusByCode(string $key): ?object
    {
        return static::db()->table('trackstatuses')
            ->where('code', $key)->where('branch_id', Settings::phBranchId())->where('is_active', 1)
            ->orderBy('id')->first();
    }

    public static function createStatus(?string $key, string $label, int $userId): int
    {
        $now = static::now();

        return (int) static::db()->table('trackstatuses')->insertGetId([
            'branch_id' => Settings::phBranchId(), 'is_broker' => 0, 'is_edit' => 0, 'user_id' => $userId,
            'code' => $key, 'description' => mb_substr($label, 0, 191), 'is_active' => 1,
            'created_at' => $now, 'updated_at' => $now,
        ]);
    }

    public static function statusLabel(?int $id): string
    {
        if (! $id) {
            return '—';
        }
        $s = static::status($id);

        return $s ? $s->description.' #'.$id : '#'.$id;
    }

    // ───────────────────────── boxes

    /**
     * The newest status row of a box, found by their invoice number (generated
     * or manual). Dispatch System may drop the leading zero, so 110457 also finds 0110457.
     */
    public static function latestRow(string $invoice): ?object
    {
        foreach (static::invoiceForms($invoice) as $no) {
            $row = static::db()->table('invoicestatuses')
                ->where(fn ($q) => $q->where('generated_invoice', $no)->orWhere('manual_invoice', $no))
                ->orderByDesc('id')->first();
            if ($row) {
                return $row;
            }
        }

        return null;
    }

    /** A row of this box with this status on this day (any row, not only the newest). */
    public static function sameStatusOn(object $base, int $trackstatusId, string $date): ?object
    {
        return static::db()->table('invoicestatuses')
            ->where('booking_id', $base->booking_id)
            ->where('generated_invoice', $base->generated_invoice)
            ->where('trackstatus_id', $trackstatusId)
            ->whereDate('date_update', $date)
            ->orderByDesc('id')->first();
    }

    /** A box with no status row yet: from bookings (+ receiver address). */
    public static function bookingBase(string $invoice): ?object
    {
        foreach (static::invoiceForms($invoice) as $no) {
            $b = static::db()->table('bookings')
                ->where(fn ($q) => $q->where('booking_invoice', $no)->orWhere('manual_invoice', $no))
                ->whereNull('deleted_at')->orderByDesc('id')->first();
            if (! $b) {
                continue;
            }
            $addr = static::db()->table('receiveraddresses')->where('id', $b->receiveraddress_id)->first();
            if (! $addr) {
                return null;
            }

            return (object) [
                'generated_invoice' => $b->booking_invoice, 'manual_invoice' => $b->manual_invoice,
                'provincephil_id' => $addr->provincephil_id, 'cityphil_id' => $addr->cityphil_id,
                'booking_id' => $b->id, 'batch_id' => $b->batch_id, 'receiver_id' => $b->receiver_id,
                'sender_id' => $b->sender_id, 'boxtype_id' => $b->boxtype_id, 'waybill' => null,
                'trackstatus_id' => null, 'date_update' => null, 'user_id' => null,
            ];
        }

        return null;
    }

    /** @return list<string> */
    public static function invoiceForms(string $invoice): array
    {
        $no = trim($invoice);
        $forms = [$no];
        if (ctype_digit($no) && strlen($no) < 7) {
            $forms[] = str_pad($no, 7, '0', STR_PAD_LEFT);
        }
        if (ctype_digit($no) && strlen($no) > 1 && $no[0] === '0') {
            $forms[] = ltrim($no, '0');
        }

        return array_values(array_unique($forms));
    }

    /** Adds one status row, copied from the box's base row. Returns the new row id. */
    public static function addRow(object $base, int $trackstatusId, string $date, ?string $remarks, ?string $location, int $userId): int
    {
        $now = static::now();

        return (int) static::db()->table('invoicestatuses')->insertGetId([
            'generated_invoice' => $base->generated_invoice,
            'manual_invoice' => $base->manual_invoice,
            'trackstatus_id' => $trackstatusId,
            'provincephil_id' => $base->provincephil_id,
            'cityphil_id' => $base->cityphil_id,
            'booking_id' => $base->booking_id,
            'batch_id' => $base->batch_id,
            'user_id' => $userId,
            'receiver_id' => $base->receiver_id,
            'sender_id' => $base->sender_id,
            'boxtype_id' => $base->boxtype_id,
            'date_update' => $date,
            'remarks' => $remarks,
            'location' => $location === null ? null : mb_substr($location, 0, 191),
            'waybill' => $base->waybill ?? null,
            'created_at' => $now,
            'updated_at' => $now,
        ]);
    }

    /** Deletes a row only if the connector added it (same id and our user). */
    public static function deleteOwnRow(int $rowId, int $userId): bool
    {
        return static::db()->table('invoicestatuses')->where('id', $rowId)->where('user_id', $userId)->delete() === 1;
    }

    public static function addActivity(int $rowId, int $userId, string $description, array $properties, string $event = 'created', ?string $subjectType = null): void
    {
        $now = static::now();
        static::db()->table('activity_log')->insert([
            'log_name' => config('connector.activity.log_name'),
            'description' => mb_substr($description, 0, 1000),
            'subject_type' => $subjectType ?? config('connector.activity.subject_type'),
            'event' => $event,
            'subject_id' => $rowId,
            'causer_type' => config('connector.activity.causer_type'),
            'causer_id' => $userId,
            'properties' => json_encode($properties, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES),
            'batch_uuid' => null,
            'created_at' => $now,
            'updated_at' => $now,
        ]);
    }

    // ───────────────────────── people and places

    public static function userByEmail(string $email): ?object
    {
        return static::db()->table('users')->where('email', trim($email))->first(['id', 'first_name', 'last_name', 'email', 'is_active']);
    }

    public static function userName(object $u): string
    {
        return trim(($u->first_name ?? '').' '.($u->last_name ?? '')) ?: ('#'.$u->id);
    }

    /** @return array<string,string> code => place */
    public static function locationCodes(): array
    {
        return static::db()->table('locationcodes')->orderBy('code')->pluck('location', 'code')->map(fn ($v) => (string) $v)->all();
    }

    // ───────────────────────── permissions of the MySQL user

    /** The lines of SHOW GRANTS for the connector's MySQL user (empty when not MySQL). */
    public static function grantLines(): array
    {
        if (! static::isMysql()) {
            return [];
        }

        return array_map(fn ($r) => (string) array_values((array) $r)[0], static::db()->select('SHOW GRANTS FOR CURRENT_USER()'));
    }

    public static function grants(): Grants
    {
        return new Grants(static::grantLines(), (string) config('database.connections.cms.database'), static::isMysql());
    }

    // ───────────────────────── helpers

    /** Time for created_at, in the CMS app's time zone (their Laravel app.timezone). */
    public static function now(): string
    {
        return now(Settings::cmsTimezone())->format('Y-m-d H:i:s');
    }

    public static function clean(string $message): string
    {
        $password = (string) config('database.connections.cms.password');
        if ($password !== '') {
            $message = str_replace($password, '••••', $message);
        }

        return mb_substr(preg_replace('/\s*\(Connection: .*$/s', '', $message), 0, 240);
    }
}
CONNECTOR_FILE_END_0

# ---------------------------------------------------------------- app/Connector/Grants.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Grants.php' <<'CONNECTOR_FILE_END_1'
<?php

namespace App\Connector;

/**
 * Reads SHOW GRANTS and answers "may this user do X on table Y?".
 * Also lists what is more than the connector needs (so their IT can remove it).
 */
class Grants
{
    /** @var list<array{privs: list<string>, db: string, table: string}> */
    protected array $rules = [];

    public function __construct(protected array $lines, protected string $database, protected bool $checked = true)
    {
        foreach ($lines as $line) {
            if (! preg_match('/^GRANT\s+(.+?)\s+ON\s+(?:TABLE\s+)?(\S+)\s+TO\s/i', $line, $m)) {
                continue; // GRANT role TO user, PROXY, ...
            }
            $privs = array_map(
                fn ($p) => strtoupper(trim(preg_replace('/\(.*?\)/', '', $p))),
                preg_split('/,(?![^(]*\))/', $m[1])
            );
            [$db, $table] = array_pad(explode('.', str_replace('`', '', $m[2]), 2), 2, '*');
            $this->rules[] = ['privs' => $privs, 'db' => $db, 'table' => $table];
        }
    }

    /** false when the database is not MySQL (tests, SQLite): nothing to check. */
    public function checked(): bool
    {
        return $this->checked;
    }

    public function can(string $priv, string $table): bool
    {
        if (! $this->checked) {
            return true;
        }
        foreach ($this->rules as $r) {
            $dbOk = $r['db'] === '*' || $this->same($r['db'], $this->database);
            $tableOk = $r['table'] === '*' || strcasecmp($r['table'], $table) === 0;
            if ($dbOk && $tableOk && (in_array(strtoupper($priv), $r['privs'], true) || in_array('ALL PRIVILEGES', $r['privs'], true) || in_array('ALL', $r['privs'], true))) {
                return true;
            }
        }

        return false;
    }

    /** @return list<string> what is missing to work */
    public function missing(): array
    {
        $out = [];
        foreach (Cms::NEEDS as $t) {
            if (! $this->can('SELECT', $t)) {
                $out[] = "SELECT on $t";
            }
        }
        if (! $this->can('INSERT', 'invoicestatuses')) {
            $out[] = 'INSERT on invoicestatuses';
        }

        return $out;
    }

    /**
     * @return list<string> rights that are more than needed (UPDATE, DELETE, DROP...).
     *                      DELETE on invoicestatuses and INSERT on trackstatuses are fine when their switches are on.
     */
    public function extra(): array
    {
        if (! $this->checked) {
            return [];
        }
        $out = [];
        foreach ($this->rules as $r) {
            if ($r['db'] !== '*' && ! $this->same($r['db'], $this->database)) {
                continue;
            }
            $where = ($r['db'] === '*' ? 'all databases' : $r['db']).($r['table'] === '*' ? '' : '.'.$r['table']);
            foreach ($r['privs'] as $p) {
                if (in_array($p, ['USAGE', 'SELECT'], true)) {
                    continue;
                }
                if ($p === 'INSERT' && in_array($r['table'], ['invoicestatuses', 'activity_log'], true)) {
                    continue;
                }
                if ($p === 'INSERT' && $r['table'] === 'trackstatuses') { // "Add our standard statuses" (C9) and the allow_create switch
                    continue;
                }
                if ($p === 'DELETE' && $r['table'] === 'invoicestatuses' && Settings::on('allow_delete')) {
                    continue;
                }
                $out[] = "$p on $where";
            }
        }

        return array_values(array_unique($out));
    }

    /** One line for the screen: "SELECT (6 tables) · INSERT invoicestatuses, activity_log · no UPDATE, no DELETE". */
    public function summary(): string
    {
        if (! $this->checked) {
            return 'not MySQL: permissions not checked';
        }
        $sel = count(array_filter(Cms::NEEDS, fn ($t) => $this->can('SELECT', $t)));
        $ins = array_values(array_filter(['invoicestatuses', 'activity_log', 'trackstatuses'], fn ($t) => $this->can('INSERT', $t)));
        $parts = ["SELECT ($sel tables)", 'INSERT '.($ins ? implode(', ', $ins) : 'none')];
        $parts[] = $this->can('UPDATE', 'invoicestatuses') ? 'UPDATE allowed (not needed)' : 'no UPDATE';
        $parts[] = $this->can('DELETE', 'invoicestatuses') ? 'DELETE allowed' : 'no DELETE';

        return implode(' · ', $parts);
    }

    protected function same(string $pattern, string $db): bool
    {
        // In GRANT ... ON `cms\_calgary`.*, "\_" is a plain underscore, "_" any one letter, "%" anything.
        $re = '';
        for ($i = 0, $n = strlen($pattern); $i < $n; $i++) {
            $c = $pattern[$i];
            if ($c === '\\' && $i + 1 < $n) {
                $re .= preg_quote($pattern[++$i], '/');
            } elseif ($c === '%') {
                $re .= '.*';
            } elseif ($c === '_') {
                $re .= '.';
            } else {
                $re .= preg_quote($c, '/');
            }
        }

        return preg_match('/^'.$re.'$/i', $db) === 1;
    }

    /** The name for the limited user: never root or an admin name from a test .env. */
    public static function suggestedUser(string $current): string
    {
        $current = trim($current);

        return $current === '' || in_array(strtolower($current), ['root', 'admin', 'admin_cms'], true) ? 'dispatch_connector' : $current;
    }

    /** The commands their IT runs once as the MySQL admin (Plesk: plesk db). */
    public static function guide(string $database, string $user = 'dispatch_connector', string $host = 'localhost'): string
    {
        $db = '`'.str_replace('`', '', $database).'`';
        $u = "'".$user."'@'".$host."'";

        return implode("\n", [
            "CREATE USER $u IDENTIFIED BY 'TYPE-A-LONG-PASSWORD-HERE';",
            "GRANT SELECT ON $db.* TO $u;",
            "GRANT INSERT ON $db.`invoicestatuses` TO $u;",
            "GRANT INSERT ON $db.`activity_log` TO $u;",
            '-- removes only its own wrong row when Dispatch System undoes a status (customer sees a clean history):',
            "GRANT DELETE ON $db.`invoicestatuses` TO $u;",
            '-- only adds new statuses when Dispatch System asks ("Add our standard statuses"); never changes old ones:',
            "GRANT INSERT ON $db.`trackstatuses` TO $u;",
            'FLUSH PRIVILEGES;',
        ]);
    }

    /** The one line their IT runs so the connector may add statuses. */
    public static function addStatusesLine(string $database, string $user, string $host = 'localhost'): string
    {
        return 'GRANT INSERT ON `'.str_replace('`', '', $database)."`.`trackstatuses` TO '".$user."'@'".$host."';";
    }
}
CONNECTOR_FILE_END_1

# ---------------------------------------------------------------- app/Connector/Health.php
mkdir -p 'app/Connector'
cat > 'app/Connector/Health.php' <<'CONNECTOR_FILE_END_2'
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
CONNECTOR_FILE_END_2

# ---------------------------------------------------------------- app/Filament/Pages/AuditLogPage.php
mkdir -p 'app/Filament/Pages'
cat > 'app/Filament/Pages/AuditLogPage.php' <<'CONNECTOR_FILE_END_3'
<?php

namespace App\Filament\Pages;

use App\Connector\Explain;
use App\Connector\Settings;
use App\Models\AuditLog;
use Filament\Actions\Action;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Filament\Tables\Columns\TextColumn;
use Filament\Tables\Concerns\InteractsWithTable;
use Filament\Tables\Contracts\HasTable;
use Filament\Tables\Filters\SelectFilter;
use Filament\Tables\Table;
use Illuminate\Database\Eloquent\Builder;
use Illuminate\Support\Carbon;
use Symfony\Component\HttpFoundation\StreamedResponse;

/** Read only: every event, refusal, login and change. */
class AuditLogPage extends Page implements HasTable
{
    use InteractsWithTable;

    public const RESULTS = [
        'saved' => 'Saved', 'skipped' => 'Skipped', 'not_found' => 'Not found', 'needs_mapping' => 'Needs mapping',
        'refused' => 'Refused', 'failed' => 'Failed',
    ];

    public const KINDS = [
        'event' => 'Event', 'refused' => 'Refused request', 'pairing' => 'Pairing', 'mapping' => 'Mapping',
        'setting' => 'Settings', 'login' => 'Login', 'install' => 'Install', 'explain' => 'AI explain', 'archive' => 'Archive', 'statuses' => 'Statuses added',
    ];

    protected static ?string $title = 'Audit log';

    protected static ?string $slug = 'audit-log';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedClipboardDocumentList;

    protected static ?int $navigationSort = 3;

    protected ?string $subheading = 'Read only: no edit, no delete. Each saved line is also written to their activity_log (the CMS audit they already have).';

    protected string $view = 'filament.pages.audit-log';

    public function table(Table $table): Table
    {
        return $table
            ->query(AuditLog::query())
            ->defaultSort('id', 'desc')
            ->searchPlaceholder('Box, person, date…')
            ->splitSearchTerms(false) // "Juan Dela Cruz" and "Nov 27" are one search, not words
            ->columns([
                TextColumn::make('created_at')->label('Received')->dateTime('M j · g:i A', Settings::cmsTimezone())->sortable(query: fn (Builder $query, string $direction) => $query->orderBy('id', $direction))
                    ->searchable(query: fn (Builder $query, string $search) => static::searchDate($query, $search)),
                TextColumn::make('invoice')->label('Box')->fontFamily('mono')->weight('bold')->placeholder('—')->searchable(),
                TextColumn::make('status')->label('Status (row)')->wrap()
                    ->state(fn (AuditLog $r) => $r->status ?? (self::KINDS[$r->kind] ?? ucfirst($r->kind)))
                    ->color(fn (AuditLog $r) => $r->status === null ? 'gray' : null)
                    ->description(fn (AuditLog $r) => in_array($r->kind, ['event', 'refused'], true) ? null : $r->message),
                TextColumn::make('who')->label('Who (Dispatch side)')->placeholder(fn (AuditLog $r) => $r->kind === 'refused' ? 'unknown' : '—')->wrap()->searchable(),
                TextColumn::make('check')->label('Check')->size('xs')->color('gray')->placeholder('—')
                    ->description(fn (AuditLog $r) => in_array($r->kind, ['event', 'refused'], true) ? $r->message : null)->wrap()->searchable(['check', 'message', 'ip']),
                TextColumn::make('result')->label('Result')->badge()
                    ->formatStateUsing(fn (string $state) => self::RESULTS[$state] ?? ucfirst($state))
                    ->color(fn (string $state) => match ($state) {
                        'saved' => 'success', 'skipped' => 'gray', 'not_found', 'needs_mapping' => 'warning', default => 'danger',
                    }),
            ])
            ->filters([
                SelectFilter::make('result')->options(self::RESULTS),
                SelectFilter::make('kind')->label('Kind')->options(self::KINDS),
            ])
            ->headerActions([
                Action::make('csv')->label('Export CSV')->icon(Heroicon::OutlinedArrowDownTray)->color('gray')
                    ->action(fn () => $this->csv()),
            ])
            ->recordActions([
                Action::make('explain')->label('Explain')->icon(Heroicon::OutlinedSparkles)->color('gray')->size('sm')
                    ->visible(fn (AuditLog $r) => Explain::available() && $r->result !== 'saved')
                    ->modalHeading('✨ Explain')->modalSubmitAction(false)->modalCancelActionLabel('Close')
                    ->modalContent(function (AuditLog $r) {
                        $line = trim(implode(' · ', array_filter([$r->invoice ? 'Box '.$r->invoice : null, $r->status, $r->check, self::RESULTS[$r->result] ?? $r->result, $r->message])));
                        $a = Explain::ask('audit', $line);

                        return view('filament.pages.partials.explain', ['line' => $line, 'answer' => $a]);
                    }),
            ])
            ->paginated([25, 50, 100])
            ->emptyStateHeading('Nothing yet')
            ->emptyStateDescription('Events from Dispatch System show here as soon as they arrive.');
    }

    /** "Nov 27", "2026-11-27", "27/11" find that day (in their time zone); anything else is matched as text. */
    public static function searchDate(Builder $query, string $search): Builder
    {
        $search = trim($search);
        if (preg_match('/\d/', $search) && preg_match('/^[A-Za-z]{3,9}\.? \d{1,2}$|^\d{4}-\d{1,2}-\d{1,2}$|^\d{1,2}[\/-]\d{1,2}([\/-]\d{2,4})?$/', $search)) {
            try {
                $day = Carbon::parse($search, Settings::cmsTimezone());

                return $query->whereBetween('created_at', [$day->copy()->startOfDay()->utc(), $day->copy()->endOfDay()->utc()]);
            } catch (\Throwable) {
                // not a date: fall through
            }
        }

        return $query->where('created_at', 'like', '%'.str_replace(['%', '_'], ['\%', '\_'], $search).'%');
    }

    public function csv(): StreamedResponse
    {
        $query = $this->getFilteredSortedTableQuery();

        return response()->streamDownload(function () use ($query) {
            $out = fopen('php://output', 'w');
            fputcsv($out, ['Received', 'Kind', 'Box', 'Status (row)', 'Who', 'Check', 'Result', 'Message', 'IP', 'Event ID']);
            $query->clone()->reorder('id', 'desc')->chunk(500, function ($rows) use ($out) {
                foreach ($rows as $r) {
                    fputcsv($out, array_map(fn ($v) => is_string($v) && preg_match('/^[=+\-@]/', $v) ? "'".$v : $v, [
                        $r->created_at?->setTimezone(Settings::cmsTimezone())->format('Y-m-d H:i:s'), $r->kind, $r->invoice, $r->status, $r->who, $r->check,
                        self::RESULTS[$r->result] ?? $r->result, $r->message, $r->ip, $r->event_id,
                    ]));
                }
            });
            fclose($out);
        }, 'connector-audit-'.now()->format('Y-m-d-His').'.csv', ['Content-Type' => 'text/csv']);
    }
}
CONNECTOR_FILE_END_3

# ---------------------------------------------------------------- app/Http/Controllers/Connector/ApiController.php
mkdir -p 'app/Http/Controllers/Connector'
cat > 'app/Http/Controllers/Connector/ApiController.php' <<'CONNECTOR_FILE_END_4'
<?php

namespace App\Http\Controllers\Connector;

use App\Connector\Cms;
use App\Connector\EventProcessor;
use App\Connector\Health;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\StatusResolver;
use App\Connector\Tracking;
use App\Http\Controllers\Controller;
use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;

/**
 * What Dispatch System calls. All but /pair need the token and the signature
 * (see App\Http\Middleware\DispatchAuth and docs/PROTOCOL.md).
 */
class ApiController extends Controller
{
    /** POST /api/v1/pair  {code, dispatch_url?, dispatch_name?}  → token + secret, once. */
    public function pair(Request $request): JsonResponse
    {
        $data = $request->validate([
            'code' => ['required', 'string', 'max:20'],
            'dispatch_url' => ['nullable', 'url', 'max:250'],
            'dispatch_name' => ['nullable', 'string', 'max:250'],
        ]);

        $done = PairingCode::redeem($data['code'], $data['dispatch_url'] ?? null, $data['dispatch_name'] ?? null, $request->ip());
        if (! $done) {
            return response()->json(['message' => 'Wrong or expired pairing code. Make a new code on the connector.'], 422);
        }
        [$token, $secret, $pairing] = $done;
        Settings::set('last_contact_at', now()->toIso8601String());

        return response()->json([
            'token' => $token,
            'secret' => $secret,
            'key_id' => $pairing->key_id,
            'connector' => $this->about(),
        ], 201);
    }

    /** GET /api/v1/health */
    public function health(): JsonResponse
    {
        return response()->json(Health::report());
    }

    /** GET /api/v1/statuses → their status list (to make the mapping in Dispatch System). */
    public function statuses(): JsonResponse
    {
        return response()->json([
            'connector' => $this->about(),
            'ph_branch_id' => Settings::phBranchId(),
            'statuses' => Cms::statuses(),
            'mapping' => Mapping::query()->orderBy('key')->get(['key', 'trackstatus_id', 'skip', 'source']),
        ]);
    }

    /** PUT /api/v1/mapping  {rows: [{key, trackstatus_id, skip}]}  → replaces the whole copy. */
    public function mapping(Request $request): JsonResponse
    {
        $data = $request->validate([
            'rows' => ['present', 'array', 'max:500'],
            'rows.*.key' => ['required', 'string', 'max:140', 'regex:'.StatusResolver::KEY, 'distinct'],
            'rows.*.trackstatus_id' => ['nullable', 'integer', 'min:1'],
            'rows.*.skip' => ['nullable', 'boolean'],
        ]);

        $ph = Settings::phBranchId();
        $ids = collect($data['rows'])->pluck('trackstatus_id')->filter()->unique()->values();
        $found = $ids->isEmpty() ? collect() : Cms::db()->table('trackstatuses')->whereIn('id', $ids)->get()->keyBy('id');
        $errors = [];
        foreach ($data['rows'] as $i => $r) {
            $id = $r['trackstatus_id'] ?? null;
            if (! $id) {
                continue;
            }
            $s = $found->get($id);
            if (! $s) {
                $errors["rows.$i.trackstatus_id"] = ["Their status #$id does not exist"];
            } elseif ((int) $s->branch_id !== $ph) {
                $errors["rows.$i.trackstatus_id"] = ["#$id {$s->description} is not a Philippines status (branch $ph)"];
            } elseif (! $s->is_active) {
                $errors["rows.$i.trackstatus_id"] = ["#$id {$s->description} is turned off in their CMS"];
            }
        }
        if ($errors) {
            return response()->json(['message' => 'Some statuses cannot be used', 'errors' => $errors], 422);
        }

        DB::transaction(function () use ($data) {
            Mapping::query()->delete();
            foreach ($data['rows'] as $r) {
                Mapping::query()->create([
                    'key' => $r['key'], 'trackstatus_id' => $r['trackstatus_id'] ?? null,
                    'skip' => (bool) ($r['skip'] ?? false), 'source' => 'dispatch',
                ]);
            }
        });
        AuditLog::add('mapping', 'saved', [
            'check' => $request->attributes->get('check'),
            'message' => 'Mapping updated by Dispatch System ('.count($data['rows']).' rows)',
        ]);

        // Events that waited for a mapping go now (the rest by the next retry).
        $done = 0;
        foreach (ConnectorEvent::query()->where('result', 'needs_mapping')->orderBy('id')->limit(200)->get() as $ev) {
            EventProcessor::run($ev, 'mapping changed');
            $done++;
        }

        return response()->json(['saved' => count($data['rows']), 'retried' => $done]);
    }

    /**
     * POST /api/v1/statuses  {statuses: [{name, key?}], by?: {name, role}}  (C9, at most 40)
     * "Add our standard statuses": adds the names that are not in their Philippines list yet.
     * Only adds. A status with the same name (any case) is used as it is, even when it is
     * turned off; their old statuses and every box's old rows are never changed.
     */
    public function addStatuses(Request $request): JsonResponse
    {
        $data = $request->validate([
            'statuses' => ['required', 'array', 'min:1', 'max:40'],
            'statuses.*.name' => ['required', 'string', 'max:191'],
            'statuses.*.key' => ['nullable', 'string', 'max:140', 'regex:'.StatusResolver::KEY],
            'by' => ['nullable', 'array'],
            'by.name' => ['nullable', 'string', 'max:100'],
            'by.role' => ['nullable', 'string', 'max:50'],
        ]);
        $userId = Settings::cmsUserId();
        if (! $userId) {
            return response()->json(['message' => 'The "Dispatch System" user of the CMS is not set yet (Settings → Run setup again).'], 422);
        }
        if (! Cms::grants()->can('INSERT', 'trackstatuses')) {
            $db = (string) config('database.connections.cms.database');
            $user = (string) config('database.connections.cms.username');

            return response()->json([
                'message' => 'The connector may not add statuses yet: their MySQL user needs INSERT on trackstatuses.',
                'grant' => \App\Connector\Grants::addStatusesLine($db, $user),
            ], 403);
        }

        $ph = Settings::phBranchId();
        $have = Cms::db()->table('trackstatuses')->where('branch_id', $ph)->get(['id', 'description', 'is_active'])
            ->mapWithKeys(fn ($s) => [mb_strtolower(trim((string) $s->description)) => $s]);
        $out = [];
        $added = [];
        foreach ($data['statuses'] as $row) {
            $name = trim(preg_replace('/\s+/', ' ', $row['name']));
            $norm = mb_strtolower($name);
            if ($s = $have->get($norm)) {
                $out[] = ['name' => $name, 'key' => $row['key'] ?? null, 'id' => (int) $s->id, 'result' => $s->is_active ? 'exists' : 'exists_off'];

                continue;
            }
            $id = Cms::createStatus($row['key'] ?? null, $name, $userId);
            $have->put($norm, (object) ['id' => $id, 'description' => $name, 'is_active' => 1]);
            $added[] = $id;
            $out[] = ['name' => $name, 'key' => $row['key'] ?? null, 'id' => $id, 'result' => 'added'];
            if (Settings::on('write_activity') && Cms::hasActivityLog()) {
                try {
                    Cms::addActivity($id, $userId, "Status \"$name\" added by Dispatch System", [
                        'attributes' => ['description' => $name, 'branch_id' => $ph, 'is_active' => 1],
                        'dispatch' => ['by' => $data['by']['name'] ?? null, 'role' => $data['by']['role'] ?? null, 'key' => $row['key'] ?? null],
                    ], 'created', (string) config('connector.activity.status_subject_type'));
                } catch (\Throwable) {
                    // their own audit is optional
                }
            }
        }

        if ($added) {
            AuditLog::add('statuses', 'saved', [
                'check' => $request->attributes->get('check'),
                'who' => implode(' · ', array_filter([$data['by']['name'] ?? null, $data['by']['role'] ?? null])) ?: null,
                'status' => count($added).' added (#'.min($added).($added !== [min($added)] ? '–#'.max($added) : '').')',
                'message' => 'Added for Dispatch System: '.collect($out)->where('result', 'added')->pluck('name')->implode(', '),
            ]);
        }

        return response()->json(['added' => count($added), 'statuses' => $out], $added ? 201 : 200);
    }

    /** POST /api/v1/events  {events: [...]}  → one result per event, same order. */
    public function events(Request $request): JsonResponse
    {
        $events = $request->input('events');
        if (! is_array($events) || ! array_is_list($events)) {
            return response()->json(['message' => 'Send {"events": [ ... ]}'], 422);
        }
        if (count($events) > config('connector.max_batch')) {
            return response()->json(['message' => 'At most '.config('connector.max_batch').' events per request'], 413);
        }

        // One batch at a time: a second batch while one is running is told to come back.
        $lock = Cache::lock('connector:events', 120);
        if (! $lock->get()) {
            return response()->json(['message' => 'Busy with another batch. Send again in a few seconds.'], 503)->header('Retry-After', '15');
        }

        try {
            $check = (string) $request->attributes->get('check');
            $start = microtime(true);
            $budget = (float) config('connector.time_budget_seconds');
            $busy = 0;
            $results = [];
            foreach ($events as $e) {
                // Stop before PHP's time limit: the rest is answered "busy" and sent again (nothing is stored for them).
                if (microtime(true) - $start > $budget) {
                    $busy++;
                    $results[] = ['id' => is_array($e) && is_string($e['id'] ?? null) ? $e['id'] : null, 'result' => 'busy', 'message' => 'Not done yet: send again'];

                    continue;
                }
                $results[] = EventProcessor::receive($e, 'push', $check);
            }
        } finally {
            $lock->release();
        }

        $res = response()->json(['results' => $results]);

        return $busy ? $res->header('Retry-After', '10') : $res;
    }

    /** GET /api/v1/results?since=ISO  → events whose result changed (retries, mapping). */
    public function results(Request $request): JsonResponse
    {
        $request->validate(['since' => ['required', 'date']]);
        $since = Carbon::parse($request->query('since'));

        $rows = ConnectorEvent::query()->where('updated_at', '>', $since)->orderBy('updated_at')->limit(500)->get();

        return response()->json([
            'results' => $rows->map->toResult()->values(),
            'until' => $rows->last()?->updated_at?->toIso8601String() ?? $since->toIso8601String(),
        ]);
    }

    /** GET /api/v1/track?invoice=0110457  → that box's history in their CMS (read only). */
    public function track(Request $request): JsonResponse
    {
        $data = $request->validate(['invoice' => ['required', 'string', 'max:40']]);

        return response()->json(Tracking::box($data['invoice']));
    }

    /** POST /api/v1/track  {invoices: [...]} (up to 500)  → the newest status of each box. */
    public function trackMany(Request $request): JsonResponse
    {
        $data = $request->validate([
            'invoices' => ['required', 'array', 'max:'.Tracking::MAX_BATCH],
            'invoices.*' => ['required', 'string', 'max:40'],
        ]);

        return response()->json(['boxes' => Tracking::latest($data['invoices'])]);
    }

    protected function about(): array
    {
        return [
            'name' => config('app.name'),
            'version' => config('connector.version'),
            'mode' => config('connector.mode'),
            'location_code' => Settings::locationCode(),
            'location_name' => Settings::get('location_name'),
            'features' => ['add_statuses' => true, 'track' => true],
        ];
    }
}
CONNECTOR_FILE_END_4

# ---------------------------------------------------------------- config/connector.php
mkdir -p 'config'
cat > 'config/connector.php' <<'CONNECTOR_FILE_END_5'
<?php

/*
| Dispatch connector settings. The secrets (CMS password) live only in .env on
| the consolidator's server. Switches that their staff may change (skip
| duplicates, IP lock, ...) are in the admin under Settings, not here.
*/

return [

    'version' => '2.6.0',

    // push: Dispatch System sends each event here (HTTPS + token + signature).
    // pull: this connector asks Dispatch System for new events every few minutes.
    'mode' => env('CONNECTOR_MODE', 'push'),

    'pull_every_minutes' => (int) env('CONNECTOR_PULL_EVERY', 5),

    'dispatch_url' => rtrim((string) env('DISPATCH_URL', 'https://wmsv2.icargoxpress.net'), '/'),

    // Comma separated IPs or ranges (203.0.113.24, 203.0.113.0/24). Used when
    // "Only accept Dispatch System's IP" is on in Settings.
    'allowed_ips' => array_values(array_filter(array_map('trim', explode(',', (string) env('DISPATCH_ALLOWED_IPS', ''))))),

    // A signed request older or newer than this is refused (clock difference).
    'time_window_seconds' => 300,

    // The most events in one request.
    'max_batch' => 200,

    // Stop working on a batch after this many seconds; the rest is answered "busy"
    // and Dispatch System sends it again (stays under PHP's 30 s limit on Plesk).
    'time_budget_seconds' => (float) env('CONNECTOR_TIME_BUDGET', 20),

    // Housekeeping (every night): how long the connector keeps its own history.
    'keep_audit_days' => (int) env('CONNECTOR_KEEP_AUDIT_DAYS', 730),
    'slim_events_after_days' => 90,
    'keep_events_days' => 730,

    // A box is written by one request at a time; another waits up to this long.
    'box_lock_wait_seconds' => 10,

    // Time zone of the place where the scan happens (date_update in the CMS).
    'event_timezone' => env('CONNECTOR_EVENT_TIMEZONE', 'Asia/Manila'),

    // Class names written in the CMS activity_log (Spatie), the same as their app.
    'activity' => [
        'log_name' => 'dispatch-system',
        'subject_type' => env('CMS_SUBJECT_TYPE', 'App\\Models\\Invoicestatus'),
        'status_subject_type' => env('CMS_STATUS_SUBJECT_TYPE', 'App\\Models\\Trackstatus'),
        'causer_type' => env('CMS_CAUSER_TYPE', 'App\\Models\\User'),
    ],

    // The consolidator's CMS database. Use a limited MySQL user:
    // php artisan connector:grants shows the exact commands.
    'cms' => [
        'driver' => env('CMS_DB_DRIVER', 'mysql'),
        'host' => env('CMS_DB_HOST', '127.0.0.1'),
        'port' => env('CMS_DB_PORT', '3306'),
        'database' => env('CMS_DB_DATABASE', ''),
        'username' => env('CMS_DB_USERNAME', ''),
        'password' => env('CMS_DB_PASSWORD', ''),
        'unix_socket' => env('CMS_DB_SOCKET', ''),
        'charset' => 'utf8mb4',
        'collation' => 'utf8mb4_unicode_ci',
        'prefix' => '',
        'prefix_indexes' => true,
        'strict' => false,
        'engine' => null,
        'options' => [],
    ],

];
CONNECTOR_FILE_END_5

# ---------------------------------------------------------------- routes/connector.php
mkdir -p 'routes'
cat > 'routes/connector.php' <<'CONNECTOR_FILE_END_6'
<?php

use App\Http\Controllers\Connector\ApiController;
use App\Http\Middleware\DispatchAuth;
use Illuminate\Support\Facades\Route;

/*
| The connector API (prefix /api/v1). Loaded by App\Providers\ConnectorServiceProvider.
*/

Route::post('pair', [ApiController::class, 'pair'])->middleware('throttle:connector-pair');

Route::middleware(['throttle:connector', DispatchAuth::class])->group(function () {
    Route::get('health', [ApiController::class, 'health']);
    Route::get('statuses', [ApiController::class, 'statuses']);
    Route::post('statuses', [ApiController::class, 'addStatuses']);
    Route::put('mapping', [ApiController::class, 'mapping']);
    Route::post('events', [ApiController::class, 'events']);
    Route::get('results', [ApiController::class, 'results']);
    Route::get('track', [ApiController::class, 'track']);
    Route::post('track', [ApiController::class, 'trackMany']);
});
CONNECTOR_FILE_END_6

# ---------------------------------------------------------------- tests/Feature/ConnectorStatusesTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorStatusesTest.php' <<'CONNECTOR_FILE_END_7'
<?php

namespace Tests\Feature;

use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Models\AuditLog;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\DB;
use Illuminate\Testing\TestResponse;
use Tests\Support\FakeCms;
use Tests\TestCase;

/** C9: "Add our standard statuses" only adds; old statuses and old rows never change. */
class ConnectorStatusesTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected string $token;

    protected string $secret;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        $this->setUpFakeCms();
        $this->installFake();
        $res = $this->postJson('/api/v1/pair', ['code' => PairingCode::make('test'), 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
        $this->token = $res->json('token');
        $this->secret = $res->json('secret');
    }

    protected function signed(string $method, string $uri, array $data = []): TestResponse
    {
        $body = json_encode($data);
        $t = time();

        return $this->call($method, $uri, [], [], [], $this->transformHeadersToServerVars([
            'Authorization' => 'Bearer '.$this->token, Signature::TIME => (string) $t,
            Signature::SIGN => Signature::make($this->secret, $t, $method, $uri, $body),
            'Accept' => 'application/json', 'Content-Type' => 'application/json',
        ]), $body);
    }

    public function test_it_adds_only_the_missing_names_and_changes_nothing_old(): void
    {
        $db = DB::connection('cms');
        $before = $db->table('trackstatuses')->orderBy('id')->get()->map(fn ($s) => (array) $s)->all();
        $rowsBefore = $db->table('invoicestatuses')->get()->map(fn ($s) => (array) $s)->all();

        $res = $this->signed('POST', '/api/v1/statuses', ['by' => ['name' => 'Ramon', 'role' => 'office'], 'statuses' => [
            ['name' => 'delivered', 'key' => 'ds.delivered'],                         // same name, other case: theirs is used
            ['name' => 'Out for delivery (2nd attempt)', 'key' => 'ds.load.2'],
            ['name' => 'Loaded to Truck for Delivery - 2nd Attempt', 'key' => 'ds.load.2'], // theirs, but turned off
            ['name' => 'Waiting  for next delivery schedule', 'key' => 'ds.waiting_next_try'],
            ['name' => 'Waiting for next delivery schedule'],                            // asked twice: added once
        ]])->assertCreated();

        $s = collect($res->json('statuses'));
        $this->assertSame(['exists', 'added', 'exists_off', 'added', 'exists'], $s->pluck('result')->all());
        $this->assertSame(15, $s[0]['id']);
        $this->assertSame(22, $s[2]['id']);
        $this->assertSame($s[3]['id'], $s[4]['id']);
        $this->assertSame(2, $res->json('added'));

        // the old statuses and rows are exactly as they were
        foreach ($before as $old) {
            $this->assertEquals($old, (array) $db->table('trackstatuses')->where('id', $old['id'])->first());
        }
        $this->assertEquals($rowsBefore, $db->table('invoicestatuses')->get()->map(fn ($r) => (array) $r)->all());

        $new = $db->table('trackstatuses')->find($s[1]['id']);
        $this->assertSame('Out for delivery (2nd attempt)', $new->description);
        $this->assertSame(2, (int) $new->branch_id);
        $this->assertSame(1, (int) $new->is_active);
        $this->assertSame(88, (int) $new->user_id);
        $this->assertSame('Waiting for next delivery schedule', $db->table('trackstatuses')->find($s[3]['id'])->description);

        $a = AuditLog::query()->where('kind', 'statuses')->sole();
        $this->assertStringContainsString('2 added', $a->status);
        $this->assertSame('Ramon · office', $a->who);
        $this->assertSame(2, $db->table('activity_log')->where('subject_type', 'App\Models\Trackstatus')->count());

        // asking again adds nothing
        $again = $this->signed('POST', '/api/v1/statuses', ['statuses' => [['name' => 'Out for delivery (2nd attempt)']]])->assertOk();
        $this->assertSame('exists', $again->json('statuses.0.result'));
        $this->assertSame(0, $again->json('added'));
    }

    public function test_it_needs_the_signature(): void
    {
        $this->postJson('/api/v1/statuses', ['statuses' => [['name' => 'X']]], ['Authorization' => 'Bearer '.$this->token])->assertUnauthorized();
        $this->assertSame(9, DB::connection('cms')->table('trackstatuses')->count());
    }

    public function test_pairing_says_it_can_add_statuses(): void
    {
        $res = $this->postJson('/api/v1/pair', ['code' => PairingCode::make('test')])->assertCreated();
        $this->assertTrue($res->json('connector.features.add_statuses'));
    }
}
CONNECTOR_FILE_END_7

# Register the connector's service provider (once).
php -r '$f = "bootstrap/providers.php"; $s = file_get_contents($f); if (strpos($s, "ConnectorServiceProvider") === false) { $s = preg_replace("/return\s*\[/", "return [\n    App\\Providers\\ConnectorServiceProvider::class,", $s, 1); file_put_contents($f, $s); }'
grep -q ConnectorServiceProvider bootstrap/providers.php || fail "Could not add ConnectorServiceProvider to bootstrap/providers.php"
ok "Files written"

step "3/5 Own database (SQLite): new tables"
[ -f database/database.sqlite ] || touch database/database.sqlite
php artisan migrate --force --no-interaction
php artisan filament:assets --no-interaction >/dev/null
php artisan optimize:clear >/dev/null
ok "Migrated"

step "4/5 Tests"
php artisan test --filter=Connector || fail "Some tests failed: send the red text."

step "5/5 Git commit"
git add -A
git commit -qm "Connector C9 · add standard statuses" && ok "Committed ($(git rev-parse --short HEAD))"
echo "  Push to GitHub when ready:  git push"

printf '\n\033[1;32mDone.\033[0m Backup: %s\n' "$BACKUP"
echo "  Try it on this Mac:  php artisan serve  → http://127.0.0.1:8000/admin"
echo "  Commands:  php artisan connector:install | connector:grants | connector:check | connector:pair"
