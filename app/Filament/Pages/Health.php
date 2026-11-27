<?php

namespace App\Filament\Pages;

use App\Connector\Explain;
use App\Connector\Health as HealthReport;
use Filament\Pages\Dashboard;
use Filament\Support\Icons\Heroicon;

/** Home page of the connector admin. */
class Health extends Dashboard
{
    protected static ?string $title = 'Health';

    protected static ?string $navigationLabel = 'Health';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedHeart;

    protected static ?int $navigationSort = 1;

    protected string $view = 'filament.pages.health';

    /** AI answers for the warnings, by their text. */
    public array $answers = [];

    public function explain(int $i): void
    {
        $w = HealthReport::report()['warnings'][$i] ?? null;
        if ($w === null) {
            return;
        }
        $this->answers[md5($w)] = Explain::ask('health', $w);
    }

    protected function getViewData(): array
    {
        $h = HealthReport::report();

        return [
            'h' => $h,
            'cards' => [
                ['Status', ($h['online'] ? '● ' : '○ ').$h['status'], $h['online'] ? 'is-good' : ($h['paired'] ? 'is-warn' : 'is-bad')],
                ['Mode', $h['mode_text'], ''],
                ['Version', $h['version'], ''],
                ['Rows added today', number_format($h['rows_today']), ''],
                ['Last received', $h['last_received_text'], ''],
                ['Database user', $h['cms']['user'] ?: '—', ''],
            ],
        ];
    }
}
