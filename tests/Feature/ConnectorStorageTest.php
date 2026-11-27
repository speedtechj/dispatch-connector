<?php

namespace Tests\Feature;

use App\Connector\Archiver;
use App\Connector\Settings;
use App\Filament\Pages\StoragePage;
use App\Models\Archive;
use App\Models\AuditLog;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\UploadedFile;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;
use ZipArchive;

class ConnectorStorageTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected User $user;

    protected string $storage;

    protected function setUp(): void
    {
        parent::setUp();
        // Its own storage folder: the project's real backups and archives are never touched.
        $this->storage = sys_get_temp_dir().'/conn-storage-'.uniqid();
        File::ensureDirectoryExists($this->storage.'/app');
        File::ensureDirectoryExists($this->storage.'/framework/cache');
        $this->app->useStoragePath($this->storage);
        Settings::flush();
        $this->setUpFakeCms();
        $this->installFake();
        $this->user = User::factory()->create(['email' => 'it@forex.test']);
        foreach ([400, 300, 100, 20] as $days) {
            $at = now()->subDays($days);
            DB::table('connector_events')->insert(['event_id' => "e$days", 'code' => 'ds.delivered', 'map_key' => 'ds.delivered', 'invoice' => "01$days", 'result' => 'saved', 'via' => 'push', 'payload' => '{"id":"e'.$days.'"}', 'created_at' => $at, 'updated_at' => $at]);
            DB::table('connector_audit_logs')->insert(['kind' => 'event', 'invoice' => "01$days", 'status' => 'Delivered #15', 'who' => "Driver $days", 'result' => 'saved', 'created_at' => $at]);
        }
    }

    protected function tearDown(): void
    {
        File::deleteDirectory($this->storage);
        parent::tearDown();
    }

    public function test_archive_download_then_delete_only_the_archived_lines(): void
    {
        $page = Livewire::actingAs($this->user)->test(StoragePage::class)->call('setPeriod', '6m')
            ->assertSee('Older than 6 months')->call('makeArchive');

        $a = Archive::query()->first();
        $this->assertSame([2, 2], [$a->events, $a->audit_lines]); // the 400- and 300-day-old lines
        $this->assertFileExists($a->path());

        // The zip: 4 files, checksums in the manifest.
        $zip = new ZipArchive;
        $zip->open($a->path());
        $this->assertSame(4, $zip->numFiles);
        $manifest = json_decode($zip->getFromName('manifest.json'), true);
        $zip->close();
        $this->assertSame('01', $manifest['location_code']);
        $this->assertArrayHasKey('archive.sqlite', $manifest['files']);

        // Cannot delete before downloading and ticking.
        $page->call('deleteRows', $a->id);
        $this->assertSame(4, DB::table('connector_events')->count());

        $page->call('download', $a->id)->assertFileDownloaded($a->file);
        $page->set('saved', true)->call('deleteRows', $a->id);

        $this->assertSame(['e100', 'e20'], DB::table('connector_events')->orderBy('id')->pluck('event_id')->all());
        $this->assertSame(0, DB::table('connector_audit_logs')->where('who', 'Driver 400')->count());
        $this->assertNotNull($a->fresh()->rows_deleted_at);
        $this->assertStringContainsString('Archived lines deleted from the server', AuditLog::query()->where('kind', 'archive')->latest('id')->value('message'));
        $this->assertSame(1, DB::connection('cms')->table('invoicestatuses')->count()); // their CMS untouched

        // The file leaves the server 7 days later.
        $this->travel(8)->days();
        Archiver::cleanup();
        $this->assertFileDoesNotExist($a->path());
        $this->assertNotNull($a->fresh()->file_removed_at);
    }

    public function test_open_an_archive_file_to_look_and_a_changed_file_is_refused(): void
    {
        [$from, $to] = Archiver::range('6m');
        $a = Archiver::make($from, $to, 'it@forex.test');
        $copy = sys_get_temp_dir().'/arc-'.uniqid().'.zip';
        copy($a->path(), $copy);

        $page = Livewire::actingAs($this->user)->test(StoragePage::class)->call('setTab', 'open')
            ->set('upload', UploadedFile::fake()->createWithContent('archive.zip', file_get_contents($copy)))
            ->assertSee('checksums match')->assertSee('Driver 300')->assertSee('2 line(s)');
        $page->set('q', 'Driver 400')->assertSee('1 line(s)')->assertDontSee('Driver 300');
        $page->call('closeView')->assertSee('Choose a connector-archive');

        // Change one file inside: refused.
        $zip = new ZipArchive;
        $zip->open($copy);
        $zip->addFromString('events.csv', "changed\n");
        $zip->close();
        Livewire::actingAs($this->user)->test(StoragePage::class)->call('setTab', 'open')
            ->set('upload', UploadedFile::fake()->createWithContent('archive.zip', file_get_contents($copy)))
            ->assertSee('was changed after the archive was made');
        @unlink($copy);
    }

    public function test_backups_are_compressed_and_keep_choices_are_saved(): void
    {
        $file = sys_get_temp_dir().'/conn-st-'.uniqid().'.sqlite';
        touch($file);
        config(['database.connections.st_test' => ['driver' => 'sqlite', 'database' => $file, 'prefix' => '']]);
        $this->artisan('migrate', ['--force' => true, '--database' => 'st_test']);
        config(['database.default' => 'st_test']);
        File::ensureDirectoryExists(storage_path('app/backups'));
        touch(storage_path('app/backups/connector-2020-01-01.sqlite')); // an old plain copy from before C6
        DB::table('connector_settings')->insert(['key' => 'keep_backups', 'value' => '3']);

        $name = 'connector-'.now()->format('Y-m-d').'.sqlite.gz';
        try {
            $this->artisan('connector:backup')->expectsOutputToContain('.sqlite.gz')->assertSuccessful();
            $this->assertFileExists(storage_path('app/backups/'.$name));
            $this->assertSame('SQLite format 3', substr(gzdecode(file_get_contents(storage_path('app/backups/'.$name))), 0, 15));
        } finally {
            config(['database.default' => 'sqlite']);
            DB::purge('st_test');
            @unlink($file);
        }

        Livewire::actingAs($this->user)->test(StoragePage::class)->call('setTab', 'back')->assertSee($name)
            ->call('setKeep', 'keep_audit_days', '365')->call('setKeep', 'keep_audit_days', '9999')
            ->call('downloadBackup', $name)->assertFileDownloaded($name)
            ->call('downloadBackup', '../../.env')->assertNoFileDownloaded()
            ->call('deleteBackup', $name);
        Settings::flush();
        $this->assertSame('365', Settings::get('keep_audit_days'));
        $this->assertFileDoesNotExist(storage_path('app/backups/'.$name));
    }

    public function test_page_shows_the_space(): void
    {
        $this->actingAs($this->user)->get('/admin/storage')->assertOk()
            ->assertSee('Free on this server')->assertSee('Connector database')->assertSee('Archive old log lines');
    }
}
