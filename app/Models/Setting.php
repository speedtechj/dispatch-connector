<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;

/**
 * One remembered value of the connector (key → value).
 * Use App\Connector\Settings to read and change them.
 */
class Setting extends Model
{
    protected $table = 'connector_settings';

    protected $primaryKey = 'key';

    public $incrementing = false;

    protected $keyType = 'string';

    protected $fillable = ['key', 'value'];
}
