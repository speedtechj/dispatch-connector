<?php

namespace App\Connector;

/**
 * C10 · Help (board 86): how to install and use the connector, in English and Tagalog.
 * The text lives in resources/help/guide.json; the screenshots in public/help.
 */
class HelpGuide
{
    public const LANGS = ['en' => 'English', 'tl' => 'Tagalog'];

    /** Shown from the setup wizard, before anyone can sign in. */
    public const SETUP = ['what', 'install', 'wizard', 'pair'];

    /** The "?" on each admin page opens this section. */
    public const FOR_PAGE = [
        'health' => 'trouble', 'box-lookup' => 'daily', 'audit-log' => 'daily', 'status-mapping' => 'map',
        'pairing' => 'pair', 'storage' => 'storage', 'settings' => 'storage',
    ];

    protected static ?array $data = null;

    /** @return array{groups: array, ui: array, sections: list<array>} */
    public static function data(): array
    {
        return static::$data ??= json_decode((string) file_get_contents(resource_path('help/guide.json')), true) ?: ['groups' => [], 'ui' => [], 'sections' => []];
    }

    public static function lang(?string $lang): string
    {
        return isset(static::LANGS[$lang]) ? $lang : 'tl';
    }

    /** @return list<array> the sections that match the words (all when empty), limited to some ids */
    public static function sections(string $lang, string $q = '', ?array $only = null): array
    {
        $q = mb_strtolower(trim($q));

        return array_values(array_filter(static::data()['sections'], function (array $s) use ($lang, $q, $only) {
            if ($only !== null && ! in_array($s['id'], $only, true)) {
                return false;
            }
            if ($q === '') {
                return true;
            }
            $text = $s['t'][$lang].' '.$s['intro'][$lang];
            foreach ($s['steps'] as $st) {
                $text .= ' '.$st['t'][$lang].' '.$st['d'][$lang].' '.($st['code'] ?? '');
            }

            return str_contains(mb_strtolower($text), $q);
        }));
    }

    public static function section(string $id, ?array $only = null): ?array
    {
        foreach (static::data()['sections'] as $s) {
            if ($s['id'] === $id && ($only === null || in_array($id, $only, true))) {
                return $s;
            }
        }

        return null;
    }

    /** The section after this one (within the allowed ones). */
    public static function next(string $id, ?array $only = null): ?array
    {
        $list = array_values(array_filter(static::data()['sections'], fn ($s) => $only === null || in_array($s['id'], $only, true)));
        foreach ($list as $i => $s) {
            if ($s['id'] === $id) {
                return $list[$i + 1] ?? null;
            }
        }

        return null;
    }

    public static function ui(string $lang): array
    {
        return static::data()['ui'][$lang] ?? [];
    }

    public static function groups(): array
    {
        return static::data()['groups'];
    }
}
