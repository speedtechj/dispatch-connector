<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;

/**
 * One event from Dispatch System. The event ID is unique, so the same event
 * sent twice is written to the CMS only once.
 */
class ConnectorEvent extends Model
{
    public const DONE = ['saved', 'skipped', 'refused'];

    public const WAITING = ['needs_mapping', 'not_found', 'failed'];

    protected $table = 'connector_events';

    protected $fillable = [
        'event_id', 'code', 'map_key', 'invoice', 'result', 'message', 'trackstatus_id', 'row_id',
        'corrects', 'corrected_by', 'via', 'payload', 'attempts', 'happened_at', 'written_at', 'reported_at', 'took_ms',
    ];

    protected function casts(): array
    {
        return [
            'payload' => 'array', 'happened_at' => 'datetime', 'written_at' => 'datetime',
            'reported_at' => 'datetime', 'row_id' => 'integer', 'trackstatus_id' => 'integer',
        ];
    }

    /** What Dispatch System gets back for this event. */
    public function toResult(): array
    {
        return [
            'id' => $this->event_id,
            'result' => $this->result,
            'message' => $this->message,
            'trackstatus_id' => $this->trackstatus_id,
            'row_id' => $this->row_id,
            'updated_at' => $this->updated_at?->toIso8601String(),
        ];
    }
}
