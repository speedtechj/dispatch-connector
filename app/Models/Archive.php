<?php

namespace App\Models;

use Illuminate\Database\Eloquent\Model;

class Archive extends Model
{
    protected $table = 'connector_archives';

    protected $fillable = ['file', 'from_date', 'to_date', 'events', 'audit_lines', 'max_event_id', 'max_audit_id', 'size', 'sha256', 'made_by', 'downloaded_at', 'rows_deleted_at', 'file_removed_at'];

    protected function casts(): array
    {
        return ['from_date' => 'date', 'to_date' => 'date', 'downloaded_at' => 'datetime', 'rows_deleted_at' => 'datetime', 'file_removed_at' => 'datetime'];
    }

    public function path(): string
    {
        return storage_path('app/archives/'.basename($this->file));
    }

    public function label(): string
    {
        return $this->from_date->format('M j, Y').' – '.$this->to_date->format('M j, Y');
    }
}
