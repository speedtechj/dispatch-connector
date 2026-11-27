<?php

namespace App\Http\Middleware;

use App\Connector\Settings;
use App\Connector\Signature;
use App\Models\AuditLog;
use App\Models\Pairing;
use Closure;
use Illuminate\Http\Request;
use Symfony\Component\HttpFoundation\IpUtils;
use Symfony\Component\HttpFoundation\Response;

/**
 * Lets a request in only with: the right IP (if locked), the token, a fresh
 * time and a valid signature. Every refusal is written to the audit log.
 */
class DispatchAuth
{
    public function handle(Request $request, Closure $next): Response
    {
        $ip = (string) $request->ip();
        $ips = config('connector.allowed_ips');

        if (Settings::on('ip_lock') && $ips && ! IpUtils::checkIp($ip, $ips)) {
            return $this->refuse($request, "IP ✗ ($ip)", 'IP not allowed', 403);
        }

        $pairing = Pairing::findByToken($request->bearerToken());
        if (! $pairing) {
            return $this->refuse($request, 'token ✗', 'Unknown or revoked token', 401);
        }

        $time = $request->header(Signature::TIME);
        if (! is_string($time) || ! ctype_digit($time)) {
            return $this->refuse($request, 'token ✓ time ✗', 'Missing time header', 401);
        }
        $off = abs(time() - (int) $time);
        if ($off > config('connector.time_window_seconds')) {
            return $this->refuse($request, 'token ✓ time ✗ (clock off '.round($off / 60).' min)', 'Request too old or clock off', 401);
        }

        if (! Signature::valid($pairing->secret, $request->header(Signature::SIGN), (int) $time, $request->method(), $request->getRequestUri(), $request->getContent())) {
            return $this->refuse($request, 'token ✓ signature ✗', 'Bad signature', 401);
        }

        $request->attributes->set('pairing', $pairing);
        $request->attributes->set('check', 'token ✓ signature ✓'.($ips && Settings::on('ip_lock') ? ' IP ✓' : ''));

        // Note the contact (not more than every 30 seconds: fewer writes to SQLite).
        if (! $pairing->last_used_at || $pairing->last_used_at->lt(now()->subSeconds(30))) {
            $pairing->forceFill(['last_used_at' => now()])->save();
            Settings::set('last_contact_at', now()->toIso8601String());
        }

        return $next($request);
    }

    protected function refuse(Request $request, string $check, string $message, int $code): Response
    {
        AuditLog::add('refused', 'refused', [
            'check' => $check,
            'message' => $message.' · '.$request->method().' '.$request->path(),
            'ip' => $request->ip(),
        ]);

        return response()->json(['message' => $message], $code);
    }
}
