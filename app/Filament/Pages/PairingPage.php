<?php

namespace App\Filament\Pages;

use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Models\Pairing;
use Filament\Actions\Action;
use Filament\Notifications\Notification;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Illuminate\Support\Facades\Auth;

class PairingPage extends Page
{
    protected static ?string $title = 'Pairing and tokens';

    protected static ?string $slug = 'pairing';

    protected static string|\BackedEnum|null $navigationIcon = Heroicon::OutlinedKey;

    protected static ?int $navigationSort = 5;

    protected string $view = 'filament.pages.pairing';

    /** The code just made (shown once on this screen). */
    public ?string $code = null;

    public function newCodeAction(): Action
    {
        return Action::make('newCode')->label('New pairing code')->color('gray')
            ->requiresConfirmation(fn () => (bool) Pairing::current())
            ->modalHeading('Make a new pairing code?')
            ->modalDescription('When the code is used, the current link stops and Dispatch System gets a new token.')
            ->action(function () {
                $this->code = PairingCode::make(Auth::user()->email);
            });
    }

    public function revokeAction(): Action
    {
        return Action::make('revoke')->label('Revoke')->color('danger')
            ->visible(fn () => (bool) Pairing::current())
            ->requiresConfirmation()
            ->modalHeading('Revoke the link with Dispatch System?')
            ->modalDescription('Dispatch System can no longer send statuses until you pair again with a new code.')
            ->action(function () {
                PairingCode::revoke(Auth::user()->email);
                $this->code = null;
                Notification::make()->title('Revoked')->success()->send();
            });
    }

    protected function getViewData(): array
    {
        $expires = PairingCode::expiresAt()?->setTimezone(Settings::cmsTimezone());

        return [
            'pairing' => Pairing::current(),
            'expires' => $this->code && $expires?->isFuture() ? $expires : null,
            'waiting' => ! $this->code && $expires?->isFuture() ? $expires : null,
        ];
    }
}
