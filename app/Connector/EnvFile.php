<?php

namespace App\Connector;

use RuntimeException;

/**
 * Writes values into this connector's .env (used by the setup wizard, so
 * nobody has to edit the file by hand). Only the given keys change.
 */
class EnvFile
{
    public static function path(): string
    {
        return app()->environmentFilePath();
    }

    /** @param array<string, string|null> $values */
    public static function set(array $values): void
    {
        $path = static::path();
        if (! is_file($path)) {
            throw new RuntimeException('There is no .env file yet (run: php artisan connector:setup-link).');
        }
        if (! is_writable($path)) {
            throw new RuntimeException('The .env file cannot be written by the web server (check the file owner in Plesk).');
        }

        $text = (string) file_get_contents($path);
        foreach ($values as $key => $value) {
            if (! preg_match('/^[A-Z][A-Z0-9_]*$/', $key)) {
                throw new RuntimeException("Bad .env key: $key");
            }
            $line = $key.'='.static::quote((string) $value);
            $pattern = '/^'.preg_quote($key, '/').'=.*$/m';
            $text = preg_match($pattern, $text)
                ? preg_replace_callback($pattern, fn () => $line, $text, 1)
                : rtrim($text, "\n")."\n".$line."\n";
        }

        $tmp = $path.'.tmp-'.bin2hex(random_bytes(4));
        file_put_contents($tmp, $text);
        @chmod($tmp, fileperms($path) & 0777);
        rename($tmp, $path);
    }

    public static function get(string $key): ?string
    {
        $path = static::path();
        if (! is_file($path) || ! preg_match('/^'.preg_quote($key, '/').'=(.*)$/m', (string) file_get_contents($path), $m)) {
            return null;
        }
        $v = trim($m[1]);
        if (strlen($v) >= 2 && ($v[0] === '"' || $v[0] === "'") && $v[-1] === $v[0]) {
            $v = substr($v, 1, -1);
        }

        return $v;
    }

    /** Plain words stay plain; anything else is put in single quotes (no ${} expansion), or double quotes if it has a single quote. */
    public static function quote(string $value): string
    {
        if ($value === '' || preg_match('/^[A-Za-z0-9_.:\/@+-]+$/', $value)) {
            return $value;
        }
        if (! str_contains($value, "'") && ! str_contains($value, "\n")) {
            return "'".$value."'";
        }

        return '"'.str_replace(['\\', '"', '$', "\n"], ['\\\\', '\\"', '\\$', '\\n'], $value).'"';
    }
}
