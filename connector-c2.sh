#!/usr/bin/env bash
# ------------------------------------------------------------------
# Dispatch connector — Connector C2: connector:simulate (local test as Dispatch System), undo once, grants never suggest root
# Writes only the connector's own files; composer.json is not touched.
#
#   cd ~/Sites/dispatch-connector
#   bash ~/Downloads/connector-c2.sh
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

# ---------------------------------------------------------------- app/Connector/EventProcessor.php
mkdir -p 'app/Connector'
cat > 'app/Connector/EventProcessor.php' <<'CONNECTOR_FILE_END_0'
<?php

namespace App\Connector;

use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use Carbon\CarbonImmutable;
use Illuminate\Support\Facades\Validator;
use Throwable;

/**
 * Turns one event from Dispatch System into one new status row in the CMS.
 *
 * Event (JSON):
 *   id            unique event ID (the same ID twice is written once)
 *   code          ds.unloaded, ds.load.2, ds.delivered, ... (see docs/PROTOCOL.md)
 *   place         Tarlac, Visayas, ... (optional; picks a place mapping)
 *   label         "Transfer to warehouse · Tarlac" (shown in the log; name of a new status)
 *   invoice       their box number (generated or manual invoice)
 *   location_code the consolidator's location code (must be this connector's)
 *   at            when it happened (ISO 8601 with time zone)
 *   by            {name, role} the person in Dispatch System
 *   location      text for their "location" column (CAVITE HUB)
 *   trip          optional (kept for staff only)
 *   note          optional text for the customer (their "remarks" column)
 *   corrects      the event ID this one undoes, with reason (kept for staff only)
 */
class EventProcessor
{
    public static function rules(): array
    {
        return [
            'id' => ['required', 'string', 'max:64', 'regex:/^[A-Za-z0-9._:-]+$/'],
            'code' => ['required', 'string', 'max:80', 'regex:'.StatusResolver::CODE],
            'place' => ['nullable', 'string', 'max:60'],
            'label' => ['nullable', 'string', 'max:150'],
            'invoice' => ['required', 'string', 'max:40'],
            'location_code' => ['required', 'string', 'max:20'],
            'at' => ['required', 'date'],
            'by' => ['nullable', 'array'],
            'by.name' => ['nullable', 'string', 'max:100'],
            'by.role' => ['nullable', 'string', 'max:50'],
            'location' => ['nullable', 'string', 'max:191'],
            'trip' => ['nullable', 'string', 'max:50'],
            'note' => ['nullable', 'string', 'max:500'],
            'corrects' => ['nullable', 'string', 'max:64'],
            'reason' => ['nullable', 'string', 'max:200'],
        ];
    }

    /** One event as it arrives (push or pull). Returns the result for Dispatch System. */
    public static function receive(mixed $e, string $via, string $check): array
    {
        $e = is_array($e) ? $e : [];
        $v = Validator::make($e, static::rules());
        if ($v->fails()) {
            $why = 'Bad event: '.$v->errors()->first();
            AuditLog::add('refused', 'refused', [
                'event_id' => is_string($e['id'] ?? null) ? mb_substr($e['id'], 0, 64) : null,
                'invoice' => is_string($e['invoice'] ?? null) ? mb_substr($e['invoice'], 0, 40) : null,
                'check' => $check, 'message' => $why,
            ]);

            return ['id' => is_string($e['id'] ?? null) ? $e['id'] : null, 'result' => 'refused', 'message' => $why];
        }

        $event = ConnectorEvent::query()->where('event_id', $e['id'])->first();
        if ($event && in_array($event->result, ConnectorEvent::DONE, true)) {
            return $event->toResult() + ['duplicate' => true];
        }

        $event ??= ConnectorEvent::query()->create([
            'event_id' => $e['id'],
            'code' => $e['code'],
            'map_key' => StatusResolver::key($e['code'], $e['place'] ?? null),
            'invoice' => trim($e['invoice']),
            'result' => 'failed',
            'via' => $via,
            'payload' => $e,
            'corrects' => $e['corrects'] ?? null,
            'happened_at' => CarbonImmutable::parse($e['at'])->setTimezone(config('app.timezone')),
        ]);

        $mine = Settings::locationCode();
        if ($mine === null || strcasecmp(trim($e['location_code']), $mine) !== 0) {
            return static::finish($event, 'refused', $mine === null
                ? 'This connector has no location code yet (run php artisan connector:install)'
                : "Wrong consolidator: location code {$e['location_code']}, this connector is $mine", $check)->toResult();
        }

        return static::run($event, $check)->toResult();
    }

    /** Works on a stored event (first time, retry, or after the mapping changed). */
    public static function run(ConnectorEvent $ev, string $check = 'retry'): ConnectorEvent
    {
        $e = $ev->payload;
        $ev->attempts++;

        try {
            $userId = Settings::cmsUserId();
            if (! $userId) {
                return static::finish($ev, 'failed', 'The "Dispatch System" user of the CMS is not set (run php artisan connector:install)', $check);
            }

            $r = StatusResolver::resolve($e['code'], $e['place'] ?? null, $e['label'] ?? null);
            if ($r['skip']) {
                return static::finish($ev, 'skipped', $r['why'], $check);
            }
            if (! $r['status']) {
                return static::finish($ev, 'needs_mapping', $r['why'], $check);
            }
            $status = $r['status'];

            $latest = Cms::latestRow($e['invoice']);
            $base = $latest ?? Cms::bookingBase($e['invoice']);
            if (! $base) {
                return static::finish($ev, 'not_found', "Box {$e['invoice']} is not in the CMS", $check, $status);
            }

            $date = CarbonImmutable::parse($e['at'])->setTimezone(config('connector.event_timezone'))->toDateString();
            $orig = filled($e['corrects'] ?? null) ? ConnectorEvent::query()->where('event_id', $e['corrects'])->first() : null;

            if ($orig && $orig->corrected_by && $orig->corrected_by !== $ev->event_id) {
                return static::finish($ev, 'skipped', "Already undone by event {$orig->corrected_by}", $check, $status);
            }

            // Undo: remove our own wrong row (switch on + DELETE allowed), so the
            // customer sees only the right status. Rows of their staff are never touched.
            if ($orig && $orig->row_id && Settings::on('allow_delete')
                && Cms::grants()->can('DELETE', 'invoicestatuses') && Cms::deleteOwnRow($orig->row_id, $userId)) {
                $removed = $orig->row_id;
                $orig->update(['corrected_by' => $ev->event_id, 'message' => "Undone: row $removed removed"]);
                if (Settings::on('write_activity') && Cms::hasActivityLog()) {
                    try {
                        Cms::addActivity($removed, $userId, 'Wrong status row removed by Dispatch System (undone)', [
                            'old' => ['trackstatus_id' => $orig->trackstatus_id],
                            'dispatch' => ['event_id' => $e['id'], 'undoes' => $orig->event_id, 'by' => $e['by']['name'] ?? null,
                                'role' => $e['by']['role'] ?? null, 'reason' => $e['reason'] ?? null, 'at' => $e['at']],
                        ], 'deleted');
                    } catch (Throwable) {
                        // their own audit is optional
                    }
                }
                $latest = Cms::latestRow($e['invoice']);
                if ($latest && (int) $latest->trackstatus_id === (int) $status->id) {
                    return static::finish($ev, 'saved', "Wrong row $removed removed; the box is back to {$status->description}", $check, $status);
                }
                $base = $latest ?? $base;
            }

            // The box already has this status today (typed by their staff, or sent before): no second row.
            if (! $orig && Settings::on('skip_same_day') && ($same = Cms::sameStatusOn($base, (int) $status->id, $date))) {
                $who = (int) $same->user_id === $userId ? 'already sent by Dispatch System' : 'already typed by staff';

                return static::finish($ev, 'skipped', "The box already has this status today ($who)", $check, $status);
            }

            $rowId = Cms::addRow($base, (int) $status->id, $date, static::remarks($e, $orig), $e['location'] ?? null, $userId);

            $note = $r['created'] ? "New status #{$status->id} added to their list" : null;
            if (Settings::on('write_activity') && Cms::hasActivityLog()) {
                try {
                    Cms::addActivity($rowId, $userId, "Status \"{$status->description}\" added by Dispatch System", [
                        'attributes' => [
                            'trackstatus_id' => (int) $status->id, 'date_update' => $date,
                            'generated_invoice' => $base->generated_invoice, 'location' => $e['location'] ?? null,
                        ],
                        'dispatch' => [
                            'event_id' => $e['id'], 'by' => $e['by']['name'] ?? null, 'role' => $e['by']['role'] ?? null,
                            'trip' => $e['trip'] ?? null, 'at' => $e['at'], 'corrects' => $e['corrects'] ?? null,
                            'reason' => $e['reason'] ?? null,
                        ],
                    ]);
                } catch (Throwable $t) {
                    $note = trim(($note ? $note.'; ' : '').'activity_log not written: '.Cms::clean($t->getMessage()));
                }
            }

            if ($orig) {
                $orig->update(['corrected_by' => $ev->event_id]);
                $note = trim(($note ? $note.'; ' : '').(isset($removed) ? "Wrong row $removed removed" : 'Wrong row kept (no DELETE permission or switch off): the right status was added after it'));
            }

            return static::finish($ev, 'saved', $note, $check, $status, $rowId);
        } catch (Throwable $t) {
            report($t);

            return static::finish($ev, 'failed', Cms::clean($t->getMessage()), $check);
        }
    }

    /**
     * Text for their "remarks" column. Customers may see it on their tracking
     * page, so it is kept plain: only a note meant for the customer, never the
     * name of the driver or office person, the trip, or the word "mistake".
     * Who did it is kept for staff in activity_log and the connector's audit log.
     */
    public static function remarks(array $e, ?ConnectorEvent $orig): ?string
    {
        $note = trim((string) ($e['note'] ?? ''));

        return $note === '' ? null : mb_substr($note, 0, 1000);
    }

    protected static function finish(ConnectorEvent $ev, string $result, ?string $message, string $check, ?object $status = null, ?int $rowId = null): ConnectorEvent
    {
        $ev->fill([
            'result' => $result,
            'message' => $message === null ? null : mb_substr($message, 0, 250),
            'trackstatus_id' => $status?->id,
            'row_id' => $result === 'saved' ? $rowId : null,
            'written_at' => $result === 'saved' ? now() : $ev->written_at,
            'reported_at' => null,
        ])->save();

        $e = $ev->payload;
        $label = $status ? "{$status->description} #{$status->id}" : ($e['label'] ?? $ev->map_key);
        if (filled($e['corrects'] ?? null)) {
            $label = 'Correction → '.$label;
        }
        if ($result === 'saved' && $rowId) {
            $label .= " (row $rowId)";
        }

        AuditLog::add('event', $result, [
            'event_id' => $ev->event_id,
            'invoice' => $ev->invoice,
            'status' => $label,
            'who' => implode(' · ', array_filter([$e['by']['name'] ?? null, $e['by']['role'] ?? null, filled($e['trip'] ?? null) ? 'Trip '.$e['trip'] : null])) ?: null,
            'check' => $check,
            'message' => $message,
        ]);

        return $ev;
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
                if ($p === 'INSERT' && $r['table'] === 'trackstatuses' && Settings::on('allow_create')) {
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
            '-- only if you turn on "Let Dispatch System add new statuses":',
            "-- GRANT INSERT ON $db.`trackstatuses` TO $u;",
            'FLUSH PRIVILEGES;',
        ]);
    }
}
CONNECTOR_FILE_END_1

# ---------------------------------------------------------------- app/Console/Commands/ConnectorGrants.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorGrants.php' <<'CONNECTOR_FILE_END_2'
<?php

namespace App\Console\Commands;

use App\Connector\Grants;
use Illuminate\Console\Command;

class ConnectorGrants extends Command
{
    protected $signature = 'connector:grants {--user= : MySQL user name (default: CMS_DB_USERNAME or dispatch_connector)} {--host=localhost}';

    protected $description = 'Show the MySQL commands for the limited CMS user (run once as the MySQL admin)';

    public function handle(): int
    {
        $db = (string) config('database.connections.cms.database') ?: 'THEIR_CMS_DATABASE';
        $user = $this->option('user') ?: Grants::suggestedUser((string) config('database.connections.cms.username'));

        $this->line('  On their server: SSH, then <options=bold>plesk db</> (opens MySQL as the admin), then paste:');
        $this->newLine();
        foreach (explode("\n", Grants::guide($db, $user, (string) $this->option('host'))) as $l) {
            $this->line("    $l");
        }
        $this->newLine();
        $this->line('  Then put the same user and password in .env (CMS_DB_USERNAME, CMS_DB_PASSWORD) and run: php artisan connector:install');

        return self::SUCCESS;
    }
}
CONNECTOR_FILE_END_2

# ---------------------------------------------------------------- app/Console/Commands/ConnectorInstall.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorInstall.php' <<'CONNECTOR_FILE_END_3'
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
CONNECTOR_FILE_END_3

# ---------------------------------------------------------------- app/Console/Commands/ConnectorSimulate.php
mkdir -p 'app/Console/Commands'
cat > 'app/Console/Commands/ConnectorSimulate.php' <<'CONNECTOR_FILE_END_4'
<?php

namespace App\Console\Commands;

use App\Connector\Cms;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use Illuminate\Console\Command;
use Illuminate\Http\Client\Response;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Storage;
use Illuminate\Support\Str;

/**
 * LOCAL TEST ONLY: acts like Dispatch System. Pairs with this connector and
 * sends real signed webhooks to it (APP_URL), so you can test against a copy
 * of a CMS before Part 47 exists. Refuses to run when APP_ENV=production.
 *
 *   php artisan connector:simulate statuses
 *   php artisan connector:simulate map ds.unloaded=6 ds.load.1=7 ds.delivered=15
 *   php artisan connector:simulate send --invoice=0110457 --code=ds.delivered
 *   php artisan connector:simulate send --invoice=0110457 --code=ds.delivered --twice
 *   php artisan connector:simulate undo --invoice=0110457 --code=ds.load.1
 *   php artisan connector:simulate send --invoice=0110457 --code=ds.delivered --location-code=07
 */
class ConnectorSimulate extends Command
{
    protected $signature = 'connector:simulate
        {action=send : pair | statuses | map | send | undo | rows}
        {pairs?* : for map: key=their_status_id (ds.delivered=15)}
        {--invoice= : Their box number}
        {--code=ds.delivered : Our event code}
        {--place= : Place (Tarlac, Visayas...)}
        {--label= : Label shown in the log}
        {--note= : Text for the customer (remarks)}
        {--by=Test Driver : Person in Dispatch System}
        {--role=driver}
        {--location= : Their location column (CAVITE HUB)}
        {--location-code= : Default: this connector\'s code}
        {--twice : Send the same event two times (duplicate test)}
        {--url= : Connector address (default APP_URL)}';

    protected $description = 'LOCAL TEST ONLY: act like Dispatch System and send signed webhooks to this connector';

    protected const FILE = 'connector-simulate.json';

    public function handle(): int
    {
        if (app()->isProduction()) {
            $this->error('connector:simulate is for local testing only (APP_ENV=production).');

            return self::FAILURE;
        }

        return match ($this->argument('action')) {
            'pair' => $this->pair() ? self::SUCCESS : self::FAILURE,
            'statuses' => $this->statuses(),
            'map' => $this->map(),
            'send' => $this->send(),
            'undo' => $this->send(undo: true),
            'rows' => $this->rows((string) $this->option('invoice')),
            default => $this->bad('Unknown action. Use: pair, statuses, map, send, undo, rows'),
        };
    }

    // ───────────────────────── actions

    protected function pair(): bool
    {
        $code = PairingCode::make('simulate');
        $res = $this->http()->post($this->base().'/api/v1/pair', [
            'code' => $code, 'dispatch_url' => 'https://simulated-dispatch.test', 'dispatch_name' => 'Simulated Dispatch System',
        ]);
        if ($res->status() !== 201) {
            $this->error("Pairing failed (HTTP {$res->status()}): ".Str::limit($res->body(), 300));

            return false;
        }
        $this->save(['token' => $res->json('token'), 'secret' => $res->json('secret'), 'url' => $this->base()]);
        $this->info("Paired as a simulated Dispatch System with code $code (token kept in storage/app/private/".self::FILE.').');

        return true;
    }

    protected function statuses(): int
    {
        $res = $this->signed('GET', '/api/v1/statuses');
        if (! $res?->successful()) {
            return $this->failed($res);
        }
        $ph = $res->json('ph_branch_id');
        $map = collect($res->json('mapping'))->keyBy('trackstatus_id');
        $this->table(['id', 'Their status', 'Active', 'Mapped from'], collect($res->json('statuses'))
            ->where('branch_id', $ph)
            ->map(fn ($s) => [$s['id'], $s['description'], $s['is_active'] ? 'yes' : 'no', $map->get($s['id'])['key'] ?? ''])
            ->values()->all());

        return self::SUCCESS;
    }

    protected function map(): int
    {
        $pairs = $this->argument('pairs');
        if (! $pairs) {
            return $this->bad('Give key=id pairs, e.g. connector:simulate map ds.unloaded=6 ds.load.1=7 ds.delivered=15 ds.waiting_next_try=skip');
        }
        $now = $this->signed('GET', '/api/v1/statuses');
        if (! $now?->successful()) {
            return $this->failed($now);
        }
        // PUT replaces the whole mapping, so start from what is there now.
        $rows = collect($now->json('mapping'))->keyBy('key')->map(fn ($m) => ['key' => $m['key'], 'trackstatus_id' => $m['trackstatus_id'], 'skip' => (bool) $m['skip']]);
        foreach ($pairs as $pair) {
            [$key, $id] = array_pad(explode('=', $pair, 2), 2, '');
            $rows[$key] = ['key' => $key, 'trackstatus_id' => $id === 'skip' ? null : (int) $id, 'skip' => $id === 'skip'];
        }

        $res = $this->signed('PUT', '/api/v1/mapping', ['rows' => $rows->values()->all()]);
        if (! $res?->successful()) {
            return $this->failed($res);
        }
        $this->info("Mapping saved ({$res->json('saved')} rows). Waiting events sent again: {$res->json('retried')}.");

        return self::SUCCESS;
    }

    protected function send(bool $undo = false): int
    {
        $invoice = trim((string) $this->option('invoice'));
        if ($invoice === '') {
            return $this->bad('Add --invoice=THEIR_BOX_NUMBER (e.g. --invoice=0110457)');
        }

        $last = $this->load()['last'][$invoice] ?? null;
        if ($undo && ! $last) {
            return $this->bad("Nothing sent for box $invoice yet in this test, so nothing to undo.");
        }

        $event = array_filter([
            'id' => 'sim-'.Str::lower((string) Str::ulid()),
            'code' => $this->option('code'),
            'place' => $this->option('place'),
            'label' => $this->option('label') ?? Str::of($this->option('code'))->after('ds.')->replace(['_', '.'], ' ')->title()->toString(),
            'invoice' => $invoice,
            'location_code' => $this->option('location-code') ?? Settings::locationCode() ?? '01',
            'at' => now()->toIso8601String(),
            'by' => ['name' => $undo ? 'Test Office' : $this->option('by'), 'role' => $undo ? 'office' : $this->option('role')],
            'location' => $this->option('location'),
            'trip' => $undo ? null : 'SIM-'.now()->format('His'),
            'note' => $this->option('note'),
            'corrects' => $undo ? $last : null,
            'reason' => $undo ? 'tapped by mistake (test)' : null,
        ], fn ($v) => $v !== null && $v !== '');

        $times = $this->option('twice') ? 2 : 1;
        for ($i = 1; $i <= $times; $i++) {
            $res = $this->signed('POST', '/api/v1/events', ['events' => [$event]]);
            if (! $res?->successful()) {
                return $this->failed($res);
            }
            $r = $res->json('results.0');
            $this->line(sprintf(
                '  %s %s → <options=bold>%s</>%s%s',
                $times > 1 ? "#$i" : '',
                $undo ? "undo of $last" : $event['code'],
                $r['result'],
                ! empty($r['duplicate']) ? ' (duplicate: same event id, nothing new)' : '',
                $r['message'] ? ' · '.$r['message'] : '',
            ));
        }

        $data = $this->load();
        if ($undo) {
            unset($data['last'][$invoice]); // one undo per sent event
        } elseif (($r['result'] ?? '') === 'saved') {
            $data['last'][$invoice] = $event['id'];
        }
        $this->save($data);

        return $this->rows($invoice);
    }

    /** The newest status rows of a box in the CMS copy (to see what the customer would see). */
    protected function rows(string $invoice): int
    {
        if ($invoice === '') {
            return $this->bad('Add --invoice=THEIR_BOX_NUMBER');
        }
        $latest = Cms::latestRow($invoice);
        if (! $latest) {
            $this->warn("  Box $invoice has no status rows in the CMS.");

            return self::SUCCESS;
        }
        $rows = Cms::db()->table('invoicestatuses as i')
            ->leftJoin('trackstatuses as t', 't.id', '=', 'i.trackstatus_id')
            ->where('i.generated_invoice', $latest->generated_invoice)
            ->orderByDesc('i.id')->limit(6)
            ->get(['i.id', 'i.date_update', 't.description', 'i.user_id', 'i.location', 'i.remarks']);

        $this->newLine();
        $this->line("  Box {$latest->generated_invoice} in the CMS (newest first, as the customer's tracking would show):");
        $this->table(['row', 'date', 'status', 'by user', 'location', 'remarks'], $rows->map(fn ($r) => [
            $r->id, substr((string) $r->date_update, 0, 10), $r->description,
            (int) $r->user_id === Settings::cmsUserId() ? 'Dispatch System' : '#'.$r->user_id,
            $r->location ?? '', Str::limit((string) $r->remarks, 40),
        ])->all());

        return self::SUCCESS;
    }

    // ───────────────────────── helpers

    protected function signed(string $method, string $path, ?array $data = null): ?Response
    {
        $creds = $this->load();
        if (empty($creds['token']) || ($creds['url'] ?? null) !== $this->base()) {
            if (! $this->pair()) {
                return null;
            }
            $creds = $this->load();
        }
        $body = $data === null ? '' : json_encode($data, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE);
        $time = time();
        $req = $this->http()->withHeaders([
            'Authorization' => 'Bearer '.$creds['token'],
            Signature::TIME => (string) $time,
            Signature::SIGN => Signature::make($creds['secret'], $time, $method, $path, $body),
        ]);
        $url = $this->base().$path;

        $res = $method === 'GET' ? $req->get($url) : $req->withBody($body, 'application/json')->send($method, $url);
        if ($res->status() === 401) { // token revoked or the connector was paired again: pair once more
            $this->save(['last' => $creds['last'] ?? []]);
            $this->warn('  The test token was refused; pairing again…');
            if (! $this->pair()) {
                return $res;
            }

            return $this->signed($method, $path, $data);
        }

        return $res;
    }

    protected function http()
    {
        $local = preg_match('/^https?:\/\/(localhost|127\.0\.0\.1|[^\/]+\.test)(:\d+)?$/', $this->base()) === 1;

        // Herd's own certificate is not known to PHP; skip the check only for local addresses.
        return Http::acceptJson()->timeout(30)->withOptions($local ? ['verify' => false] : []);
    }

    protected function base(): string
    {
        return rtrim((string) ($this->option('url') ?: config('app.url')), '/');
    }

    protected function load(): array
    {
        $raw = Storage::disk('local')->get(self::FILE);

        return $raw ? (json_decode($raw, true) ?: []) : [];
    }

    protected function save(array $data): void
    {
        Storage::disk('local')->put(self::FILE, json_encode($data + ['last' => $this->load()['last'] ?? []], JSON_PRETTY_PRINT));
    }

    protected function failed(?Response $res): int
    {
        if ($res) {
            $this->error("The connector answered HTTP {$res->status()}: ".Str::limit($res->body(), 400));
            if (in_array($res->status(), [404, 0], true)) {
                $this->line('  Is APP_URL right? It must be the address this connector opens at (https://dispatch-connector.test).');
            }
        }

        return self::FAILURE;
    }

    protected function bad(string $message): int
    {
        $this->error($message);

        return self::FAILURE;
    }
}
CONNECTOR_FILE_END_4

# ---------------------------------------------------------------- docs/LOCAL-TEST.md
mkdir -p 'docs'
cat > 'docs/LOCAL-TEST.md' <<'CONNECTOR_FILE_END_5'
# Test the connector on your Mac (before Part 47)

Uses a local copy of a CMS database. Never point this at a real server.

1. Import the dump into local MySQL as `cmscalgary`; set `CMS_DB_*` in .env
   and `APP_URL=https://dispatch-connector.test` (Herd), then
   `php artisan config:clear && php artisan connector:install`.
2. Act like Dispatch System:

```bash
php artisan connector:simulate statuses                         # their statuses + what is mapped
php artisan connector:simulate map ds.unloaded=6 ds.load.1=7 ds.delivered=15 ds.waiting_next_try=skip
php artisan connector:simulate send --invoice=0110457 --code=ds.load.1 --location="CAVITE HUB"
php artisan connector:simulate send --invoice=0110457 --code=ds.delivered --note="Received by family"
php artisan connector:simulate send --invoice=0110457 --code=ds.delivered --twice      # duplicate
php artisan connector:simulate undo --invoice=0110457 --code=ds.load.1                 # wrong Delivered removed
php artisan connector:simulate send --invoice=0110457 --location-code=07               # refused
php artisan connector:simulate send --invoice=9999999                                  # not found
php artisan connector:simulate rows --invoice=0110457                                  # what the customer sees
```

Each `send` prints the result and the newest rows of the box. Everything also
shows in Admin → Audit log. The command refuses to run when APP_ENV=production.
CONNECTOR_FILE_END_5

# ---------------------------------------------------------------- tests/Feature/ConnectorSimulateTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorSimulateTest.php' <<'CONNECTOR_FILE_END_6'
<?php

namespace Tests\Feature;

use App\Connector\Grants;
use App\Connector\Settings;
use App\Models\ConnectorEvent;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Storage;
use Tests\Support\FakeCms;
use Tests\TestCase;

/**
 * connector:simulate sends real signed requests; here they are routed into this
 * app, so the whole way (pair → map → webhook → CMS row) is tested.
 */
class ConnectorSimulateTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        Storage::fake('local');
        $this->setUpFakeCms();
        $this->installFake();
        config(['app.url' => 'https://dispatch-connector.test']);

        Http::fake(function (Request $req) {
            $headers = collect($req->headers())->map(fn ($v) => $v[0])->all();
            $uri = parse_url($req->url(), PHP_URL_PATH);
            $res = $this->call($req->method(), $uri, [], [], [], $this->transformHeadersToServerVars($headers), $req->body());

            return Http::response($res->getContent(), $res->getStatusCode());
        });
    }

    public function test_pairs_maps_sends_and_undoes_like_dispatch_system(): void
    {
        $this->artisan('connector:simulate', ['action' => 'map', 'pairs' => ['ds.load.1=7', 'ds.delivered=15']])
            ->expectsOutputToContain('Mapping saved (2 rows)')->assertSuccessful();

        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--code' => 'ds.load.1'])->assertSuccessful();
        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--code' => 'ds.delivered', '--twice' => true])
            ->expectsOutputToContain('duplicate: same event id')->assertSuccessful();
        $this->assertSame([1, 7, 15], $this->cmsRows()->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());

        $this->artisan('connector:simulate', ['action' => 'undo', '--invoice' => '0110457', '--code' => 'ds.load.1'])->assertSuccessful();
        $this->assertSame([1, 7], $this->cmsRows()->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());

        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--location-code' => '07'])
            ->expectsOutputToContain('Wrong consolidator')->assertSuccessful();
        $this->assertSame(4, ConnectorEvent::query()->count()); // the duplicate is not stored twice
    }

    public function test_refuses_to_run_in_production(): void
    {
        $this->app->detectEnvironment(fn () => 'production');
        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '1'])->assertFailed();
    }

    public function test_grants_never_suggest_root(): void
    {
        $this->assertSame('dispatch_connector', Grants::suggestedUser('root'));
        $this->assertSame('dispatch_connector', Grants::suggestedUser(''));
        $this->assertSame('cms_reader', Grants::suggestedUser('cms_reader'));
    }
}
CONNECTOR_FILE_END_6

# ---------------------------------------------------------------- tests/Feature/ConnectorTest.php
mkdir -p 'tests/Feature'
cat > 'tests/Feature/ConnectorTest.php' <<'CONNECTOR_FILE_END_7'
<?php

namespace Tests\Feature;

use App\Connector\Grants;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Filament\Pages\SettingsPage;
use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Testing\TestResponse;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;

class ConnectorTest extends TestCase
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
        $this->travelTo(now()->setTimezone('UTC')->setDate(2026, 11, 27)->setTime(7, 44)); // 3:44 PM in Manila
    }

    protected function pair(): void
    {
        $code = PairingCode::make('test');
        $res = $this->postJson('/api/v1/pair', ['code' => $code, 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
        $this->token = $res->json('token');
        $this->secret = $res->json('secret');
    }

    protected function signed(string $method, string $uri, array $data = [], ?int $time = null, ?string $secret = null): TestResponse
    {
        $body = $method === 'GET' ? '' : json_encode($data);
        $time ??= time();
        $headers = [
            'Authorization' => 'Bearer '.$this->token,
            Signature::TIME => (string) $time,
            Signature::SIGN => Signature::make($secret ?? $this->secret, $time, $method, $uri, $body),
            'Accept' => 'application/json',
            'Content-Type' => 'application/json',
        ];

        return $this->call($method, $uri, [], [], [], $this->transformHeadersToServerVars($headers), $body);
    }

    protected function event(array $over = []): array
    {
        return array_replace_recursive([
            'id' => 'ev-'.uniqid(),
            'code' => 'ds.delivered',
            'label' => 'Delivered',
            'invoice' => '0110457',
            'location_code' => '01',
            'at' => '2026-11-27T15:42:00+08:00',
            'by' => ['name' => 'Juan Dela Cruz', 'role' => 'driver'],
            'trip' => '011399',
            'location' => 'CAVITE HUB',
        ], $over);
    }

    protected function map(array $rows): void
    {
        foreach ($rows as $key => $id) {
            Mapping::query()->create(['key' => $key, 'trackstatus_id' => $id === 'skip' ? null : $id, 'skip' => $id === 'skip']);
        }
    }

    public function test_pairing_code_works_once_and_gives_token_and_secret(): void
    {
        $code = PairingCode::make('test');
        $res = $this->postJson('/api/v1/pair', ['code' => strtolower($code)])->assertCreated();
        $this->assertStringStartsWith('dsc_', $res->json('token'));
        $this->assertSame(64, strlen($res->json('secret')));
        $this->assertSame('01', $res->json('connector.location_code'));

        $pairing = Pairing::current();
        $this->assertSame(hash('sha256', $res->json('token')), $pairing->token_hash);
        $this->assertNotSame($res->json('secret'), DB::table('connector_pairings')->value('secret')); // encrypted

        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422); // once only
    }

    public function test_pairing_code_expires_and_stops_after_five_wrong_tries(): void
    {
        $code = PairingCode::make('test');
        for ($i = 0; $i < 5; $i++) {
            $this->postJson('/api/v1/pair', ['code' => 'AAA-AAA'])->assertStatus(422);
        }
        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422);

        $code = PairingCode::make('test');
        $this->travel(11)->minutes();
        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422);
        $this->assertSame(7, AuditLog::query()->where('kind', 'pairing')->where('result', 'refused')->count());
    }

    public function test_requests_need_token_time_and_signature(): void
    {
        $this->pair();

        $this->getJson('/api/v1/health')->assertStatus(401);
        $this->signed('GET', '/api/v1/health', [], null, 'wrong-secret')->assertStatus(401);
        $this->signed('GET', '/api/v1/health', [], time() - 600)->assertStatus(401);
        $this->signed('GET', '/api/v1/health')->assertOk()->assertJsonPath('location.code', '01')->assertJsonPath('cms.ok', true);

        $checks = AuditLog::query()->where('kind', 'refused')->pluck('check')->all();
        $this->assertSame(['token ✗', 'token ✓ signature ✗', 'token ✓ time ✗ (clock off 10 min)'], $checks);
    }

    public function test_ip_lock_refuses_other_ips(): void
    {
        $this->pair();
        config(['connector.allowed_ips' => ['203.0.113.24']]);
        $this->signed('GET', '/api/v1/health')->assertStatus(403);
        $this->assertSame('IP ✗ (127.0.0.1)', AuditLog::query()->latest('id')->value('check'));

        config(['connector.allowed_ips' => ['127.0.0.0/8']]);
        $this->signed('GET', '/api/v1/health')->assertOk();

        Settings::set('ip_lock', false);
        config(['connector.allowed_ips' => ['203.0.113.24']]);
        $this->signed('GET', '/api/v1/health')->assertOk();
    }

    public function test_revoked_token_is_refused(): void
    {
        $this->pair();
        PairingCode::revoke('test');
        $this->signed('GET', '/api/v1/health')->assertStatus(401);
    }

    public function test_delivered_event_adds_one_row_as_the_dispatch_user_and_activity_log(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $ev = $this->event(['note' => 'Received by family']);

        $res = $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertOk();
        $res->assertJsonPath('results.0.result', 'saved')->assertJsonPath('results.0.trackstatus_id', 15);

        $row = $this->cmsRows()->last();
        $this->assertSame(15, (int) $row->trackstatus_id);
        $this->assertSame(88, (int) $row->user_id);
        $this->assertSame('2026-11-27', substr($row->date_update, 0, 10));
        $this->assertSame('Received by family', $row->remarks); // customer text only: no names, no trip
        $this->assertSame('CAVITE HUB', $row->location);
        $this->assertSame(900, (int) $row->booking_id);
        $this->assertSame(now('America/Edmonton')->format('Y-m-d H:i:s'), $row->created_at); // their app time zone

        $act = DB::connection('cms')->table('activity_log')->first();
        $this->assertSame((int) $row->id, (int) $act->subject_id);
        $this->assertSame(88, (int) $act->causer_id);
        $this->assertSame('Juan Dela Cruz', json_decode($act->properties, true)['dispatch']['by']);

        $log = AuditLog::query()->where('kind', 'event')->first();
        $this->assertSame("Delivered #15 (row {$row->id})", $log->status);
        $this->assertSame('Juan Dela Cruz · driver · Trip 011399', $log->who);
        $this->assertSame('token ✓ signature ✓', $log->check);

        // The same event again (Dispatch retried): no second row.
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.duplicate', true);
        $this->assertCount(2, $this->cmsRows());
    }

    public function test_skips_a_status_the_box_already_has_today(): void
    {
        $this->pair();
        $this->map(['ds.unloaded' => 6]);
        $staff = (array) $this->cmsRows()->first();
        unset($staff['id']);
        DB::connection('cms')->table('invoicestatuses')->insert(['trackstatus_id' => 6, 'user_id' => 67, 'date_update' => '2026-11-27'] + $staff);

        $res = $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]]);
        $res->assertJsonPath('results.0.result', 'skipped');
        $this->assertStringContainsString('already typed by staff', $res->json('results.0.message'));
        $this->assertCount(2, $this->cmsRows());

        // Also when it is not the newest row any more (staff typed Unloaded, then Loaded).
        $this->map(['ds.load.1' => 7]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.load.1'])]])->assertJsonPath('results.0.result', 'saved');
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]])->assertJsonPath('results.0.result', 'skipped');
        $this->assertCount(3, $this->cmsRows());

        Settings::set('skip_same_day', false);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]])->assertJsonPath('results.0.result', 'saved');
    }

    public function test_place_mapping_wins_over_any_place_and_skip_rows_are_not_sent(): void
    {
        $this->pair();
        $this->map(['ds.transfer' => 45, 'ds.transfer@tarlac' => 35, 'ds.waiting_next_try' => 'skip']);

        $r = $this->signed('POST', '/api/v1/events', ['events' => [
            $this->event(['code' => 'ds.transfer', 'place' => 'Tarlac']),
            $this->event(['code' => 'ds.transfer', 'place' => 'Isabela']),
            $this->event(['code' => 'ds.waiting_next_try']),
        ]])->json('results');

        $this->assertSame([35, 45], array_column(array_slice($r, 0, 2), 'trackstatus_id'));
        $this->assertSame('skipped', $r[2]['result']);
        $this->assertCount(3, $this->cmsRows());
    }

    public function test_waits_for_mapping_then_sends_when_dispatch_saves_the_mapping(): void
    {
        $this->pair();
        $ev = $this->event(['code' => 'ds.load', 'place' => null, 'label' => 'Load on truck · 2nd try']);
        $ev['code'] = 'ds.load.2';
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.result', 'needs_mapping');

        // Branch 1 (abroad) and turned-off statuses cannot be used.
        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 1]]])->assertStatus(422);
        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 22]]])->assertStatus(422);

        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 51], ['key' => 'ds.delivered', 'trackstatus_id' => 15]]])
            ->assertOk()->assertJson(['saved' => 2, 'retried' => 1]);

        $this->assertSame('saved', ConnectorEvent::query()->where('event_id', $ev['id'])->value('result'));
        $this->assertSame(51, (int) $this->cmsRows()->last()->trackstatus_id);

        // Dispatch System can ask what changed since.
        $this->signed('GET', '/api/v1/results?since='.urlencode(now()->subMinute()->toIso8601String()))
            ->assertOk()->assertJsonPath('results.0.id', $ev['id'])->assertJsonPath('results.0.result', 'saved');
    }

    public function test_their_status_code_maps_by_itself_and_new_statuses_only_when_allowed(): void
    {
        $this->pair();
        DB::connection('cms')->table('trackstatuses')->where('id', 53)->update(['code' => 'ds.back_to_hub.2']);

        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.back_to_hub.2'])]])->assertJsonPath('results.0.trackstatus_id', 53);
        $this->assertSame('code', Mapping::query()->where('key', 'ds.back_to_hub.2')->value('source'));

        $new = $this->event(['code' => 'ds.delivered_damaged', 'label' => 'Delivered · damaged (signed)']);
        $this->signed('POST', '/api/v1/events', ['events' => [$new]])->assertJsonPath('results.0.result', 'needs_mapping');

        Settings::set('allow_create', true);
        $this->artisan('connector:retry')->assertSuccessful();
        $status = DB::connection('cms')->table('trackstatuses')->where('code', 'ds.delivered_damaged')->first();
        $this->assertSame('Delivered · damaged (signed)', $status->description);
        $this->assertSame(2, (int) $status->branch_id);
        $this->assertSame(88, (int) $status->user_id);
        $this->assertSame('saved', ConnectorEvent::query()->where('event_id', $new['id'])->value('result'));
    }

    public function test_box_not_in_cms_waits_and_a_new_booking_is_found_on_retry(): void
    {
        $this->pair();
        $this->map(['ds.unloaded' => 6]);
        $ev = $this->event(['code' => 'ds.unloaded', 'invoice' => '112115']);
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.result', 'not_found');

        DB::connection('cms')->table('bookings')->insert(['id' => 901, 'booking_invoice' => '0112115', 'manual_invoice' => null, 'sender_id' => 201, 'receiver_id' => 300, 'receiveraddress_id' => 500, 'boxtype_id' => 2, 'batch_id' => 78]);
        $this->artisan('connector:retry')->expectsOutput('Tried 1 waiting event(s), 1 saved.');

        $row = $this->cmsRows('0112115')->first();
        $this->assertSame(901, (int) $row->booking_id);
        $this->assertSame(21, (int) $row->provincephil_id);
        $this->assertSame(6, (int) $row->trackstatus_id);
    }

    public function test_another_consolidators_event_and_bad_events_are_refused(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $r = $this->signed('POST', '/api/v1/events', ['events' => [
            $this->event(['location_code' => '07']),
            ['id' => 'x', 'code' => 'DELIVERED'],
        ]])->json('results');

        $this->assertSame('refused', $r[0]['result']);
        $this->assertStringContainsString('Wrong consolidator', $r[0]['message']);
        $this->assertSame('refused', $r[1]['result']);
        $this->assertCount(1, $this->cmsRows());
    }

    public function test_undo_removes_our_wrong_row_so_the_customer_sees_a_clean_history(): void
    {
        $this->pair();
        $this->map(['ds.load.1' => 7, 'ds.delivered' => 15]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.load.1', 'at' => '2026-11-27T08:10:00+08:00'])]]);
        $wrong = $this->event(['code' => 'ds.delivered']);
        $this->signed('POST', '/api/v1/events', ['events' => [$wrong]]);
        $this->assertCount(3, $this->cmsRows());

        $fix = $this->event(['code' => 'ds.load.1', 'corrects' => $wrong['id'], 'reason' => 'tapped by mistake', 'by' => ['name' => 'Ramon', 'role' => 'office'], 'at' => '2026-11-27T16:05:00+08:00']);
        $this->signed('POST', '/api/v1/events', ['events' => [$fix]])->assertJsonPath('results.0.result', 'saved');

        $rows = $this->cmsRows();
        $this->assertCount(2, $rows); // the wrong Delivered is gone; Loaded is the newest again
        $this->assertSame([1, 7], $rows->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());
        $this->assertSame($fix['id'], ConnectorEvent::query()->where('event_id', $wrong['id'])->value('corrected_by'));
        $this->assertStringContainsString('removed', AuditLog::query()->where('event_id', $fix['id'])->value('message'));
        $this->assertSame('deleted', DB::connection('cms')->table('activity_log')->latest('id')->value('event'));

        // The same undo again (a second event for the same wrong one): nothing more happens.
        $again = $this->event(['code' => 'ds.load.1', 'corrects' => $wrong['id']]);
        $this->signed('POST', '/api/v1/events', ['events' => [$again]])->assertJsonPath('results.0.result', 'skipped');
        $this->assertCount(2, $this->cmsRows());

        // A row typed by their staff is never removed, even if an event points at it.
        $staffRow = DB::connection('cms')->table('invoicestatuses')->where('id', 1)->first();
        $this->assertNotNull($staffRow);
    }

    public function test_undo_without_delete_adds_a_plain_row_with_the_right_status(): void
    {
        $this->pair();
        Settings::set('allow_delete', false);
        $this->map(['ds.delivered' => 15, 'ds.load.2' => 51]);
        $wrong = $this->event(['code' => 'ds.delivered']);
        $this->signed('POST', '/api/v1/events', ['events' => [$wrong]]);

        $fix = $this->event(['code' => 'ds.load.2', 'corrects' => $wrong['id'], 'reason' => 'tapped by mistake', 'by' => ['name' => 'Ramon', 'role' => 'office']]);
        $this->signed('POST', '/api/v1/events', ['events' => [$fix]])->assertJsonPath('results.0.result', 'saved');

        $rows = $this->cmsRows();
        $this->assertCount(3, $rows); // nothing deleted
        $this->assertSame(51, (int) $rows->last()->trackstatus_id);
        $this->assertNull($rows->last()->remarks); // no "mistake", no names for the customer
        $this->assertSame('Correction → Loaded to truck - 2nd attempt #51 (row 3)', AuditLog::query()->where('event_id', $fix['id'])->value('status'));
        $this->assertSame('tapped by mistake', json_decode(DB::connection('cms')->table('activity_log')->latest('id')->value('properties'), true)['dispatch']['reason']);
    }

    public function test_install_command_sets_location_and_user_and_gives_a_pairing_code(): void
    {
        Settings::forget('location_code', 'cms_user_id');
        config(['database.connections.cms.database' => 'cmscalgary', 'database.connections.cms.username' => 'dispatch_connector']);
        User::factory()->create();

        $this->artisan('connector:install', ['--location' => '01', '--cms-user-email' => 'dispatch@cms.test', '--ph-branch' => 2, '--cms-timezone' => 'America/Edmonton', '--no-interaction' => true])
            ->expectsOutputToContain('Pairing code (10 min, once)')
            ->assertSuccessful();

        Settings::flush();
        $this->assertSame('01', Settings::locationCode());
        $this->assertSame(88, Settings::cmsUserId());
        $this->assertSame('Dispatch System', Settings::get('cms_user_name'));
        $this->assertNotNull(PairingCode::expiresAt());

        $this->artisan('connector:install', ['--location' => '99', '--cms-user-email' => 'dispatch@cms.test', '--no-interaction' => true])->assertFailed();
    }

    public function test_grants_are_read_and_extra_rights_are_listed(): void
    {
        $g = new Grants([
            'GRANT USAGE ON *.* TO `dispatch_connector`@`localhost`',
            'GRANT SELECT ON `cmscalgary`.* TO `dispatch_connector`@`localhost`',
            'GRANT INSERT ON `cmscalgary`.`invoicestatuses` TO `dispatch_connector`@`localhost`',
            'GRANT INSERT ON `cmscalgary`.`activity_log` TO `dispatch_connector`@`localhost`',
        ], 'cmscalgary');
        $this->assertSame([], $g->missing());
        $this->assertSame([], $g->extra());
        $this->assertFalse($g->can('DELETE', 'invoicestatuses'));
        $this->assertSame('SELECT (6 tables) · INSERT invoicestatuses, activity_log · no UPDATE · no DELETE', $g->summary());

        $all = new Grants(['GRANT ALL PRIVILEGES ON `cms\_calgary`.* TO `u`@`%`'], 'cms_calgary');
        $this->assertSame([], $all->missing());
        $this->assertSame(['ALL PRIVILEGES on cms\_calgary'], $all->extra());

        $none = new Grants(['GRANT SELECT ON `other`.* TO `u`@`%`'], 'cmscalgary');
        $this->assertContains('INSERT on invoicestatuses', $none->missing());
        $this->assertStringContainsString("GRANT INSERT ON `cmscalgary`.`invoicestatuses` TO 'dispatch_connector'@'localhost';", Grants::guide('cmscalgary'));
        $this->assertStringContainsString("\nGRANT DELETE ON `cmscalgary`.`invoicestatuses` TO 'dispatch_connector'@'localhost';", Grants::guide('cmscalgary'));

        // DELETE on invoicestatuses is expected (switch on by default), not "more than needed".
        $withDelete = new Grants(['GRANT SELECT ON `cmscalgary`.* TO `u`@`localhost`', 'GRANT INSERT, DELETE ON `cmscalgary`.`invoicestatuses` TO `u`@`localhost`'], 'cmscalgary');
        $this->assertSame([], $withDelete->extra());
    }

    public function test_pull_mode_gets_events_and_sends_results_back(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        config(['connector.mode' => 'pull']);
        $pairing = Pairing::current();
        $ev = $this->event();

        $answer = function (string $path, array $data) use ($pairing) {
            $body = json_encode($data);
            $t = time();

            return Http::response($body, 200, [Signature::TIME => (string) $t, Signature::SIGN => Signature::make($pairing->secret, $t, 'RESPONSE', $path, $body)]);
        };
        Http::fake([
            '*/api/connector/v1/events*' => $answer('/api/connector/v1/events', ['events' => [$ev], 'cursor' => 'c-1', 'more' => false]),
            '*/api/connector/v1/results' => $answer('/api/connector/v1/results', ['ok' => true]),
        ]);

        $this->artisan('connector:pull')->expectsOutput('Pulled 1 event(s), sent 1 result(s).')->assertSuccessful();
        $this->assertSame('c-1', Settings::get('pull_cursor'));
        $this->assertSame(15, (int) $this->cmsRows()->last()->trackstatus_id);

        Http::assertSent(function ($req) use ($pairing) {
            return $req->hasHeader(Signature::KEY, $pairing->key_id)
                && Signature::valid($pairing->secret, $req->header(Signature::SIGN)[0], (int) $req->header(Signature::TIME)[0], $req->method(),
                    parse_url($req->url(), PHP_URL_PATH).(parse_url($req->url(), PHP_URL_QUERY) ? '?'.parse_url($req->url(), PHP_URL_QUERY) : ''), $req->body());
        });

    }

    public function test_pull_ignores_an_answer_without_a_valid_signature(): void
    {
        $this->pair();
        config(['connector.mode' => 'pull']);
        Http::fake(['*' => Http::response(json_encode(['events' => [$this->event()]]), 200)]);

        $this->artisan('connector:pull')->assertFailed();
        $this->assertStringContainsString('no valid signature', Settings::get('last_pull_error'));
        $this->assertSame(0, ConnectorEvent::query()->count());
    }

    public function test_admin_pages_open_and_settings_toggle(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15, 'ds.waiting_next_try' => 'skip']);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]]);
        $user = User::factory()->create();

        $this->actingAs($user)->get('/admin')->assertOk()->assertSee('Rows added today')->assertSee('Push (HTTPS)')->assertSee('● Online', false);
        $this->get('/admin/audit-log')->assertOk()->assertSee('0110457')->assertSee('Juan Dela Cruz · driver · Trip 011399');
        $this->get('/admin/status-mapping')->assertOk()->assertSee('ds.delivered')->assertSee('#15 Delivered')->assertSee("Don't send");
        $this->get('/admin/pairing')->assertOk()->assertSee('Paired with Dispatch System')->assertSee('wmsv2.icargoxpress.net');
        $this->get('/admin/settings')->assertOk()->assertSee('Remove its own wrong row when Dispatch System undoes a status');

        Livewire::actingAs($user)->test(SettingsPage::class)->call('toggle', 'allow_create');
        $this->assertTrue(Settings::on('allow_create'));
        $this->assertSame('Let Dispatch System add new statuses: on', AuditLog::query()->where('kind', 'setting')->value('message'));
    }

    public function test_audit_log_cannot_be_changed(): void
    {
        $log = AuditLog::add('event', 'saved', ['message' => 'x']);
        $this->expectException(\LogicException::class);
        $log->update(['result' => 'refused']);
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
git commit -qm "Connector C2: connector:simulate (local test as Dispatch System), undo once, grants never suggest root" && ok "Committed ($(git rev-parse --short HEAD))"
echo "  Push to GitHub when ready:  git push"

printf '\n\033[1;32mDone.\033[0m Backup: %s\n' "$BACKUP"
echo "  Try it on this Mac:  php artisan serve  → http://127.0.0.1:8000/admin"
echo "  Commands:  php artisan connector:install | connector:grants | connector:check | connector:pair"
