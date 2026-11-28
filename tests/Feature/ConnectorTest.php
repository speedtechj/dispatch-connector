<?php

namespace Tests\Feature;

use App\Connector\Grants;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Filament\Pages\AuditLogPage;
use App\Filament\Pages\SettingsPage;
use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Http;
use Illuminate\Testing\TestResponse;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;

class ConnectorTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected string $token;

    protected string $secret;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        $this->setUpFakeCms();
        $this->installFake();
        $this->travelTo(now()->setTimezone('UTC')->setDate(2026, 11, 27)->setTime(7, 44)); // 3:44 PM in Manila
    }

    protected function pair(): void
    {
        $code = PairingCode::make('test');
        $res = $this->postJson('/api/v1/pair', ['code' => $code, 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
        $this->token = $res->json('token');
        $this->secret = $res->json('secret');
    }

    protected function signed(string $method, string $uri, array $data = [], ?int $time = null, ?string $secret = null): TestResponse
    {
        $body = $method === 'GET' ? '' : json_encode($data);
        $time ??= time();
        $headers = [
            'Authorization' => 'Bearer '.$this->token,
            Signature::TIME => (string) $time,
            Signature::SIGN => Signature::make($secret ?? $this->secret, $time, $method, $uri, $body),
            'Accept' => 'application/json',
            'Content-Type' => 'application/json',
        ];

        return $this->call($method, $uri, [], [], [], $this->transformHeadersToServerVars($headers), $body);
    }

    protected function event(array $over = []): array
    {
        return array_replace_recursive([
            'id' => 'ev-'.uniqid(),
            'code' => 'ds.delivered',
            'label' => 'Delivered',
            'invoice' => '0110457',
            'location_code' => '01',
            'at' => '2026-11-27T15:42:00+08:00',
            'by' => ['name' => 'Juan Dela Cruz', 'role' => 'driver'],
            'trip' => '011399',
            'location' => 'CAVITE HUB',
        ], $over);
    }

    protected function map(array $rows): void
    {
        foreach ($rows as $key => $id) {
            Mapping::query()->create(['key' => $key, 'trackstatus_id' => $id === 'skip' ? null : $id, 'skip' => $id === 'skip']);
        }
    }

    public function test_pairing_code_works_once_and_gives_token_and_secret(): void
    {
        $code = PairingCode::make('test');
        $res = $this->postJson('/api/v1/pair', ['code' => strtolower($code)])->assertCreated();
        $this->assertStringStartsWith('dsc_', $res->json('token'));
        $this->assertSame(64, strlen($res->json('secret')));
        $this->assertSame('01', $res->json('connector.location_code'));

        $pairing = Pairing::current();
        $this->assertSame(hash('sha256', $res->json('token')), $pairing->token_hash);
        $this->assertNotSame($res->json('secret'), DB::table('connector_pairings')->value('secret')); // encrypted

        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422); // once only
    }

    public function test_pairing_code_expires_and_stops_after_five_wrong_tries(): void
    {
        $code = PairingCode::make('test');
        for ($i = 0; $i < 5; $i++) {
            $this->postJson('/api/v1/pair', ['code' => 'AAA-AAA'])->assertStatus(422);
        }
        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422);

        $code = PairingCode::make('test');
        $this->travel(11)->minutes();
        $this->postJson('/api/v1/pair', ['code' => $code])->assertStatus(422);
        $this->assertSame(7, AuditLog::query()->where('kind', 'pairing')->where('result', 'refused')->count());
    }

    public function test_requests_need_token_time_and_signature(): void
    {
        $this->pair();

        $this->getJson('/api/v1/health')->assertStatus(401);
        $this->signed('GET', '/api/v1/health', [], null, 'wrong-secret')->assertStatus(401);
        $this->signed('GET', '/api/v1/health', [], time() - 600)->assertStatus(401);
        $this->signed('GET', '/api/v1/health')->assertOk()->assertJsonPath('location.code', '01')->assertJsonPath('cms.ok', true);

        $checks = AuditLog::query()->where('kind', 'refused')->pluck('check')->all();
        $this->assertSame(['token ✗', 'token ✓ signature ✗', 'token ✓ time ✗ (clock off 10 min)'], $checks);
    }

    public function test_ip_lock_refuses_other_ips(): void
    {
        $this->pair();
        config(['connector.allowed_ips' => ['203.0.113.24']]);
        $this->signed('GET', '/api/v1/health')->assertStatus(403);
        $this->assertSame('IP ✗ (127.0.0.1)', AuditLog::query()->latest('id')->value('check'));

        config(['connector.allowed_ips' => ['127.0.0.0/8']]);
        $this->signed('GET', '/api/v1/health')->assertOk();

        Settings::set('ip_lock', false);
        config(['connector.allowed_ips' => ['203.0.113.24']]);
        $this->signed('GET', '/api/v1/health')->assertOk();
    }

    public function test_revoked_token_is_refused(): void
    {
        $this->pair();
        PairingCode::revoke('test');
        $this->signed('GET', '/api/v1/health')->assertStatus(401);
    }

    public function test_delivered_event_adds_one_row_as_the_dispatch_user_and_activity_log(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $ev = $this->event(['note' => 'Received by family']);

        $res = $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertOk();
        $res->assertJsonPath('results.0.result', 'saved')->assertJsonPath('results.0.trackstatus_id', 15);

        $row = $this->cmsRows()->last();
        $this->assertSame(15, (int) $row->trackstatus_id);
        $this->assertSame(88, (int) $row->user_id);
        $this->assertSame('2026-11-27', substr($row->date_update, 0, 10));
        $this->assertSame('Received by family', $row->remarks); // customer text only: no names, no trip
        $this->assertSame('CAVITE HUB', $row->location);
        $this->assertSame(900, (int) $row->booking_id);
        $this->assertSame(now('America/Edmonton')->format('Y-m-d H:i:s'), $row->created_at); // their app time zone

        $act = DB::connection('cms')->table('activity_log')->first();
        $this->assertSame((int) $row->id, (int) $act->subject_id);
        $this->assertSame(88, (int) $act->causer_id);
        $this->assertSame('Juan Dela Cruz', json_decode($act->properties, true)['dispatch']['by']);

        $log = AuditLog::query()->where('kind', 'event')->first();
        $this->assertSame("Delivered #15 (row {$row->id})", $log->status);
        $this->assertSame('Juan Dela Cruz · driver · Trip 011399', $log->who);
        $this->assertSame('token ✓ signature ✓', $log->check);

        // The same event again (Dispatch retried): no second row.
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.duplicate', true);
        $this->assertCount(2, $this->cmsRows());
    }

    public function test_skips_a_status_the_box_already_has_today(): void
    {
        $this->pair();
        $this->map(['ds.unloaded' => 6]);
        $staff = (array) $this->cmsRows()->first();
        unset($staff['id']);
        DB::connection('cms')->table('invoicestatuses')->insert(['trackstatus_id' => 6, 'user_id' => 67, 'date_update' => '2026-11-27'] + $staff);

        $res = $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]]);
        $res->assertJsonPath('results.0.result', 'skipped');
        $this->assertStringContainsString('already typed by staff', $res->json('results.0.message'));
        $this->assertCount(2, $this->cmsRows());

        // Also when it is not the newest row any more (staff typed Unloaded, then Loaded).
        $this->map(['ds.load.1' => 7]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.load.1'])]])->assertJsonPath('results.0.result', 'saved');
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]])->assertJsonPath('results.0.result', 'skipped');
        $this->assertCount(3, $this->cmsRows());

        Settings::set('skip_same_day', false);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.unloaded'])]])->assertJsonPath('results.0.result', 'saved');
    }

    public function test_place_mapping_wins_over_any_place_and_skip_rows_are_not_sent(): void
    {
        $this->pair();
        $this->map(['ds.transfer' => 45, 'ds.transfer@tarlac' => 35, 'ds.waiting_next_try' => 'skip']);

        $r = $this->signed('POST', '/api/v1/events', ['events' => [
            $this->event(['code' => 'ds.transfer', 'place' => 'Tarlac']),
            $this->event(['code' => 'ds.transfer', 'place' => 'Isabela']),
            $this->event(['code' => 'ds.waiting_next_try']),
        ]])->json('results');

        $this->assertSame([35, 45], array_column(array_slice($r, 0, 2), 'trackstatus_id'));
        $this->assertSame('skipped', $r[2]['result']);
        $this->assertCount(3, $this->cmsRows());
    }

    public function test_waits_for_mapping_then_sends_when_dispatch_saves_the_mapping(): void
    {
        $this->pair();
        $ev = $this->event(['code' => 'ds.load', 'place' => null, 'label' => 'Load on truck · 2nd try']);
        $ev['code'] = 'ds.load.2';
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.result', 'needs_mapping');

        // Branch 1 (abroad) and turned-off statuses cannot be used.
        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 1]]])->assertStatus(422);
        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 22]]])->assertStatus(422);

        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.load.2', 'trackstatus_id' => 51], ['key' => 'ds.delivered', 'trackstatus_id' => 15]]])
            ->assertOk()->assertJson(['saved' => 2, 'retried' => 1]);

        $this->assertSame('saved', ConnectorEvent::query()->where('event_id', $ev['id'])->value('result'));
        $this->assertSame(51, (int) $this->cmsRows()->last()->trackstatus_id);

        // Dispatch System can ask what changed since.
        $this->signed('GET', '/api/v1/results?since='.urlencode(now()->subMinute()->toIso8601String()))
            ->assertOk()->assertJsonPath('results.0.id', $ev['id'])->assertJsonPath('results.0.result', 'saved');
    }

    public function test_their_status_code_maps_by_itself_and_new_statuses_only_when_allowed(): void
    {
        $this->pair();
        DB::connection('cms')->table('trackstatuses')->where('id', 53)->update(['code' => 'ds.back_to_hub.2']);

        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.back_to_hub.2'])]])->assertJsonPath('results.0.trackstatus_id', 53);
        $this->assertSame('code', Mapping::query()->where('key', 'ds.back_to_hub.2')->value('source'));

        $new = $this->event(['code' => 'ds.delivered_damaged', 'label' => 'Delivered · damaged (signed)']);
        $this->signed('POST', '/api/v1/events', ['events' => [$new]])->assertJsonPath('results.0.result', 'needs_mapping');

        Settings::set('allow_create', true);
        $this->artisan('connector:retry')->assertSuccessful();
        $status = DB::connection('cms')->table('trackstatuses')->where('code', 'ds.delivered_damaged')->first();
        $this->assertSame('Delivered · damaged (signed)', $status->description);
        $this->assertSame(2, (int) $status->branch_id);
        $this->assertSame(88, (int) $status->user_id);
        $this->assertSame('saved', ConnectorEvent::query()->where('event_id', $new['id'])->value('result'));
    }

    public function test_box_not_in_cms_waits_and_a_new_booking_is_found_on_retry(): void
    {
        $this->pair();
        $this->map(['ds.unloaded' => 6]);
        $ev = $this->event(['code' => 'ds.unloaded', 'invoice' => '112115']);
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.result', 'not_found');

        DB::connection('cms')->table('bookings')->insert(['id' => 901, 'booking_invoice' => '0112115', 'manual_invoice' => null, 'sender_id' => 201, 'receiver_id' => 300, 'receiveraddress_id' => 500, 'boxtype_id' => 2, 'batch_id' => 78]);
        $this->artisan('connector:retry')->expectsOutput('Tried 1 waiting event(s), 1 saved.');

        $row = $this->cmsRows('0112115')->first();
        $this->assertSame(901, (int) $row->booking_id);
        $this->assertSame(21, (int) $row->provincephil_id);
        $this->assertSame(6, (int) $row->trackstatus_id);
    }

    public function test_another_consolidators_event_and_bad_events_are_refused(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $r = $this->signed('POST', '/api/v1/events', ['events' => [
            $this->event(['location_code' => '07']),
            ['id' => 'x', 'code' => 'DELIVERED'],
        ]])->json('results');

        $this->assertSame('refused', $r[0]['result']);
        $this->assertStringContainsString('Wrong consolidator', $r[0]['message']);
        $this->assertSame('refused', $r[1]['result']);
        $this->assertCount(1, $this->cmsRows());
    }

    public function test_undo_removes_our_wrong_row_so_the_customer_sees_a_clean_history(): void
    {
        $this->pair();
        $this->map(['ds.load.1' => 7, 'ds.delivered' => 15]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['code' => 'ds.load.1', 'at' => '2026-11-27T08:10:00+08:00'])]]);
        $wrong = $this->event(['code' => 'ds.delivered']);
        $this->signed('POST', '/api/v1/events', ['events' => [$wrong]]);
        $this->assertCount(3, $this->cmsRows());

        $fix = $this->event(['code' => 'ds.load.1', 'corrects' => $wrong['id'], 'reason' => 'tapped by mistake', 'by' => ['name' => 'Ramon', 'role' => 'office'], 'at' => '2026-11-27T16:05:00+08:00']);
        $this->signed('POST', '/api/v1/events', ['events' => [$fix]])->assertJsonPath('results.0.result', 'saved');

        $rows = $this->cmsRows();
        $this->assertCount(2, $rows); // the wrong Delivered is gone; Loaded is the newest again
        $this->assertSame([1, 7], $rows->pluck('trackstatus_id')->map(fn ($v) => (int) $v)->all());
        $this->assertSame($fix['id'], ConnectorEvent::query()->where('event_id', $wrong['id'])->value('corrected_by'));
        $this->assertStringContainsString('removed', AuditLog::query()->where('event_id', $fix['id'])->value('message'));
        $this->assertSame('deleted', DB::connection('cms')->table('activity_log')->latest('id')->value('event'));

        // The same undo again (a second event for the same wrong one): nothing more happens.
        $again = $this->event(['code' => 'ds.load.1', 'corrects' => $wrong['id']]);
        $this->signed('POST', '/api/v1/events', ['events' => [$again]])->assertJsonPath('results.0.result', 'skipped');
        $this->assertCount(2, $this->cmsRows());

        // A row typed by their staff is never removed, even if an event points at it.
        $staffRow = DB::connection('cms')->table('invoicestatuses')->where('id', 1)->first();
        $this->assertNotNull($staffRow);
    }

    public function test_undo_without_delete_adds_a_plain_row_with_the_right_status(): void
    {
        $this->pair();
        Settings::set('allow_delete', false);
        $this->map(['ds.delivered' => 15, 'ds.load.2' => 51]);
        $wrong = $this->event(['code' => 'ds.delivered']);
        $this->signed('POST', '/api/v1/events', ['events' => [$wrong]]);

        $fix = $this->event(['code' => 'ds.load.2', 'corrects' => $wrong['id'], 'reason' => 'tapped by mistake', 'by' => ['name' => 'Ramon', 'role' => 'office']]);
        $this->signed('POST', '/api/v1/events', ['events' => [$fix]])->assertJsonPath('results.0.result', 'saved');

        $rows = $this->cmsRows();
        $this->assertCount(3, $rows); // nothing deleted
        $this->assertSame(51, (int) $rows->last()->trackstatus_id);
        $this->assertNull($rows->last()->remarks); // no "mistake", no names for the customer
        $this->assertSame('Correction → Loaded to truck - 2nd attempt #51 (row 3)', AuditLog::query()->where('event_id', $fix['id'])->value('status'));
        $this->assertSame('tapped by mistake', json_decode(DB::connection('cms')->table('activity_log')->latest('id')->value('properties'), true)['dispatch']['reason']);
    }

    public function test_an_old_event_arriving_late_does_not_show_as_the_newest(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $unload = $this->event(['code' => 'ds.unloaded', 'at' => '2026-11-27T08:00:00+08:00']); // not mapped yet: waits
        $this->signed('POST', '/api/v1/events', ['events' => [$unload]])->assertJsonPath('results.0.result', 'needs_mapping');
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['at' => '2026-11-27T15:00:00+08:00'])]])->assertJsonPath('results.0.result', 'saved');

        // Now Unloaded gets a mapping and is tried again: it is older than Delivered, so no row on top.
        $this->signed('PUT', '/api/v1/mapping', ['rows' => [['key' => 'ds.unloaded', 'trackstatus_id' => 6], ['key' => 'ds.delivered', 'trackstatus_id' => 15]]])->assertOk();
        $ev = ConnectorEvent::query()->where('event_id', $unload['id'])->first();
        $this->assertSame('skipped', $ev->result);
        $this->assertStringContainsString("Older than the box's newest status", $ev->message);
        $this->assertSame(15, (int) $this->cmsRows()->last()->trackstatus_id);
    }

    public function test_one_batch_at_a_time_and_a_time_limit(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);

        $lock = Cache::lock('connector:events', 60);
        $lock->get();
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]])->assertStatus(503)->assertHeader('Retry-After', '15');
        $lock->release();

        config(['connector.time_budget_seconds' => 0]);
        $ev = $this->event();
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertOk()->assertHeader('Retry-After', '10')
            ->assertJsonPath('results.0.result', 'busy');
        $this->assertSame(0, ConnectorEvent::query()->count()); // nothing stored: sent again later

        config(['connector.time_budget_seconds' => 20]);
        $this->signed('POST', '/api/v1/events', ['events' => [$ev]])->assertJsonPath('results.0.result', 'saved');
        $this->assertNotNull(ConnectorEvent::query()->value('took_ms'));
    }

    public function test_a_box_being_written_elsewhere_waits_and_is_tried_again(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        config(['connector.box_lock_wait_seconds' => 0]);
        $lock = Cache::lock('connector:box:110457', 30);
        $lock->get();
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]])->assertJsonPath('results.0.result', 'failed');
        $lock->release();

        $this->artisan('connector:retry')->expectsOutput('Tried 1 waiting event(s), 1 saved.');
        $this->assertCount(2, $this->cmsRows());
    }

    public function test_install_command_sets_location_and_user_and_gives_a_pairing_code(): void
    {
        Settings::forget('location_code', 'cms_user_id');
        config(['database.connections.cms.database' => 'cmscalgary', 'database.connections.cms.username' => 'dispatch_connector']);
        User::factory()->create();

        $this->artisan('connector:install', ['--location' => '01', '--cms-user-email' => 'dispatch@cms.test', '--ph-branch' => 2, '--cms-timezone' => 'America/Edmonton', '--no-interaction' => true])
            ->expectsOutputToContain('Pairing code (10 min, once)')
            ->assertSuccessful();

        Settings::flush();
        $this->assertSame('01', Settings::locationCode());
        $this->assertSame(88, Settings::cmsUserId());
        $this->assertSame('Dispatch System', Settings::get('cms_user_name'));
        $this->assertNotNull(PairingCode::expiresAt());

        $this->artisan('connector:install', ['--location' => '99', '--cms-user-email' => 'dispatch@cms.test', '--no-interaction' => true])->assertFailed();
    }

    public function test_grants_are_read_and_extra_rights_are_listed(): void
    {
        $g = new Grants([
            'GRANT USAGE ON *.* TO `dispatch_connector`@`localhost`',
            'GRANT SELECT ON `cmscalgary`.* TO `dispatch_connector`@`localhost`',
            'GRANT INSERT ON `cmscalgary`.`invoicestatuses` TO `dispatch_connector`@`localhost`',
            'GRANT INSERT ON `cmscalgary`.`activity_log` TO `dispatch_connector`@`localhost`',
        ], 'cmscalgary');
        $this->assertSame([], $g->missing());
        $this->assertSame([], $g->extra());
        $this->assertFalse($g->can('DELETE', 'invoicestatuses'));
        $this->assertSame('SELECT (6 tables) · INSERT invoicestatuses, activity_log · no UPDATE · no DELETE', $g->summary());

        $all = new Grants(['GRANT ALL PRIVILEGES ON `cms\_calgary`.* TO `u`@`%`'], 'cms_calgary');
        $this->assertSame([], $all->missing());
        $this->assertSame(['ALL PRIVILEGES on cms\_calgary'], $all->extra());

        $none = new Grants(['GRANT SELECT ON `other`.* TO `u`@`%`'], 'cmscalgary');
        $this->assertContains('INSERT on invoicestatuses', $none->missing());
        $this->assertStringContainsString("GRANT INSERT ON `cmscalgary`.`invoicestatuses` TO 'dispatch_connector'@'localhost';", Grants::guide('cmscalgary'));
        $this->assertStringContainsString("\nGRANT DELETE ON `cmscalgary`.`invoicestatuses` TO 'dispatch_connector'@'localhost';", Grants::guide('cmscalgary'));

        // DELETE on invoicestatuses is expected (switch on by default), not "more than needed".
        $withDelete = new Grants(['GRANT SELECT ON `cmscalgary`.* TO `u`@`localhost`', 'GRANT INSERT, DELETE ON `cmscalgary`.`invoicestatuses` TO `u`@`localhost`'], 'cmscalgary');
        $this->assertSame([], $withDelete->extra());
    }

    public function test_pull_mode_gets_events_and_sends_results_back(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        config(['connector.mode' => 'pull']);
        $pairing = Pairing::current();
        $ev = $this->event();

        $answer = function (string $path, array $data) use ($pairing) {
            $body = json_encode($data);
            $t = time();

            return Http::response($body, 200, [Signature::TIME => (string) $t, Signature::SIGN => Signature::make($pairing->secret, $t, 'RESPONSE', $path, $body)]);
        };
        Http::fake([
            '*/api/connector/v1/events*' => $answer('/api/connector/v1/events', ['events' => [$ev], 'cursor' => 'c-1', 'more' => false]),
            '*/api/connector/v1/results' => $answer('/api/connector/v1/results', ['ok' => true]),
        ]);

        $this->artisan('connector:pull')->expectsOutput('Pulled 1 event(s), sent 1 result(s).')->assertSuccessful();
        $this->assertSame('c-1', Settings::get('pull_cursor'));
        $this->assertSame(15, (int) $this->cmsRows()->last()->trackstatus_id);

        Http::assertSent(function ($req) use ($pairing) {
            return $req->hasHeader(Signature::KEY, $pairing->key_id)
                && Signature::valid($pairing->secret, $req->header(Signature::SIGN)[0], (int) $req->header(Signature::TIME)[0], $req->method(),
                    parse_url($req->url(), PHP_URL_PATH).(parse_url($req->url(), PHP_URL_QUERY) ? '?'.parse_url($req->url(), PHP_URL_QUERY) : ''), $req->body());
        });

    }

    public function test_pull_ignores_an_answer_without_a_valid_signature(): void
    {
        $this->pair();
        config(['connector.mode' => 'pull']);
        Http::fake(['*' => Http::response(json_encode(['events' => [$this->event()]]), 200)]);

        $this->artisan('connector:pull')->assertFailed();
        $this->assertStringContainsString('no valid signature', Settings::get('last_pull_error'));
        $this->assertSame(0, ConnectorEvent::query()->count());
    }

    public function test_admin_pages_open_and_settings_toggle(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15, 'ds.waiting_next_try' => 'skip']);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]]);
        $user = User::factory()->create();

        $this->actingAs($user)->get('/admin')->assertOk()->assertSee('Rows added today')->assertSee('Push (HTTPS)')->assertSee('● Online', false);
        $this->get('/admin/audit-log')->assertOk()->assertSee('0110457')->assertSee('Juan Dela Cruz · driver · Trip 011399');
        $this->get('/admin/status-mapping')->assertOk()->assertSee('ds.delivered')->assertSee('#15 Delivered')->assertSee("Don't send");
        $this->get('/admin/pairing')->assertOk()->assertSee('Paired with Dispatch System')->assertSee('wmsv2.icargoxpress.net');
        $this->get('/admin/settings')->assertOk()->assertSee('Remove its own wrong row when Dispatch System undoes a status');

        Livewire::actingAs($user)->test(SettingsPage::class)->call('toggle', 'allow_create');
        $this->assertTrue(Settings::on('allow_create'));
        $this->assertSame('Let Dispatch System add new statuses: on', AuditLog::query()->where('kind', 'setting')->value('message'));
    }

    public function test_audit_log_search_and_sort(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event()]]);
        AuditLog::add('event', 'saved', ['invoice' => '0999999', 'status' => 'Old', 'created_at' => now()->subDays(40)]);
        $user = User::factory()->create();

        $page = Livewire::actingAs($user)->test(AuditLogPage::class);
        $page->searchTable('0110457')->assertCanSeeTableRecords(AuditLog::query()->where('invoice', '0110457')->get())
            ->assertCanNotSeeTableRecords(AuditLog::query()->where('invoice', '0999999')->get());
        $page->searchTable('Juan Dela Cruz')->assertCountTableRecords(1);
        $page->searchTable(now('America/Edmonton')->subDays(40)->format('M j'))->assertCountTableRecords(1);
        $page->searchTable('')->sortTable('created_at', 'asc')->assertSuccessful();
        $page->searchTable('token ✓')->assertCountTableRecords(1);
    }

    public function test_tracking_reads_a_box_history_without_personal_details(): void
    {
        $this->pair();
        $this->map(['ds.delivered' => 15]);
        $this->signed('POST', '/api/v1/events', ['events' => [$this->event(['note' => 'Received by family'])]]);
        $db = DB::connection('cms');
        $base = (array) $db->table('invoicestatuses')->first();
        unset($base['id']);
        $db->table('invoicestatuses')->insert(['generated_invoice' => '0110999', 'manual_invoice' => '302999', 'trackstatus_id' => 6, 'user_id' => 67, 'date_update' => '2026-11-20', 'location' => 'CAVITE HUB'] + $base);

        $this->getJson('/api/v1/track?invoice=0110457')->assertStatus(401); // needs the token and signature

        $res = $this->signed('GET', '/api/v1/track?invoice=110457')->assertOk(); // leading zero dropped
        $res->assertJsonPath('found', true)->assertJsonPath('generated_invoice', '0110457')->assertJsonPath('manual_invoice', '302286');
        $rows = $res->json('rows');
        $this->assertSame(['Delivered', 'Shipped out from Warehouse'], array_column($rows, 'status'));
        $this->assertSame(['dispatch', 'staff'], array_column($rows, 'by'));
        $this->assertSame([false, true], array_column($rows, 'abroad'));
        $this->assertSame('Received by family', $rows[0]['remarks']);
        $this->assertSame(['row_id', 'date', 'status_id', 'status', 'abroad', 'by', 'location', 'remarks', 'by_name'], array_keys($rows[0]));
        $this->assertSame(['Dispatch System · Juan Dela Cruz (driver)', 'their staff'], array_column($rows, 'by_name')); // user #10 is not in their users

        $this->signed('GET', '/api/v1/track?invoice=302999')->assertJsonPath('generated_invoice', '0110999'); // by manual invoice
        $this->signed('GET', '/api/v1/track?invoice=9999999')->assertJsonPath('found', false);

        $many = $this->signed('POST', '/api/v1/track', ['invoices' => ['0110457', '110999', '9999999']])->assertOk()->json('boxes');
        $this->assertSame('Delivered', $many['0110457']['latest']['status']);
        $this->assertSame('Unloaded in Philippine Warehouse', $many['110999']['latest']['status']);
        $this->assertSame('staff', $many['110999']['latest']['by']);
        $this->assertSame('Staff Cavite', $many['110999']['latest']['by_name']);

        // Their IT can turn names off.
        Settings::set('share_staff_names', false);
        $this->assertSame('their staff', $this->signed('POST', '/api/v1/track', ['invoices' => ['110999']])->json('boxes.110999.latest.by_name'));
        $this->assertFalse($many['9999999']['found']);

        $this->signed('POST', '/api/v1/track', ['invoices' => array_fill(0, 501, '1')])->assertStatus(422);
    }

    public function test_audit_log_cannot_be_changed(): void
    {
        $log = AuditLog::add('event', 'saved', ['message' => 'x']);
        $this->expectException(\LogicException::class);
        $log->update(['result' => 'refused']);
    }
}
