@php
    $slug = (string) str(request()->route()?->getName())->afterLast('pages.');
    $sec = \App\Connector\HelpGuide::FOR_PAGE[$slug] ?? null;
@endphp
@if ($sec)
    <a href="{{ \App\Filament\Pages\HelpPage::getUrl(['sec' => $sec]) }}" title="Help / Tulong" aria-label="Help for this page"
       style="display: inline-grid; place-items: center; width: 36px; height: 36px; border-radius: 50%; background: #f6be00; color: #111a21; font-weight: 900; text-decoration: none">?</a>
@endif
