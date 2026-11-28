<?php

namespace App\Connector;

use App\Models\ConnectorEvent;
use Illuminate\Support\Collection;

/**
 * Read-only: a box's status history in their CMS, as their tracking page
 * shows it (for Dispatch System's "Consolidator tracking" panel).
 * Only statuses, dates, location, remarks and who updated: the name of their
 * staff user (switch "Share staff names with Dispatch System"), or for rows the
 * connector added, the person in Dispatch System. No sender or receiver details.
 */
class Tracking
{
    public const MAX_ROWS = 100;

    public const MAX_BATCH = 500;

    /** One box, newest first. */
    public static function box(string $invoice): array
    {
        $latest = Cms::latestRow($invoice);
        if (! $latest) {
            return ['invoice' => $invoice, 'found' => false, 'rows' => []];
        }
        $rows = static::named(static::rowsFor([$latest->generated_invoice], static::MAX_ROWS));

        return [
            'invoice' => $invoice,
            'found' => true,
            'generated_invoice' => $latest->generated_invoice,
            'manual_invoice' => $latest->manual_invoice,
            'rows' => $rows->values()->all(),
        ];
    }

    /**
     * Many boxes at once (a container): the newest status of each.
     *
     * @param  list<string>  $invoices
     */
    public static function latest(array $invoices): array
    {
        $invoices = array_values(array_unique(array_filter(array_map(fn ($i) => trim((string) $i), $invoices))));
        // every way a number may be written → the box asked for
        $ask = [];
        foreach ($invoices as $inv) {
            foreach (Cms::invoiceForms($inv) as $form) {
                $ask[$form] ??= $inv;
            }
        }

        $found = [];
        foreach (array_chunk(array_keys($ask), 400) as $chunk) {
            Cms::db()->table('invoicestatuses as i')
                ->leftJoin('trackstatuses as t', 't.id', '=', 'i.trackstatus_id')
                ->where(fn ($q) => $q->whereIn('i.generated_invoice', $chunk)->orWhereIn('i.manual_invoice', $chunk))
                ->orderByDesc('i.id')
                ->get(['i.id', 'i.generated_invoice', 'i.manual_invoice', 'i.trackstatus_id', 'i.date_update', 'i.user_id', 'i.location', 't.description', 't.branch_id'])
                ->each(function ($r) use ($ask, &$found) {
                    $inv = $ask[$r->generated_invoice] ?? $ask[$r->manual_invoice] ?? null;
                    if ($inv !== null && ! isset($found[$inv])) {
                        $found[$inv] = static::row($r);
                    }
                });
        }

        $named = static::named(collect($found))->all();

        return collect($invoices)->mapWithKeys(fn ($inv) => [$inv => isset($named[$inv])
            ? ['found' => true, 'latest' => $named[$inv]]
            : ['found' => false, 'latest' => null]])->all();
    }

    /** @param list<string> $generated */
    protected static function rowsFor(array $generated, int $limit): Collection
    {
        return Cms::db()->table('invoicestatuses as i')
            ->leftJoin('trackstatuses as t', 't.id', '=', 'i.trackstatus_id')
            ->whereIn('i.generated_invoice', $generated)
            ->orderByDesc('i.id')->limit($limit)
            ->get(['i.id', 'i.generated_invoice', 'i.trackstatus_id', 'i.date_update', 'i.user_id', 'i.location', 'i.remarks', 't.description', 't.branch_id'])
            ->map(fn ($r) => static::row($r, true));
    }

    /** Adds "by_name": their staff user's name, or the Dispatch System person for rows the connector added. */
    protected static function named(Collection $rows): Collection
    {
        if ($rows->isEmpty()) {
            return $rows;
        }
        $names = Settings::on('share_staff_names')
            ? Cms::db()->table('users')->whereIn('id', $rows->pluck('user_id')->unique()->all())->get(['id', 'first_name', 'last_name'])
                ->mapWithKeys(fn ($u) => [(int) $u->id => Cms::userName($u)])
            : collect();
        $ours = ConnectorEvent::query()->whereIn('row_id', $rows->where('by', 'dispatch')->pluck('row_id')->all())->get()
            ->mapWithKeys(fn ($e) => [(int) $e->row_id => trim(($e->payload['by']['name'] ?? '').(filled($e->payload['by']['role'] ?? null) ? ' ('.$e->payload['by']['role'].')' : ''))]);

        return $rows->map(function (array $r) use ($names, $ours) {
            $r['by_name'] = $r['by'] === 'dispatch'
                ? trim('Dispatch System'.(($ours[$r['row_id']] ?? '') !== '' ? ' · '.$ours[$r['row_id']] : ''))
                : ($names[$r['user_id']] ?? 'their staff');
            unset($r['user_id']);

            return $r;
        });
    }

    protected static function row(object $r, bool $withRemarks = false): array
    {
        $row = [
            'row_id' => (int) $r->id,
            'date' => substr((string) $r->date_update, 0, 10),
            'status_id' => (int) $r->trackstatus_id,
            'status' => $r->description ?? null,
            'abroad' => $r->branch_id !== null && (int) $r->branch_id !== Settings::phBranchId(),
            'by' => (int) $r->user_id === Settings::cmsUserId() ? 'dispatch' : 'staff',
            'user_id' => (int) $r->user_id,
            'location' => $r->location,
        ];
        if ($withRemarks) {
            $row['remarks'] = $r->remarks;
        }

        return $row;
    }
}
