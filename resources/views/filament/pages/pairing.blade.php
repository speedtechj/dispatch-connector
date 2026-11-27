<x-filament-panels::page>
    @include('filament.pages.partials.style')
    <div class="dc">
        <div class="dc-pair">
            @if ($pairing)
                <span>
                    <b>Paired with Dispatch System</b>
                    <small>{{ parse_url($pairing->dispatch_url ?? '', PHP_URL_HOST) ?: 'Dispatch System' }} · since {{ $pairing->created_at->setTimezone(\App\Connector\Settings::cmsTimezone())->format('M j, Y') }} · token {{ $pairing->last_used_at ? 'used '.$pairing->last_used_at->diffForHumans() : 'not used yet' }}</small>
                </span>
            @else
                <span>
                    <b>Not paired yet</b>
                    <small>Make a code here, then type it in Dispatch System → Settings → Consolidator connections.</small>
                </span>
            @endif
            {{ $this->newCodeAction }}
            {{ $this->revokeAction }}
        </div>

        @if ($expires)
            <div class="dc-pair" wire:poll.15s>
                <span>
                    <small>Pairing code · type it in Dispatch System before {{ $expires->format('g:i A') }}</small>
                    <span class="dc-code">{{ $code }}</span>
                </span>
            </div>
        @elseif ($waiting)
            <span class="dc-note is-warn">A pairing code is waiting to be used until {{ $waiting->format('g:i A') }}. It is shown only once; make a new one if you lost it.</span>
        @endif

        <p class="dc-help">Tokens are stored hashed and the signing secret is encrypted. The pairing code is valid 10 minutes and works once. After 5 wrong tries it stops.</p>
    </div>
</x-filament-panels::page>
