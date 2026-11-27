<x-filament-panels::page>
    @include('filament.pages.partials.style')
    <div class="dc">
        <p class="dc-help">Made in Dispatch System → Settings, sent here at pairing and on every change. Shown so their staff know which of their statuses Dispatch System uses.</p>

        @if ($problem)
            <span class="dc-note is-warn">! CMS database: {{ $problem }}</span>
        @endif

        @foreach ($waiting as $key => $n)
            <span class="dc-note is-warn">! {{ $n }} event(s) wait for a status for <code>{{ $key }}</code>. Map it in Dispatch System; they are sent right after.</span>
        @endforeach

        <div class="dc-list">
            @forelse ($rows as $r)
                <span class="dc-row">
                    <code>{{ $r['key'] }}</code>
                    <span class="{{ $r['class'] }}">{{ $r['their'] }}@if ($r['source'])<small class="dc-help"> · {{ $r['source'] }}</small>@endif</span>
                </span>
            @empty
                <span class="dc-note is-warn">No mapping yet. It comes from Dispatch System after pairing.</span>
            @endforelse
        </div>
    </div>
</x-filament-panels::page>
