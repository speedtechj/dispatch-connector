<?php

namespace App\Connector;

use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use Carbon\CarbonImmutable;
use Illuminate\Contracts\Cache\LockTimeoutException;
use Illuminate\Support\Facades\Cache;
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

    /**
     * Works on a stored event (first time, retry, or after the mapping changed).
     * One box is written by one worker at a time (lock), so two scans of the
     * same box at the same second cannot both add a row.
     */
    public static function run(ConnectorEvent $ev, string $check = 'retry'): ConnectorEvent
    {
        $start = hrtime(true);
        $lock = Cache::lock('connector:box:'.static::boxKey($ev->invoice), 30);

        try {
            $lock->block((int) config('connector.box_lock_wait_seconds', 10));
            $ev = static::work($ev, $check);
        } catch (LockTimeoutException) {
            $ev = static::finish($ev, 'failed', 'Busy: this box is being written by another request; tried again later', $check);
        } finally {
            $lock->release();
        }

        $ev->forceFill(['took_ms' => (int) round((hrtime(true) - $start) / 1e6)])->save();

        return $ev;
    }

    public static function boxKey(string $invoice): string
    {
        return ltrim(trim($invoice), '0') ?: '0';
    }

    /** A newer status of the same box that Dispatch System already wrote (so an older event must not go on top). */
    protected static function newerSaved(ConnectorEvent $ev): ?ConnectorEvent
    {
        if (! $ev->happened_at) {
            return null;
        }

        return ConnectorEvent::query()
            ->whereIn('invoice', Cms::invoiceForms($ev->invoice))
            ->whereKeyNot($ev->getKey())
            ->where('result', 'saved')
            ->whereNull('corrected_by')
            ->whereNull('corrects')
            ->where('happened_at', '>', $ev->happened_at)
            ->orderByDesc('happened_at')
            ->first();
    }

    protected static function work(ConnectorEvent $ev, string $check): ConnectorEvent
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

            // An old event that arrives late (a retry) must not show as the newest status.
            if (! $orig && ($newer = static::newerSaved($ev))) {
                $when = $newer->happened_at->setTimezone(config('connector.event_timezone'))->format('M j g:i A');

                return static::finish($ev, 'skipped', "Older than the box's newest status from Dispatch System ({$newer->code} at $when)", $check, $status);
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
