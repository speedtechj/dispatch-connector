<?php

namespace Tests\Feature;

use App\Connector\Settings;
use App\Connector\Setup;
use App\Filament\Pages\SettingsPage;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Livewire\Livewire;
use Tests\Support\FakeCms;
use Tests\TestCase;

class ConnectorSetupTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected string $dir;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        // A private .env for these tests (the wizard writes to it).
        $this->dir = sys_get_temp_dir().'/conn-env-'.uniqid();
        mkdir($this->dir);
        file_put_contents($this->dir.'/.env', "APP_NAME=Test\nCMS_DB_HOST=127.0.0.1\nCMS_DB_DATABASE=\nCMS_DB_USERNAME=\nCMS_DB_PASSWORD=\n");
        $this->app->useEnvironmentPath($this->dir);
        // The CMS copy lives in a file so the wizard can open it again with what was typed.
        touch($this->dir.'/cms.sqlite');
        $this->setUpFakeCms($this->dir.'/cms.sqlite');
        config(['database.connections.cms.database' => '', 'database.connections.cms.username' => '']);
    }

    protected function tearDown(): void
    {
        parent::tearDown();
        foreach (array_merge(glob($this->dir.'/*') ?: [], glob($this->dir.'/.env*') ?: []) as $f) {
            @unlink($f);
        }
        @rmdir($this->dir);
    }

    protected function open(): void
    {
        $link = Setup::makeLink('http://localhost', 'test');
        $this->get(parse_url($link, PHP_URL_PATH))->assertRedirect('/setup');
    }

    public function test_setup_needs_the_one_time_link(): void
    {
        $this->get('/setup')->assertStatus(403)->assertSee('Setup is closed');
        $this->get('/setup/'.str_repeat('a', 40))->assertOk()->assertSee('wrong, used or older');

        $link = Setup::makeLink('http://localhost', 'test');
        $this->get(parse_url($link, PHP_URL_PATH))->assertRedirect('/setup');
        $this->get('/setup')->assertOk()->assertSee('Step 1 of 6');

        $this->flushSession();
        $this->get(parse_url($link, PHP_URL_PATH))->assertOk()->assertSee('wrong, used or older'); // once only
    }

    public function test_setup_link_command_prepares_and_prints_a_link(): void
    {
        $this->artisan('connector:setup-link', ['--url' => 'https://connector.forexcalgary.ca'])
            ->expectsOutputToContain('https://connector.forexcalgary.ca/setup/')
            ->assertSuccessful();
        $this->assertNotNull(Settings::get('setup_token_hash'));
    }

    public function test_the_six_steps_set_everything_without_a_terminal(): void
    {
        $this->open();

        // 1 · admin
        $this->post('/setup', ['action' => 'admin', 'name' => 'Forex IT', 'email' => 'it@forex.test', 'password' => 'long-password-123', 'password_confirmation' => 'long-password-123'])
            ->assertRedirect('/setup?step=2');
        $this->assertTrue(User::query()->where('email', 'it@forex.test')->exists());

        // 2 · CMS database: a wrong one is refused, the right one is tested and saved in .env
        $this->post('/setup', ['action' => 'cms', 'host' => 'localhost', 'database' => $this->dir.'/nothing-here.sqlite', 'username' => 'dispatch_connector', 'password' => 'p@ss w0rd!'])
            ->assertSessionHas('bad');
        $this->post('/setup', ['action' => 'cms', 'host' => 'localhost', 'port' => 3306, 'database' => $this->dir.'/cms.sqlite', 'username' => 'dispatch_connector', 'password' => 'p@ss w0rd!'])
            ->assertSessionHas('good');
        $env = file_get_contents($this->dir.'/.env');
        $this->assertStringContainsString('CMS_DB_DATABASE='.$this->dir.'/cms.sqlite', $env);
        $this->assertStringContainsString("CMS_DB_PASSWORD='p@ss w0rd!'", $env);
        $this->get('/setup?step=2')->assertDontSee('p@ss w0rd!');

        // 3 · permissions (not MySQL here: nothing to check)
        $this->get('/setup?step=3')->assertOk()->assertSee('Read their tables');

        // 4 · consolidator: picked from their CMS
        $this->get('/setup?step=4&q=dispatch')->assertOk()->assertSee('01 · Forex Calgary')->assertSee('dispatch@cms.test')->assertDontSee('staff@cms.test');
        $this->post('/setup', ['action' => 'consolidator', 'location_code' => '01', 'cms_user_id' => 88, 'ph_branch_id' => 2, 'cms_timezone' => 'America/Toronto'])
            ->assertRedirect('/setup?step=5');
        Settings::flush();
        $this->assertSame('01', Settings::locationCode());
        $this->assertSame(88, Settings::cmsUserId());
        $this->assertSame('America/Toronto', Settings::cmsTimezone());

        // 5 · pairing code shown; turns green once Dispatch System uses it
        $page = $this->get('/setup?step=5')->assertOk()->assertSee('Waiting for Dispatch System');
        preg_match('/<span class="code">([A-Z0-9]{3}-[A-Z0-9]{3})<\/span>/', $page->getContent(), $m);
        $this->getJson('/setup/status')->assertJson(['paired' => false]);
        $this->postJson('/api/v1/pair', ['code' => $m[1], 'dispatch_url' => 'https://wmsv2.icargoxpress.net'])->assertCreated();
        $this->getJson('/setup/status')->assertJson(['paired' => true, 'with' => 'wmsv2.icargoxpress.net']);

        // 6 · finish locks it
        $this->get('/setup?step=6')->assertOk()->assertSee('01 · Forex Calgary')->assertSee('paired ✓');
        $this->post('/setup', ['action' => 'finish'])->assertRedirect('/admin');
        $this->assertNotNull(Settings::get('setup_done_at'));
        $this->get('/setup')->assertStatus(403);
    }

    public function test_cannot_skip_ahead(): void
    {
        $this->open();
        $this->get('/setup?step=5')->assertOk()->assertSee('Step 1 of 6');
        $this->post('/setup', ['action' => 'finish'])->assertRedirect('/setup?step=1');
    }

    public function test_admin_can_run_setup_again(): void
    {
        $user = User::factory()->create();
        Livewire::actingAs($user)->test(SettingsPage::class)
            ->callAction('setup')->assertRedirectContains('/setup/');
        $this->assertNotNull(Settings::get('setup_token_hash'));
    }
}
