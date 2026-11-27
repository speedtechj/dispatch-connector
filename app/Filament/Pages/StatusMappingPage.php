<?php

namespace App\Filament\Pages;

use App\Connector\Cms;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Throwable;

/** Read only here: the mapping is made in Dispatch System and sent to the connector. */
class StatusMappingPage extends Page
{
    protected static ?string $title = 'Status mapping (read only here)';

    protected static ?string $navigationLabel = 'Status mapping';

    protected static ?string $slug = 'status-mapping';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedArrowsRightLeft;

    protected static ?int $navigationSort = 3;

    protected string $view = 'filament.pages.status-mapping';

    protected function getViewData(): array
    {
        try {
            $their = collect(Cms::statuses())->keyBy('id');
            $problem = null;
        } catch (Throwable $e) {
            $their = collect();
            $problem = Cms::clean($e->getMessage());
        }

        $rows = Mapping::query()->orderBy('key')->get()->map(function (Mapping $m) use ($their) {
            $s = $m->trackstatus_id ? $their->get($m->trackstatus_id) : null;

            return [
                'key' => $m->key,
                'their' => $m->skip ? "Don't send" : ($s ? '#'.$s['id'].' '.$s['description'] : ($m->trackstatus_id ? '#'.$m->trackstatus_id.' (not found)' : '—')),
                'class' => $m->skip ? 'is-off' : ($m->trackstatus_id && (! $s || ! $s['is_active']) ? 'is-bad' : ''),
                'source' => ['code' => 'by their status code', 'created' => 'added by Dispatch System'][$m->source] ?? null,
            ];
        });

        return [
            'rows' => $rows,
            'problem' => $problem,
            'waiting' => ConnectorEvent::query()->where('result', 'needs_mapping')->selectRaw('map_key, count(*) as n')->groupBy('map_key')->pluck('n', 'map_key'),
        ];
    }
}
