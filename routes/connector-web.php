<?php

use App\Http\Controllers\Connector\SetupController;
use App\Http\Middleware\SetupOpen;
use Illuminate\Support\Facades\Route;

/*
| The setup wizard (browser). Loaded by App\Providers\ConnectorServiceProvider.
*/

Route::get('setup/status', [SetupController::class, 'status'])->middleware(SetupOpen::class);
Route::get('setup/help', [SetupController::class, 'help'])->middleware(SetupOpen::class); // C10: the install part of the Help guide, before sign-in
Route::get('setup/{token}', [SetupController::class, 'enter'])->where('token', '[A-Za-z0-9]{40}')->middleware('throttle:connector-pair');
Route::get('setup', [SetupController::class, 'show'])->middleware(SetupOpen::class);
Route::post('setup', [SetupController::class, 'save'])->middleware([SetupOpen::class, 'throttle:connector-pair']);
