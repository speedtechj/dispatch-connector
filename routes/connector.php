<?php

use App\Http\Controllers\Connector\ApiController;
use App\Http\Middleware\DispatchAuth;
use Illuminate\Support\Facades\Route;

/*
| The connector API (prefix /api/v1). Loaded by App\Providers\ConnectorServiceProvider.
*/

Route::post('pair', [ApiController::class, 'pair'])->middleware('throttle:connector-pair');

Route::middleware(['throttle:connector', DispatchAuth::class])->group(function () {
    Route::get('health', [ApiController::class, 'health']);
    Route::get('statuses', [ApiController::class, 'statuses']);
    Route::post('statuses', [ApiController::class, 'addStatuses']);
    Route::put('mapping', [ApiController::class, 'mapping']);
    Route::post('events', [ApiController::class, 'events']);
    Route::get('results', [ApiController::class, 'results']);
    Route::get('track', [ApiController::class, 'track']);
    Route::post('track', [ApiController::class, 'trackMany']);
});
