<?php

namespace App\Providers\Filament;

use App\Filament\Pages\AuditLogPage;
use App\Filament\Pages\BoxLookupPage;
use App\Filament\Pages\Health;
use App\Filament\Pages\HelpPage;
use App\Filament\Pages\PairingPage;
use App\Filament\Pages\SettingsPage;
use App\Filament\Pages\StatusMappingPage;
use App\Filament\Pages\StoragePage;
use Filament\Auth\MultiFactor\App\AppAuthentication;
use Filament\Http\Middleware\Authenticate;
use Filament\Http\Middleware\AuthenticateSession;
use Filament\Http\Middleware\DisableBladeIconComponents;
use Filament\Http\Middleware\DispatchServingFilamentEvent;
use Filament\Panel;
use Filament\PanelProvider;
use Filament\Support\Colors\Color;
use Illuminate\Cookie\Middleware\AddQueuedCookiesToResponse;
use Illuminate\Cookie\Middleware\EncryptCookies;
use Illuminate\Foundation\Http\Middleware\VerifyCsrfToken;
use Illuminate\Routing\Middleware\SubstituteBindings;
use Illuminate\Session\Middleware\StartSession;
use Illuminate\View\Middleware\ShareErrorsFromSession;

/**
 * The connector admin (/admin). No sign-up page: admins are made in the terminal.
 */
class AdminPanelProvider extends PanelProvider
{
    public function panel(Panel $panel): Panel
    {
        return $panel
            ->default()
            ->id('admin')
            ->path('admin')
            ->login()
            ->profile(isSimple: false)
            ->multiFactorAuthentication([AppAuthentication::make()->recoverable()])
            ->brandName('Dispatch connector')
            ->colors([
                'primary' => Color::hex('#f6be00'),   // same yellow as Dispatch System
                'gray' => Color::Slate,
                'success' => Color::hex('#17895e'),
                'danger' => Color::hex('#d64236'),
            ])
            ->pages([Health::class, BoxLookupPage::class, AuditLogPage::class, StatusMappingPage::class, PairingPage::class, StoragePage::class, SettingsPage::class, HelpPage::class])
            // C10: a "?" on each page opens the right part of the Help guide
            ->renderHook(\Filament\View\PanelsRenderHook::PAGE_HEADER_ACTIONS_BEFORE, fn () => view('help.page-link'))
            ->middleware([
                EncryptCookies::class,
                AddQueuedCookiesToResponse::class,
                StartSession::class,
                AuthenticateSession::class,
                ShareErrorsFromSession::class,
                VerifyCsrfToken::class,
                SubstituteBindings::class,
                DisableBladeIconComponents::class,
                DispatchServingFilamentEvent::class,
            ])
            ->authMiddleware([Authenticate::class]);
    }
}
