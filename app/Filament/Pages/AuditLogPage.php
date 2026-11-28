<?php

namespace App\Filament\Pages;

use App\Connector\Explain;
use App\Connector\Settings;
use App\Models\AuditLog;
use Filament\Actions\Action;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Filament\Tables\Columns\TextColumn;
use Filament\Tables\Concerns\InteractsWithTable;
use Filament\Tables\Contracts\HasTable;
use Filament\Tables\Filters\SelectFilter;
use Filament\Tables\Table;
use Illuminate\Database\Eloquent\Builder;
use Illuminate\Support\Carbon;
use Symfony\Component\HttpFoundation\StreamedResponse;

/** Read only: every event, refusal, login and change. */
class AuditLogPage extends Page implements HasTable
{
    use InteractsWithTable;

    public const RESULTS = [
        'saved' => 'Saved', 'skipped' => 'Skipped', 'not_found' => 'Not found', 'needs_mapping' => 'Needs mapping',
        'refused' => 'Refused', 'failed' => 'Failed',
    ];

    public const KINDS = [
        'event' => 'Event', 'refused' => 'Refused request', 'pairing' => 'Pairing', 'mapping' => 'Mapping',
        'setting' => 'Settings', 'login' => 'Login', 'install' => 'Install', 'explain' => 'AI explain', 'archive' => 'Archive', 'statuses' => 'Statuses added',
    ];

    protected static ?string $title = 'Audit log';

    protected static ?string $slug = 'audit-log';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedClipboardDocumentList;

    protected static ?int $navigationSort = 3;

    protected ?string $subheading = 'Read only: no edit, no delete. Each saved line is also written to their activity_log (the CMS audit they already have).';

    protected string $view = 'filament.pages.audit-log';

    public function table(Table $table): Table
    {
        return $table
            ->query(AuditLog::query())
            ->defaultSort('id', 'desc')
            ->searchPlaceholder('Box, person, date…')
            ->splitSearchTerms(false) // "Juan Dela Cruz" and "Nov 27" are one search, not words
            ->columns([
                TextColumn::make('created_at')->label('Received')->dateTime('M j · g:i A', Settings::cmsTimezone())->sortable(query: fn (Builder $query, string $direction) => $query->orderBy('id', $direction))
                    ->searchable(query: fn (Builder $query, string $search) => static::searchDate($query, $search)),
                TextColumn::make('invoice')->label('Box')->fontFamily('mono')->weight('bold')->placeholder('—')->searchable(),
                TextColumn::make('status')->label('Status (row)')->wrap()
                    ->state(fn (AuditLog $r) => $r->status ?? (self::KINDS[$r->kind] ?? ucfirst($r->kind)))
                    ->color(fn (AuditLog $r) => $r->status === null ? 'gray' : null)
                    ->description(fn (AuditLog $r) => in_array($r->kind, ['event', 'refused'], true) ? null : $r->message),
                TextColumn::make('who')->label('Who (Dispatch side)')->placeholder(fn (AuditLog $r) => $r->kind === 'refused' ? 'unknown' : '—')->wrap()->searchable(),
                TextColumn::make('check')->label('Check')->size('xs')->color('gray')->placeholder('—')
                    ->description(fn (AuditLog $r) => in_array($r->kind, ['event', 'refused'], true) ? $r->message : null)->wrap()->searchable(['check', 'message', 'ip']),
                TextColumn::make('result')->label('Result')->badge()
                    ->formatStateUsing(fn (string $state) => self::RESULTS[$state] ?? ucfirst($state))
                    ->color(fn (string $state) => match ($state) {
                        'saved' => 'success', 'skipped' => 'gray', 'not_found', 'needs_mapping' => 'warning', default => 'danger',
                    }),
            ])
            ->filters([
                SelectFilter::make('result')->options(self::RESULTS),
                SelectFilter::make('kind')->label('Kind')->options(self::KINDS),
            ])
            ->headerActions([
                Action::make('csv')->label('Export CSV')->icon(Heroicon::OutlinedArrowDownTray)->color('gray')
                    ->action(fn () => $this->csv()),
            ])
            ->recordActions([
                Action::make('explain')->label('Explain')->icon(Heroicon::OutlinedSparkles)->color('gray')->size('sm')
                    ->visible(fn (AuditLog $r) => Explain::available() && $r->result !== 'saved')
                    ->modalHeading('✨ Explain')->modalSubmitAction(false)->modalCancelActionLabel('Close')
                    ->modalContent(function (AuditLog $r) {
                        $line = trim(implode(' · ', array_filter([$r->invoice ? 'Box '.$r->invoice : null, $r->status, $r->check, self::RESULTS[$r->result] ?? $r->result, $r->message])));
                        $a = Explain::ask('audit', $line);

                        return view('filament.pages.partials.explain', ['line' => $line, 'answer' => $a]);
                    }),
            ])
            ->paginated([25, 50, 100])
            ->emptyStateHeading('Nothing yet')
            ->emptyStateDescription('Events from Dispatch System show here as soon as they arrive.');
    }

    /** "Nov 27", "2026-11-27", "27/11" find that day (in their time zone); anything else is matched as text. */
    public static function searchDate(Builder $query, string $search): Builder
    {
        $search = trim($search);
        if (preg_match('/\d/', $search) && preg_match('/^[A-Za-z]{3,9}\.? \d{1,2}$|^\d{4}-\d{1,2}-\d{1,2}$|^\d{1,2}[\/-]\d{1,2}([\/-]\d{2,4})?$/', $search)) {
            try {
                $day = Carbon::parse($search, Settings::cmsTimezone());

                return $query->whereBetween('created_at', [$day->copy()->startOfDay()->utc(), $day->copy()->endOfDay()->utc()]);
            } catch (\Throwable) {
                // not a date: fall through
            }
        }

        return $query->where('created_at', 'like', '%'.str_replace(['%', '_'], ['\%', '\_'], $search).'%');
    }

    public function csv(): StreamedResponse
    {
        $query = $this->getFilteredSortedTableQuery();

        return response()->streamDownload(function () use ($query) {
            $out = fopen('php://output', 'w');
            fputcsv($out, ['Received', 'Kind', 'Box', 'Status (row)', 'Who', 'Check', 'Result', 'Message', 'IP', 'Event ID']);
            $query->clone()->reorder('id', 'desc')->chunk(500, function ($rows) use ($out) {
                foreach ($rows as $r) {
                    fputcsv($out, array_map(fn ($v) => is_string($v) && preg_match('/^[=+\-@]/', $v) ? "'".$v : $v, [
                        $r->created_at?->setTimezone(Settings::cmsTimezone())->format('Y-m-d H:i:s'), $r->kind, $r->invoice, $r->status, $r->who, $r->check,
                        self::RESULTS[$r->result] ?? $r->result, $r->message, $r->ip, $r->event_id,
                    ]));
                }
            });
            fclose($out);
        }, 'connector-audit-'.now()->format('Y-m-d-His').'.csv', ['Content-Type' => 'text/csv']);
    }
}
