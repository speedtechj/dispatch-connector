<?php

namespace App\Connector;

use Illuminate\Support\Facades\File;

/** How much space the connector uses, and how much the server has left. */
class Storage
{
    public static function dbBytes(): int
    {
        $f = (string) config('database.connections.'.config('database.default').'.database');
        if ($f === '' || $f === ':memory:' || ! is_file($f)) {
            return 0;
        }

        return (int) collect([$f, $f.'-wal', $f.'-shm'])->filter(fn ($x) => is_file($x))->sum(fn ($x) => filesize($x));
    }

    public static function dirBytes(string $dir): int
    {
        return is_dir($dir) ? (int) collect(File::allFiles($dir))->sum(fn ($f) => $f->getSize()) : 0;
    }

    public static function report(): array
    {
        $free = @disk_free_space(base_path());
        $total = @disk_total_space(base_path());

        return [
            'free' => $free === false ? null : (int) $free,
            'total' => $total === false ? null : (int) $total,
            'db' => static::dbBytes(),
            'backups' => static::dirBytes(storage_path('app/backups')),
            'archives' => static::dirBytes(storage_path('app/archives')),
            'logs' => static::dirBytes(storage_path('logs')),
        ];
    }

    public static function human(?int $bytes): string
    {
        if ($bytes === null) {
            return '?';
        }
        foreach (['B', 'KB', 'MB', 'GB', 'TB'] as $i => $u) {
            if ($bytes < 1024 ** ($i + 1) || $u === 'TB') {
                return ($i === 0 ? $bytes : number_format($bytes / 1024 ** $i, $i >= 3 ? 1 : 0)).' '.$u;
            }
        }

        return $bytes.' B';
    }
}
