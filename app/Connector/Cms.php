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
