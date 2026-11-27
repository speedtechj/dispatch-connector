<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

/**
 * The connector's own tables (in its SQLite). Nothing here touches the CMS.
 */
return new class extends Migration
{
    public function up(): void
    {
        // Switches and remembered values (location code, CMS user, pairing code...).
        Schema::create('connector_settings', function (Blueprint $table) {
            $table->string('key')->primary();
            $table->text('value')->nullable();
            $table->timestamps();
        });

        // The link with Dispatch System. Only one is active at a time.
        Schema::create('connector_pairings', function (Blueprint $table) {
            $table->id();
            $table->string('key_id', 40)->unique();     // public name of this link (pull mode header)
            $table->string('token_hash', 64)->unique();
            $table->text('secret');                 // encrypted with APP_KEY
            $table->string('dispatch_url')->nullable();
            $table->string('dispatch_name')->nullable();
            $table->string('paired_ip', 45)->nullable();
            $table->timestamp('last_used_at')->nullable();
            $table->timestamp('revoked_at')->nullable();
            $table->timestamps();
        });

        // Our event → their status. A copy of what is set in Dispatch System.
        Schema::create('connector_mappings', function (Blueprint $table) {
            $table->id();
            $table->string('key')->unique();          // ds.load.2, ds.transfer@tarlac
            $table->unsignedBigInteger('trackstatus_id')->nullable();
            $table->boolean('skip')->default(false); // "Don't send this one"
            $table->string('source', 20)->default('dispatch'); // dispatch, code, created
            $table->timestamps();
        });

        // Every event from Dispatch System, once (event ID), with what happened.
        Schema::create('connector_events', function (Blueprint $table) {
            $table->id();
            $table->string('event_id', 64)->unique();
            $table->string('code', 80);
            $table->string('map_key', 140);
            $table->string('invoice', 40)->index();
            $table->string('result', 20)->index(); // saved, skipped, not_found, needs_mapping, failed, refused
            $table->string('message')->nullable();
            $table->unsignedBigInteger('trackstatus_id')->nullable();
            $table->unsignedBigInteger('row_id')->nullable(); // invoicestatuses.id we added
            $table->string('corrects', 64)->nullable();
            $table->string('corrected_by', 64)->nullable();
            $table->string('via', 10)->default('push');
            $table->json('payload');
            $table->unsignedSmallInteger('attempts')->default(0);
            $table->timestamp('happened_at')->nullable();
            $table->timestamp('written_at')->nullable();
            $table->timestamp('reported_at')->nullable(); // pull mode: result sent back
            $table->timestamps();
        });

        // Read-only history: every event, refusal, login and change of a setting.
        Schema::create('connector_audit_logs', function (Blueprint $table) {
            $table->id();
            $table->string('kind', 20)->index(); // event, refused, pairing, mapping, setting, login, install
            $table->string('event_id', 64)->nullable()->index();
            $table->string('invoice', 40)->nullable()->index();
            $table->string('status')->nullable();   // "Delivered #15 (row 833901)"
            $table->string('who')->nullable();      // "Juan Dela Cruz · driver · Trip 011399"
            $table->string('check')->nullable();    // "token ✓ signature ✓"
            $table->string('result', 20)->index();
            $table->string('message')->nullable();
            $table->string('ip', 45)->nullable();
            $table->timestamp('created_at')->nullable()->index();
        });

        // Two-step login (authenticator app) for the connector admin.
        Schema::table('users', function (Blueprint $table) {
            $table->text('app_authentication_secret')->nullable();
            $table->text('app_authentication_recovery_codes')->nullable();
        });
    }

    public function down(): void
    {
        Schema::table('users', function (Blueprint $table) {
            $table->dropColumn(['app_authentication_secret', 'app_authentication_recovery_codes']);
        });
        Schema::dropIfExists('connector_audit_logs');
        Schema::dropIfExists('connector_events');
        Schema::dropIfExists('connector_mappings');
        Schema::dropIfExists('connector_pairings');
        Schema::dropIfExists('connector_settings');
    }
};
