<?php

namespace App\Http\Controllers\Connector;

use App\Connector\Cms;
use App\Connector\EventProcessor;
use App\Connector\Health;
use App\Connector\PairingCode;
use App\Connector\Settings;
use App\Connector\StatusResolver;
use App\Connector\Tracking;
use App\Http\Controllers\Controller;
use App\Models\AuditLog;
use App\Models\ConnectorEvent;
use App\Models\Mapping;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\Cache;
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

    /**
     * POST /api/v1/statuses  {statuses: [{name, key?}], by?: {name, role}}  (C9, at most 40)
     * "Add our standard statuses": adds the names that are not in their Philippines list yet.
     * Only adds. A status with the same name (any case) is used as it is, even when it is
     * turned off; their old statuses and every box's old rows are never changed.
     */
    public function addStatuses(Request $request): JsonResponse
    {
        $data = $request->validate([
            'statuses' => ['required', 'array', 'min:1', 'max:40'],
            'statuses.*.name' => ['required', 'string', 'max:191'],
            'statuses.*.key' => ['nullable', 'string', 'max:140', 'regex:'.StatusResolver::KEY],
            'by' => ['nullable', 'array'],
            'by.name' => ['nullable', 'string', 'max:100'],
            'by.role' => ['nullable', 'string', 'max:50'],
        ]);
        $userId = Settings::cmsUserId();
        if (! $userId) {
            return response()->json(['message' => 'The "Dispatch System" user of the CMS is not set yet (Settings → Run setup again).'], 422);
        }
        if (! Cms::grants()->can('INSERT', 'trackstatuses')) {
            $db = (string) config('database.connections.cms.database');
            $user = (string) config('database.connections.cms.username');

            return response()->json([
                'message' => 'The connector may not add statuses yet: their MySQL user needs INSERT on trackstatuses.',
                'grant' => \App\Connector\Grants::addStatusesLine($db, $user),
            ], 403);
        }

        $ph = Settings::phBranchId();
        $have = Cms::db()->table('trackstatuses')->where('branch_id', $ph)->get(['id', 'description', 'is_active'])
            ->mapWithKeys(fn ($s) => [mb_strtolower(trim((string) $s->description)) => $s]);
        $out = [];
        $added = [];
        foreach ($data['statuses'] as $row) {
            $name = trim(preg_replace('/\s+/', ' ', $row['name']));
            $norm = mb_strtolower($name);
            if ($s = $have->get($norm)) {
                $out[] = ['name' => $name, 'key' => $row['key'] ?? null, 'id' => (int) $s->id, 'result' => $s->is_active ? 'exists' : 'exists_off'];

                continue;
            }
            $id = Cms::createStatus($row['key'] ?? null, $name, $userId);
            $have->put($norm, (object) ['id' => $id, 'description' => $name, 'is_active' => 1]);
            $added[] = $id;
            $out[] = ['name' => $name, 'key' => $row['key'] ?? null, 'id' => $id, 'result' => 'added'];
            if (Settings::on('write_activity') && Cms::hasActivityLog()) {
                try {
                    Cms::addActivity($id, $userId, "Status \"$name\" added by Dispatch System", [
                        'attributes' => ['description' => $name, 'branch_id' => $ph, 'is_active' => 1],
                        'dispatch' => ['by' => $data['by']['name'] ?? null, 'role' => $data['by']['role'] ?? null, 'key' => $row['key'] ?? null],
                    ], 'created', (string) config('connector.activity.status_subject_type'));
                } catch (\Throwable) {
                    // their own audit is optional
                }
            }
        }

        if ($added) {
            AuditLog::add('statuses', 'saved', [
                'check' => $request->attributes->get('check'),
                'who' => implode(' · ', array_filter([$data['by']['name'] ?? null, $data['by']['role'] ?? null])) ?: null,
                'status' => count($added).' added (#'.min($added).($added !== [min($added)] ? '–#'.max($added) : '').')',
                'message' => 'Added for Dispatch System: '.collect($out)->where('result', 'added')->pluck('name')->implode(', '),
            ]);
        }

        return response()->json(['added' => count($added), 'statuses' => $out], $added ? 201 : 200);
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

        // One batch at a time: a second batch while one is running is told to come back.
        $lock = Cache::lock('connector:events', 120);
        if (! $lock->get()) {
            return response()->json(['message' => 'Busy with another batch. Send again in a few seconds.'], 503)->header('Retry-After', '15');
        }

        try {
            $check = (string) $request->attributes->get('check');
            $start = microtime(true);
            $budget = (float) config('connector.time_budget_seconds');
            $busy = 0;
            $results = [];
            foreach ($events as $e) {
                // Stop before PHP's time limit: the rest is answered "busy" and sent again (nothing is stored for them).
                if (microtime(true) - $start > $budget) {
                    $busy++;
                    $results[] = ['id' => is_array($e) && is_string($e['id'] ?? null) ? $e['id'] : null, 'result' => 'busy', 'message' => 'Not done yet: send again'];

                    continue;
                }
                $results[] = EventProcessor::receive($e, 'push', $check);
            }
        } finally {
            $lock->release();
        }

        $res = response()->json(['results' => $results]);

        return $busy ? $res->header('Retry-After', '10') : $res;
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

    /** GET /api/v1/track?invoice=0110457  → that box's history in their CMS (read only). */
    public function track(Request $request): JsonResponse
    {
        $data = $request->validate(['invoice' => ['required', 'string', 'max:40']]);

        return response()->json(Tracking::box($data['invoice']));
    }

    /** POST /api/v1/track  {invoices: [...]} (up to 500)  → the newest status of each box. */
    public function trackMany(Request $request): JsonResponse
    {
        $data = $request->validate([
            'invoices' => ['required', 'array', 'max:'.Tracking::MAX_BATCH],
            'invoices.*' => ['required', 'string', 'max:40'],
        ]);

        return response()->json(['boxes' => Tracking::latest($data['invoices'])]);
    }

    protected function about(): array
    {
        return [
            'name' => config('app.name'),
            'version' => config('connector.version'),
            'mode' => config('connector.mode'),
            'location_code' => Settings::locationCode(),
            'location_name' => Settings::get('location_name'),
            'features' => ['add_statuses' => true, 'track' => true],
        ];
    }
}
