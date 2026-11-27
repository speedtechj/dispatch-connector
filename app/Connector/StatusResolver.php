<?php

namespace App\Connector;

use App\Models\Mapping;
use Illuminate\Support\Str;

/**
 * Our event → their status. In this order:
 *   1. the mapping for the exact place  (ds.transfer@tarlac)
 *   2. the mapping for any place        (ds.transfer)
 *   3. their status whose "code" is the key (they can set it in their CMS)
 *   4. a new status, if "Let Dispatch System add new statuses" is on
 * Otherwise the event waits as "needs mapping".
 */
class StatusResolver
{
    public const CODE = '/^ds\.[a-z0-9_]+(\.[0-9]{1,2})?$/';

    public const KEY = '/^ds\.[a-z0-9_]+(\.[0-9]{1,2})?(@[a-z0-9_]+)?$/';

    public static function key(string $code, ?string $place): string
    {
        $slug = $place === null ? '' : Str::slug($place, '_');

        return $slug === '' || $slug === 'any' ? $code : $code.'@'.$slug;
    }

    /**
     * @return array{status: ?object, skip: bool, why: ?string, created: bool}
     */
    public static function resolve(string $code, ?string $place, ?string $label): array
    {
        $key = static::key($code, $place);
        $keys = array_values(array_unique([$key, $code]));

        $maps = Mapping::query()->whereIn('key', $keys)->get()->keyBy('key');
        foreach ($keys as $k) {
            $m = $maps->get($k);
            if (! $m) {
                continue;
            }
            if ($m->skip) {
                return ['status' => null, 'skip' => true, 'why' => "Not sent: \"$k\" is set to Don't send", 'created' => false];
            }
            if (! $m->trackstatus_id) {
                continue;
            }
            $s = Cms::status($m->trackstatus_id);
            if (! $s) {
                return static::waiting("Their status #{$m->trackstatus_id} (for $k) no longer exists");
            }
            if (! $s->is_active) {
                return static::waiting("Their status #{$s->id} {$s->description} is turned off");
            }

            return ['status' => $s, 'skip' => false, 'why' => null, 'created' => false];
        }

        foreach ($keys as $k) {
            if ($s = Cms::statusByCode($k)) {
                Mapping::query()->updateOrCreate(['key' => $k], ['trackstatus_id' => $s->id, 'skip' => false, 'source' => 'code']);

                return ['status' => $s, 'skip' => false, 'why' => null, 'created' => false];
            }
        }

        if (Settings::on('allow_create') && filled($label) && Settings::cmsUserId()) {
            $id = Cms::createStatus($key, $label, Settings::cmsUserId());
            Mapping::query()->updateOrCreate(['key' => $key], ['trackstatus_id' => $id, 'skip' => false, 'source' => 'created']);

            return ['status' => Cms::status($id), 'skip' => false, 'why' => null, 'created' => true];
        }

        return static::waiting("No status mapped for \"$key\" yet");
    }

    protected static function waiting(string $why): array
    {
        return ['status' => null, 'skip' => false, 'why' => $why, 'created' => false];
    }
}
