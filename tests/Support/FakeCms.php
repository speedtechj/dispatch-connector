<?php

namespace Tests\Support;

use App\Connector\Settings;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Schema;

/**
 * A small copy of a consolidator CMS (same table and column names as
 * Forex Calgary's), in memory, for the tests.
 */
trait FakeCms
{
    protected function setUpFakeCms(string $database = ':memory:'): void
    {
        config(['database.connections.cms' => ['driver' => 'sqlite', 'database' => $database, 'prefix' => '', 'foreign_key_constraints' => false]]);
        DB::purge('cms');
        $s = Schema::connection('cms');

        $s->create('trackstatuses', function (Blueprint $t) {
            $t->id();
            $t->unsignedBigInteger('branch_id');
            $t->boolean('is_broker')->default(false);
            $t->boolean('is_edit')->default(false);
            $t->unsignedBigInteger('user_id');
            $t->string('code')->nullable();
            $t->string('description');
            $t->boolean('is_active')->default(true);
            $t->timestamps();
        });
        $s->create('users', function (Blueprint $t) {
            $t->id();
            $t->string('first_name');
            $t->string('last_name');
            $t->string('email')->unique();
            $t->boolean('is_active')->default(true);
        });
        $s->create('locationcodes', function (Blueprint $t) {
            $t->id();
            $t->string('code');
            $t->string('location');
            $t->timestamps();
        });
        $s->create('receiveraddresses', function (Blueprint $t) {
            $t->id();
            $t->unsignedBigInteger('receiver_id');
            $t->unsignedBigInteger('provincephil_id');
            $t->unsignedBigInteger('cityphil_id');
        });
        $s->create('bookings', function (Blueprint $t) {
            $t->id();
            $t->string('booking_invoice');
            $t->string('manual_invoice')->nullable();
            $t->unsignedBigInteger('sender_id');
            $t->unsignedBigInteger('receiver_id');
            $t->unsignedBigInteger('receiveraddress_id');
            $t->unsignedBigInteger('boxtype_id');
            $t->unsignedBigInteger('batch_id');
            $t->timestamp('deleted_at')->nullable();
        });
        $s->create('invoicestatuses', function (Blueprint $t) {
            $t->id();
            $t->string('generated_invoice');
            $t->string('manual_invoice')->nullable();
            $t->unsignedBigInteger('trackstatus_id');
            $t->unsignedBigInteger('provincephil_id');
            $t->unsignedBigInteger('cityphil_id');
            $t->unsignedBigInteger('booking_id');
            $t->unsignedBigInteger('batch_id');
            $t->unsignedBigInteger('user_id');
            $t->unsignedBigInteger('receiver_id');
            $t->unsignedBigInteger('sender_id');
            $t->unsignedBigInteger('boxtype_id');
            $t->date('date_update');
            $t->text('remarks')->nullable();
            $t->string('location')->nullable();
            $t->string('waybill')->nullable();
            $t->timestamps();
        });
        $s->create('activity_log', function (Blueprint $t) {
            $t->id();
            $t->string('log_name')->nullable();
            $t->text('description');
            $t->string('subject_type')->nullable();
            $t->string('event')->nullable();
            $t->unsignedBigInteger('subject_id')->nullable();
            $t->string('causer_type')->nullable();
            $t->unsignedBigInteger('causer_id')->nullable();
            $t->longText('properties')->nullable();
            $t->char('batch_uuid', 36)->nullable();
            $t->timestamps();
        });

        $db = DB::connection('cms');
        foreach ([
            [1, 1, 'Shipped out from Warehouse', 1], [6, 2, 'Unloaded in Philippine Warehouse', 1], [7, 2, 'Loaded to Truck for Delivery', 1],
            [15, 2, 'Delivered', 1], [22, 2, 'Loaded to Truck for Delivery - 2nd Attempt', 0], [35, 2, 'Transferred Luzon Hub - Tarlac', 1],
            [45, 2, 'Transferred to Luzon Hub', 1], [51, 2, 'Loaded to truck - 2nd attempt', 1], [53, 2, 'Return To HUb - 2nd', 1],
        ] as [$id, $branch, $desc, $active]) {
            $db->table('trackstatuses')->insert(['id' => $id, 'branch_id' => $branch, 'user_id' => 1, 'description' => $desc, 'is_active' => $active]);
        }
        $db->table('users')->insert([
            ['id' => 67, 'first_name' => 'Staff', 'last_name' => 'Cavite', 'email' => 'staff@cms.test', 'is_active' => 1],
            ['id' => 88, 'first_name' => 'Dispatch', 'last_name' => 'System', 'email' => 'dispatch@cms.test', 'is_active' => 1],
        ]);
        $db->table('locationcodes')->insert(['code' => '01', 'location' => 'Forex Calgary']);
        $db->table('receiveraddresses')->insert(['id' => 500, 'receiver_id' => 300, 'provincephil_id' => 21, 'cityphil_id' => 410]);
        $db->table('bookings')->insert([
            ['id' => 900, 'booking_invoice' => '0110457', 'manual_invoice' => '302286', 'sender_id' => 200, 'receiver_id' => 300, 'receiveraddress_id' => 500, 'boxtype_id' => 3, 'batch_id' => 77],
        ]);
        $db->table('invoicestatuses')->insert([
            'generated_invoice' => '0110457', 'manual_invoice' => '302286', 'trackstatus_id' => 1, 'provincephil_id' => 21, 'cityphil_id' => 410,
            'booking_id' => 900, 'batch_id' => 77, 'user_id' => 10, 'receiver_id' => 300, 'sender_id' => 200, 'boxtype_id' => 3,
            'date_update' => '2026-10-20', 'location' => 'Calgary',
        ]);
    }

    protected function installFake(): void
    {
        Settings::set('location_code', '01');
        Settings::set('location_name', 'Forex Calgary');
        Settings::set('cms_user_id', 88);
        Settings::set('cms_user_name', 'Dispatch System');
    }

    protected function cmsRows(string $invoice = '0110457')
    {
        return DB::connection('cms')->table('invoicestatuses')->where('generated_invoice', $invoice)->orderBy('id')->get();
    }
}
