<?php

namespace Tests\Feature;

use App\Connector\HelpGuide;
use App\Connector\Settings;
use App\Connector\Setup;
use App\Models\User;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Tests\Support\FakeCms;
use Tests\TestCase;

/** C10 · Help: install and use, in English and Tagalog. */
class ConnectorHelpTest extends TestCase
{
    use FakeCms, RefreshDatabase;

    protected function setUp(): void
    {
        parent::setUp();
        Settings::flush();
        $this->setUpFakeCms();
        $this->installFake();
    }

    public function test_every_section_has_both_languages_and_every_picture_exists(): void
    {
        $sections = HelpGuide::data()['sections'];
        $this->assertCount(9, $sections);
        foreach ($sections as $s) {
            foreach (['t', 'intro'] as $k) {
                $this->assertNotEmpty($s[$k]['en']);
                $this->assertNotEmpty($s[$k]['tl']);
            }
            foreach ($s['steps'] as $st) {
                $this->assertNotEmpty($st['d']['tl']);
                if (! empty($st['img'])) {
                    $this->assertFileExists(public_path($st['img']), $st['img']);
                }
            }
        }
    }

    public function test_admin_help_opens_in_tagalog_remembers_english_and_searches(): void
    {
        $user = User::factory()->create();
        $this->actingAs($user)->get('/admin/help')->assertOk()
            ->assertSee('I-install sa Plesk (walang terminal)')->assertSee('connector:setup-link')->assertSee('help/c3-step2.jpg');

        $this->get('/admin/help?lang=en&sec=storage')->assertOk()->assertSee('Storage, backups and archive');
        $this->get('/admin/help')->assertOk()->assertSee('Install it on Plesk (no terminal)'); // English is remembered

        $this->get('/admin/help?q=GRANT')->assertOk()->assertSee('Setup wizard (6 steps)')->assertDontSee('Storage, backups and archive');
    }

    public function test_each_page_has_a_question_mark_that_opens_the_right_part(): void
    {
        $user = User::factory()->create();
        $this->actingAs($user)->get('/admin/audit-log')->assertOk()->assertSee('/admin/help?sec=daily', false);
        $this->get('/admin/storage')->assertOk()->assertSee('/admin/help?sec=storage', false);
    }

    public function test_the_setup_shows_only_the_install_part_and_only_while_open(): void
    {
        $this->get('/setup/help')->assertForbidden();

        $this->withSession([Setup::SESSION => now()->addHour()->getTimestamp()])
            ->get('/setup/help?sec=install')->assertOk()->assertSee('I-install sa Plesk')
            ->assertDontSee('Storage, backup at archive');
        $this->withSession([Setup::SESSION => now()->addHour()->getTimestamp()])
            ->get('/setup/help?sec=storage&lang=en')->assertOk()->assertSee('Install it on Plesk'); // not allowed before sign-in: back to install
        $this->withSession([Setup::SESSION => now()->addHour()->getTimestamp()])
            ->get('/setup?step=1')->assertOk()->assertSee('/setup/help?sec=wizard', false);
    }
}
