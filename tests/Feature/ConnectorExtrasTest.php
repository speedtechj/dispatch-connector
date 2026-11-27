<?php

namespace Tests\Feature;

use App\Connector\EventProcessor;
use App\Connector\Explain;
use App\Connector\Health;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Filament\Pages\Health as HealthPage;
use App\Models\AuditLog;
use App\Models\Mapping;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\File;
use Illuminate\Support\Facades\Http;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;

class ConnectorExtrasTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        $this->setUpFakeCms();
        $this->installFake();
        $this->postJson('/api/v1/pair', ['code' => PairingCode::make('test'), 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
    }

    /** A Dispatch System answer, signed like the real one. */
    protected function answer(string $path, array $data, int $status = 200)
    {
        $body = json_encode($data);
        $t = time();

        return Http::response($body, $status, [Signature::TIME => (string) $t, Signature::SIGN => Signature::make(Pairing::current()->secret, $t, 'RESPONSE', $path, $body)]);
    }

    public function test_box_lookup_shows_their_rows_and_what_dispatch_sent(): void
    {
        Mapping::query()->create(['key' => 'ds.delivered', 'trackstatus_id' => 15]);
        EventProcessor::receive(['id' => 'e1', 'code' => 'ds.delivered', 'label' => 'Delivered', 'invoice' => '0110457', 'location_code' => '01', 'at' => now()->toIso8601String(), 'by' => ['name' => 'Juan', 'role' => 'driver']], 'push', 'token ✓ signature ✓');
        $user = User::factory()->create();

        $this->actingAs($user)->get('/admin/box-lookup?box=110457')->assertOk()
            ->assertSee('Their CMS · box 0110457')->assertSee('manual 302286')
            ->assertSee('Shipped out from Warehouse')->assertSee('Dispatch System')
            ->assertSee('From Dispatch System · 1 event(s)')->assertSee('Juan · driver');
        $this->get('/admin/box-lookup?box=9999999')->assertOk()->assertSee('No status rows for this box');
    }

    public function test_housekeeping_removes_very_old_lines_and_slims_old_events(): void
    {
        DB::table('connector_audit_logs')->insert(['kind' => 'event', 'result' => 'saved', 'created_at' => now()->subYears(3)]);
        DB::table('connector_audit_logs')->insert(['kind' => 'event', 'result' => 'saved', 'created_at' => now()->subDays(10)]);
        $base = ['code' => 'ds.delivered', 'map_key' => 'ds.delivered', 'invoice' => '1', 'result' => 'saved', 'via' => 'push'];
        $long = json_encode(['id' => 'x', 'code' => 'ds.delivered', 'invoice' => '1', 'at' => '2026-01-01', 'by' => ['name' => str_repeat('A', 200)], 'note' => 'n']);
        DB::table('connector_events')->insert($base + ['event_id' => 'old', 'payload' => $long, 'created_at' => now()->subYears(3)]);
        DB::table('connector_events')->insert($base + ['event_id' => 'mid', 'payload' => $long, 'created_at' => now()->subDays(120)]);
        DB::table('connector_events')->insert($base + ['event_id' => 'new', 'payload' => $long, 'created_at' => now()->subDays(5)]);

        $this->artisan('connector:housekeeping')->expectsOutputToContain('Removed 1 audit line(s) and 1 event(s)')->assertSuccessful();

        $this->assertSame(['mid', 'new'], DB::table('connector_events')->orderBy('id')->pluck('event_id')->all());
        $this->assertArrayNotHasKey('by', json_decode(DB::table('connector_events')->where('event_id', 'mid')->value('payload'), true));
        $this->assertArrayHasKey('by', json_decode(DB::table('connector_events')->where('event_id', 'new')->value('payload'), true));
    }

    public function test_backup_copies_the_sqlite_file_and_keeps_seven(): void
    {
        $this->artisan('connector:backup')->expectsOutputToContain('nothing to copy')->assertSuccessful(); // tests use :memory:

        $file = sys_get_temp_dir().'/conn-backup-'.uniqid().'.sqlite';
        touch($file);
        config(['database.connections.backup_test' => ['driver' => 'sqlite', 'database' => $file, 'prefix' => '']]);
        $this->artisan('migrate', ['--force' => true, '--database' => 'backup_test']);
        config(['database.default' => 'backup_test']);
        $this->app->useStoragePath($tmpStorage = sys_get_temp_dir().'/conn-storage-'.uniqid()); // never the real backups
        $dir = storage_path('app/backups');
        File::ensureDirectoryExists($dir);
        foreach (range(1, 8) as $d) {
            touch($dir.'/connector-2020-01-0'.min($d, 9).'.sqlite');
        }

        try {
            $this->artisan('connector:backup')->expectsOutputToContain('Copied to storage/app/backups/connector-'.now()->format('Y-m-d').'.sqlite.gz')->assertSuccessful();
            $this->assertCount(7, File::glob($dir.'/connector-*.sqlite*'));
            $this->assertFileExists($dir.'/connector-'.now()->format('Y-m-d').'.sqlite.gz');
        } finally {
            config(['database.default' => 'sqlite']);
            DB::purge('backup_test');
            File::deleteDirectory($tmpStorage);
            @unlink($file);
        }
    }

    public function test_hello_turns_on_explain_and_warns_about_an_old_version(): void
    {
        Http::fake(['*/api/connector/v1/hello' => $this->answer('/api/connector/v1/hello', ['latest_version' => '2.3.0', 'min_version' => '9.0.0', 'features' => ['explain' => true]])]);
        $this->artisan('connector:hello')->assertSuccessful();

        $this->assertTrue(Explain::available());
        $this->assertStringContainsString('Update needed', implode(' ', Health::report()['warnings']));
    }

    public function test_an_older_dispatch_system_without_hello_means_no_explain(): void
    {
        Http::fake(['*' => Http::response('', 404)]);
        $this->artisan('connector:hello')->assertSuccessful();
        $this->assertFalse(Explain::available());

        $user = User::factory()->create();
        $this->actingAs($user)->get('/admin')->assertOk()->assertDontSee('✨ Explain');
    }

    public function test_explain_asks_dispatch_and_shows_the_answer(): void
    {
        Settings::set('dispatch_features', json_encode(['explain' => true]));
        Http::fake(['*/api/connector/v1/explain' => $this->answer('/api/connector/v1/explain', ['answer' => 'Ilagay ang IP ng Dispatch System sa DISPATCH_ALLOWED_IPS sa .env.'])]);
        $user = User::factory()->create();

        $this->actingAs($user)->get('/admin')->assertSee('✨ Explain');
        $warnings = Health::report()['warnings'];
        $i = array_search(collect($warnings)->first(fn ($w) => str_contains($w, 'DISPATCH_ALLOWED_IPS')), $warnings, true);

        Livewire::actingAs($user)->test(HealthPage::class)->call('explain', $i)->assertSee('Ilagay ang IP ng Dispatch System');

        Http::assertSent(fn ($r) => str_ends_with($r->url(), '/api/connector/v1/explain') && $r['topic'] === 'health' && str_contains($r['text'], 'DISPATCH_ALLOWED_IPS'));
        $this->assertSame(1, AuditLog::query()->where('kind', 'explain')->count());

        // Asked again: from the cache, no second call (no extra cost).
        Explain::ask('health', $warnings[$i]);
        Http::assertSentCount(1);
    }
}
