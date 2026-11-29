{{-- C10 · the Help guide (board 86). Used by Admin → Help and, before sign-in, by /setup/help. --}}
@php
    $L = $g['lang']; $ui = $g['ui']; $cur = $g['cur']; $u = $g['url'];
    $foundIds = collect($g['found'])->pluck('id')->all();
@endphp
<style>
  .hg { --navy: #0e2433; --signal: #f6be00; --ink: #111a21; --line: #e2e8f0; --muted: #64748b; color: var(--navy); font-size: 15px; line-height: 1.55; }
  .hg * { box-sizing: border-box; }
  .hg-top { display: flex; flex-wrap: wrap; align-items: center; gap: 12px; margin-bottom: 18px; }
  .hg-top .t { flex: 1; min-width: 260px; } .hg-top .t b { display: block; font-size: 22px; font-weight: 900; } .hg-top .t small { color: var(--muted); }
  .hg-lang { display: flex; padding: 4px; border-radius: 12px; background: #f6f8fa; box-shadow: inset 0 0 0 1px var(--line); }
  .hg-lang a { padding: 7px 16px; border-radius: 9px; font-weight: 700; font-size: 14px; text-decoration: none; color: var(--navy); }
  .hg-lang a.on { background: var(--navy); color: #fff; }
  .hg-btn { display: inline-flex; align-items: center; gap: 6px; height: 42px; padding: 0 16px; border-radius: 12px; border: 0; font: inherit; font-weight: 700; font-size: 14px; cursor: pointer; text-decoration: none; background: #fff; color: var(--navy); box-shadow: inset 0 0 0 1px #cbd5e1; }
  .hg-btn.dark { background: var(--navy); color: #fff; box-shadow: none; }
  .hg-body { display: flex; gap: 28px; align-items: flex-start; }
  .hg-aside { flex: 0 0 290px; display: flex; flex-direction: column; gap: 4px; position: sticky; top: 80px; }
  .hg-aside form { display: flex; gap: 6px; margin-bottom: 6px; }
  .hg-aside input { flex: 1; min-width: 0; height: 42px; padding: 0 12px; border-radius: 11px; border: 0; box-shadow: inset 0 0 0 1px #cbd5e1; font: inherit; background: #fff; color: var(--navy); }
  .hg-grp { margin: 10px 4px 2px; font-size: 11.5px; font-weight: 800; color: #94a3b8; }
  .hg-item { display: flex; align-items: center; gap: 10px; padding: 10px 12px; border-radius: 12px; text-decoration: none; color: var(--navy); font-weight: 700; font-size: 14px; }
  .hg-item:hover { background: #f6f8fa; } .hg-item.on { background: var(--navy); color: #fff; } .hg-item small { margin-left: auto; font-weight: 500; opacity: .65; font-size: 11.5px; }
  .hg-art { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 14px; }
  .hg-art h2 { display: flex; align-items: center; gap: 12px; margin: 0; font-size: 26px; font-weight: 900; }
  .hg-art h2 i { display: grid; place-items: center; width: 46px; height: 46px; border-radius: 14px; background: var(--signal); color: var(--ink); font-style: normal; font-size: 22px; }
  .hg-intro { margin: 0; max-width: 900px; font-size: 16px; color: #475569; }
  .hg-steps { margin: 0; padding: 0; list-style: none; display: flex; flex-direction: column; gap: 12px; }
  .hg-step { display: flex; gap: 16px; padding: 16px 20px; border-radius: 16px; background: #f6f8fa; box-shadow: inset 0 0 0 1px var(--line); }
  .hg-n { flex: 0 0 32px; height: 32px; border-radius: 50%; display: grid; place-items: center; background: var(--navy); color: #fff; font-weight: 900; font-size: 13px; }
  .hg-step .c { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 8px; } .hg-step .c > b { font-size: 16px; } .hg-step .c > span { color: #475569; }
  .hg-code { display: flex; align-items: center; gap: 10px; padding: 11px 14px; border-radius: 12px; background: var(--ink); color: #e9f1f7; font: 13px ui-monospace, SFMono-Regular, Menlo, monospace; }
  .hg-code code { flex: 1; word-break: break-all; } .hg-code button { flex-shrink: 0; height: 32px; padding: 0 12px; border: 0; border-radius: 8px; background: rgb(255 255 255 / .12); color: #fff; font: 700 12px ui-sans-serif, system-ui, sans-serif; cursor: pointer; }
  .hg-pic { margin: 0; display: flex; flex-direction: column; gap: 6px; } .hg-pic a { width: fit-content; max-width: 100%; display: block; }
  .hg-pic img { display: block; width: 680px; max-width: 100%; height: auto; border-radius: 12px; box-shadow: 0 0 0 1px #cbd5e1; background: #fff; }
  .hg-pic figcaption { font-size: 12.5px; color: var(--muted); }
  .hg-sk { max-width: 760px; border-radius: 12px; overflow: hidden; background: #fff; box-shadow: 0 0 0 1px #cbd5e1; }
  .hg-sk .path { display: flex; flex-wrap: wrap; align-items: center; gap: 6px; padding: 8px 12px; background: #eef2f6; font-size: 12px; color: #475569; }
  .hg-sk .path b.c { padding: 2px 7px; border-radius: 6px; background: #fff; color: var(--navy); box-shadow: 0 0 0 1px var(--line); }
  .hg-sk .in { display: flex; flex-direction: column; gap: 8px; padding: 14px 16px; }
  .hg-sk .f { display: grid; grid-template-columns: 150px 1fr; gap: 12px; align-items: center; font-size: 13px; } .hg-sk .f span { color: var(--muted); }
  .hg-sk .f code { padding: 7px 11px; border-radius: 9px; background: #f6f8fa; box-shadow: inset 0 0 0 1px var(--line); font-size: 12.5px; word-break: break-all; }
  .hg-sk .go { display: flex; align-items: center; gap: 10px; } .hg-sk .go b { padding: 8px 16px; border-radius: 10px; background: var(--signal); color: var(--ink); box-shadow: 0 0 0 4px rgb(246 190 0 / .3); font-size: 13px; } .hg-sk .go small { color: #b97412; font-size: 12px; }
  .hg-sk .out { padding: 8px 12px; border-radius: 9px; background: var(--ink); color: #e9f1f7; font: 12px ui-monospace, Menlo, monospace; }
  .hg-flow { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; max-width: 900px; padding: 14px; border-radius: 12px; background: #fff; box-shadow: 0 0 0 1px #cbd5e1; font-size: 13px; }
  .hg-flow span { display: flex; flex-direction: column; padding: 10px 14px; border-radius: 12px; } .hg-flow small { opacity: .75; } .hg-flow em { font-style: normal; font-size: 18px; color: #94a3b8; font-weight: 800; }
  .hg-foot { display: flex; flex-wrap: wrap; align-items: center; gap: 12px; padding-top: 14px; border-top: 1px solid #f1f5f9; }
  .hg-note { padding: 10px 14px; border-radius: 12px; background: #fff6d6; color: #8a6400; font-size: 13.5px; box-shadow: inset 0 0 0 1px rgb(246 190 0 / .4); }
  .hg a:focus-visible, .hg button:focus-visible, .hg input:focus-visible { outline: 3px solid var(--signal); outline-offset: 2px; }
  @media (max-width: 1000px) { .hg-body { flex-direction: column; } .hg-aside { position: static; width: 100%; flex-basis: auto; } .hg-sk .f { grid-template-columns: 1fr; } }
  @media print { .fi-sidebar, .fi-topbar, .fi-header, .hg-aside, .hg-tools, .hg-foot { display: none !important; } .hg-step { break-inside: avoid; } .fi-main { padding: 0 !important; } }
</style>
<div class="hg">
  <div class="hg-top">
    <span class="t"><b>{{ $ui['h'] }}</b><small>{{ $ui['sub'] }}</small></span>
    <span class="hg-tools" style="display: flex; gap: 10px; align-items: center">
      <nav class="hg-lang" aria-label="Language">
        @foreach (\App\Connector\HelpGuide::LANGS as $k => $name)
          <a href="{{ $u(['lang' => $k]) }}" class="{{ $L === $k ? 'on' : '' }}" @if ($L === $k) aria-current="true" @endif>{{ $name }}</a>
        @endforeach
      </nav>
      <button type="button" class="hg-btn" onclick="window.print()">⎙ {{ $ui['print'] }}</button>
    </span>
  </div>
  @if ($g['setup'])
    <p class="hg-note">{{ $ui['setup_only'] }} <a href="{{ url('setup') }}" style="font-weight: 800">← {{ $ui['back_setup'] }}</a></p>
  @endif
  <div class="hg-body">
    <aside class="hg-aside">
      <form method="get" action="{{ $u([]) }}" role="search">
        <input type="hidden" name="lang" value="{{ $L }}">
        <input type="search" name="q" value="{{ $g['q'] }}" placeholder="⌕ {{ $ui['search'] }}" aria-label="{{ $ui['search'] }}">
        <button type="submit" class="hg-btn">{{ $ui['q_btn'] }}</button>
      </form>
      @if ($g['q'] !== '')
        <a href="{{ $u(['q' => '']) }}" class="hg-item" style="font-weight: 600">✕ {{ $ui['clear'] }}: “{{ $g['q'] }}”</a>
      @endif
      @foreach ($g['groups'] as $gk => $gname)
        @php($items = collect($g['found'])->where('group', $gk))
        @if ($items->isNotEmpty())
          <span class="hg-grp">{{ $gname[$L] }}</span>
          @foreach ($items as $s)
            <a href="{{ $u(['sec' => $s['id']]) }}" class="hg-item {{ $s['id'] === $cur['id'] ? 'on' : '' }}" @if ($s['id'] === $cur['id']) aria-current="page" @endif>
              <span>{{ $s['icon'] }}</span><span>{{ $s['t'][$L] }}</span><small>{{ count($s['steps']) }} {{ $ui['steps'] }}</small></a>
          @endforeach
        @endif
      @endforeach
      @if (! $g['found'])
        <p class="hg-note">{{ $ui['none'] }}</p>
      @endif
    </aside>

    <article class="hg-art">
      <h2><i aria-hidden="true">{{ $cur['icon'] }}</i>{{ $cur['t'][$L] }}</h2>
      <p class="hg-intro">{{ $cur['intro'][$L] }}</p>
      <ol class="hg-steps">
        @foreach ($cur['steps'] as $i => $st)
          <li class="hg-step">
            <span class="hg-n" aria-hidden="true">{{ $i + 1 }}</span>
            <span class="c">
              <b>{{ $st['t'][$L] }}</b>
              <span>{{ $st['d'][$L] }}</span>
              @if (! empty($st['flow']))
                <span class="hg-flow" role="img" aria-label="Dispatch System → Dispatch connector → CMS database → tracking page">
                  <span style="background: var(--navy); color: #fff"><b>Dispatch System</b><small>scans · trips · delivered</small></span><em>→</em>
                  <span style="background: var(--signal); color: var(--ink)"><b>Dispatch connector</b><small>{{ $L === 'en' ? 'on your server' : 'sa server ninyo' }}</small></span><em>→</em>
                  <span style="background: #e8f1fb; color: #2f6fb0"><b>CMS database</b><small>invoicestatuses</small></span><em>→</em>
                  <span style="background: rgb(23 137 94 / .12); color: #0f6e4a"><b>{{ $L === 'en' ? 'Your tracking page' : 'Tracking page ninyo' }}</b><small>{{ $L === 'en' ? 'your customers see it' : 'makikita ng customer' }}</small></span>
                </span>
              @endif
              @if (! empty($st['sk']))
                <span class="hg-sk" role="img" aria-label="{{ $ui['plesk'] }}: {{ implode(' › ', $st['sk']['path']) }}">
                  <span class="path"><b>Plesk</b>@foreach ($st['sk']['path'] as $c)<span>›</span><b class="c">{{ $c }}</b>@endforeach</span>
                  <span class="in">
                    @foreach ($st['sk']['fields'] as [$k, $v])<span class="f"><span>{{ $k }}</span><code>{{ $v }}</code></span>@endforeach
                    <span class="go"><b>{{ $st['sk']['btn'] }}</b><small>← {{ $ui['click'] }}</small></span>
                    @if (! empty($st['sk']['out']))<span class="out">{{ $st['sk']['out'] }}</span>@endif
                  </span>
                </span>
              @endif
              @if (! empty($st['img']))
                <figure class="hg-pic">
                  <a href="{{ asset($st['img']) }}" target="_blank" rel="noopener"><img src="{{ asset($st['img']) }}" alt="{{ $st['cap'][$L] ?? $st['t'][$L] }}" loading="lazy"></a>
                  <figcaption>📷 {{ $st['cap'][$L] ?? '' }} · <a href="{{ asset($st['img']) }}" target="_blank" rel="noopener">{{ $ui['open_big'] }}</a></figcaption>
                </figure>
              @endif
              @if (! empty($st['code']))
                <span class="hg-code"><code>{{ $st['code'] }}</code>
                  <button type="button" data-done="✓ {{ $ui['copied'] }}" onclick="navigator.clipboard && navigator.clipboard.writeText(this.previousElementSibling.textContent); this.textContent = this.dataset.done">{{ $ui['copy'] }}</button></span>
              @endif
            </span>
          </li>
        @endforeach
      </ol>
      <div class="hg-foot">
        @if ($g['next'])
          <a href="{{ $u(['sec' => $g['next']['id'], 'q' => '']) }}" class="hg-btn dark" style="margin-left: auto">{{ $ui['next'] }}: {{ $g['next']['t'][$L] }} →</a>
        @elseif ($g['setup'])
          <a href="{{ url('setup') }}" class="hg-btn dark" style="margin-left: auto">← {{ $ui['back_setup'] }}</a>
        @endif
      </div>
    </article>
  </div>
</div>
