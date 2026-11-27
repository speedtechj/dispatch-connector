<?php

namespace App\Http\Controllers\Connector;

use App\Connector\Cms;
use App\Connector\EventProcessor;
use App\Connector\Health;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\StatusResolver;
use App\Http\Controllers\Controller;
use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\DB;

/**
 * What Dispatch System calls. All but /pair need the token and the signature
 * (see App\Http\Middleware\DispatchAuth and docs/PROTOCOL.md).
 */
class ApiController extends Controller
{
    /** POST /api/v1/pair  {code, dispatch_url?, dispatch_name?}  → token + secret, once. */
    public function pair(Request $request): JsonResponse
    {
        $data = $request->validate([
            'code' => ['required', 'string', 'max:20'],
            'dispatch_url' => ['nullable', 'url', 'max:250'],
            'dispatch_name' => ['nullable', 'string', 'max:250'],
        ]);

        $done = PairingCode::redeem($data['code'], $data['dispatch_url'] ?? null, $data['dispatch_name'] ?? null, $request->ip());
        if (! $done) {
            return response()->json(['message' => 'Wrong or expired pairing code. Make a new code on the connector.'], 422);
        }
        [$token, $secret, $pairing] = $done;
        Settings::set('last_contact_at', now()->toIso8601String());

        return response()->json([
            'token' => $token,
            'secret' => $secret,
            'key_id' => $pairing->key_id,
            'connector' => $this->about(),
        ], 201);
    }

    /** GET /api/v1/health */
    public function health(): JsonResponse
    {
        return response()->json(Health::report());
    }

    /** GET /api/v1/statuses → their status list (to make the mapping in Dispatch System). */
    public function statuses(): JsonResponse
    {
        return response()->json([
            'connector' => $this->about(),
            'ph_branch_id' => Settings::phBranchId(),
            'statuses' => Cms::statuses(),
            'mapping' => Mapping::query()->orderBy('key')->get(['key', 'trackstatus_id', 'skip', 'source']),
        ]);
    }

    /** PUT /api/v1/mapping  {rows: [{key, trackstatus_id, skip}]}  → replaces the whole copy. */
    public function mapping(Request $request): JsonResponse
    {
        $data = $request->validate([
            'rows' => ['present', 'array', 'max:500'],
            'rows.*.key' => ['required', 'string', 'max:140', 'regex:'.StatusResolver::KEY, 'distinct'],
            'rows.*.trackstatus_id' => ['nullable', 'integer', 'min:1'],
            'rows.*.skip' => ['nullable', 'boolean'],
        ]);

        $ph = Settings::phBranchId();
        $ids = collect($data['rows'])->pluck('trackstatus_id')->filter()->unique()->values();
        $found = $ids->isEmpty() ? collect() : Cms::db()->table('trackstatuses')->whereIn('id', $ids)->get()->keyBy('id');
        $errors = [];
        foreach ($data['rows'] as $i => $r) {
            $id = $r['trackstatus_id'] ?? null;
            if (! $id) {
                continue;
            }
            $s = $found->get($id);
            if (! $s) {
                $errors["rows.$i.trackstatus_id"] = ["Their status #$id does not exist"];
            } elseif ((int) $s->branch_id !== $ph) {
                $errors["rows.$i.trackstatus_id"] = ["#$id {$s->description} is not a Philippines status (branch $ph)"];
            } elseif (! $s->is_active) {
                $errors["rows.$i.trackstatus_id"] = ["#$id {$s->description} is turned off in their CMS"];
            }
        }
        if ($errors) {
            return response()->json(['message' => 'Some statuses cannot be used', 'errors' => $errors], 422);
        }

        DB::transaction(function () use ($data) {
            Mapping::query()->delete();
            foreach ($data['rows'] as $r) {
                Mapping::query()->create([
                    'key' => $r['key'], 'trackstatus_id' => $r['trackstatus_id'] ?? null,
                    'skip' => (bool) ($r['skip'] ?? false), 'source' => 'dispatch',
                ]);
            }
        });
        AuditLog::add('mapping', 'saved', [
            'check' => $request->attributes->get('check'),
            'message' => 'Mapping updated by Dispatch System ('.count($data['rows']).' rows)',
        ]);

        // Events that waited for a mapping go now (the rest by the next retry).
        $done = 0;
        foreach (ConnectorEvent::query()->where('result', 'needs_mapping')->orderBy('id')->limit(200)->get() as $ev) {
            EventProcessor::run($ev, 'mapping changed');
            $done++;
        }

        return response()->json(['saved' => count($data['rows']), 'retried' => $done]);
    }

    /** POST /api/v1/events  {events: [...]}  → one result per event, same order. */
    public function events(Request $request): JsonResponse
    {
        $events = $request->input('events');
        if (! is_array($events) || ! array_is_list($events)) {
            return response()->json(['message' => 'Send {"events": [ ... ]}'], 422);
        }
        if (count($events) > config('connector.max_batch')) {
            return response()->json(['message' => 'At most '.config('connector.max_batch').' events per request'], 413);
        }

        $check = (string) $request->attributes->get('check');
        $results = array_map(fn ($e) => EventProcessor::receive($e, 'push', $check), $events);

        return response()->json(['results' => $results]);
    }

    /** GET /api/v1/results?since=ISO  → events whose result changed (retries, mapping). */
    public function results(Request $request): JsonResponse
    {
        $request->validate(['since' => ['required', 'date']]);
        $since = Carbon::parse($request->query('since'));

        $rows = ConnectorEvent::query()->where('updated_at', '>', $since)->orderBy('updated_at')->limit(500)->get();

        return response()->json([
            'results' => $rows->map->toResult()->values(),
            'until' => $rows->last()?->updated_at?->toIso8601String() ?? $since->toIso8601String(),
        ]);
    }

    protected function about(): array
    {
        return [
            'name' => config('app.name'),
            'version' => config('connector.version'),
            'mode' => config('connector.mode'),
            'location_code' => Settings::locationCode(),
            'location_name' => Settings::get('location_name'),
        ];
    }
}
