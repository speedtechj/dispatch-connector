<?php

namespace Tests\Feature;

use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Signature;
use App\Models\AuditLog;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Support\Facades\DB;
use Illuminate\Testing\TestResponse;
use Tests\Support\FakeCms;
use Tests\TestCase;

/** C9: "Add our standard statuses" only adds; old statuses and old rows never change. */
class ConnectorStatusesTest extends TestCase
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
        $res = $this->postJson('/api/v1/pair', ['code' => PairingCode::make('test'), 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
        $this->token = $res->json('token');
        $this->secret = $res->json('secret');
    }

    protected function signed(string $method, string $uri, array $data = []): TestResponse
    {
        $body = json_encode($data);
        $t = time();

        return $this->call($method, $uri, [], [], [], $this->transformHeadersToServerVars([
            'Authorization' => 'Bearer '.$this->token, Signature::TIME => (string) $t,
            Signature::SIGN => Signature::make($this->secret, $t, $method, $uri, $body),
            'Accept' => 'application/json', 'Content-Type' => 'application/json',
        ]), $body);
    }

    public function test_it_adds_only_the_missing_names_and_changes_nothing_old(): void
    {
        $db = DB::connection('cms');
        $before = $db->table('trackstatuses')->orderBy('id')->get()->map(fn ($s) => (array) $s)->all();
        $rowsBefore = $db->table('invoicestatuses')->get()->map(fn ($s) => (array) $s)->all();

        $res = $this->signed('POST', '/api/v1/statuses', ['by' => ['name' => 'Ramon', 'role' => 'office'], 'statuses' => [
            ['name' => 'delivered', 'key' => 'ds.delivered'],                         // same name, other case: theirs is used
            ['name' => 'Out for delivery (2nd attempt)', 'key' => 'ds.load.2'],
            ['name' => 'Loaded to Truck for Delivery - 2nd Attempt', 'key' => 'ds.load.2'], // theirs, but turned off
            ['name' => 'Waiting  for next delivery schedule', 'key' => 'ds.waiting_next_try'],
            ['name' => 'Waiting for next delivery schedule'],                            // asked twice: added once
        ]])->assertCreated();

        $s = collect($res->json('statuses'));
        $this->assertSame(['exists', 'added', 'exists_off', 'added', 'exists'], $s->pluck('result')->all());
        $this->assertSame(15, $s[0]['id']);
        $this->assertSame(22, $s[2]['id']);
        $this->assertSame($s[3]['id'], $s[4]['id']);
        $this->assertSame(2, $res->json('added'));

        // the old statuses and rows are exactly as they were
        foreach ($before as $old) {
            $this->assertEquals($old, (array) $db->table('trackstatuses')->where('id', $old['id'])->first());
        }
        $this->assertEquals($rowsBefore, $db->table('invoicestatuses')->get()->map(fn ($r) => (array) $r)->all());

        $new = $db->table('trackstatuses')->find($s[1]['id']);
        $this->assertSame('Out for delivery (2nd attempt)', $new->description);
        $this->assertSame(2, (int) $new->branch_id);
        $this->assertSame(1, (int) $new->is_active);
        $this->assertSame(88, (int) $new->user_id);
        $this->assertSame('Waiting for next delivery schedule', $db->table('trackstatuses')->find($s[3]['id'])->description);

        $a = AuditLog::query()->where('kind', 'statuses')->sole();
        $this->assertStringContainsString('2 added', $a->status);
        $this->assertSame('Ramon · office', $a->who);
        $this->assertSame(2, $db->table('activity_log')->where('subject_type', 'App\Models\Trackstatus')->count());

        // asking again adds nothing
        $again = $this->signed('POST', '/api/v1/statuses', ['statuses' => [['name' => 'Out for delivery (2nd attempt)']]])->assertOk();
        $this->assertSame('exists', $again->json('statuses.0.result'));
        $this->assertSame(0, $again->json('added'));
    }

    public function test_it_needs_the_signature(): void
    {
        $this->postJson('/api/v1/statuses', ['statuses' => [['name' => 'X']]], ['Authorization' => 'Bearer '.$this->token])->assertUnauthorized();
        $this->assertSame(9, DB::connection('cms')->table('trackstatuses')->count());
    }

    public function test_pairing_says_it_can_add_statuses(): void
    {
        $res = $this->postJson('/api/v1/pair', ['code' => PairingCode::make('test')])->assertCreated();
        $this->assertTrue($res->json('connector.features.add_statuses'));
    }
}
