@include('filament.pages.partials.style')
<div class="dc">
    <span class="dc-row"><code style="white-space: normal">{{ $line }}</code></span>
    <span class="dc-answer {{ $answer['ok'] ? '' : 'is-off' }}">{{ $answer['text'] }}</span>
    <p class="dc-help">Asked through Dispatch System. Only this line was sent: no names, phones or addresses.</p>
</div>
