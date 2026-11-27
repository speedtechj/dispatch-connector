<x-filament-panels::page>
    @include('filament.pages.partials.style')
    <div class="dc">
        <div class="dc-grid">
            @foreach ($cards as [$label, $value, $class])
                <span class="dc-card"><small>{{ $label }}</small><b class="{{ $class }}">{{ $value }}</b></span>
            @endforeach
        </div>

        <span class="dc-note is-good">Everything Dispatch System sends shows below in Audit log. Nothing here can change the CMS except adding status rows.</span>

        @foreach ($h['warnings'] as $w)
            <span class="dc-note is-warn">! {{ $w }}</span>
        @endforeach

        <div class="dc-list">
            <span class="dc-row"><span>Location code</span><b>{{ $h['location']['code'] ? $h['location']['code'].' · '.$h['location']['name'] : '—' }}</b></span>
            <span class="dc-row"><span>CMS database</span><b class="{{ $h['cms']['ok'] ? '' : 'is-bad' }}">{{ $h['cms']['ok'] ? '✓' : '✗' }} {{ $h['cms']['database'] ?: '—' }}</b></span>
            <span class="dc-row"><span>What the database user may do</span><b>{{ $h['cms']['permissions'] ?? '—' }}</b></span>
            <span class="dc-row"><span>Shown in the CMS as</span><b>{{ $h['cms']['dispatch_user'] ?? '—' }}</b></span>
            <span class="dc-row"><span>Speed (last 200 events)</span><b>{{ $h['speed_ms'] === null ? '—' : $h['speed_ms'].' ms per event' }}</b></span>
            <span class="dc-row"><span>Waiting events</span><b>{{ collect($h['waiting'])->map(fn ($n, $k) => str_replace('_', ' ', $k).' '.$n)->implode(' · ') ?: 'none' }}</b></span>
        </div>
    </div>
</x-filament-panels::page>
