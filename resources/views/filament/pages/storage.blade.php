<x-filament-panels::page>
    @include('filament.pages.partials.style')
    @php
        $h = fn ($b) => \App\Connector\Storage::human($b);
        $pct = fn ($a, $b) => $b ? max(2, min(100, round($a / $b * 100))) : 0;
        $used = $space['db'] + $space['backups'] + $space['archives'] + $space['logs'];
    @endphp
    <div class="dc">
        <div class="dc-grid dc-grid--4">
            <span class="dc-card"><small>Free on this server</small><b class="{{ $space['free'] !== null && $space['free'] < 2 * 1024 ** 3 ? 'is-bad' : '' }}">{{ $h($space['free']) }}</b>
                <span class="dc-bar"><span class="is-good" style="width: {{ $pct($space['free'] ?? 0, $space['total']) }}%"></span></span><small>of {{ $h($space['total']) }} disk · shared with their CMS</small></span>
            <span class="dc-card"><small>Connector database</small><b>{{ $h($space['db']) }}</b>
                <span class="dc-bar"><span class="{{ $space['db'] > 400 * 1024 ** 2 ? 'is-warn' : 'is-good' }}" style="width: {{ $pct($space['db'], 1024 ** 3) }}%"></span></span><small>events + audit log</small></span>
            <span class="dc-card"><small>Backups and archives</small><b>{{ $h($space['backups'] + $space['archives']) }}</b>
                <span class="dc-bar"><span class="is-blue" style="width: {{ $pct($space['backups'] + $space['archives'], 1024 ** 3) }}%"></span></span><small>{{ $backups->count() }} compressed backup(s) · archives not yet removed</small></span>
            <span class="dc-card"><small>Logs</small><b>{{ $h($space['logs']) }}</b>
                <span class="dc-bar"><span class="is-gray" style="width: {{ $pct($space['logs'], 100 * 1024 ** 2) }}%"></span></span><small>one file a day · {{ $keeps['keep_log_days']['opts'][$keeps['keep_log_days']['now']] ?? '' }} kept</small></span>
        </div>

        <div class="dc-tabs">
            @foreach (['arc' => 'Archive', 'open' => 'Open an archive file', 'back' => 'Backups'] as $k => $t)
                <button type="button" wire:click="setTab('{{ $k }}')" class="dc-tab {{ $tab === $k ? 'is-on' : '' }}">{{ $t }}</button>
            @endforeach
        </div>

        @if ($tab === 'arc')
            <div class="dc-two dc-two--wide">
                <section class="dc-box">
                    <b class="dc-h2">Archive old log lines</b>
                    <p class="dc-help">Only the connector's own log (events and audit lines). Their CMS, the box statuses the customer sees, is never touched.</p>
                    <span class="dc-step">1 · Which lines</span>
                    <div class="dc-grid dc-grid--4">
                        @foreach ($periods as $k => [$t, $d])
                            <button type="button" wire:click="setPeriod('{{ $k }}')" class="dc-choice {{ $period === $k ? 'is-on' : '' }}"><b>{{ $t }}</b><small>{{ $d }}</small></button>
                        @endforeach
                    </div>
                    @if ($period === 'pick')
                        <div class="dc-dates"><label>From <input type="date" wire:model.live="from"></label><label>To <input type="date" wire:model.live="to"></label></div>
                    @endif
                    @if ($preview)
                        <div class="dc-grid dc-grid--4">
                            <span class="dc-mini"><small>Period</small><b>{{ $rangeText }}</b></span>
                            <span class="dc-mini"><small>Events</small><b>{{ number_format($preview['events']) }}</b></span>
                            <span class="dc-mini"><small>Audit lines</small><b>{{ number_format($preview['audit']) }}</b></span>
                            <span class="dc-mini"><small>Archive file</small><b>≈ {{ $h($preview['zip']) }}</b></span>
                        </div>
                    @endif

                    <span class="dc-step">2 · Make the archive file</span>
                    <span class="dc-inline">
                        <button type="button" wire:click="makeArchive" wire:loading.attr="disabled" class="dc-btn2 {{ $madeArchive ? 'is-done' : 'is-dark' }}">
                            <span wire:loading.remove wire:target="makeArchive">{{ $madeArchive ? '✓ Archive file made' : 'Make the archive' }}</span><span wire:loading wire:target="makeArchive">Making…</span>
                        </button>
                        <small class="dc-help">.zip with the lines as a small SQLite file, the same as CSV for Excel, and checksums</small>
                    </span>

                    @if ($madeArchive && ! $madeArchive->rows_deleted_at)
                        <span class="dc-step">3 · Download it to your computer</span>
                        <span class="dc-file">
                            <span class="dc-file__icon">🗜</span>
                            <span class="dc-file__name"><b>{{ $madeArchive->file }}</b><small>{{ $h($madeArchive->size) }} · {{ number_format($madeArchive->events) }} events + {{ number_format($madeArchive->audit_lines) }} audit lines · sha256 {{ substr($madeArchive->sha256, 0, 12) }}…</small></span>
                            <button type="button" wire:click="download({{ $madeArchive->id }})" class="dc-btn2 {{ $madeArchive->downloaded_at ? 'is-done' : 'is-go' }}">{{ $madeArchive->downloaded_at ? '✓ Downloaded' : '⬇ Download' }}</button>
                        </span>

                        <span class="dc-step">4 · Delete these lines from the server</span>
                        <label class="dc-tick {{ $saved ? 'is-on' : '' }} {{ $madeArchive->downloaded_at ? '' : 'is-off' }}">
                            <input type="checkbox" wire:model.live="saved" @disabled(! $madeArchive->downloaded_at)>
                            <span>I have the file saved on my computer (or a drive). I know these lines leave the server.</span>
                        </label>
                        <span class="dc-inline">
                            <button type="button" wire:click="deleteRows({{ $madeArchive->id }})" wire:confirm="Delete {{ number_format($madeArchive->events) }} events and {{ number_format($madeArchive->audit_lines) }} audit lines from the server?" class="dc-btn2 {{ $madeArchive->downloaded_at && $saved ? 'is-red' : 'is-off' }}" @disabled(! $madeArchive->downloaded_at || ! $saved)>Delete {{ number_format($madeArchive->events) }} events and {{ number_format($madeArchive->audit_lines) }} audit lines</button>
                            <small class="dc-help">{{ ! $madeArchive->downloaded_at ? 'Download the file first.' : (! $saved ? 'Tick the box first.' : 'Their CMS is not touched.') }}</small>
                        </span>
                    @elseif ($madeArchive && $madeArchive->rows_deleted_at)
                        <span class="dc-note is-good">✓ Deleted from the server. One line was kept in the audit log: who, when, the period, how many lines, the file name and its checksum. The file stays here {{ \App\Connector\Archiver::KEEP_FILE_DAYS }} more days.</span>
                    @endif
                </section>

                <section class="dc-box">
                    <b class="dc-h2">Archives made</b>
                    @forelse ($archives as $a)
                        <div class="dc-line">
                            <span class="dc-line__top"><b>{{ $a->label() }}</b>
                                <span class="dc-pill {{ $a->rows_deleted_at ? 'is-saved' : '' }}">{{ $a->rows_deleted_at ? 'Deleted from server' : ($a->downloaded_at ? 'Downloaded' : 'Not downloaded yet') }}</span></span>
                            <small>Made {{ $a->created_at->setTimezone($tz)->format('M j, Y') }} by {{ $a->made_by }} · {{ number_format($a->events) }} events + {{ number_format($a->audit_lines) }} audit lines · {{ $h($a->size) }}</small>
                            <small class="dc-mono-s">sha256 {{ substr($a->sha256, 0, 16) }}…</small>
                            <span class="dc-inline">
                                @if (! $a->file_removed_at)
                                    <button type="button" wire:click="download({{ $a->id }})" class="dc-btn3">⬇ Download again</button>
                                    <button type="button" wire:click="openServer({{ $a->id }})" class="dc-btn3">Open</button>
                                    <small class="dc-help">{{ $a->rows_deleted_at ? 'File removed from the server '.$a->rows_deleted_at->addDays(\App\Connector\Archiver::KEEP_FILE_DAYS)->setTimezone($tz)->format('M j') : '' }}</small>
                                @else
                                    <small class="dc-help">File no longer on the server: use your copy.</small>
                                @endif
                            </span>
                        </div>
                    @empty
                        <span class="dc-note is-plain">No archives yet.</span>
                    @endforelse
                </section>
            </div>
        @endif

        @if ($tab === 'open')
            <section class="dc-box">
                <b class="dc-h2">Open an archive file (look only)</b>
                @if ($viewProblem)
                    <span class="dc-note is-warn">! {{ $viewProblem }}</span>
                @endif
                @if (! $viewDir)
                    <label class="dc-drop">
                        <input type="file" wire:model="upload" accept=".zip,application/zip" class="dc-sr">
                        <span class="dc-drop__icon">⇪</span>
                        <b wire:loading.remove wire:target="upload">Choose a connector-archive-….zip</b><b wire:loading wire:target="upload">Opening…</b>
                        <small>It is read here and shown below. Nothing goes back into the database: no space used.</small>
                    </label>
                    @error('upload')<span class="dc-note is-warn">! {{ $message }}</span>@enderror
                @else
                    <span class="dc-note is-good dc-inline">✓ <b>{{ $viewManifest['location_name'] ?? '' }} · {{ $viewManifest['from'] ?? '' }} – {{ $viewManifest['to'] ?? '' }}</b> · {{ number_format($viewManifest['audit_lines'] ?? 0) }} audit lines · {{ number_format($viewManifest['events'] ?? 0) }} events · made by {{ $viewManifest['made_by'] ?? '?' }} · checksums match (file not changed)
                        <button type="button" wire:click="closeView" class="dc-btn3" style="margin-left: auto">Close file</button></span>
                    <span class="dc-inline"><input type="search" wire:model.live.debounce.400ms="q" placeholder="Box, person, status…" class="dc-input" aria-label="Search in the archive"><button type="button" wire:click="csvView" class="dc-btn3">⬇ CSV of these</button><small class="dc-help">{{ number_format($viewTotal ?? 0) }} line(s)</small></span>
                    <div class="dc-table">
                        <div class="dc-tr dc-th"><span>Received</span><span>Box</span><span>Status (row)</span><span>Who (Dispatch side)</span><span>Check</span><span>Result</span></div>
                        @forelse ($viewRows ?? [] as $r)
                            <div class="dc-tr"><span class="dc-muted">{{ $r->created_at ? \Illuminate\Support\Carbon::parse($r->created_at, 'UTC')->setTimezone($tz)->format('M j, Y · g:i A') : '' }}</span><b class="dc-mono-s">{{ $r->invoice ?? '—' }}</b><span>{{ $r->status ?? $r->kind }}</span><span>{{ $r->who ?? '—' }}</span><span class="dc-muted">{{ $r->check }}@if ($r->message)<br>{{ $r->message }}@endif</span><span><span class="dc-pill is-{{ $r->result }}">{{ \App\Filament\Pages\AuditLogPage::RESULTS[$r->result] ?? $r->result }}</span></span></div>
                        @empty
                            <div class="dc-tr"><span class="dc-muted">Nothing matches.</span></div>
                        @endforelse
                    </div>
                    @if (($viewPages ?? 1) > 1)
                        <span class="dc-inline"><button type="button" wire:click="pageTo({{ $pageNo - 1 }})" class="dc-btn3" @disabled($pageNo <= 1)>← Newer</button><small class="dc-help">Page {{ $pageNo }} of {{ $viewPages }}</small><button type="button" wire:click="pageTo({{ $pageNo + 1 }})" class="dc-btn3" @disabled($pageNo >= $viewPages)>Older →</button></span>
                    @endif
                @endif
                <p class="dc-help">Also opens in Excel (the CSV inside the zip) or in the free "DB Browser for SQLite". Big files: raise upload_max_filesize in Plesk → PHP Settings if the upload stops.</p>
            </section>
        @endif

        @if ($tab === 'back')
            <div class="dc-two dc-two--wide">
                <section class="dc-box">
                    <b class="dc-h2">Daily backups (compressed)</b>
                    @forelse ($backups as $b)
                        <span class="dc-row dc-brow"><b class="dc-mono-s">{{ $b['name'] }}</b><span class="dc-muted">{{ $b['size'] }} · {{ $b['at'] }}</span>
                            <span class="dc-inline dc-nowrap"><button type="button" wire:click="downloadBackup('{{ $b['name'] }}')" class="dc-btn3">⬇</button><button type="button" wire:click="deleteBackup('{{ $b['name'] }}')" wire:confirm="Delete {{ $b['name'] }}?" class="dc-btn3 is-red-t">Delete</button></span></span>
                    @empty
                        <span class="dc-note is-plain">No backups yet. They are made every night (Plesk → Laravel Toolkit → Scheduled Tasks on).</span>
                    @endforelse
                </section>
                <section class="dc-box">
                    <b class="dc-h2">Keep</b>
                    @foreach ($keeps as $key => $k)
                        <span class="dc-keep"><b>{{ $k['title'] }}</b>
                            <span class="dc-inline">@foreach ($k['opts'] as $v => $t)<button type="button" wire:click="setKeep('{{ $key }}', '{{ $v }}')" class="dc-tab {{ $k['now'] === (string) $v ? 'is-on' : '' }}">{{ $t }}</button>@endforeach</span>
                            <small class="dc-help">{{ $k['help'] }}</small></span>
                    @endforeach
                    <span class="dc-note is-warn">Health warns when the server has less than 2 GB free, or the connector uses more than 1 GB.</span>
                </section>
            </div>
        @endif
    </div>
</x-filament-panels::page>
