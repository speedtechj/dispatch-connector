<?php

namespace App\Filament\Pages;

use App\Connector\Settings;
use App\Connector\Setup;
use App\Models\AuditLog;
use Filament\Actions\Action;
use Filament\Notifications\Notification;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Illuminate\Support\Facades\Auth;

class SettingsPage extends Page
{
    protected static ?string $title = 'Settings';

    protected static ?string $slug = 'settings';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedAdjustmentsHorizontal;

    protected static ?int $navigationSort = 6;

    protected string $view = 'filament.pages.settings';

    protected function getHeaderActions(): array
    {
        return [
            Action::make('setup')->label('Run setup again')->icon(Heroicon::OutlinedWrenchScrewdriver)->color('gray')
                ->requiresConfirmation()
                ->modalHeading('Open the setup wizard?')
                ->modalDescription('To change the CMS database, the location code, the "Dispatch System" user or pair again. Nothing changes until you save a step.')
                ->action(fn () => redirect()->to(Setup::makeLink(request()->root(), Auth::user()->email))),
        ];
    }

    public function toggle(string $key): void
    {
        abort_unless(array_key_exists($key, Settings::SWITCHES), 404);
        $on = ! Settings::on($key);
        Settings::set($key, $on);
        AuditLog::add('setting', 'saved', [
            'who' => Auth::user()?->email,
            'message' => Settings::SWITCHES[$key][0].': '.($on ? 'on' : 'off'),
        ]);
        Notification::make()->title(Settings::SWITCHES[$key][0].': '.($on ? 'on' : 'off'))->success()->send();
    }

    protected function getViewData(): array
    {
        return [
            'switches' => collect(Settings::SWITCHES)->map(fn ($s, $k) => ['key' => $k, 'title' => $s[0], 'help' => $s[1], 'on' => Settings::on($k)]),
            'env' => [
                ['CONNECTOR_MODE', config('connector.mode'), 'push or pull'],
                ['DISPATCH_URL', config('connector.dispatch_url'), ''],
                ['DISPATCH_ALLOWED_IPS', implode(', ', config('connector.allowed_ips')) ?: '(empty)', 'for the IP lock'],
                ['CMS_DB_DATABASE', config('database.connections.cms.database') ?: '(empty)', ''],
                ['CMS_DB_USERNAME', config('database.connections.cms.username') ?: '(empty)', 'limited user'],
                ['CMS_DB_PASSWORD', filled(config('database.connections.cms.password')) ? '••••••••' : '(empty)', 'never sent to Dispatch System'],
            ],
        ];
    }
}
