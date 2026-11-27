<?php

namespace Tests\Feature;

use App\Connector\Grants;
use App\Connector\Settings;
use App\Models\ConnectorEvent;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Http\Client\Request;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Storage;
use Tests\Support\FakeCms;
use Tests\TestCase;

/**
 * connector:simulate sends real signed requests; here they are routed into this
 * app, so the whole way (pair → map → webhook → CMS row) is tested.
 */
class ConnectorSimulateTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        Storage::fake('local');
        $this->setUpFakeCms();
        $this->installFake();
        config(['app.url' => 'https://dispatch-connector.test']);

        Http::fake(function (Request $req) {
            $headers = collect($req->headers())->map(fn ($v) => $v[0])->all();
            $uri = parse_url($req->url(), PHP_URL_PATH);
            $res = $this->call($req->method(), $uri, [], [], [], $this->transformHeadersToServerVars($headers), $req->body());

            return Http::response($res->getContent(), $res->getStatusCode());
        });
    }

    public function test_pairs_maps_sends_and_undoes_like_dispatch_system(): void
    {
        $this->artisan('connector:simulate', ['action' => 'map', 'pairs' => ['ds.load.1=7', 'ds.delivered=15']])
            ->expectsOutputToContain('Mapping saved (2 rows)')->assertSuccessful();

        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--code' => 'ds.load.1'])->assertSuccessful();
        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--code' => 'ds.delivered', '--twice' => true])
            ->expectsOutputToContain('duplicate: same event id')->assertSuccessful();
        $this->assertSame([1, 7, 15], $this->cmsRows()->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());

        $this->artisan('connector:simulate', ['action' => 'undo', '--invoice' => '0110457', '--code' => 'ds.load.1'])->assertSuccessful();
        $this->assertSame([1, 7], $this->cmsRows()->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());

        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '0110457', '--location-code' => '07'])
            ->expectsOutputToContain('Wrong consolidator')->assertSuccessful();
        $this->assertSame(4, ConnectorEvent::query()->count()); // the duplicate is not stored twice
    }

    public function test_load_test_sends_batches_and_cleanup_removes_the_test_rows(): void
    {
        $db = DB::connection('cms');
        $base = (array) $db->table('invoicestatuses')->first();
        unset($base['id']);
        foreach (range(1, 7) as $n) {
            $db->table('invoicestatuses')->insert(['generated_invoice' => '09000'.$n] + $base);
        }
        $this->artisan('connector:simulate', ['action' => 'map', 'pairs' => ['ds.unloaded=6']])->assertSuccessful();

        $this->artisan('connector:simulate', ['action' => 'load', '--count' => 6, '--batch' => 4, '--code' => 'ds.unloaded'])
            ->expectsOutputToContain('batch 2 · 2 events')
            ->expectsOutputToContain('Done: 6 events')->assertSuccessful();
        $this->assertSame(6, $db->table('invoicestatuses')->where('trackstatus_id', 6)->count());

        $this->artisan('connector:simulate', ['action' => 'cleanup'])->expectsOutputToContain('Removed 6 test row(s)')->assertSuccessful();
        $this->assertSame(0, $db->table('invoicestatuses')->where('trackstatus_id', 6)->count());
    }

    public function test_refuses_to_run_in_production(): void
    {
        $this->app->detectEnvironment(fn () => 'production');
        $this->artisan('connector:simulate', ['action' => 'send', '--invoice' => '1'])->assertFailed();
    }

    public function test_grants_never_suggest_root(): void
    {
        $this->assertSame('dispatch_connector', Grants::suggestedUser('root'));
        $this->assertSame('dispatch_connector', Grants::suggestedUser(''));
        $this->assertSame('cms_reader', Grants::suggestedUser('cms_reader'));
    }
}
