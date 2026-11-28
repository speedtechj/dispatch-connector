<?php

namespace App\Filament\Pages;

use App\Connector\Cms;
use App\Connector\Settings;
use App\Models\ConnectorEvent;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Livewire\Attributes\Url;
use Throwable;

/**
 * One box: its status history in the CMS (what the customer sees) next to
 * everything Dispatch System sent for it and what the connector did.
 */
class BoxLookupPage extends Page
{
    protected static ?string $title = 'Box lookup';

    protected static ?string $slug = 'box-lookup';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedMagnifyingGlass;

    protected static ?int $navigationSort = 2;

    protected string $view = 'filament.pages.box-lookup';

    #[Url(as: 'box')]
    public string $box = '';

    public string $draft = '';

    public function mount(): void
    {
        $this->draft = $this->box;
    }

    public function find(): void
    {
        $this->box = mb_substr(trim($this->draft), 0, 30);
    }

    protected function getViewData(): array
    {
        if ($this->box === '') {
            return ['searched' => false];
        }
        $userId = Settings::cmsUserId();
        $tz = Settings::cmsTimezone();

        $rows = collect();
        $problem = null;
        $names = collect();
        $ours = collect();
        $latest = null;
        try {
            $latest = Cms::latestRow($this->box);
            if ($latest) {
                $raw = Cms::db()->table('invoicestatuses as i')
                    ->leftJoin('trackstatuses as t', 't.id', '=', 'i.trackstatus_id')
                    ->where('i.generated_invoice', $latest->generated_invoice)
                    ->orderByDesc('i.id')->limit(40)
                    ->get(['i.id', 'i.date_update', 'i.created_at', 't.description', 't.branch_id', 'i.user_id', 'i.location', 'i.remarks']);
                $names = Cms::db()->table('users')->whereIn('id', $raw->pluck('user_id')->unique()->all())->get(['id', 'first_name', 'last_name'])
                    ->mapWithKeys(fn ($u) => [(int) $u->id => Cms::userName($u)]);
                $ours = ConnectorEvent::query()->whereIn('row_id', $raw->pluck('id')->all())->get()
                    ->mapWithKeys(fn ($e) => [(int) $e->row_id => trim(($e->payload['by']['name'] ?? '').(filled($e->payload['by']['role'] ?? null) ? ' ('.$e->payload['by']['role'].')' : ''))]);
                $rows = $raw->map(fn ($r) => [
                    'id' => $r->id, 'date' => substr((string) $r->date_update, 0, 10), 'status' => $r->description ?? '#?',
                    'by' => (int) $r->user_id === $userId
                        ? 'Dispatch System'.(($ours[(int) $r->id] ?? '') !== '' ? ' · '.$ours[(int) $r->id] : '')
                        : ($names[(int) $r->user_id] ?? 'their staff').' (#'.$r->user_id.')',
                    'ours' => (int) $r->user_id === $userId, 'abroad' => (int) $r->branch_id !== Settings::phBranchId(),
                    'location' => $r->location, 'remarks' => $r->remarks,
                ]);
            }
        } catch (Throwable $e) {
            $problem = Cms::clean($e->getMessage());
        }

        $events = ConnectorEvent::query()->whereIn('invoice', Cms::invoiceForms($this->box))->latest('id')->limit(40)->get()
            ->map(fn (ConnectorEvent $e) => [
                'at' => $e->happened_at?->setTimezone($tz)->format('M j · g:i A'),
                'got' => $e->created_at?->setTimezone($tz)->format('M j · g:i A'),
                'code' => $e->map_key, 'label' => $e->payload['label'] ?? null,
                'who' => trim(($e->payload['by']['name'] ?? '').(isset($e->payload['by']['role']) ? ' · '.$e->payload['by']['role'] : '')),
                'result' => $e->result, 'message' => $e->message, 'row' => $e->row_id,
                'undone' => (bool) $e->corrected_by,
            ]);

        return [
            'searched' => true, 'rows' => $rows, 'events' => $events, 'problem' => $problem,
            'invoice' => $latest->generated_invoice ?? $this->box, 'manual' => $latest->manual_invoice ?? null,
        ];
    }
}
