<?php

namespace App\Connector;

use Illuminate\Support\Collection;

/**
 * Read-only: a box's status history in their CMS, as their tracking page
 * shows it (for Dispatch System's "Consolidator tracking" panel).
 * Only statuses, dates, location and remarks. No sender or receiver details,
 * and no names of their staff (only "staff" or "dispatch").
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
        $rows = static::rowsFor([$latest->generated_invoice], static::MAX_ROWS);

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

        return collect($invoices)->mapWithKeys(fn ($inv) => [$inv => isset($found[$inv])
            ? ['found' => true, 'latest' => $found[$inv]]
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

    protected static function row(object $r, bool $withRemarks = false): array
    {
        $row = [
            'row_id' => (int) $r->id,
            'date' => substr((string) $r->date_update, 0, 10),
            'status_id' => (int) $r->trackstatus_id,
            'status' => $r->description ?? null,
            'abroad' => $r->branch_id !== null && (int) $r->branch_id !== Settings::phBranchId(),
            'by' => (int) $r->user_id === Settings::cmsUserId() ? 'dispatch' : 'staff',
            'location' => $r->location,
        ];
        if ($withRemarks) {
            $row['remarks'] = $r->remarks;
        }

        return $row;
    }
}
