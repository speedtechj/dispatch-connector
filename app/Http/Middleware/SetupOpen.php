<?php

namespace App\Http\Middleware;

use App\Connector\Setup;
use Closure;
use Illuminate\Http\Request;
use Symfony\Component\HttpFoundation\Response;

/** /setup works only after the one-time link opened it in this browser (2 hours). */
class SetupOpen
{
    public function handle(Request $request, Closure $next): Response
    {
        $until = (int) $request->session()->get(Setup::SESSION, 0);
        if ($until < now()->getTimestamp()) {
            return response()->view('setup.closed', ['why' => 'Setup is closed. Open it with a new link: php artisan connector:setup-link (or Admin → Settings → Run setup again).'], 403);
        }

        return $next($request);
    }
}
