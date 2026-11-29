<?php

namespace App\Filament\Pages;

use App\Connector\HelpGuide;
use App\Connector\Settings;
use BackedEnum;
use Filament\Pages\Page;
use Filament\Support\Icons\Heroicon;
use Illuminate\Support\Facades\Auth;
use Livewire\Attributes\Url;

/** C10 · Admin → Help (board 86). */
class HelpPage extends Page
{
    protected string $view = 'filament.pages.help';

    protected static string|BackedEnum|null $navigationIcon = Heroicon::OutlinedQuestionMarkCircle;

    protected static ?string $navigationLabel = 'Help';

    protected static ?string $title = 'Help';

    protected static ?string $slug = 'help';

    protected static ?int $navigationSort = 99;

    #[Url]
    public string $sec = 'install';

    #[Url]
    public string $lang = '';

    #[Url]
    public string $q = '';

    public function mount(): void
    {
        // the language each person picked last time
        $key = 'help_lang_'.Auth::id();
        $this->lang = HelpGuide::lang($this->lang ?: Settings::get($key, 'tl'));
        Settings::get($key) === $this->lang || Settings::set($key, $this->lang);
        if (! HelpGuide::section($this->sec)) {
            $this->sec = 'install';
        }
    }

    public function getTitle(): string
    {
        return $this->lang === 'en' ? 'Help' : 'Tulong';
    }

    protected function getViewData(): array
    {
        $found = HelpGuide::sections($this->lang, $this->q);
        $cur = ($this->q !== '' && $found && ! collect($found)->contains('id', $this->sec)) ? $found[0] : HelpGuide::section($this->sec);

        return [
            'g' => [
                'lang' => $this->lang, 'q' => $this->q, 'cur' => $cur, 'found' => $found, 'next' => HelpGuide::next($cur['id']),
                'ui' => HelpGuide::ui($this->lang), 'groups' => HelpGuide::groups(), 'setup' => false,
                'url' => fn (array $p) => static::getUrl(array_filter(array_merge(['sec' => $cur['id'], 'lang' => $this->lang, 'q' => $this->q], $p), fn ($v) => $v !== '' && $v !== null)),
            ],
        ];
    }
}
