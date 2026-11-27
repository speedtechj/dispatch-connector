<x-filament-panels::page>
    @include('filament.pages.partials.style')
    <div class="dc">
        @foreach ($switches as $s)
            <button type="button" class="dc-switch" wire:click="toggle('{{ $s['key'] }}')" wire:loading.attr="disabled" role="switch" aria-checked="{{ $s['on'] ? 'true' : 'false' }}">
                <span><b>{{ $s['title'] }}</b><small>{{ $s['help'] }}</small></span>
                <span class="dc-track {{ $s['on'] ? 'is-on' : '' }}" aria-hidden="true"></span>
            </button>
        @endforeach

        <p class="dc-help">From .env on this server (change there, then: php artisan config:clear):</p>
<div class="dc-env">
            @foreach ($env as [$k, $v, $hint])
                <div>{{ $k }}={{ $v }}@if ($hint) <span>&nbsp;&nbsp;# {{ $hint }}</span>@endif</div>
            @endforeach
        </div>
    </div>
</x-filament-panels::page>
