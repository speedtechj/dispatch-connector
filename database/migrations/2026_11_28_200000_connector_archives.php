<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

/** Archives of old log lines (Storage and archive page). */
return new class extends Migration
{
    public function up(): void
    {
        Schema::create('connector_archives', function (Blueprint $table) {
            $table->id();
            $table->string('file');                      // storage/app/archives/…zip
            $table->date('from_date');
            $table->date('to_date');
            $table->unsignedInteger('events')->default(0);
            $table->unsignedInteger('audit_lines')->default(0);
            $table->unsignedBigInteger('max_event_id')->default(0);   // only lines that existed when the file was made
            $table->unsignedBigInteger('max_audit_id')->default(0);
            $table->unsignedBigInteger('size')->default(0);
            $table->string('sha256', 64);
            $table->string('made_by')->nullable();
            $table->timestamp('downloaded_at')->nullable();
            $table->timestamp('rows_deleted_at')->nullable();
            $table->timestamp('file_removed_at')->nullable();
            $table->timestamps();
        });
    }

    public function down(): void
    {
        Schema::dropIfExists('connector_archives');
    }
};
