<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;

/**
 * Our event (key) → their status (trackstatus_id). Sent by Dispatch System.
 * key: ds.unloaded · ds.load.2 · ds.transfer@tarlac (place after @).
 */
class Mapping extends Model
{
    protected $table = 'connector_mappings';

    protected $fillable = ['key', 'trackstatus_id', 'skip', 'source'];

    protected function casts(): array
    {
        return ['skip' => 'boolean', 'trackstatus_id' => 'integer'];
    }
}
