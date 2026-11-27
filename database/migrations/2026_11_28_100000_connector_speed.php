<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

/** How long each event took (Health shows the speed). */
return new class extends Migration
{
    public function up(): void
    {
        Schema::table('connector_events', function (Blueprint $table) {
            $table->unsignedInteger('took_ms')->nullable();
        });
    }

    public function down(): void
    {
        Schema::table('connector_events', function (Blueprint $table) {
            $table->dropColumn('took_ms');
        });
    }
};
