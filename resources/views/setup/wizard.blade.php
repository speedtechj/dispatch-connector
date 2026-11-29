@extends('setup.layout')
@php
    $leads = [
        1 => "The login for this connector's admin page. Made here, not in a terminal.",
        2 => 'Where their CMS keeps its data. Use a MySQL user for the connector (step 3 shows how to make one).',
        3 => 'Read from MySQL itself. The connector needs to read, add status rows, and remove its own wrong rows. Nothing more.',
        4 => 'Read from their CMS: pick, do not type.',
        5 => 'Links this connector with Dispatch System. The code works once and stops after 10 minutes.',
        6 => 'Everything is set. Finish to lock this setup.',
    ];
@endphp
@section('body')
<div class="frame">
  <aside>
    @foreach ($steps as $n => [$t, $d])
      @php $cls = $n === $step ? 'is-cur' : ($status[$n] && $n < 6 ? 'is-done' : ''); if ($n > $open) $cls .= ' is-locked'; @endphp
      <a class="st {{ $cls }}" href="/setup?step={{ $n }}" @if ($n === $step) aria-current="step" @endif>
        <span class="dot">{{ $status[$n] && $n < 6 && $n !== $step ? '✓' : $n }}</span>
        <span><b>{{ $t }}</b><small>{{ $d }}</small></span>
      </a>
    @endforeach
  </aside>

  <main>
    <div>
      <span class="kicker">Step {{ $step }} of 6 · <a href="/setup/help?sec={{ $step === 5 ? 'pair' : 'wizard' }}" target="_blank" rel="noopener">Need help? / Tulong</a></span>
      <h1>{{ $steps[$step][0] }}</h1>
      <p class="lead">{{ $leads[$step] }}</p>
    </div>

    @if (session('good'))<div class="note good">✓ {{ session('good') }}</div>@endif
    @if (session('bad'))<div class="note bad">✗ {{ session('bad') }}</div>@endif
    @if ($errors->any())<div class="note bad">✗ {{ $errors->first() }}</div>@endif

    {{-- 1 · Admin login --}}
    @if ($step === 1)
      @if ($status[1])
        <div class="note good">✓ An admin login is already made. Go on, or add another one below.</div>
      @endif
      <form method="post" action="/setup" id="f">
        @csrf <input type="hidden" name="action" value="admin">
        <div class="grid">
          <label><span>Your name</span><input name="name" value="{{ old('name') }}" required autocomplete="name"></label>
          <label><span>Email</span><input type="email" name="email" value="{{ old('email') }}" required autocomplete="email"></label>
          <label><span>Password</span><input type="password" name="password" required minlength="12" autocomplete="new-password"><small>At least 12 letters</small></label>
          <label><span>Type it again</span><input type="password" name="password_confirmation" required autocomplete="new-password"></label>
        </div>
      </form>
      <div class="foot">
        @if ($status[1])<a class="btn btn-plain" href="/setup?step=2">Skip →</a>@endif
        <button class="btn btn-go right" form="f">{{ $status[1] ? 'Add this admin' : 'Next →' }}</button>
      </div>
    @endif

    {{-- 2 · CMS database --}}
    @if ($step === 2)
      <form method="post" action="/setup" id="f">
        @csrf <input type="hidden" name="action" value="cms">
        <div class="grid">
          <label><span>Server</span><input class="mono" name="host" value="{{ old('host', $db['host']) }}" required><small>Same server as the CMS: leave localhost</small></label>
          <label><span>Port</span><input class="mono" name="port" value="{{ old('port', $db['port']) }}" inputmode="numeric"><small>Usually 3306</small></label>
          <label><span>Database</span><input class="mono" name="database" value="{{ old('database', $db['database']) }}" required placeholder="cmscalgary"><small>Plesk → Databases shows the name</small></label>
          <label><span>MySQL user</span><input class="mono" name="username" value="{{ old('username', $db['username']) }}" required placeholder="dispatch_connector"><small>Not root, not the CMS app's own user</small></label>
          <label><span>Password</span><input class="mono" type="password" name="password" autocomplete="new-password" placeholder="{{ $db['has_password'] ? '•••••••• (saved, leave empty to keep)' : '' }}"><small>From Plesk → User Management</small></label>
        </div>
      </form>
      <div class="note plain">Saved only in this server's .env. Never shown again on screen and never sent to Dispatch System.</div>
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=1">← Back</a>
        <button class="btn btn-dark" form="f">{{ $status[2] ? 'Test again and save' : 'Test connection and save' }}</button>
        @if ($status[2])<a class="btn btn-go right" href="/setup?step=3">Next →</a>@else<button class="btn right" disabled>Next →</button>@endif
      </div>
    @endif

    {{-- 3 · Permissions --}}
    @if ($step === 3)
      @isset($problem)
        <div class="note bad">✗ {{ $problem }}</div>
      @else
        @unless ($grants->checked())
          <div class="note warn">This database is not MySQL, so the permissions cannot be read. Go on.</div>
        @endunless
        <div class="checks">
          @foreach ($checks as $c)
            @php [$t, $why, $ok] = $c; $soft = $c[3] ?? null; $need = in_array($why, ['SELECT', 'INSERT'], true) && ! str_contains($t, 'activity'); @endphp
            <div class="check {{ $ok ? 'ok' : ($need ? 'no' : 'soft') }}"><b>{{ $ok ? '✓' : ($need ? '✗' : '!') }}</b><span>{{ $t }}</span><small>{{ $ok ? $why : ($soft ?? $why) }}</small></div>
          @endforeach
        </div>
        @if ($grants->missing() || ! $grants->can('DELETE', 'invoicestatuses'))
          <div class="note warn">
            <b>{{ $grants->missing() ? 'Fix it one of two ways, then press Check again' : 'Optional: allow it to remove its own wrong row' }}</b>
            <details open>
              <summary>Easy: the Plesk screen</summary>
              <ol style="margin: 4px 0 0; padding-left: 20px">
                <li>Plesk → Databases → {{ config('database.connections.cms.database') }} → <b>User Management</b> → Add Database User</li>
                <li>Name <b>dispatch_connector</b>, a long password (then use it in step 2)</li>
                <li>Role <b>Custom</b>: tick only <b>SELECT, INSERT, DELETE</b> → OK</li>
              </ol>
              <small>Easy, but INSERT and DELETE then cover all their tables. The connector still only adds status rows and removes its own wrong rows.</small>
            </details>
            <details>
              <summary>Strict: plesk db (only the tables it needs)</summary>
              <pre id="sql">{{ $sql }}</pre>
              <button type="button" class="btn btn-plain" style="height: 34px; margin-top: 8px" onclick="navigator.clipboard.writeText(document.getElementById('sql').innerText); this.textContent = '✓ Copied'">⧉ Copy</button>
              <small> SSH → <span class="mono">plesk db</span> → paste.</small>
            </details>
          </div>
        @endif
      @endisset
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=2">← Back</a>
        <a class="btn btn-dark" href="/setup?step=3">↻ Check again</a>
        @if ($status[3])<a class="btn btn-go right" href="/setup?step=4">Next →</a>@else<button class="btn right" disabled>Next →</button>@endif
      </div>
    @endif

    {{-- 4 · Consolidator --}}
    @if ($step === 4)
      <form method="post" action="/setup" id="f">
        @csrf <input type="hidden" name="action" value="consolidator">
        <div class="grid">
          <label><span>Location code (from their locationcodes)</span>
            <select name="location_code" required>
              @foreach ($codes as $c => $place)<option value="{{ $c }}" @selected(old('location_code', \App\Connector\Settings::locationCode()) == $c)>{{ $c }} · {{ $place }}</option>@endforeach
            </select>
            <small>Must be the same code as in Dispatch System → Consolidators.</small></label>
          <label><span>Their time zone (CMS app)</span>
            <select name="cms_timezone">
              @foreach ($zones as $z => $zl)<option value="{{ $z }}" @selected(\App\Connector\Settings::cmsTimezone() === $z)>{{ $zl }}</option>@endforeach
            </select>
            <small>Scan dates use Manila time.</small></label>
        </div>

        <div style="display: flex; flex-direction: column; gap: 8px; margin-top: 18px; max-width: 880px">
          <span style="font-size: 13px; font-weight: 700">Shown as "updated by" in their CMS</span>
          <div class="search"><input form="s" name="q" value="{{ $q }}" placeholder="Search their users (name or email)" aria-label="Search their users"><button form="s" class="btn btn-plain">⌕ Search</button></div>
          <div class="pick">
            @forelse ($users as $u)
              <label class="opt"><input type="radio" name="cms_user_id" value="{{ $u->id }}" required @checked(old('cms_user_id', \App\Connector\Settings::cmsUserId()) == $u->id)><b>{{ trim($u->first_name.' '.$u->last_name) }}</b><span style="color: #64748b">{{ $u->email }}</span><small>#{{ $u->id }}</small></label>
            @empty
              <span class="help" style="padding: 6px 8px">No user matches "{{ $q }}".</span>
            @endforelse
          </div>
          <small class="help">Not in the list? Their staff add a user named <b>Dispatch System</b> in their CMS admin (Users → Add), then search again. Nobody signs in with it.</small>
        </div>

        <div style="display: flex; flex-direction: column; gap: 8px; margin-top: 18px">
          <span style="font-size: 13px; font-weight: 700">Which statuses are the Philippines ones?</span>
          <div class="cards">
            @foreach ($branches as $b)
              <label class="card"><input type="radio" name="ph_branch_id" value="{{ $b->id }}" @checked(\App\Connector\Settings::phBranchId() === $b->id)><span><b>Branch {{ $b->id }} · {{ $b->active }} active</b><small>{{ $b->sample }}</small></span></label>
            @endforeach
          </div>
        </div>
      </form>
      <form method="get" action="/setup" id="s"><input type="hidden" name="step" value="4"></form>
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=3">← Back</a>
        <button class="btn btn-go right" form="f">Save and next →</button>
      </div>
    @endif

    {{-- 5 · Connect to Dispatch --}}
    @if ($step === 5)
      <div class="pair">
        <div class="dark">
          <span class="y">Type these two in Dispatch System → Settings → Consolidator connections</span>
          <span><small>Connector address</small>
            <span class="copyrow"><span id="addr">{{ $address }}</span><button type="button" class="copy" onclick="navigator.clipboard.writeText(document.getElementById('addr').innerText); this.textContent = '✓'">⧉ Copy</button></span></span>
          @if ($pairing)
            <span><small>Pairing code</small><span class="code" style="font-size: 26px">used ✓</span></span>
          @else
            <span><small>Pairing code · works once · until {{ $expires?->setTimezone(\App\Connector\Settings::cmsTimezone())->format('g:i A') }}</small><span class="code">{{ $code }}</span></span>
          @endif
        </div>
        <div class="wait {{ $pairing ? 'ok' : '' }}" id="wait">
          <b>{{ $pairing ? '✓ Paired with Dispatch System' : '◌ Waiting for Dispatch System…' }}</b>
          <span style="color: #475569; font-size: 13.5px">{{ $pairing ? (parse_url((string) $pairing->dispatch_url, PHP_URL_HOST) ?: 'Dispatch System').' · '.$pairing->created_at->diffForHumans() : 'Nothing to do here: once the code is typed in Dispatch System, this page turns green by itself.' }}</span>
          @unless ($pairing)
            <form method="post" action="/setup">@csrf<input type="hidden" name="action" value="new_code"><button class="btn btn-plain" style="height: 36px">New code</button></form>
          @endunless
        </div>
      </div>
      <div class="note plain">Dispatch System then reads their statuses and opens the mapping with ✨ suggestions. You can also finish now and pair later (Admin → Pairing and tokens).</div>
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=4">← Back</a>
        <a class="btn {{ $pairing ? 'btn-go' : 'btn-plain' }} right" href="/setup?step=6">{{ $pairing ? 'Next →' : 'Pair later →' }}</a>
      </div>
      @unless ($pairing)
        <script>
          setInterval(async () => {
            try { const r = await fetch('/setup/status', { headers: { Accept: 'application/json' } }); if ((await r.json()).paired) location.reload(); } catch (e) {}
          }, 3000);
        </script>
      @endunless
    @endif

    {{-- 6 · Done --}}
    @if ($step === 6)
      <div class="checks">
        @foreach ($summary as [$t, $v])<div class="check ok"><b>✓</b><span>{{ $t }}</span><small style="opacity: 1; font-weight: 700">{{ $v }}</small></div>@endforeach
      </div>
      <div class="note plain">Finishing locks this setup. To change something later: Admin → Settings → Run setup again (admins only). Turn on Scheduled Tasks in Plesk's Laravel Toolkit: it retries waiting events every 10 minutes.</div>
      <form method="post" action="/setup" id="f">@csrf<input type="hidden" name="action" value="finish"></form>
      <div class="foot">
        <a class="btn btn-plain" href="/setup?step=5">← Back</a>
        <button class="btn btn-go right" form="f">Finish and open the admin →</button>
      </div>
    @endif
  </main>
</div>
@endsection
