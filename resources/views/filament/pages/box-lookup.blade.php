<x-filament-panels::page>
    @include('filament.pages.partials.style')
    <div class="dc">
        <form wire:submit="find" class="dc-search">
            <input type="text" wire:model="draft" placeholder="Box number (generated or manual invoice)" aria-label="Box number" autofocus>
            <button type="submit" class="dc-btn">⌕ Find</button>
        </form>
        <p class="dc-help">Left: what their customer sees (their CMS). Right: what Dispatch System sent for this box and what the connector did.</p>

        @if ($searched)
            @if ($problem)
                <span class="dc-note is-warn">! CMS database: {{ $problem }}</span>
            @endif
            <div class="dc-two">
                <section class="dc-list">
                    <b class="dc-h">Their CMS · box {{ $invoice }}@if ($manual) · manual {{ $manual }}@endif</b>
                    @forelse ($rows as $r)
                        <div class="dc-line {{ $r['ours'] ? 'is-ours' : '' }}">
                            <span class="dc-line__top"><b>{{ $r['status'] }}</b><small>{{ $r['date'] }} · row {{ $r['id'] }}</small></span>
                            <small>{{ $r['by'] }}@if ($r['location']) · {{ $r['location'] }}@endif @if ($r['abroad']) · abroad/customs status @endif</small>
                            @if ($r['remarks'])<small class="dc-remark">"{{ $r['remarks'] }}"</small>@endif
                        </div>
                    @empty
                        <span class="dc-note is-warn">No status rows for this box in their CMS.</span>
                    @endforelse
                </section>
                <section class="dc-list">
                    <b class="dc-h">From Dispatch System · {{ $events->count() }} event(s)</b>
                    @forelse ($events as $e)
                        <div class="dc-line">
                            <span class="dc-line__top"><b>{{ $e['label'] ?? $e['code'] }}</b><span class="dc-pill is-{{ $e['undone'] ? 'undone' : $e['result'] }}">{{ $e['undone'] ? 'Undone' : (\App\Filament\Pages\AuditLogPage::RESULTS[$e['result']] ?? $e['result']) }}</span></span>
                            <small>Happened {{ $e['at'] }} · received {{ $e['got'] }}@if ($e['who']) · {{ $e['who'] }}@endif @if ($e['row']) · row {{ $e['row'] }}@endif @if ($e['undone']) · undone later @endif</small>
                            @if ($e['message'])<small>{{ $e['message'] }}</small>@endif
                        </div>
                    @empty
                        <span class="dc-note is-warn">Nothing from Dispatch System for this box yet.</span>
                    @endforelse
                </section>
            </div>
        @endif
    </div>
</x-filament-panels::page>
