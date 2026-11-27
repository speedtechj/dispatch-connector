<?php

namespace App\Filament\Pages;

use App\Connector\Archiver;
use App\Connector\Settings;
use App\Connector\Storage;
use App\Models\Archive;
use App\Models\AuditLog;
use Filament\Notifications\Notification;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\Auth;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Livewire\Features\SupportFileUploads\TemporaryUploadedFile;
use Livewire\WithFileUploads;
use Symfony\Component\HttpFoundation\BinaryFileResponse;
use Symfony\Component\HttpFoundation\StreamedResponse;
use Throwable;

/**
 * Storage and archive (board 82): the space used, archive old log lines to your
 * computer and remove them from the server, open an archive file again, backups.
 */
class StoragePage extends Page
{
    use WithFileUploads;

    public const KEEPS = [
        'keep_backups' => ['Daily backups to keep', 'Older copies are deleted each night.', ['3' => '3', '7' => '7', '14' => '14'], '7'],
        'keep_audit_days' => ['Audit log on the server', 'Older lines are deleted at night. Archive them first if you want to keep them.', ['182' => '6 months', '365' => '1 year', '730' => '2 years', '1825' => '5 years'], '730'],
        'keep_log_days' => ['Log files (errors)', 'One file a day.', ['7' => '7 days', '14' => '14 days', '30' => '30 days'], '14'],
    ];

    protected static ?string $title = 'Storage and archive';

    protected static ?string $slug = 'storage';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedArchiveBox;

    protected static ?int $navigationSort = 6;

    protected string $view = 'filament.pages.storage';

    public string $tab = 'arc';

    public string $period = '6m';

    public ?string $from = null;

    public ?string $to = null;

    public ?int $made = null;

    public bool $saved = false;

    /** @var TemporaryUploadedFile|null */
    public $upload = null;

    public ?string $viewDir = null;

    public array $viewManifest = [];

    public ?string $viewProblem = null;

    public string $q = '';

    public int $pageNo = 1;

    public function setTab(string $tab): void
    {
        $this->tab = in_array($tab, ['arc', 'open', 'back'], true) ? $tab : 'arc';
    }

    public function setPeriod(string $p): void
    {
        if (in_array($p, ['3m', '6m', '1y', 'pick'], true)) {
            $this->period = $p;
            $this->made = null;
            $this->saved = false;
        }
    }

    protected function range(): ?array
    {
        if ($this->period === 'pick' && (! $this->from || ! $this->to || $this->from > $this->to)) {
            return null;
        }

        return Archiver::range($this->period, $this->from, $this->to);
    }

    public function makeArchive(): void
    {
        $r = $this->range();
        if (! $r) {
            Notification::make()->title('Pick both dates first')->warning()->send();

            return;
        }
        $p = Archiver::preview(...$r);
        if (! $p['events'] && ! $p['audit']) {
            Notification::make()->title('Nothing to archive in that period')->warning()->send();

            return;
        }
        $this->made = Archiver::make($r[0], $r[1], (string) Auth::user()?->email)->id;
        $this->saved = false;
    }

    public function download(int $id): ?BinaryFileResponse
    {
        $a = Archive::query()->find($id);
        if (! $a || ! is_file($a->path())) {
            Notification::make()->title('The file is no longer on the server: use your own copy')->warning()->send();

            return null;
        }
        $a->update(['downloaded_at' => $a->downloaded_at ?? now()]);
        AuditLog::add('archive', 'saved', ['who' => Auth::user()?->email, 'message' => 'Archive downloaded: '.$a->file]);

        return response()->download($a->path(), $a->file, ['Content-Type' => 'application/zip']);
    }

    public function deleteRows(int $id): void
    {
        $a = Archive::query()->find($id);
        if (! $a || ! $this->saved) {
            return;
        }
        try {
            [$ev, $au] = Archiver::deleteRows($a, (string) Auth::user()?->email);
            Notification::make()->title("Deleted $ev events and $au audit lines from the server")->success()->send();
            $this->saved = false;
        } catch (Throwable $e) {
            Notification::make()->title($e->getMessage())->danger()->send();
        }
    }

    // ───────────────────────── open an archive (look only)

    public function updatedUpload(): void
    {
        $this->validate(['upload' => ['required', 'file', 'max:512000']]);
        $this->openZip($this->upload->getRealPath());
        $this->upload->delete();
        $this->upload = null;
    }

    public function openServer(int $id): void
    {
        $a = Archive::query()->find($id);
        if ($a && is_file($a->path())) {
            $this->tab = 'open';
            $this->openZip($a->path());
        }
    }

    protected function openZip(string $path): void
    {
        $this->closeView();
        $r = Archiver::open($path);
        $this->viewDir = $r['dir'];
        $this->viewManifest = $r['manifest'];
        $this->viewProblem = $r['problem'];
        $this->q = '';
        $this->pageNo = 1;
        if (! $r['ok']) {
            File::deleteDirectory($r['dir']);
            $this->viewDir = null;
        }
    }

    public function closeView(): void
    {
        if ($this->viewDir && $this->safeDir()) {
            File::deleteDirectory($this->viewDir);
        }
        $this->viewDir = null;
        $this->viewManifest = [];
        $this->viewProblem = null;
    }

    public function updatedQ(): void
    {
        $this->pageNo = 1;
    }

    public function pageTo(int $n): void
    {
        $this->pageNo = max(1, $n);
    }

    protected function safeDir(): bool
    {
        $base = realpath(storage_path('app/archive-view'));
        $dir = $this->viewDir ? realpath($this->viewDir) : false;

        return $base && $dir && str_starts_with($dir, $base.DIRECTORY_SEPARATOR) && is_file($dir.'/archive.sqlite');
    }

    protected function viewQuery()
    {
        config(['database.connections.archive_view' => ['driver' => 'sqlite', 'database' => realpath($this->viewDir).'/archive.sqlite', 'prefix' => '']]);
        DB::purge('archive_view');
        $q = DB::connection('archive_view')->table('connector_audit_logs');
        if (($s = trim($this->q)) !== '') {
            $like = '%'.str_replace(['%', '_'], ['\%', '\_'], $s).'%';
            $q->where(fn ($w) => $w->where('invoice', 'like', $like)->orWhere('status', 'like', $like)->orWhere('who', 'like', $like)->orWhere('check', 'like', $like)->orWhere('message', 'like', $like));
        }

        return $q;
    }

    public function csvView(): ?StreamedResponse
    {
        if (! $this->safeDir()) {
            return null;
        }
        $q = $this->viewQuery()->orderBy('id');

        return response()->streamDownload(function () use ($q) {
            $out = fopen('php://output', 'w');
            fputcsv($out, ['Received (UTC)', 'Kind', 'Box', 'Status (row)', 'Who', 'Check', 'Result', 'Message', 'IP', 'Event ID']);
            $q->chunk(1000, function ($rows) use ($out) {
                foreach ($rows as $r) {
                    fputcsv($out, array_map(fn ($v) => is_string($v) && preg_match('/^[=+\-@]/', $v) ? "'".$v : $v, [$r->created_at, $r->kind, $r->invoice, $r->status, $r->who, $r->check, $r->result, $r->message, $r->ip, $r->event_id]));
                }
            });
            fclose($out);
        }, 'archive-lines.csv', ['Content-Type' => 'text/csv']);
    }

    // ───────────────────────── backups

    public function downloadBackup(string $name): ?BinaryFileResponse
    {
        $path = $this->backupPath($name);

        return $path ? response()->download($path, $name) : null;
    }

    public function deleteBackup(string $name): void
    {
        if ($path = $this->backupPath($name)) {
            File::delete($path);
            AuditLog::add('setting', 'saved', ['who' => Auth::user()?->email, 'message' => 'Backup deleted: '.$name]);
        }
    }

    protected function backupPath(string $name): ?string
    {
        $name = basename($name);
        $path = storage_path('app/backups/'.$name);

        return preg_match('/^connector-\d{4}-\d{2}-\d{2}\.sqlite(\.gz)?$/', $name) && is_file($path) ? $path : null;
    }

    public function setKeep(string $key, string $value): void
    {
        if (! isset(self::KEEPS[$key]) || ! array_key_exists($value, self::KEEPS[$key][2])) {
            return;
        }
        Settings::set($key, $value);
        AuditLog::add('setting', 'saved', ['who' => Auth::user()?->email, 'message' => self::KEEPS[$key][0].': '.self::KEEPS[$key][2][$value]]);
    }

    protected function getViewData(): array
    {
        $space = Storage::report();
        $tz = Settings::cmsTimezone();
        $data = ['space' => $space, 'tz' => $tz];

        $range = $this->range();
        $data['preview'] = $range ? Archiver::preview(...$range) : null;
        $data['rangeText'] = $range ? $range[0]->setTimezone($tz)->format('M j, Y').' – '.$range[1]->setTimezone($tz)->subSecond()->format('M j, Y') : 'pick both dates';
        $data['madeArchive'] = $this->made ? Archive::query()->find($this->made) : null;
        $data['archives'] = Archive::query()->latest('id')->limit(20)->get();
        $data['periods'] = [
            '3m' => ['Older than 3 months', 'before '.now($tz)->subMonthsNoOverflow(3)->format('M j, Y')],
            '6m' => ['Older than 6 months', 'before '.now($tz)->subMonthsNoOverflow(6)->format('M j, Y')],
            '1y' => ['Older than 1 year', 'before '.now($tz)->subYear()->format('M j, Y')],
            'pick' => ['Pick dates', 'from – to'],
        ];

        if ($this->tab === 'open' && $this->viewDir && $this->safeDir()) {
            $q = $this->viewQuery();
            $total = (clone $q)->count();
            $data['viewTotal'] = $total;
            $data['viewRows'] = $q->orderByDesc('id')->forPage($this->pageNo, 50)->get();
            $data['viewPages'] = max(1, (int) ceil($total / 50));
        }

        $data['backups'] = collect(is_dir(storage_path('app/backups')) ? File::glob(storage_path('app/backups/connector-*.sqlite*')) : [])
            ->sortDesc()->values()->map(fn ($f) => ['name' => basename($f), 'size' => Storage::human(filesize($f)), 'at' => Carbon::createFromTimestamp(filemtime($f))->setTimezone($tz)->format('M j, Y g:i A')]);
        $data['keeps'] = collect(self::KEEPS)->map(fn ($k, $key) => ['title' => $k[0], 'help' => $k[1], 'opts' => $k[2], 'now' => (string) Settings::get($key, $k[3])]);

        return $data;
    }
}
