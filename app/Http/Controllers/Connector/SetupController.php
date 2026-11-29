<?php

namespace App\Http\Controllers\Connector;

use App\Connector\Cms;
use App\Connector\EnvFile;
use App\Connector\Grants;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\Setup;
use App\Http\Controllers\Controller;
use App\Models\AuditLog;
use App\Models\Pairing;
use App\Models\User;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\RedirectResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Str;
use Illuminate\Validation\Rules\Password;
use Illuminate\View\View;
use Throwable;

/**
 * The 6-step setup wizard (board 78). Opens only with the one-time link.
 */
class SetupController extends Controller
{
    /** GET /setup/{token}: the one-time link. */
    public function enter(Request $request, string $token): RedirectResponse|View
    {
        if (! Setup::redeem($token)) {
            return view('setup.closed', ['why' => 'This setup link is wrong, used or older than '.Setup::LINK_MINUTES.' minutes. Make a new one: php artisan connector:setup-link (or Admin → Settings → Run setup again).']);
        }
        $request->session()->regenerate();
        $request->session()->put(Setup::SESSION, now()->addHours(2)->getTimestamp());
        Settings::forget('setup_done_at');

        // Remember the real address of this connector (used in the pairing step).
        $root = $request->root();
        if (! Str::contains($root, ['localhost', '127.0.0.1']) && config('app.url') !== $root) {
            try {
                EnvFile::set(['APP_URL' => $root]);
                config(['app.url' => $root]);
            } catch (Throwable) {
                // not needed to go on
            }
        }
        AuditLog::add('install', 'saved', ['message' => 'Setup opened with the one-time link']);

        return redirect('/setup');
    }

    /** GET /setup?step=N */
    /** C10 · the install part of the Help guide (no sign-in yet: only while the setup is open). */
    public function help(Request $request): View
    {
        $lang = \App\Connector\HelpGuide::lang($request->query('lang', (string) $request->session()->get('help_lang', 'tl')));
        $request->session()->put('help_lang', $lang);
        $only = \App\Connector\HelpGuide::SETUP;
        $q = trim((string) $request->query('q', ''));
        $found = \App\Connector\HelpGuide::sections($lang, $q, $only);
        $cur = \App\Connector\HelpGuide::section((string) $request->query('sec', 'install'), $only) ?? \App\Connector\HelpGuide::section('install');
        if ($q !== '' && $found && ! collect($found)->contains('id', $cur['id'])) {
            $cur = $found[0];
        }

        return view('setup.help', ['g' => [
            'lang' => $lang, 'q' => $q, 'cur' => $cur, 'found' => $found, 'next' => \App\Connector\HelpGuide::next($cur['id'], $only),
            'ui' => \App\Connector\HelpGuide::ui($lang), 'groups' => \App\Connector\HelpGuide::groups(), 'setup' => true,
            'url' => fn (array $p) => url('setup/help').'?'.http_build_query(array_filter(array_merge(['sec' => $cur['id'], 'lang' => $lang, 'q' => $q], $p), fn ($v) => $v !== '' && $v !== null)),
        ]]);
    }

    public function show(Request $request): View
    {
        $status = Setup::status();
        $open = Setup::firstOpen($status);
        $step = (int) $request->query('step', $open);
        $step = max(1, min($step, $open));

        $data = ['step' => $step, 'status' => $status, 'open' => $open, 'steps' => Setup::STEPS];

        if ($step === 2) {
            $data['db'] = [
                'host' => config('database.connections.cms.host') ?: 'localhost',
                'port' => config('database.connections.cms.port') ?: '3306',
                'database' => config('database.connections.cms.database'),
                'username' => config('database.connections.cms.username'),
                'has_password' => filled(config('database.connections.cms.password')),
            ];
        }
        if ($step === 3) {
            try {
                $g = Cms::grants();
                $data['grants'] = $g;
                $data['checks'] = [
                    ['Read their tables ('.count(Cms::NEEDS).')', 'SELECT', collect(Cms::NEEDS)->every(fn ($t) => $g->can('SELECT', $t))],
                    ['Add status rows · invoicestatuses', 'INSERT', $g->can('INSERT', 'invoicestatuses')],
                    ['Add to their own audit · activity_log', 'INSERT', ! Cms::hasActivityLog() || $g->can('INSERT', 'activity_log'), ! Cms::hasActivityLog() ? 'no activity_log table: skipped' : null],
                    ['Remove its own wrong row · invoicestatuses', 'DELETE', $g->can('DELETE', 'invoicestatuses'), 'optional: without it, a row with the right status is added instead'],
                    ['Cannot change their rows', 'no UPDATE', ! $g->checked() || ! $g->can('UPDATE', 'invoicestatuses'), 'more than needed, but works'],
                    ['Cannot drop or alter tables', 'no DROP/ALTER', ! $g->checked() || (! $g->can('DROP', 'invoicestatuses') && ! $g->can('ALTER', 'invoicestatuses')), 'more than needed, but works'],
                ];
                $data['sql'] = Grants::guide((string) config('database.connections.cms.database'), Grants::suggestedUser((string) config('database.connections.cms.username')));
            } catch (Throwable $e) {
                $data['problem'] = Cms::clean($e->getMessage());
            }
        }
        if ($step === 4) {
            $q = trim((string) $request->query('q', 'dispatch'));
            $data['q'] = $q;
            $data['codes'] = Cms::locationCodes();
            $users = Cms::db()->table('users')
                ->where(fn ($w) => $w->where('email', 'like', "%$q%")->orWhere('first_name', 'like', "%$q%")->orWhere('last_name', 'like', "%$q%"))
                ->orderBy('first_name')->limit(12)->get(['id', 'first_name', 'last_name', 'email', 'is_active']);
            if (Settings::cmsUserId() && ! $users->contains('id', Settings::cmsUserId())) {
                $users->prepend(Cms::db()->table('users')->where('id', Settings::cmsUserId())->first(['id', 'first_name', 'last_name', 'email', 'is_active']));
            }
            $data['users'] = $users->filter();
            $data['branches'] = Cms::db()->table('trackstatuses')->selectRaw('branch_id, count(*) as n, sum(is_active) as active')->groupBy('branch_id')->orderBy('branch_id')->get()
                ->map(fn ($b) => (object) ['id' => (int) $b->branch_id, 'n' => (int) $b->n, 'active' => (int) $b->active,
                    'sample' => Cms::db()->table('trackstatuses')->where('branch_id', $b->branch_id)->where('is_active', 1)->orderBy('id')->limit(3)->pluck('description')->implode(' · ')]);
            $data['zones'] = ['America/Edmonton' => 'America/Edmonton (Calgary, Edmonton)', 'America/Toronto' => 'America/Toronto (Montreal, Toronto)', 'America/Vancouver' => 'America/Vancouver', 'America/Winnipeg' => 'America/Winnipeg', 'Asia/Manila' => 'Asia/Manila', 'UTC' => 'UTC'];
        }
        if ($step === 5) {
            $data['address'] = rtrim((string) config('app.url'), '/');
            $data['code'] = $request->session()->get('setup_pair_code');
            $data['expires'] = PairingCode::expiresAt();
            if (! $status[5] && (! $data['code'] || ! $data['expires'] || $data['expires']->isPast())) {
                $data['code'] = PairingCode::make('setup');
                $data['expires'] = PairingCode::expiresAt();
                $request->session()->put('setup_pair_code', $data['code']);
            }
            $data['pairing'] = Pairing::current();
        }
        if ($step === 6) {
            $data['summary'] = [
                ['Admin login', User::query()->orderBy('id')->value('email')],
                ['CMS database', config('database.connections.cms.database').' ✓'],
                ['Permissions', Cms::grants()->summary()],
                ['Location code', Settings::locationCode().' · '.Settings::get('location_name')],
                ['Shown in their CMS as', Settings::get('cms_user_name')],
                ['Philippines statuses', 'branch '.Settings::phBranchId()],
                ['Dispatch System', Pairing::current() ? 'paired ✓ '.parse_url((string) Pairing::current()->dispatch_url, PHP_URL_HOST) : 'not yet'],
            ];
        }

        return view('setup.wizard', $data);
    }

    /** POST /setup */
    public function save(Request $request): RedirectResponse
    {
        return match ($request->input('action')) {
            'admin' => $this->admin($request),
            'cms' => $this->cms($request),
            'consolidator' => $this->consolidator($request),
            'new_code' => $this->newCode($request),
            'finish' => $this->finish($request),
            default => back(),
        };
    }

    /** GET /setup/status: the pairing step asks every 3 seconds. */
    public function status(): JsonResponse
    {
        $p = Pairing::current();

        return response()->json(['paired' => (bool) $p, 'with' => $p ? parse_url((string) $p->dispatch_url, PHP_URL_HOST) : null]);
    }

    protected function admin(Request $request): RedirectResponse
    {
        $data = $request->validate([
            'name' => ['required', 'string', 'max:100'],
            'email' => ['required', 'email', 'max:190', 'unique:users,email'],
            'password' => ['required', 'confirmed', Password::min(12)],
        ]);
        User::query()->create($data);
        AuditLog::add('install', 'saved', ['who' => $data['email'], 'message' => 'Admin login made in setup']);

        return redirect('/setup?step=2');
    }

    protected function cms(Request $request): RedirectResponse
    {
        $in = $request->validate([
            'host' => ['required', 'string', 'max:190'],
            'port' => ['nullable', 'integer', 'between:1,65535'],
            'database' => ['required', 'string', 'max:255'], // a MySQL name (64), or a file path in tests
            'username' => ['required', 'string', 'max:80'],
            'password' => ['nullable', 'string', 'max:200'],
        ]);
        [$problem, $info] = Setup::tryCms($in);
        if ($problem) {
            return redirect('/setup?step=2')->withInput($request->except('password'))->with('bad', $problem);
        }
        try {
            Setup::saveCms($in);
        } catch (Throwable $e) {
            return redirect('/setup?step=2')->withInput($request->except('password'))->with('bad', $e->getMessage());
        }
        AuditLog::add('install', 'saved', ['message' => "CMS database set: {$in['database']} as {$in['username']}"]);

        return redirect('/setup?step=2')->with('good', 'Connected and saved · '.$info);
    }

    protected function consolidator(Request $request): RedirectResponse
    {
        $codes = Cms::locationCodes();
        $data = $request->validate([
            'location_code' => ['required', 'string', 'in:'.implode(',', array_map(fn ($c) => str_replace(',', '', (string) $c), array_keys($codes)))],
            'cms_user_id' => ['required', 'integer'],
            'ph_branch_id' => ['required', 'integer'],
            'cms_timezone' => ['required', 'timezone:all'],
        ]);
        $user = Cms::db()->table('users')->where('id', $data['cms_user_id'])->first(['id', 'first_name', 'last_name', 'email']);
        if (! $user) {
            return back()->with('bad', 'That user is not in their CMS.');
        }

        Settings::set('location_code', $data['location_code']);
        Settings::set('location_name', $codes[$data['location_code']]);
        Settings::set('cms_user_id', $user->id);
        Settings::set('cms_user_name', Cms::userName($user));
        Settings::set('cms_user_email', $user->email);
        Settings::set('ph_branch_id', $data['ph_branch_id']);
        Settings::set('cms_timezone', $data['cms_timezone']);
        AuditLog::add('install', 'saved', ['message' => "Installed: location {$data['location_code']}, CMS user #{$user->id}, branch {$data['ph_branch_id']}"]);

        return redirect('/setup?step=5');
    }

    protected function newCode(Request $request): RedirectResponse
    {
        $request->session()->put('setup_pair_code', PairingCode::make('setup'));

        return redirect('/setup?step=5');
    }

    protected function finish(Request $request): RedirectResponse
    {
        $status = Setup::status();
        foreach ([1, 2, 3, 4] as $n) {
            if (! $status[$n]) {
                return redirect('/setup?step='.$n)->with('bad', 'This step is not done yet.');
            }
        }
        Settings::set('setup_done_at', now()->toIso8601String());
        AuditLog::add('install', 'saved', ['message' => 'Setup finished and locked'.($status[5] ? '' : ' (not paired yet)')]);
        $request->session()->forget([Setup::SESSION, 'setup_pair_code']);

        return redirect('/admin');
    }
}
